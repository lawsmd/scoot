-- scootauras/dismiss.lua - Dismissing a reminder with its X, and bringing it back
--
-- The X on a Missing Buff or Weapon Buff reminder (missing.lua, the dismiss
-- button) writes a record here, and while the record stands the reminder's
-- permission gate reads closed (Missing.UpdateGate). A record ends three ways:
--
--   the buff returns    seen on a plain read: the player's aura while auras
--                       are not secret, the group scan, the weapon slots. The
--                       next time it drops, the reminder shows as usual
--   the hour timer      the tracker's "Show Again After" setting
--   a fresh login       the tracker's "Show Again at Each Login" setting; a
--                       /reload keeps the record
--
-- Records are per character (addon.db.char): the store of trackers is
-- account-wide, and an alt that logs in still needs its own reminder. A record
-- is the time() of the click, keyed by tracker id.
local addonName, addon = ...

local SAU = addon.ScootAuras

local Dismiss = {}
SAU.Dismiss = Dismiss

local POLL_SECONDS = 1
local SECONDS_PER_HOUR = 3600
local HOURS_MIN, HOURS_MAX = 1, 8

local ticker = nil

--------------------------------------------------------------------------------
-- Store
--------------------------------------------------------------------------------

-- Read-only unless `create`: the table is made by the first dismissal, never
-- by a read (zero-touch).
local function Records(create)
    local db = addon.db
    local char = db and db.char
    if not char then return nil end
    local records = rawget(char, "auraDismissals")
    if type(records) ~= "table" then
        if not create then return nil end
        records = {}
        char.auraDismissals = records
    end
    return records
end

-- A tracker's setting, read through its component when it is registered and
-- from the raw styling table before that (the login pass can run ahead of
-- component registration). Every key read here defaults off, so an absent
-- value is the default.
local function Setting(trackerId, key)
    local db = SAU.GetDB(trackerId)
    if db then return db[key] end
    local styling = SAU.GetStylingContainer and SAU.GetStylingContainer(false)
    local raw = styling and styling[SAU.GetComponentId(trackerId)]
    return type(raw) == "table" and raw[key] or nil
end

--- The hour count the timer waits, clamped to the selector's range.
function Dismiss.Hours(trackerId)
    local hours = tonumber(Setting(trackerId, "reshowAfterHours")) or HOURS_MIN
    return math.max(HOURS_MIN, math.min(HOURS_MAX, math.floor(hours)))
end

--------------------------------------------------------------------------------
-- Follow-up after a record moves
--------------------------------------------------------------------------------

-- Re-gates the reminder, gives back or takes its group slot, and syncs the
-- polls (this file's included). Every step is Tier 1, so a click in combat
-- may run it.
local function AfterChange(trackerId)
    local Missing = SAU.Missing
    if Missing then Missing.UpdateGate(trackerId) end
    local state = SAU._activeStates[trackerId]
    if state and state.entry and state.entry.grouped and SAU.Groups then
        SAU.Groups.RequestReflow()
    end
    if Missing then Missing.SyncTickers() end
end

--- Dismisses one reminder: the X's click.
function Dismiss.Set(trackerId)
    local records = Records(true)
    if not records or type(trackerId) ~= "number" then return end
    records[trackerId] = time()
    AfterChange(trackerId)
end

--- Ends a dismissal. Silent when there is none.
function Dismiss.Clear(trackerId)
    local records = Records(false)
    if not (records and records[trackerId]) then return end
    records[trackerId] = nil
    AfterChange(trackerId)
end

--- Seconds since the dismissal, or nil when the reminder is not dismissed.
function Dismiss.Age(trackerId)
    local records = Records(false)
    local at = records and records[trackerId]
    if type(at) ~= "number" then return nil end
    return math.max(0, time() - at)
end

--- Whether the reminder is dismissed now. The hour timer is checked here, so
-- an expired record ends at the first gate pass after it runs out. The
-- record is dropped quietly: the caller is the gate itself.
function Dismiss.IsActive(trackerId)
    local records = Records(false)
    local at = records and records[trackerId]
    if type(at) ~= "number" then return false end
    if Setting(trackerId, "reshowAfterEnabled") == true
        and time() - at >= Dismiss.Hours(trackerId) * SECONDS_PER_HOUR then
        records[trackerId] = nil
        return false
    end
    return true
end

--------------------------------------------------------------------------------
-- The buff returning (plain reads only)
--------------------------------------------------------------------------------

local function IsSecret(v)
    return issecretvalue ~= nil and issecretvalue(v)
end

-- True when the unit plainly carries one of the reminder's ids. Nothing is
-- not proof of absence and is not needed here: only presence ends a record.
local function UnitPlainlyHas(unit, trackerId, tracker)
    if addon.AurasSecretNow() then return false end
    local fn = C_UnitAuras and C_UnitAuras.GetUnitAuraBySpellID
    if type(fn) ~= "function" or type(unit) ~= "string" then return false end
    for _, id in ipairs(SAU.Missing.SpellIds(trackerId, tracker)) do
        local ok, aura = pcall(fn, unit, id)
        if ok and aura ~= nil and not IsSecret(aura) then return true end
    end
    return false
end

--- Whether the buff the reminder watches is plainly back. False whenever a
-- read is secret or fails, so a record outlives any doubt.
function Dismiss.BuffBack(trackerId, tracker)
    if not tracker then return false end
    if tracker.kind == "weaponbuff" then
        local WeaponBuff = SAU.WeaponBuff
        if not WeaponBuff then return false end
        local anyBuffed = false
        for _, slot in ipairs(WeaponBuff.Hands(tracker.unit)) do
            local state = WeaponBuff.SlotState(slot)
            if state == "bare" or state == "unknown" then return false end
            if state == "buffed" then anyBuffed = true end
        end
        return anyBuffed
    end
    if tracker.kind ~= "missingbuff" or not SAU.Missing then return false end
    -- A form swap hides the tracked spell behind another: the player has it.
    local own = (SAU.EscapingOverrideFor(tracker.spellId) ~= nil)
        or UnitPlainlyHas(SAU.EngineUnitFor(tracker), trackerId, tracker)
    if not own then return false end
    if tracker.unit == "group" and SAU.Missing.Provider(trackerId, tracker) == "scan" then
        return not SAU.Missing.GroupSignalActive(trackerId, tracker)
    end
    return true
end

--------------------------------------------------------------------------------
-- Upkeep: the poll and the login pass
--------------------------------------------------------------------------------

-- Records held by trackers live on this character now: what the poll walks.
local function AnyLiveRecord()
    local records = Records(false)
    if not records then return false end
    for trackerId in pairs(records) do
        if SAU._activeStates[trackerId] then return true end
    end
    return false
end

-- Collect first, clear second: Clear re-enters the gate and the ticker sync.
local ending = {}

local function Poll()
    local records = Records(false)
    if not records then return Dismiss.SyncTicker() end
    wipe(ending)
    for trackerId in pairs(records) do
        local tracker = SAU.GetTracker(trackerId)
        if SAU._activeStates[trackerId] and tracker then
            if not Dismiss.IsActive(trackerId) or Dismiss.BuffBack(trackerId, tracker) then
                ending[#ending + 1] = trackerId
            end
        end
    end
    for _, trackerId in ipairs(ending) do
        -- IsActive may already have dropped an expired record; re-gate anyway.
        records[trackerId] = nil
        AfterChange(trackerId)
    end
    Dismiss.SyncTicker()
end

--- Starts or stops the poll to match the live dismissed reminders. Called
-- from Missing.SyncTickers.
function Dismiss.SyncTicker()
    if AnyLiveRecord() then
        if not ticker then ticker = C_Timer.NewTicker(POLL_SECONDS, Poll) end
    elseif ticker then
        ticker:Cancel()
        ticker = nil
    end
end

-- A fresh login ends the records of trackers that ask for it, and drops the
-- records of trackers deleted on another character. A /reload is not a login.
addon.Events.On("ScootAurasDismiss", "PLAYER_ENTERING_WORLD", function(_, isInitialLogin)
    local records = Records(false)
    if not records then return end
    wipe(ending)
    for trackerId in pairs(records) do
        if not SAU.GetTracker(trackerId)
            or (isInitialLogin == true and Setting(trackerId, "reshowOnLogin") == true) then
            ending[#ending + 1] = trackerId
        end
    end
    for _, trackerId in ipairs(ending) do
        records[trackerId] = nil
    end
end)

--------------------------------------------------------------------------------
-- Debug
--------------------------------------------------------------------------------

--- One line for /<brand> debug sa missing <id>.
function Dismiss.DebugLine(trackerId)
    local age = Dismiss.Age(trackerId)
    local timer = Setting(trackerId, "reshowAfterEnabled") == true
    return string.format("dismissed=%s reshowAfter=%s reshowOnLogin=%s",
        age and string.format("%dm%02ds ago", math.floor(age / 60), age % 60) or "no",
        timer and (Dismiss.Hours(trackerId) .. "h") or "off",
        tostring(Setting(trackerId, "reshowOnLogin") == true))
end
