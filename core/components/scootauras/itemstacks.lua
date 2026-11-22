-- scootauras/itemstacks.lua - Item Stacks trackers: how many of one item the
-- bags hold, as a count on the item's icon
--
-- The sixth kind that owns no AuraContainer, and the first with an item in
-- place of a spell. Every element is Scoot art on entry.visual: the item's
-- icon from C_Item.GetItemIconByID, and the count from C_Item.GetItemCount
-- written to the stacks FontString. The count covers the bags alone, with no
-- bank and no charges. It carries no secrecy annotation and is read as a
-- plain number; one that comes back secret is written as it came and counted
-- as held, so the icon never hides on a read it could not make.
--
--   visual (Scoot, W x H from SetHostSize)
--    +- root (Scoot)                                   level visual+3
--        +- element set (Engine.BuildElementSet): the icon and the stacks
--           FontString; the duration text, the bar, the name and the drain
--           Cooldown stay hidden
--
-- The record's showWhen field is the rule for a count of 0: "always" leaves
-- the icon as it is with a 0 on it, "desat" grays it, and "held" hides the
-- root, which in a group gives the slot up (ItemStacks.HoldsSlot).
local addonName, addon = ...

local SAU = addon.ScootAuras
local Engine = SAU.Engine

local ItemStacks = {}
SAU.ItemStacks = ItemStacks

-- [trackerId] = entry, for the live trackers. The bag event repaints these
-- and nothing while the table is empty.
local live = {}
local repaintPending = false

local function IsSecret(v)
    return issecretvalue ~= nil and issecretvalue(v)
end

--------------------------------------------------------------------------------
-- The read
--------------------------------------------------------------------------------

--- The bag count for an item, and a word for how it read: "plain", "secret",
-- or nil with "no item", "no api" or "read failed".
local function ReadCount(itemId)
    if type(itemId) ~= "number" then return nil, "no item" end
    local get = C_Item and C_Item.GetItemCount
    if type(get) ~= "function" then return nil, "no api" end
    local ok, count = pcall(get, itemId)
    if not ok then return nil, "read failed" end
    if IsSecret(count) then return count, "secret" end
    if type(count) ~= "number" then return nil, "read failed" end
    return count, "plain"
end

ItemStacks.ReadCount = ReadCount

--------------------------------------------------------------------------------
-- Scoot-owned visual (per pool entry, session-permanent)
--------------------------------------------------------------------------------

local function FindElements(elements)
    local found = {}
    for _, elem in ipairs(elements or {}) do
        if elem.type == "texture" then
            found.icon = elem
        elseif elem.type == "text" then
            local source = elem.def.source
            if source == "duration" then
                found.duration = elem
            elseif source == "name" then
                found.name = elem
            elseif source == "applications" then
                found.stacks = elem
            end
        elseif elem.type == "bar" then
            found.bar = elem
        elseif elem.type == "cooldown" then
            found.cd = elem
        end
    end
    return found
end

local function EnsureVisual(entry)
    if entry.itemstacks then return entry.itemstacks end
    local visual = entry.visual

    -- Above the missing-state underlay (visual + 2), below a parked container
    -- (visual + 5) and the Edit Mode preview (visual + 10).
    local root = CreateFrame("Frame", nil, visual)
    root:SetAllPoints(visual)
    root:SetFrameLevel(visual:GetFrameLevel() + 3)
    root:Hide()

    local set = Engine.BuildElementSet(root)
    local found = FindElements(set.elements)
    local iv = {
        root = root,
        elements = set.elements,
        textFrame = set.textFrame,
        icon = found.icon,
        duration = found.duration,
        name = found.name,
        stacks = found.stacks,
        bar = found.bar,
        cd = found.cd,
        last = {},
    }
    entry.itemstacks = iv
    return iv
end

--------------------------------------------------------------------------------
-- Values (per bag event: setters only)
--------------------------------------------------------------------------------

--- Writes the count and the gray of a count of 0, and records whether the
-- bags hold none: true or false on a plain read, nil on any other.
local function PaintValues(tracker, iv, db)
    local last = iv.last
    local vis = SAU.ResolveVisibility(tracker, db)
    local count, how = ReadCount(tracker.itemId)
    last.read = how

    local empty
    if how == "plain" then empty = (count == 0) end
    iv.empty = empty

    -- ClearText first, the one call that releases the Text aspect a secret
    -- count stamped.
    local stacksFS = iv.stacks and iv.stacks.widget
    if stacksFS then
        if stacksFS.ClearText then stacksFS:ClearText() else stacksFS:SetText("") end
        if count ~= nil and vis.showStacks then
            local ok = pcall(stacksFS.SetText, stacksFS, count)
            stacksFS:SetShown(ok)
            last.count = ok and "set" or "set failed"
        else
            stacksFS:Hide()
            last.count = vis.showStacks and "no count" or "hidden"
        end
    end

    local iconTex = iv.icon and iv.icon.widget
    if iconTex and vis.showIcon then
        local gray = empty == true and SAU.ShowWhenFor(tracker) == "desat"
        iconTex:SetDesaturated(gray)
        last.desat = gray and "on" or "off"
    end
end

--------------------------------------------------------------------------------
-- The gate: a count of 0 under "held"
--------------------------------------------------------------------------------

--- Shows the root unless the rule hides a count of 0. Edit Mode forces it
-- open: the preview and the drag box live on this art. A change of the
-- verdict takes or gives up a grouped tracker's slot.
function ItemStacks.UpdateGate(trackerId)
    local state = SAU._activeStates[trackerId]
    local entry = state and state.entry
    local iv = entry and entry.itemstacks
    if not iv then return end
    local tracker = SAU.GetTracker(trackerId)
    if not tracker or not SAU.KindNeedsItem(tracker.kind) then return end
    local editing = SAU._isEditModeActive and SAU._isEditModeActive() or false

    local hidden = iv.empty == true and SAU.ShowWhenFor(tracker) == "held"
    iv.root:SetShown(editing or not hidden)
    iv.last.gate = editing and "edit mode" or (hidden and "hidden at 0" or "open")

    if iv.hidden ~= hidden then
        local first = iv.hidden == nil
        iv.hidden = hidden
        if not first and entry.grouped and SAU.Groups then
            SAU.Groups.RequestReflow()
        end
    end

    ItemStacks.SyncUse(trackerId)
end

--- Whether a grouped tracker takes a slot: one hidden at a count of 0 does
-- not. True for any tracker this file does not draw.
function ItemStacks.HoldsSlot(trackerId)
    local entry = live[trackerId]
    local iv = entry and entry.itemstacks
    if not iv then return true end
    return iv.hidden ~= true
end

--------------------------------------------------------------------------------
-- Click to use
--------------------------------------------------------------------------------

-- The click target is a SecureActionButton parented to UIParent and never
-- anchored to a Scoot frame, for the reason missingcast.lua gives: a protected
-- frame in the visual's tree would block every move of that tree in combat.
-- Its rect is copied from the visual out of combat (MissingCast.PlaceButton).
--
-- Unlike a reminder's button this one stays up in combat, where a potion is
-- used. Lua can write nothing to it then, so it keeps the rect, the item and
-- the mouse state it entered the fight with:
--   * a grouped tracker whose group reflows in combat leaves the click target
--     where the icon stood until the fight ends;
--   * an icon the rule hides at a count of 0 keeps its click target until the
--     fight ends; the click finds no item and does nothing.
--
-- An "Only in Combat" tracker is hidden out of combat, so its button carries
-- a visibility driver that shows it in combat alone, and is placed from the
-- hidden visual's rect. A grouped one has no slot until the fight starts, and
-- no rect to copy before it, so it takes no clicks.
local DRIVER_ALWAYS = "[petbattle] hide; show"
local DRIVER_COMBAT = "[petbattle] hide; [combat] show; hide"
local RECHECK_SECONDS = 0.25

local useResults = {}
local useTicker = nil
-- [entry] = trackerId for every button whose mouse is on, so one released in
-- combat is turned off when the fight ends.
local armed = {}

local function UseButtonOff(entry)
    local b = entry.useButton
    if b and b.mouseOn then
        b:EnableMouse(false)
        b.mouseOn = false
    end
    armed[entry] = nil
end

local function EnsureUseButton(entry)
    if entry.useButton then return entry.useButton end
    if InCombatLockdown() then return nil end
    -- UIParent is explicitly protected already (it parents Blizzard's own
    -- action bars), so this child changes nothing about it.
    local b = CreateFrame("Button", nil, UIParent, "SecureActionButtonTemplate")
    b:SetSize(1, 1)
    b:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", 0, 0)
    b:RegisterForClicks("AnyUp")
    -- Fire on the release, as Blizzard's own buttons do for a mouse click.
    b:SetAttribute("useOnKeyDown", false)
    b:SetAttribute("type", "item")
    b:EnableMouse(false)
    b.mouseOn = false
    entry.useButton = b
    return b
end

--- Turns one tracker's click target on or off and places it. Out of combat
-- only; in combat the button keeps what it has.
function ItemStacks.SyncUse(trackerId)
    if InCombatLockdown() then return end
    local entry = live[trackerId]
    local state = SAU._activeStates[trackerId]
    if not entry and state then entry = state.entry end
    if not entry then return end

    local function off(reason)
        useResults[trackerId] = reason
        UseButtonOff(entry)
    end

    local tracker = SAU.GetTracker(trackerId)
    local iv = entry.itemstacks
    if not (tracker and iv and live[trackerId] == entry and SAU.KindNeedsItem(tracker.kind)) then
        return off("not an item tracker")
    end
    if type(tracker.itemId) ~= "number" then return off("no item") end
    local db = SAU.GetDB(trackerId)
    if not (db and db.clickToUse ~= false) then return off("setting off") end
    if SAU._isEditModeActive and SAU._isEditModeActive() then return off("edit mode") end
    if iv.hidden == true then return off("hidden at 0") end

    local combatOnly = SAU.OnlyInCombat(tracker)
    if combatOnly then
        if entry.grouped then return off("only in combat, in a group") end
    elseif not entry.visual:IsVisible() then
        return off("visual hidden")
    end

    local place = SAU.MissingCast and SAU.MissingCast.PlaceButton
    if not place then return off("no placer") end
    local b = EnsureUseButton(entry)
    if not b then return off("no button") end
    if not place(b, entry.visual) then return off("no rect") end

    local driver = combatOnly and DRIVER_COMBAT or DRIVER_ALWAYS
    if b.driver ~= driver then
        RegisterStateDriver(b, "visibility", driver)
        b.driver = driver
    end
    local item = "item:" .. tracker.itemId
    if b:GetAttribute("item") ~= item then b:SetAttribute("item", item) end
    if not b.mouseOn then
        b:EnableMouse(true)
        b.mouseOn = true
    end
    armed[entry] = trackerId
    useResults[trackerId] = combatOnly and "clickable in combat" or "clickable"
end

-- A group reflow, a drag or a hidden parent moves or hides the visual with no
-- gate pass. While any item tracker is live or any button takes clicks, this
-- re-reads each one.
local function RecheckUse()
    if InCombatLockdown() then return end
    for entry, trackerId in pairs(armed) do
        if live[trackerId] ~= entry then UseButtonOff(entry) end
    end
    for trackerId in pairs(live) do
        ItemStacks.SyncUse(trackerId)
    end
    if not next(live) and not next(armed) and useTicker then
        useTicker:Cancel()
        useTicker = nil
    end
end

local function WatchUse()
    if not useTicker then useTicker = C_Timer.NewTicker(RECHECK_SECONDS, RecheckUse) end
end

--- Both regen edges (events.lua). The event that starts a fight arrives
-- before lockdown, so this is the last placement the fight is entered with;
-- the one that ends it catches up on what the fight moved.
function ItemStacks.RefreshUse()
    if next(live) or next(armed) then RecheckUse() end
end

--------------------------------------------------------------------------------
-- Styling and layout (Tier 1: Scoot frames only)
--------------------------------------------------------------------------------

local function PaintLive(trackerId, tracker, entry, iv)
    local db = SAU.GetDB(trackerId)
    local vis = SAU.ResolveVisibility(tracker, db)
    local shim = { container = iv.root, elements = iv.elements, entry = entry }

    SAU._ApplyIconMode(trackerId, tracker, shim)
    SAU._ApplyShapeStyling(trackerId, tracker, shim)
    SAU._ApplyBorders(trackerId, tracker, shim)
    SAU._ApplyBarStyling(trackerId, tracker, shim)
    SAU._ApplyTextStyling(trackerId, tracker, shim)
    SAU._LayoutElements(trackerId, tracker, shim)

    -- Everything the kind never shows.
    local iconElem = iv.icon
    if iconElem then
        if not vis.showIcon then
            iconElem.widget:Hide()
            if iconElem.borderFrame then iconElem.borderFrame:Hide() end
        end
        if iconElem.silhouette then iconElem.silhouette:Hide() end
    end
    if iv.duration then iv.duration.widget:Hide() end
    if iv.name then
        iv.name.widget:SetText("")
        iv.name.widget:Hide()
    end
    if iv.bar then iv.bar.widget:Hide() end
    local cdElem = iv.cd
    if cdElem then
        pcall(cdElem.widget.Clear, cdElem.widget)
        cdElem.widget:Hide()
        if cdElem.backdrop then cdElem.backdrop:Hide() end
        if cdElem.shade then cdElem.shade:Hide() end
    end

    -- An item whose data is not loaded yet has no name; the load's event
    -- (OnItemLoaded) renames the Edit Mode frame.
    local itemId = tracker.itemId
    if type(itemId) == "number" and C_Item and C_Item.GetItemNameByID
        and not C_Item.GetItemNameByID(itemId) and C_Item.RequestLoadItemDataByID then
        pcall(C_Item.RequestLoadItemDataByID, itemId)
    end

    PaintValues(tracker, iv, db)
    ItemStacks.UpdateGate(trackerId)
end

--- Full Tier 1 pass for one live tracker: build the art on first use, paint
-- it, write the count, apply the gate, and join the event fan-out.
function ItemStacks.Restyle(trackerId, tracker, state)
    local entry = state and state.entry
    if not entry then return end
    local iv = EnsureVisual(entry)
    -- Before the paint: its gate pass ends in SyncUse, which reads this.
    live[trackerId] = entry
    WatchUse()
    PaintLive(trackerId, tracker, entry, iv)
    Engine._SetResult("build.t" .. trackerId, "item stacks (no container)")
end

--- Hides the art and drops the tracker from the event fan-out. Safe for any
-- tracker id and for an entry that never built one.
function ItemStacks.Release(trackerId, entry)
    if trackerId then live[trackerId] = nil end
    local iv = entry and entry.itemstacks
    if iv then
        iv.root:Hide()
        iv.hidden, iv.empty = nil, nil
    end
    -- In combat the button stays as it is; the recheck turns it off after.
    if entry and entry.useButton and not InCombatLockdown() then UseButtonOff(entry) end
end

--- The one entry point from ApplyStyling, for every kind: an Item Stacks
-- tracker repaints, anything else on an entry that once hosted one hides it.
function ItemStacks.Sync(trackerId, tracker, state)
    if tracker and SAU.KindNeedsItem(tracker.kind) then
        ItemStacks.Restyle(trackerId, tracker, state)
    else
        ItemStacks.Release(trackerId, state and state.entry)
    end
end

-- The art is not torn down: pool frames are session-permanent, and the next
-- occupant's Sync repaints it or leaves it hidden.
function ItemStacks.OnEntryReleased(entry, trackerId)
    ItemStacks.Release(trackerId or (entry and entry.occupantId), entry)
end

--------------------------------------------------------------------------------
-- Events (registered on the bus by events.lua; dispatched here)
--------------------------------------------------------------------------------

function ItemStacks.AnyLive()
    return next(live) ~= nil
end

local function ForEachLive(fn)
    for trackerId, entry in pairs(live) do
        local tracker = SAU.GetTracker(trackerId)
        local state = SAU._activeStates[trackerId]
        local iv = entry.itemstacks
        if tracker and SAU.KindNeedsItem(tracker.kind) and state and state.entry == entry and iv then
            fn(trackerId, tracker, entry, iv)
        else
            live[trackerId] = nil
        end
    end
end

--- BAG_UPDATE_DELAYED: the count and the gate for every live tracker, once
-- per frame.
function ItemStacks.RequestRepaint()
    if repaintPending or not next(live) then return end
    repaintPending = true
    C_Timer.After(0, function()
        repaintPending = false
        ForEachLive(function(trackerId, tracker, entry, iv)
            PaintValues(tracker, iv, SAU.GetDB(trackerId))
            ItemStacks.UpdateGate(trackerId)
        end)
    end)
end

--- ITEM_DATA_LOAD_RESULT: a live tracker's item now has its name, so the
-- Edit Mode frame takes it.
function ItemStacks.OnItemLoaded(itemId)
    if not next(live) or type(itemId) ~= "number" or IsSecret(itemId) then return end
    ForEachLive(function(trackerId, tracker)
        if tracker.itemId == itemId then
            Engine.UpdateEditModeName(trackerId)
        end
    end)
end

--------------------------------------------------------------------------------
-- Debug
--------------------------------------------------------------------------------

--- Lines for /<slash> debug sa item <id>: the item, what the count read
-- returns right now, the rule, and the last paint.
function ItemStacks.DebugInfo(trackerId)
    local lines, add = addon.DebugLines()

    local tracker = SAU.GetTracker(trackerId)
    if not tracker then
        add("t%s: no such tracker", tostring(trackerId))
        return lines
    end
    local db = SAU.GetDB(trackerId)
    add("t%d name=%q kind=%s shape=%s item=%s whenZero=%s onlyInCombat=%s enabled=%s",
        trackerId, SAU.DisplayName(tracker), tostring(tracker.kind), tostring(tracker.shape),
        tostring(tracker.itemId), SAU.ShowWhenFor(tracker), tostring(tracker.onlyInCombat),
        tostring(tracker.enabled))
    add("hideStackText=%s iconMode=%s", tostring(db and db.hideStackText), tostring(db and db.iconMode))
    add("InCombatLockdown=%s editMode=%s gateOpen=%s active=%s",
        tostring(InCombatLockdown()),
        tostring(SAU._isEditModeActive and SAU._isEditModeActive()),
        tostring(SAU.CombatGateOpen(tracker)), tostring(SAU.IsTrackerActive(trackerId, tracker)))

    add("")
    add("--- item ---")
    local name, icon = SAU.DescribeItem(tracker.itemId)
    local count, how = ReadCount(tracker.itemId)
    add("name=%q icon=%s", name, tostring(icon))
    add("GetItemCount: %s (%s)", how == "plain" and tostring(count) or "-", tostring(how))

    add("")
    add("--- entry ---")
    local state = SAU._activeStates[trackerId]
    local entry = state and state.entry
    if not entry then
        add("no active entry (not claimed)")
        return lines
    end
    add("host=%sx%s grouped=%s live=%s", tostring(entry.hostW), tostring(entry.hostH),
        tostring(entry.grouped), tostring(live[trackerId] == entry))
    local iv = entry.itemstacks
    if not iv then
        add("no item art on this entry")
        return lines
    end
    add("root shown=%s empty=%s hidden=%s holdsSlot=%s", tostring(iv.root:IsShown()),
        tostring(iv.empty), tostring(iv.hidden), tostring(ItemStacks.HoldsSlot(trackerId)))
    local b = entry.useButton
    add("click: %s button=%s mouse=%s shown=%s item=%s", tostring(useResults[trackerId] or "not synced"),
        tostring(b ~= nil), tostring(b and b.mouseOn or false), tostring(b and b:IsShown() or false),
        tostring(b and b:GetAttribute("item") or "none"))
    add("--- last paint ---")
    local keys = {}
    for k in pairs(iv.last) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
        add("%s=%s", k, tostring(iv.last[k]))
    end
    return lines
end
