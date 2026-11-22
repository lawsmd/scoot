--------------------------------------------------------------------------------
-- core/debug/scootauras.lua
-- ScootAuras phase-0 probe battery (/scoot debug scootauras, alias sa)
--
-- Throwaway harness that gates the ScootAuras engine design. Every probe is a
-- Scoot-owned frame holding an AuraContainer wired slot-first, unit-last:
--   create -> SetSize -> AddAuraSlot -> SetUnit -> UpdateAllAuras
-- Unit assignment finalizes event registration against current content;
-- unit-first containers look fine out of combat and go event-dead in it.
--
-- Probes:
--   1. slot-first wiring updates through a full combat (player and target)
--   2. SetEnabled(false) parks a container; SetEnabled(true) revives it
--   3. a fresh container inside an already-used frame works beside a parked one
--   4. SetAuraSlotCandidateFilters live re-point (spell-edit path) + latency
--   5. SetAuraSlotFilterString re-point to "HELPFUL|HARMFUL" (park filter)
--   6. SetUnit re-call on a slot-bearing container (recycling optimization gate)
--   7. container cost at 10/25/50 (budget; decides whether a cap is needed)
--   8. duplicate same-spell probes both render
--
-- Observations accumulate in a results table shown by the state dump. Session
-- only; nothing persists and nothing here ships past phase 0.
--------------------------------------------------------------------------------

local addonName, addon = ...

-- Both addons list this file: window titles and messages carry the host's
-- name, and the help text its slash word.
local function Title(s) return addon.Brand .. "Auras " .. s end
local SLASH = "/" .. addon.SlashToken .. " debug sa"

local issecretvalue = _G.issecretvalue
local debugprofilestop = _G.debugprofilestop

local SA = {
    probes = {},        -- [id] = probe
    order = {},         -- creation order of probe ids
    count = 0,
    results = {},
    log = {},
    seq = 0,
}

local function SafeToString(v)
    if issecretvalue and issecretvalue(v) then return "<secret>" end
    local ok, s = pcall(tostring, v)
    return ok and s or "<unprintable>"
end

local function SetResult(key, value)
    SA.results[key] = value
end

local function Record(tag, detail)
    SA.seq = SA.seq + 1
    table.insert(SA.log, { t = GetTime(), seq = SA.seq, tag = tag, detail = detail or "" })
    if #SA.log > 200 then table.remove(SA.log, 1) end
end

local function GateClosed()
    if InCombatLockdown() then return "in combat" end
    if addon.AurasSecretNow and addon.AurasSecretNow() then return "aura restrictions active" end
    return nil
end

--------------------------------------------------------------------------------
-- Wiring
--------------------------------------------------------------------------------

-- All regions are descendants of the aura button; the engine's access stamp
-- covers them as a unit and the bindings stay legal afterward.
local function WireProbeButton(probe, centry, button)
    button:SetSize(40, 40)
    button:SetPoint("CENTER", centry.container, "CENTER", 0, 0)

    local icon = button:CreateTexture(nil, "ARTWORK")
    icon:SetAllPoints()
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)

    local dur = button:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    dur:SetPoint("TOP", button, "BOTTOM", 0, -2)

    local stacks = button:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    stacks:SetPoint("BOTTOMRIGHT", button, "BOTTOMRIGHT", -1, 1)

    local okIcon, errIcon = pcall(button.SetIcon, button, icon)
    local okDur, errDur = pcall(button.SetDurationText, button, dur, {})
    local okCount, errCount = pcall(button.SetApplicationCount, button, stacks)

    SetResult(centry.key .. ".bind.icon", okIcon and "ok" or ("FAILED: " .. SafeToString(errIcon)))
    SetResult(centry.key .. ".bind.duration", okDur and "ok" or ("FAILED: " .. SafeToString(errDur)))
    SetResult(centry.key .. ".bind.count", okCount and "ok" or ("FAILED: " .. SafeToString(errCount)))
end

-- Creates and wires one AuraContainer inside the probe's frame, slot first,
-- unit last. Returns the container entry or nil plus an error string.
local function AttachContainer(probe, spellId, unit, kind)
    local index = #probe.containers + 1
    local key = probe.id .. ".c" .. index
    local t0 = debugprofilestop()

    local ok, container = pcall(CreateFrame, "AuraContainer", nil, probe.frame, "CustomAuraContainerTemplate")
    if not ok or not container then
        SetResult(key .. ".create", "FAILED: " .. SafeToString(container))
        Record("create-fail", key)
        return nil, "container creation failed: " .. SafeToString(container)
    end

    pcall(container.SetFrameLevel, container, probe.frame:GetFrameLevel() + 5)
    pcall(container.SetSize, container, 44, 44)
    -- Containers process only while shown and anchored; an unanchored one is
    -- silently dead.
    pcall(container.SetPoint, container, "CENTER", probe.frame, "CENTER", 0, 0)

    local centry = {
        key = key,
        slotKey = key .. ".slot",
        container = container,
        spellId = spellId,
        unit = unit,
        kind = kind,
        enabled = true,
    }

    local filter = (kind == "debuff") and "HARMFUL" or "HELPFUL"
    local slotOk, slotErr = pcall(container.AddAuraSlot, container, centry.slotKey, filter, {
        candidateFilters = { includeSpellIDs = { [spellId] = true } },
        initializeFrame = function(button)
            centry.button = button
            local wok, werr = pcall(WireProbeButton, probe, centry, button)
            centry.wired = wok and true or false
            SetResult(key .. ".wire", wok and "ok" or ("FAILED: " .. SafeToString(werr)))
        end,
    })
    if not slotOk then
        SetResult(key .. ".slot", "FAILED: " .. SafeToString(slotErr))
        Record("slot-fail", key)
        return nil, "AddAuraSlot failed: " .. SafeToString(slotErr)
    end

    local uok, uerr = pcall(container.SetUnit, container, unit)
    local kok, kerr = pcall(container.UpdateAllAuras, container)
    local ms = debugprofilestop() - t0

    SetResult(key .. ".create", string.format("ok in %.2f ms (slot=%s unit=%s kick=%s)",
        ms, "ok",
        uok and unit or ("FAILED: " .. SafeToString(uerr)),
        kok and "ok" or ("FAILED: " .. SafeToString(kerr))))
    Record("created", key .. " spell=" .. tostring(spellId) .. " unit=" .. unit .. " kind=" .. kind)

    table.insert(probe.containers, centry)
    probe.active = index
    return centry
end

--------------------------------------------------------------------------------
-- Retarget kicks (target/focus containers do not self-refresh)
--------------------------------------------------------------------------------

local kickEventsArmed
local function EnsureKickEvents()
    if kickEventsArmed then return end
    kickEventsArmed = true
    local function onRetarget(event)
        local unit = (event == "PLAYER_FOCUS_CHANGED") and "focus" or "target"
        for _, id in ipairs(SA.order) do
            local probe = SA.probes[id]
            if probe then
                for _, centry in ipairs(probe.containers) do
                    if centry.unit == unit and centry.enabled then
                        pcall(centry.container.UpdateAllAuras, centry.container)
                    end
                end
            end
        end
    end
    addon.Events.On("Debug:ScootAuras", "PLAYER_TARGET_CHANGED", onRetarget)
    addon.Events.On("Debug:ScootAuras", "PLAYER_FOCUS_CHANGED", onRetarget)
end

--------------------------------------------------------------------------------
-- Probe operations
--------------------------------------------------------------------------------

local PROBE_ANCHOR_X = -420
local PROBE_ANCHOR_Y = 240
local PROBE_STEP = 56
local PROBES_PER_COLUMN = 9

local function CreateProbe(spellId, unit, kind)
    local closed = GateClosed()
    if closed then return nil, "structural window closed (" .. closed .. "); run out of combat and outside restricted content" end

    EnsureKickEvents()
    SA.count = SA.count + 1
    local id = "p" .. SA.count

    local frame = CreateFrame("Frame", addon.Brand .. "AurasProbe" .. SA.count, UIParent)
    frame:SetSize(44, 44)
    local column = math.floor((SA.count - 1) / PROBES_PER_COLUMN)
    local row = (SA.count - 1) % PROBES_PER_COLUMN
    frame:SetPoint("CENTER", UIParent, "CENTER", PROBE_ANCHOR_X + column * PROBE_STEP, PROBE_ANCHOR_Y - row * PROBE_STEP)
    if addon.Strata and addon.Strata.ApplyHUD then
        addon.Strata.ApplyHUD(frame, 25)
    end

    local label = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    label:SetPoint("RIGHT", frame, "LEFT", -4, 0)
    label:SetText(id)

    local probe = { id = id, frame = frame, containers = {} }
    SA.probes[id] = probe
    table.insert(SA.order, id)

    local centry, err = AttachContainer(probe, spellId, unit, kind)
    if not centry then return nil, err end
    return probe
end

local function ResolveProbe(arg)
    if not arg or arg == "" then return nil end
    local id = arg
    if not SA.probes[id] then id = "p" .. arg end
    return SA.probes[id]
end

local function ActiveEntry(probe)
    return probe and probe.containers[probe.active or 0] or nil
end

local function SetProbeEnabled(probe, enabled)
    local centry = ActiveEntry(probe)
    if not centry then return "no active container" end
    local ok, err = pcall(centry.container.SetEnabled, centry.container, enabled)
    centry.enabled = enabled and ok
    local verdict = ok and "ok" or ("FAILED: " .. SafeToString(err))
    SetResult(centry.key .. (enabled and ".revive" or ".park"), verdict)
    Record(enabled and "revive" or "park", centry.key .. " " .. verdict)
    return verdict
end

local function RepointSpell(probe, newSpellId)
    local centry = ActiveEntry(probe)
    if not centry then return "no active container" end
    local t0 = debugprofilestop()
    local ok, err = pcall(centry.container.SetAuraSlotCandidateFilters, centry.container, centry.slotKey,
        { includeSpellIDs = { [newSpellId] = true } })
    local ms = debugprofilestop() - t0
    local verdict
    if ok then
        centry.spellId = newSpellId
        verdict = string.format("ok in %.2f ms (call time; watch how fast the icon flips)", ms)
    else
        verdict = "FAILED: " .. SafeToString(err)
    end
    SetResult(centry.key .. ".repoint", verdict .. " -> " .. tostring(newSpellId))
    Record("repoint", centry.key .. " -> " .. tostring(newSpellId) .. " " .. verdict)
    return verdict
end

local function ParkFilter(probe)
    local centry = ActiveEntry(probe)
    if not centry then return "no active container" end
    if type(centry.container.SetAuraSlotFilterString) ~= "function" then
        SetResult(centry.key .. ".parkfilter", "method missing")
        return "SetAuraSlotFilterString missing on this build"
    end
    local ok, err = pcall(centry.container.SetAuraSlotFilterString, centry.container, centry.slotKey, "HELPFUL|HARMFUL")
    local verdict = ok and "ok (button should now stay empty forever)" or ("FAILED: " .. SafeToString(err))
    SetResult(centry.key .. ".parkfilter", verdict)
    Record("parkfilter", centry.key .. " " .. verdict)
    return verdict
end

local function ReUnit(probe, newUnit)
    local centry = ActiveEntry(probe)
    if not centry then return "no active container" end
    local ok, err = pcall(centry.container.SetUnit, centry.container, newUnit)
    local kok = pcall(centry.container.UpdateAllAuras, centry.container)
    local verdict
    if ok then
        centry.unit = newUnit
        verdict = "ok (kick=" .. tostring(kok) .. "); verify the display now tracks " .. newUnit
    else
        verdict = "FAILED: " .. SafeToString(err)
    end
    SetResult(centry.key .. ".reunit", verdict)
    Record("reunit", centry.key .. " -> " .. newUnit .. " " .. verdict)
    return verdict
end

local function FreshContainer(probe, spellId, unit, kind)
    local closed = GateClosed()
    if closed then return "structural window closed (" .. closed .. ")" end
    -- Park the current occupant first: the claim path always retires the old
    -- container rather than reusing it.
    local old = ActiveEntry(probe)
    if old and old.enabled then
        SetProbeEnabled(probe, false)
    end
    local centry, err = AttachContainer(probe, spellId, unit, kind)
    if not centry then return err end
    return "ok: container #" .. tostring(probe.active) .. " live beside " .. tostring(#probe.containers - 1) .. " parked"
end

local function RunBudget(count, spellId)
    local closed = GateClosed()
    if closed then return nil, "structural window closed (" .. closed .. ")" end
    local t0 = debugprofilestop()
    local made = 0
    for _ = 1, count do
        local probe = CreateProbe(spellId, "player", "buff")
        if not probe then break end
        made = made + 1
    end
    local ms = debugprofilestop() - t0
    local summary = string.format("%d containers in %.2f ms (%.2f ms each)", made, ms, made > 0 and (ms / made) or 0)
    SetResult("budget." .. count, summary)
    Record("budget", summary)
    return summary
end

local function ClearAll()
    for _, id in ipairs(SA.order) do
        local probe = SA.probes[id]
        if probe then
            for _, centry in ipairs(probe.containers) do
                pcall(centry.container.SetEnabled, centry.container, false)
                centry.enabled = false
            end
            probe.frame:Hide()
        end
    end
    Record("clear", "all probes parked and hidden (frames persist until reload)")
end

--------------------------------------------------------------------------------
-- Dumps
--------------------------------------------------------------------------------

local function DumpState()
    local lines, push = addon.DebugLines()

    push("=== " .. Title("Probe Battery") .. " ===")
    push("")
    push("In combat: " .. tostring(InCombatLockdown()))
    local secretNow = addon.AurasSecretNow and addon.AurasSecretNow()
    push("Aura restrictions active: " .. tostring(secretNow))
    push("")

    if #SA.order == 0 then
        push("No probes. Start with: " .. SLASH .. " create <spellId> [unit] [buff|debuff]")
    end
    for _, id in ipairs(SA.order) do
        local probe = SA.probes[id]
        if probe then
            push(("[%s] shown=%s containers=%d active=#%d"):format(
                id, tostring(probe.frame:IsShown()), #probe.containers, probe.active or 0))
            for i, centry in ipairs(probe.containers) do
                push(("    #%d spell=%s unit=%s kind=%s enabled=%s wired=%s"):format(
                    i, tostring(centry.spellId), centry.unit, centry.kind,
                    tostring(centry.enabled), tostring(centry.wired)))
            end
        end
    end
    push("")

    push("--- Recorded observations ---")
    local keys = {}
    for k in pairs(SA.results) do table.insert(keys, k) end
    table.sort(keys)
    if #keys == 0 then
        push("(none yet)")
    else
        for _, k in ipairs(keys) do
            push(k .. " = " .. tostring(SA.results[k]))
        end
    end
    push("")

    addon.DebugShowWindow(Title("Probes"), lines)
end

local function DumpLog()
    local lines = {}
    for _, e in ipairs(SA.log) do
        table.insert(lines, ("%.2f #%d [%s] %s"):format(e.t or 0, e.seq, e.tag, e.detail))
    end
    if #lines == 0 then lines[1] = "(empty)" end
    addon.DebugShowWindow(Title("Probe Log"), lines)
end

--------------------------------------------------------------------------------
-- Phase 1 lifecycle commands (drive the real ScootAuras API)
--------------------------------------------------------------------------------

local function LifecycleDump()
    local SAU = addon.ScootAuras
    local lines, push = addon.DebugLines()

    push("=== " .. Title("Lifecycle") .. " ===")
    push("")
    push("Module enabled: " .. tostring(SAU.IsModuleActive()))
    push("In combat: " .. tostring(InCombatLockdown()))
    push("Aura restrictions active: " .. tostring(addon.AurasSecretNow and addon.AurasSecretNow()))
    push("Engine initialized: " .. tostring(SAU.Engine.IsInitialized()))
    push("Pending queue: " .. tostring(SAU.Engine.HasPendingWork()))
    push("Current spec: " .. tostring(SAU.CurrentSpecID()))
    push("")

    local store = SAU.GetStore()
    local rows = SAU.SortedTrackers()
    if not store or not next(store.trackers or {}) then
        push("No trackers. Start with: " .. SLASH .. " add <spellId> [unit] [buff|debuff] [icon|bar|vbar|shape]")
    else
        local loaded, notLoaded = 0, 0
        push("--- Trackers (account-wide) ---")
        for _, row in ipairs(rows) do
            local t = row.tracker
            local active = SAU.IsTrackerActive(row.id, t)
            if active then loaded = loaded + 1 else notLoaded = notLoaded + 1 end
            local db = SAU.GetDB(row.id)
            local pand = (db and SAU._WantPandemic and SAU._WantPandemic(t, db)) and "on" or "off"
            push(("t%d '%s': spell=%s %s on %s as %s enabled=%s oic=%s miss=%s pand=%s wired=%s loaded=%s"):format(
                row.id, tostring(t.name), tostring(t.spellId), t.kind, t.unit, t.shape,
                tostring(t.enabled), tostring(SAU.OnlyInCombat(t)),
                tostring(SAU.MissingVisualFor(t)), pand,
                tostring(SAU.Engine.IsWired(row.id)), tostring(active)))
        end
        push(("(%d loaded / %d not loaded; see " .. SLASH .. " specs)"):format(loaded, notLoaded))
    end
    push("")

    push("--- Pool ---")
    if #SAU.Engine._pool == 0 then
        push("(empty)")
    end
    for _, entry in ipairs(SAU.Engine._pool) do
        push(("shell%d occupant=%s wired=[spell=%s unit=%s kind=%s] retired=%d lem=%s shown=%s grouped=%s"):format(
            entry.index, tostring(entry.occupantId), tostring(entry.wiredSpellId),
            tostring(entry.wiredUnit), tostring(entry.wiredKind), #entry.containers,
            tostring(entry.lemRegistered or false), tostring(entry.shell:IsShown()),
            tostring(entry.grouped or false)))
    end
    push("")

    if SAU.Groups then
        push("--- Groups (profile) ---")
        local groupRows = SAU.SortedGroups()
        if #groupRows == 0 then
            push("(none)")
        end
        for _, row in ipairs(groupRows) do
            local g = row.group
            local s = g.settings or {}
            push(("g%d '%s': grow=%s spacing=%s scale=%s members=[%s] enabled=%s loaded=%s"):format(
                row.id, tostring(g.name), tostring(s.grow), tostring(s.spacing), tostring(s.scale),
                table.concat(g.memberOrder or {}, ","), tostring(g.enabled ~= false),
                tostring(SAU.IsGroupActive(row.id, g))))
        end
        push("")
        push("--- Group pool ---")
        if #SAU.Groups._pool == 0 then
            push("(empty)")
        end
        for _, entry in ipairs(SAU.Groups._pool) do
            push(("group%d occupant=%s lem=%s shown=%s"):format(
                entry.index, tostring(entry.occupantId),
                tostring(entry.lemRegistered or false), tostring(entry.frame:IsShown())))
        end
        push("Group parenting queued: " .. tostring(SAU.Groups.HasPendingWork()))
        if SAU.Slots then SAU.Slots.AddDebug(push) end
        push("")
    end

    push("--- Engine observations ---")
    local keys = {}
    for k in pairs(SAU.Engine._results) do table.insert(keys, k) end
    table.sort(keys)
    if #keys == 0 then push("(none yet)") end
    for _, k in ipairs(keys) do
        push(k .. " = " .. tostring(SAU.Engine._results[k]))
    end
    push("")

    addon.DebugShowWindow(Title("Lifecycle"), lines)
end

-- Why a tracker does or does not load in the current spec. This mirrors
-- SpecAllows branch by branch, so the two must move together.
-- The host in effect and what the client answers for the questions the port
-- asks of it: which addon, the tokens, where the store is and its counts, the
-- specialization axis, the Cooldown Manager, the aura restrictions and the
-- raw saved variable.
local function HostDump()
    local SAU = addon.ScootAuras
    local lines, push = addon.DebugLines()

    push("=== " .. Title("Host") .. " ===")
    push("")
    local host = addon.AurasHost
    push("Brand: " .. tostring(addon.Brand))
    push("Host table: " .. (type(host) == "table" and "set" or "none (the fallback keys)"))
    push("Component prefix: " .. tostring(SAU.ComponentPrefix()))
    push("Module category: " .. tostring(SAU.ModuleCategory()))
    push("Module enabled: " .. tostring(SAU.IsModuleActive()))
    push("")

    push("--- Store ---")
    local store = SAU.GetStore()
    if store then
        local function count(t)
            local n = 0
            for _ in pairs(type(t) == "table" and t or {}) do n = n + 1 end
            return n
        end
        push("Found through: " .. (host and "the host table" or "db.global"))
        push(("trackers=%d groups=%d styling=%d positions=%d nextId=%s"):format(
            count(store.trackers), count(store.groups), count(store.styling),
            count(store.positions), tostring(store.nextId)))
    else
        push("No store yet")
    end
    local pos = SAU.GetEditorPosition()
    if pos then
        push(("Editor position: %s %s %s %s"):format(
            tostring(pos[1]), tostring(pos[2]), tostring(pos[3]), tostring(pos[4])))
    else
        push("Editor position: unset")
    end
    push("")

    push("--- Specialization ---")
    local Specs = addon.Specs
    push("Spec axis: " .. tostring(Specs and Specs.HasSpecAxis()))
    push("Current spec: " .. tostring(Specs and Specs.CurrentSpecID()))
    local getSpec = C_SpecializationInfo and C_SpecializationInfo.GetSpecialization or GetSpecialization
    if type(getSpec) == "function" then
        local ok, index = pcall(getSpec)
        push("GetSpecialization(): " .. (ok and SafeToString(index) or "error"))
    else
        push("GetSpecialization: absent")
    end
    local _, _, classID = UnitClass("player")
    local numForClass = C_SpecializationInfo and C_SpecializationInfo.GetNumSpecializationsForClassID
        or _G.GetNumSpecializationsForClassID
    if type(numForClass) == "function" and classID then
        local ok, n = pcall(numForClass, classID)
        push(("GetNumSpecializationsForClassID(%d): %s"):format(classID, ok and SafeToString(n) or "error"))
    else
        push("GetNumSpecializationsForClassID: absent")
    end
    local classes = Specs and Specs.Buckets() or {}
    local specCount = 0
    for _, entry in ipairs(classes) do specCount = specCount + #(entry.specs or {}) end
    push(("Specs.Buckets(): %d classes, %d specs"):format(#classes, specCount))
    push("")

    push("--- Talent trees ---")
    push("Tree axis: " .. tostring(Specs and Specs.HasTreeAxis and Specs.HasTreeAxis()))
    if Specs and Specs.ReadTrees then
        -- Both counts side by side: whether the group currencies carry
        -- per-tree points is still to be seen on the client.
        local ok, reading = pcall(Specs.ReadTrees, true)
        if not ok then
            push("ReadTrees: error " .. tostring(reading))
        elseif not reading then
            push("ReadTrees: no reading (no trees for this class, or no active config)")
        else
            push(("Spec group: %s, config: %s, held tie winner: %s"):format(
                tostring(reading.group), tostring(reading.configID), tostring(reading.held)))
            for _, tree in ipairs(reading.trees) do
                local currency = reading.currency and reading.currency[tree.groupID]
                local nodes = reading.nodes and reading.nodes[tree.groupID]
                push(("  %d '%s' group=%s tree=%s currency=%s nodes=%s%s"):format(
                    tree.id, tostring(tree.name), tostring(tree.groupID), tostring(tree.treeID),
                    tostring(currency), tostring(nodes), reading.set[tree.id] and "  <- counts" or ""))
            end
            push("Winner: " .. tostring(reading.winner) .. (reading.winner and "" or " (no points: every tree)"))
        end
    end
    for _, entry in ipairs(classes) do
        local trees = Specs.TreesForClass and Specs.TreesForClass(entry.classID) or {}
        local names = {}
        for _, tree in ipairs(trees) do names[#names + 1] = tostring(tree.name) end
        push(("  %s: %s"):format(tostring(entry.name),
            #names > 0 and table.concat(names, ", ") or "trees unreadable"))
    end
    push("")

    push("--- Cooldown Manager ---")
    push("C_CooldownViewer: " .. tostring(C_CooldownViewer ~= nil))
    local available = _G.IsCooldownViewerAvailable
    if type(available) == "function" then
        local ok, v = pcall(available)
        push("IsCooldownViewerAvailable(): " .. (ok and SafeToString(v) or "error"))
    else
        push("IsCooldownViewerAvailable: absent")
    end
    local enum = Enum and Enum.CooldownViewerCategory
    if enum and C_CooldownViewer and C_CooldownViewer.GetCooldownViewerCategorySet then
        local entries, categories = 0, 0
        for _, category in pairs(enum) do
            if type(category) == "number" then
                categories = categories + 1
                local ok, ids = pcall(C_CooldownViewer.GetCooldownViewerCategorySet, category, true)
                if ok and type(ids) == "table" and not (issecretvalue and issecretvalue(ids)) then
                    entries = entries + #ids
                end
            end
        end
        push(("Catalog: %d entries over %d categories"):format(entries, categories))
    else
        push("Catalog: no category set API")
    end
    push("")

    push("--- Client state ---")
    push("Aura restrictions active: " .. tostring(addon.AurasSecretNow and addon.AurasSecretNow()))
    push("In combat: " .. tostring(InCombatLockdown()))
    push("")

    push("--- Saved variables ---")
    local svName = addon.Brand .. "DB"
    local sv = _G[svName]
    if type(sv) == "table" then
        local version = sv.schemaVersion ~= nil and (", schemaVersion " .. tostring(sv.schemaVersion)) or ""
        push(svName .. ": present" .. version)
    else
        push(svName .. ": absent")
    end

    addon.DebugShowWindow(Title("Host"), lines)
end

local function SpecsDump()
    local SAU = addon.ScootAuras
    local lines, push = addon.DebugLines()

    local current = SAU.CurrentSpecID()
    push("=== " .. Title("Spec Gate") .. " ===")
    push("")
    push("Current spec: " .. tostring(current)
        .. (current and (" (" .. SAU.SpecName(current) .. ")") or ""))
    local named = {}
    for _, id in ipairs(SAU.DefaultSpecsForPlayer()) do
        table.insert(named, id .. "=" .. SAU.SpecName(id))
    end
    push("This class: " .. ((#named > 0) and table.concat(named, ", ") or "(not loaded)"))
    local trees = SAU.HasTreeAxis() and addon.Specs.CurrentTrees() or nil
    if SAU.HasTreeAxis() then
        local counted = {}
        for id in pairs(trees or {}) do table.insert(counted, id .. "=" .. SAU.SpecName(id)) end
        table.sort(counted)
        push("Counts as tree: " .. ((#counted > 0) and table.concat(counted, ", ") or "(not read yet)"))
    end
    push("")

    local function reason(record)
        local specs = record and record.specs
        if record and record._pendingSpecClass ~= nil then
            return "migration stamp pending (" .. tostring(record._pendingSpecClass) .. ")"
        end
        if type(specs) ~= "table" or #specs == 0 then return "no specs (loads nowhere)" end
        if not current and not trees then return "current spec unknown" end
        for _, id in ipairs(specs) do
            if id == current then return "match" end
            if trees and trees[id] then return "tree match" end
        end
        return "blocked"
    end

    push("--- Trackers ---")
    local trackerIds = {}
    for id in pairs(SAU.AllTrackers()) do table.insert(trackerIds, id) end
    table.sort(trackerIds)
    if #trackerIds == 0 then push("(none)") end
    for _, id in ipairs(trackerIds) do
        local t = SAU.GetTracker(id)
        push(("t%d '%s' specs=%s home=%s -> %s | enabled=%s group=%s active=%s"):format(
            id, tostring(t.name), SAU.DescribeSpecs(t.specs) or "none", tostring(t.homeSpec), reason(t),
            tostring(t.enabled), tostring(t.groupId),
            tostring(SAU.IsTrackerActive(id, t))))
    end

    push("")
    push("--- Groups ---")
    local groupIds = {}
    for gid in pairs(SAU.AllGroups()) do table.insert(groupIds, gid) end
    table.sort(groupIds)
    if #groupIds == 0 then push("(none)") end
    for _, gid in ipairs(groupIds) do
        local g = SAU.GetGroup(gid)
        push(("g%d '%s' specs=%s -> %s | members=%d"):format(
            gid, tostring(g.name), SAU.DescribeSpecs(g.specs) or "none", reason(g),
            #(g.memberOrder or {})))
    end

    addon.DebugShowWindow(Title("Spec Gate"), lines)
end

-- The icon swipe's pieces on a live tracker: the drain Cooldown, its clip,
-- the gray copy, the shade and the live icon. "plain" swaps the swipe for a
-- flat red square and hides the copy, "tint" keeps the icon swipe tinted red
-- with the copy hidden; the next restyle pass puts both back.
local function DumpIconSwipe(trackerId, mode)
    local SAU = addon.ScootAuras
    local Engine = SAU.Engine
    local S = Engine._SafeToString
    local entry = Engine._byTracker[trackerId]
    local tracker = SAU.GetTracker(trackerId)
    local lines, push = addon.DebugLines("=== Icon swipe (t" .. trackerId .. ") ===", "")
    if not (entry and entry.elements and tracker) then
        push("No wired tracker t" .. trackerId .. ".")
        addon.DebugShowWindow(Title("Icon Swipe"), lines)
        return
    end
    local db = SAU.GetDB(trackerId)
    local vis = db and SAU.ResolveVisibility(tracker, db)

    local function Try(obj, method, ...)
        if not (obj and obj[method]) then return "n/a" end
        local r = { pcall(obj[method], obj, ...) }
        if not r[1] then return "error: " .. S(r[2]) end
        local out = {}
        for i = 2, #r do out[#out + 1] = S(r[i]) end
        return #out > 0 and table.concat(out, ", ") or "nil"
    end
    local function Region(label, obj)
        if not obj then push(label .. ": none"); return end
        push(label .. ": shown=" .. Try(obj, "IsShown") .. " visible=" .. Try(obj, "IsVisible")
            .. " alpha=" .. Try(obj, "GetAlpha") .. " size=" .. Try(obj, "GetSize"))
        if obj.GetDrawLayer then push("  layer=" .. Try(obj, "GetDrawLayer")) end
        if obj.GetTexture then push("  texture=" .. Try(obj, "GetTexture")
            .. " desat=" .. Try(obj, "IsDesaturated") .. " vertex=" .. Try(obj, "GetVertexColor")) end
        if obj.GetNumMaskTextures then push("  masks=" .. Try(obj, "GetNumMaskTextures")) end
        if obj.GetFrameLevel then push("  level=" .. Try(obj, "GetFrameLevel")
            .. " strata=" .. Try(obj, "GetFrameStrata")) end
    end

    push("kind=" .. S(tracker.kind) .. " shape=" .. S(tracker.shape) .. " spell=" .. S(tracker.spellId)
        .. " iconMode=" .. S(db and db.iconMode))
    push("wants swipe=" .. S(SAU.WantsIconSwipe(tracker, db, vis))
        .. " missing visual=" .. S(SAU.MissingVisualFor(tracker))
        .. " result=" .. S(Engine._results["swipe.t" .. trackerId]))
    push("spell icon=" .. S(SAU._SpellIcon(tracker.spellId)))
    push("")

    local iconTex, cdElem
    for _, elem in ipairs(entry.elements) do
        if elem.type == "texture" then iconTex = elem.widget end
        if elem.type == "cooldown" then cdElem = elem end
    end
    Region("live icon", iconTex)
    if iconTex and iconTex.GetParent then
        Region("live icon parent", iconTex:GetParent())
    end
    if not cdElem then
        push("No cooldown element.")
        addon.DebugShowWindow(Title("Icon Swipe"), lines)
        return
    end
    local cd = cdElem.widget
    push("")
    Region("clip", cdElem.clip)
    push("  clips children=" .. Try(cdElem.clip, "DoesClipChildren"))
    Region("cooldown", cd)
    push("  drawSwipe=" .. Try(cd, "GetDrawSwipe") .. " drawEdge=" .. Try(cd, "GetDrawEdge")
        .. " reverse=" .. Try(cd, "GetReverse") .. " auraTime=" .. Try(cd, "GetUseAuraDisplayTime"))
    push("  times=" .. Try(cd, "GetCooldownTimes") .. " paused=" .. Try(cd, "IsPaused"))
    push("  rotation=" .. Try(cd, "GetRotation") .. " edgeScale=" .. Try(cd, "GetEdgeScale"))
    push("  points=" .. Try(cd, "GetNumPoints"))
    Region("gray copy", cdElem.backdrop)
    Region("shade", cdElem.shade)
    push("masked icon=" .. S(cdElem.maskedIcon ~= nil))

    if mode == "plain" or mode == "tint" then
        if cdElem.backdrop then cdElem.backdrop:Hide() end
        if cdElem.shade then cdElem.shade:Hide() end
        if mode == "plain" then
            pcall(cd.SetSwipeTexture, cd, "Interface\\BUTTONS\\WHITE8X8", 1, 0, 0, 1)
            pcall(cd.SetTexCoordRange, cd, { x = 0, y = 0 }, { x = 1, y = 1 })
        end
        pcall(cd.SetSwipeColor, cd, 1, 0, 0, 1)
        pcall(cd.SetDrawSwipe, cd, true)
        push("")
        push("Applied '" .. mode .. "': gray copy and shade hidden, swipe red.")
    end
    addon.DebugShowWindow(Title("Icon Swipe"), lines)
end

-- Binding-method inventory on a live tracker's engine button; gates the Shape
-- drain-swipe design (SetDurationCooldown) without guesswork.
local function DumpButtonMethods(trackerId)
    local entry = addon.ScootAuras.Engine._byTracker[trackerId]
    if not entry or not entry.button then
        addon.DebugShowWindow(Title("Button Methods"), {
            "Tracker t" .. tostring(trackerId) .. " has no wired button.",
            "Tracker ids are in " .. SLASH .. " list.",
        })
        return
    end
    local names = {
        "SetIcon", "ClearIcon", "SetDurationText", "ClearDurationText",
        "SetDurationBar", "ClearDurationBar", "SetDurationCooldown", "ClearDurationCooldown",
        "SetApplicationCount", "ClearApplicationCount", "SetApplicationBar", "ClearApplicationBar",
        "SetSpellName", "ClearSpellName", "SetAuraBorder", "ClearAuraBorder",
        "SetDispelTypeText", "ClearDispelTypeText",
        "AddPandemicRegion", "RemovePandemicRegion", "ClearPandemicRegions",
    }
    local lines = { "=== Engine button methods (t" .. trackerId .. ") ===", "" }
    for _, n in ipairs(names) do
        table.insert(lines, n .. " = " .. type(entry.button[n]))
    end
    addon.DebugShowWindow(Title("Button Methods"), lines)
end

-- A value for a dump line: "secret" for a secret, "err" for a refused read,
-- the plain value rounded otherwise. Never compares or formats a secret.
local function DV(v)
    if issecretvalue and issecretvalue(v) then return "secret" end
    if type(v) == "number" then return string.format("%.3f", v) end
    return tostring(v)
end

-- Every return of method `m` on `obj`, through DV, as one string.
local function DCall(obj, m, ...)
    if not (obj and obj[m]) then return "n/a" end
    local r = { pcall(obj[m], obj, ...) }
    if not r[1] then return "err" end
    local out = {}
    for i = 2, #r do out[#out + 1] = DV(r[i]) end
    return #out > 0 and table.concat(out, " ") or "-"
end

local function DumpRegion(push, label, region)
    if not region then
        push(label .. ": none")
        return
    end
    push(label .. ": shown=" .. DCall(region, "IsShown") .. " visible=" .. DCall(region, "IsVisible")
        .. " alpha=" .. DCall(region, "GetAlpha") .. " size=" .. DCall(region, "GetSize"))
    if region.GetFrameLevel then
        push("  level=" .. DCall(region, "GetFrameLevel") .. " strata=" .. DCall(region, "GetFrameStrata")
            .. " clips=" .. DCall(region, "DoesClipChildren"))
    end
    if region.GetTexture then
        push("  texture=" .. DCall(region, "GetTexture") .. " atlas=" .. DCall(region, "GetAtlas")
            .. " layer=" .. DCall(region, "GetDrawLayer"))
        push("  texcoord=" .. DCall(region, "GetTexCoord"))
        push("  vertex=" .. DCall(region, "GetVertexColor") .. " blend=" .. DCall(region, "GetBlendMode"))
    end
    local n = region.GetNumPoints and select(2, pcall(region.GetNumPoints, region))
    if type(n) == "number" and not issecretvalue(n) then
        for i = 1, n do
            local ok, p, rel, rp = pcall(region.GetPoint, region, i)
            if ok then
                local relName = rel and (rel.GetDebugName and select(2, pcall(rel.GetDebugName, rel))) or "?"
                push(string.format("  point%d %s -> %s %s", i, DV(p), DV(relName), DV(rp)))
            else
                push(string.format("  point%d err", i))
            end
        end
    end
end

-- The bar element of a live tracker, piece by piece: the StatusBar the engine
-- drives, its fill texture, the turned fill copy and its host, the clip, the
-- two backgrounds. Run it while the aura is up.
local function DumpBar(trackerId)
    local entry = addon.ScootAuras.Engine._byTracker[trackerId]
    local lines, push = addon.DebugLines("=== Bar element (t" .. tostring(trackerId) .. ") ===", "")
    local bar
    for _, elem in ipairs(entry and entry.elements or {}) do
        if elem.type == "bar" then bar = elem end
    end
    if not bar then
        push("No bar element on this tracker's entry. Tracker ids are in " .. SLASH .. " list.")
        addon.DebugShowWindow(Title("Bar"), lines)
        return
    end
    local tracker = addon.ScootAuras.GetTracker(trackerId)
    local db = addon.ScootAuras.GetDB(trackerId)
    push("shape=" .. DV(tracker and tracker.shape) .. " fg=" .. DV(db and db.barForegroundTexture)
        .. " bg=" .. DV(db and db.barBackgroundTexture) .. " inCombat=" .. DV(InCombatLockdown()))
    push("button=" .. DV(entry.button ~= nil) .. " buttonShown=" .. DCall(entry.button, "IsShown"))
    push("")
    local fill = bar.barFill
    DumpRegion(push, "barFill (StatusBar)", fill)
    push("  orientation=" .. DCall(fill, "GetOrientation") .. " rotates=" .. DCall(fill, "GetRotatesTexture")
        .. " reverse=" .. DCall(fill, "GetReverseFill"))
    push("  value=" .. DCall(fill, "GetValue") .. " minmax=" .. DCall(fill, "GetMinMaxValues")
        .. " timer=" .. DCall(fill, "GetTimerDuration"))
    local okT, fillTex = pcall(fill.GetStatusBarTexture, fill)
    DumpRegion(push, "fill texture", okT and fillTex or nil)
    push("  sameAsFirstSeen=" .. DV(bar._dbgFillTex == nil and "first look" or (bar._dbgFillTex == fillTex)))
    bar._dbgFillTex = bar._dbgFillTex or (okT and fillTex) or nil
    push("  file=" .. DCall(okT and fillTex or nil, "GetTexture") .. " atlas=" .. DCall(okT and fillTex or nil, "GetAtlas"))
    DumpRegion(push, "barClip", bar.barClip)
    DumpRegion(push, "barRegion", bar.widget)
    DumpRegion(push, "barBg", bar.barBg)
    DumpRegion(push, "barBgTurned", bar.barBgTurned)
    DumpRegion(push, "bgTurn", bar.bgTurn)
    addon.DebugShowWindow(Title("Bar"), lines)
end

--------------------------------------------------------------------------------
-- Spell resolution: what a tracker (or a bare spell ID) expands to, and every
-- CDM entry that touches those IDs. Built for the Flame Shock case, where the
-- CDM keys its entries on a hidden base spell (470411) and the real debuff
-- (188389) is only a linked spell on some of them.
--------------------------------------------------------------------------------

local function PlainNum(v)
    if type(v) == "number" and not issecretvalue(v) and v > 0 then return v end
    return nil
end

local function SpellLabel(spellId)
    local ok, name = pcall(C_Spell.GetSpellName, spellId)
    if ok and type(name) == "string" and not issecretvalue(name) and name ~= "" then
        return name
    end
    return "?"
end

local function CategoryName(value)
    local enum = Enum and Enum.CooldownViewerCategory
    if type(enum) == "table" then
        for k, v in pairs(enum) do
            if v == value then return k end
        end
    end
    return tostring(value)
end

-- Every CDM entry (all categories, unlearned included) as plain fields.
local function ScanCDMEntries()
    local out = {}
    local enum = Enum and Enum.CooldownViewerCategory
    if not enum or not C_CooldownViewer
        or not C_CooldownViewer.GetCooldownViewerCategorySet
        or not C_CooldownViewer.GetCooldownViewerCooldownInfo then
        return out
    end
    local cats = {}
    for _, v in pairs(enum) do
        if type(v) == "number" then table.insert(cats, v) end
    end
    table.sort(cats)
    for _, cat in ipairs(cats) do
        local ok, ids = pcall(C_CooldownViewer.GetCooldownViewerCategorySet, cat, true)
        if ok and type(ids) == "table" and not issecretvalue(ids) then
            for _, cooldownID in ipairs(ids) do
                if not issecretvalue(cooldownID) then
                    local iok, info = pcall(C_CooldownViewer.GetCooldownViewerCooldownInfo, cooldownID)
                    if iok and type(info) == "table" and not issecretvalue(info) then
                        local linked = {}
                        if type(info.linkedSpellIDs) == "table" and not issecretvalue(info.linkedSpellIDs) then
                            for _, lid in ipairs(info.linkedSpellIDs) do
                                lid = PlainNum(lid)
                                if lid then table.insert(linked, lid) end
                            end
                        end
                        table.insert(out, {
                            category = cat,
                            cooldownID = cooldownID,
                            base = PlainNum(info.spellID),
                            override = PlainNum(info.overrideSpellID),
                            tooltip = PlainNum(info.overrideTooltipSpellID),
                            linked = linked,
                            isKnown = info.isKnown,
                            hasAura = info.hasAura,
                            selfAura = info.selfAura,
                            isInvisible = info.isInvisible,
                        })
                    end
                end
            end
        end
    end
    return out
end

local function SpellDump(arg)
    local SAU = addon.ScootAuras
    local Engine = SAU.Engine
    local lines, push = addon.DebugLines()

    local n = tonumber(arg)
    if not n then return end

    -- Tracker ids are small profile counters; anything else is a spell id.
    local trackerId, tracker = nil, SAU.GetTracker(n)
    local spellId
    if tracker then
        trackerId = n
        spellId = tracker.spellId
    else
        spellId = n
    end

    push("=== " .. Title("spell resolution") .. " ===")
    push("")
    push("In combat: " .. tostring(InCombatLockdown())
        .. "  aura restrictions: " .. tostring(addon.AurasSecretNow and addon.AurasSecretNow())
        .. "  structural gate open: " .. tostring(Engine.CanDoStructuralWork()))
    push("")

    if tracker then
        push(("Tracker t%d '%s': spell=%s kind=%s unit=%s shape=%s enabled=%s owner=%s"):format(
            trackerId, tostring(tracker.name), tostring(spellId), tostring(tracker.kind), tostring(tracker.unit),
            tostring(tracker.shape), tostring(tracker.enabled), tostring(tracker.owner)))
        if not spellId then
            push("This kind tracks no spell. See " .. SLASH .. " power " .. trackerId)
            addon.DebugShowWindow(Title("Spell Resolution"), lines)
            return
        end
        push("Filter string: " .. tostring(SAU.FilterForKind(tracker.kind)))
        local entry = Engine._byTracker[trackerId]
        if entry then
            push(("Pool entry shell%d: container=%s button=%s wired=%s wiredSpell=%s wiredUnit=%s wiredKind=%s retired=%d desiredEnabled=%s enabledDirty=%s"):format(
                entry.index, tostring(entry.container ~= nil), tostring(entry.button ~= nil),
                tostring(entry.wired), tostring(entry.wiredSpellId), tostring(entry.wiredUnit),
                tostring(entry.wiredKind), #(entry.containers or {}), tostring(entry.desiredEnabled),
                tostring(entry.enabledDirty)))
            local shown = entry.shell and entry.shell:IsShown()
            push("Shell shown: " .. tostring(shown) .. "  grouped: " .. tostring(entry.grouped or false))
        else
            push("Pool entry: NONE (tracker not claimed)")
        end
        push("Pending wire: " .. tostring(Engine.HasPendingWork()))
        for _, key in ipairs({ "build.t" .. trackerId, "wire.t" .. trackerId, "filters.t" .. trackerId,
                               "cadence.t" .. trackerId }) do
            if Engine._results[key] ~= nil then
                push(key .. " = " .. tostring(Engine._results[key]))
            end
        end
    else
        push("Spell " .. spellId .. " (no tracker with that id; treated as a spell ID)")
    end
    push("")

    -- What the player sees for this ID (fresh override state).
    SAU.InvalidateSpellDescriptions()
    local dname, dicon, dshown = SAU.DescribeSpell(spellId)
    push(("Described as: '%s' icon=%s via spell %d%s"):format(
        dname, tostring(dicon), dshown, (dshown ~= spellId) and (" (override of " .. spellId .. ")") or ""))
    local ook, ov = pcall(C_Spell.GetOverrideSpell, spellId)
    push("C_Spell.GetOverrideSpell(" .. spellId .. ") = " .. (ook and tostring(ov) or ("ERR " .. tostring(ov))))
    local bok, bs = pcall(C_Spell.GetBaseSpell, spellId)
    push("C_Spell.GetBaseSpell(" .. spellId .. ") = " .. (bok and tostring(bs) or ("ERR " .. tostring(bs))))
    push("Own name/icon: '" .. SpellLabel(spellId) .. "'")
    push("")

    -- The include set the engine would build right now.
    local filters = Engine._BuildCandidateFilters({ spellId = spellId })
    local include = filters and filters.includeSpellIDs or {}
    local ids = {}
    for id in pairs(include) do table.insert(ids, id) end
    table.sort(ids)
    push("--- includeSpellIDs (" .. #ids .. ") ---")
    for _, id in ipairs(ids) do
        push(("  %d  %s"):format(id, SpellLabel(id)))
    end
    push("")

    -- Every CDM entry touching any included ID.
    local wanted = {}
    for id in pairs(include) do wanted[id] = true end
    push("--- CDM entries touching these IDs ---")
    local entries = ScanCDMEntries()
    local hits = 0
    for _, e in ipairs(entries) do
        local touch = (e.base and wanted[e.base]) or (e.override and wanted[e.override])
            or (e.tooltip and wanted[e.tooltip])
        if not touch then
            for _, lid in ipairs(e.linked) do
                if wanted[lid] then touch = true break end
            end
        end
        if touch then
            hits = hits + 1
            local linkedStr = {}
            for _, lid in ipairs(e.linked) do
                table.insert(linkedStr, lid .. " " .. SpellLabel(lid))
            end
            push(("  [%s] cooldownID=%s base=%s '%s' override=%s%s tooltipOverride=%s linked=[%s] known=%s hasAura=%s selfAura=%s invisible=%s"):format(
                CategoryName(e.category), tostring(e.cooldownID), tostring(e.base),
                e.base and SpellLabel(e.base) or "?",
                tostring(e.override), e.override and (" '" .. SpellLabel(e.override) .. "'") or "",
                tostring(e.tooltip), table.concat(linkedStr, ", "),
                tostring(e.isKnown), tostring(e.hasAura), tostring(e.selfAura), tostring(e.isInvisible)))
        end
    end
    if hits == 0 then
        push("  (none: the ID is off-catalog; the include set is the raw ID only)")
    end
    push("Catalog scanned: " .. #entries .. " entries")
    push("")

    -- What the picker shows for this ID, if it is a catalog base.
    local Picker = addon.UI and addon.UI.ScootAuraCDMPicker
    if Picker and Picker.BuildCatalog then
        local cell
        for _, c in ipairs(Picker.BuildCatalog()) do
            if c.spellId == spellId or c.shownSpellId == spellId or c.baseSpellId == spellId then
                cell = c
                break
            end
        end
        if cell then
            push(("Picker cell: '%s' stores %d (entry base %s) shows %d icon=%s"):format(
                cell.name, cell.spellId, tostring(cell.baseSpellId), tostring(cell.shownSpellId),
                tostring(cell.icon)))
        else
            push("Picker cell: none (not a CDM entry identity for this character)")
        end
    end

    -- Live aura check (plain outside restrictions; a debuff tracker wants a target).
    if tracker and not (addon.AurasSecretNow and addon.AurasSecretNow()) then
        push("")
        local unit = tracker.unit or "target"
        if UnitExists(unit) then
            push("--- Auras on " .. unit .. " matching the include set (plain read, out of restrictions) ---")
            local found = 0
            for _, id in ipairs(ids) do
                local aok, data = pcall(C_UnitAuras.GetUnitAuraBySpellID, unit, id)
                if aok and type(data) == "table" and not issecretvalue(data) then
                    found = found + 1
                    push(("  %d %s source=%s"):format(id, tostring(data.name), tostring(data.sourceUnit)))
                end
            end
            if found == 0 then push("  (none present right now)") end
        else
            push("No " .. unit .. "; target something with the aura up and re-run for a live match check.")
        end
    end

    addon.DebugShowWindow(Title("Spell Resolution"), lines)
end

local function CatalogDump()
    local Picker = addon.UI and addon.UI.ScootAuraCDMPicker
    if not (Picker and Picker.BuildCatalog) then
        addon:Print("CDM picker not loaded.")
        return
    end
    local lines = { "=== " .. Title("CDM picker catalog (as the grid shows it)") .. " ===", "" }
    local cells = Picker.BuildCatalog()
    for _, c in ipairs(cells) do
        local notes = {}
        if c.baseSpellId and c.baseSpellId ~= c.spellId then
            table.insert(notes, "tooltip override of base " .. c.baseSpellId)
        end
        if c.shownSpellId and c.shownSpellId ~= c.spellId then
            table.insert(notes, "shown as " .. c.shownSpellId)
        end
        local via = (#notes > 0) and ("  (" .. table.concat(notes, "; ") .. ")") or ""
        table.insert(lines, ("%-32s stores %d%s"):format(c.name, c.spellId, via))
    end
    table.insert(lines, "")
    table.insert(lines, #cells .. " cells")
    addon.DebugShowWindow(Title("Catalog"), lines)
end

--------------------------------------------------------------------------------
-- Dispatch
--------------------------------------------------------------------------------

local VALID_UNITS = {
    player = true, group = true, target = true, focus = true,
    weapons = true, mainhand = true, offhand = true,
}
local VALID_SHAPES = { icon = true, bar = true, vbar = true, shape = true, text = true, icontext = true, icons = true }
local VALID_KINDS = {
    buff = true, debuff = true, buffstacks = true, debuffstacks = true,
    missingbuff = true, classpower = true, classresource = true, cooldown = true,
    reactive = true, weaponbuff = true, itemstacks = true,
}

local Commands = addon.Commands

local function lc(s) return string.lower(s or "") end

local function setTrackerEnabled(word, a1)
    local trackerId = tonumber(a1)
    local ok, err = addon.ScootAuras.SetTrackerEnabled(trackerId or -1, word == "enable")
    addon:Print(ok and (Title("t") .. trackerId .. " " .. word .. "d.") or (word .. " failed: " .. tostring(err)))
end

-- The last string `sa export` produced. Chat input caps at 255 characters,
-- so `sa import last` is the round trip; the Aura List box is the paste path.
local lastExport

local function exportRecord(a1)
    local SAU = addon.ScootAuras
    local prefix, num = lc(a1):match("^([tg]?)(%d+)$")
    if not num then return Commands.USAGE end
    local id = tonumber(num)
    local key = (prefix ~= "" and prefix or "t") .. id
    local str, err
    if prefix == "g" then
        str, err = SAU.ExportGroup(id)
    else
        str, err = SAU.ExportTracker(id)
    end
    local lines, push = addon.DebugLines()
    if str then
        lastExport = str
        push(str)
    else
        push("Export failed: %s", tostring(err))
    end
    addon.DebugShowWindow(Title("Export ") .. key, lines)
end

local function importRecord(a1)
    local SAU = addon.ScootAuras
    local str = (lc(a1) == "last") and lastExport or a1
    if not str then return Commands.USAGE end
    local lines, push = addon.DebugLines()
    local result, err = SAU.ImportString(str)
    if result then
        if result.kind == "group" then
            push("g%d imported with %d members", result.id, #(result.memberIds or {}))
        else
            push("t%d imported", result.id)
        end
        if not SAU.Engine.CanDoStructuralWork() then
            push("Wiring queued; it applies when combat or instance restrictions end.")
        end
    else
        push("Import failed: %s", tostring(err))
    end
    addon.DebugShowWindow(Title("Import"), lines)
end

local function setGroupEnabled(a1, a2)
    local gid = tonumber(a1)
    local word = lc(a2)
    if not gid or (word ~= "on" and word ~= "off") then return Commands.USAGE end
    local ok, err = addon.ScootAuras.SetGroupEnabled(gid, word == "on")
    local lines, push = addon.DebugLines()
    push(ok and ("g%d switched %s"):format(gid, word) or ("genable failed: " .. tostring(err)))
    addon.DebugShowWindow(Title("Group Enable"), lines)
end

local function createProbes(times, a1, a2, a3)
    local spellId = tonumber(a1)
    if not spellId then return Commands.USAGE end
    a2, a3 = lc(a2), lc(a3)
    local unit = VALID_UNITS[a2] and a2 or "player"
    local kind = (a3 == "debuff" or a2 == "debuff") and "debuff" or "buff"
    for _ = 1, times do
        local probe, err = CreateProbe(spellId, unit, kind)
        if probe then
            addon:Print((Title("probe %s: spell %d on %s (%s)")):format(probe.id, spellId, unit, kind))
        else
            addon:Print(Title("probe failed: ") .. tostring(err))
            return
        end
    end
end

local function setProbeEnabled(word, a1)
    local probe = ResolveProbe(lc(a1))
    if not probe then addon:Print("Unknown probe. See " .. SLASH .. " state") return end
    addon:Print(Title(word) .. " " .. probe.id .. ": " .. SetProbeEnabled(probe, word == "revive"))
end

-- Cadence lock probes: dump the record, force the lock bar's value
-- (geometry check), or show the lock bar (alpha) to watch it drain.
local function cadence(a1, a2, a3)
    local SAU = addon.ScootAuras
    local trackerId = tonumber(a1)
    local Cadence = SAU.Cadence
    if not trackerId or not Cadence then return Commands.USAGE end
    a2, a3 = lc(a2), lc(a3)
    -- Tracker ids are small profile counters; a spell id (e.g. 589 for
    -- Shadow Word: Pain) resolves to every bar tracker on that spell.
    local ids = {}
    if SAU.GetTracker(trackerId) then
        ids[1] = trackerId
    else
        for _, row in ipairs(SAU.SortedTrackers()) do
            if row.tracker.spellId == trackerId and SAU.IsBarShape(row.tracker.shape) then
                table.insert(ids, row.id)
            end
        end
        if #ids == 0 then
            addon:Print(Title("cadence: no tracker with id ") .. trackerId
                .. " and no bar tracker on spell " .. trackerId .. " (ids: " .. SLASH .. ")")
            return
        end
    end
    -- on/off: flip the tracker's toggle without the editor (same db key
    -- the Bar tab writes), then re-apply so Configure grabs the object.
    if a2 == "on" or a2 == "off" then
        local want = (a2 == "on")
        for _, id in ipairs(ids) do
            local db = SAU.GetDB(id)
            if db then db.barLockCadence = want end
            local comp = addon.Components and addon.Components[SAU.GetComponentId(id)]
            if comp and comp.ApplyStyling then
                C_Timer.After(0, function() comp:ApplyStyling() end)
            end
            addon:Print((Title("cadence t%d barLockCadence=%s%s")):format(
                id, tostring(want), db and "" or " (no db)"))
        end
        return
    end
    if a2 == "set" or a2 == "alpha" or a2 == "mirror" then
        for _, id in ipairs(ids) do
            local ok, err = Cadence.DebugSet(id, a2, a3)
            addon:Print(ok and (Title("cadence t") .. id .. " " .. a2 .. " " .. tostring(a3))
                or ("cadence t" .. id .. " " .. a2 .. " failed: " .. tostring(err)))
        end
        return
    end
    local out = {}
    for _, id in ipairs(ids) do
        local t = SAU.GetTracker(id)
        local db = SAU.GetDB(id)
        table.insert(out, ("=== Cadence lock (t%d '%s' spell=%s %s on %s) ==="):format(
            id, tostring(t and t.name), tostring(t and t.spellId), tostring(t and t.kind), tostring(t and t.unit)))
        table.insert(out, "barLockCadence(db)=" .. tostring(db and db.barLockCadence)
            .. " barFillMode(db)=" .. tostring(db and db.barFillMode))
        local lines, err = Cadence.DebugInfo(id)
        if lines then
            for _, l in ipairs(lines) do table.insert(out, l) end
        else
            table.insert(out, tostring(err))
        end
        table.insert(out, "")
    end
    addon.DebugShowWindow(Title("Cadence"), out)
end

-- Verb functions receive the raw tokens after the word, nil when absent;
-- lc() lowercases only the ones compared against a word list.
addon:RegisterDebugCommand({
    name = "scootauras", aliases = { "sa", "auras" }, help = Title("lifecycle commands and probes"),
    default = "state",
    verbs = {
        { word = "state", help = "probe battery and recorded results", fn = DumpState },
        { word = "list", help = "lifecycle dump of trackers and groups", fn = LifecycleDump },
        { word = "specs", help = "per record: stored specs, current spec, gate verdict", fn = SpecsDump },
        { word = "host", help = "the host in effect: brand, tokens, store, spec axis, Cooldown Manager, saved variable", fn = HostDump },
        { word = "catalog", help = "every picker cell: shown name, stored base", fn = CatalogDump },
        { word = "log", help = "probe log", fn = DumpLog },
        { word = "add", usage = "add <spellId|itemId|classpower|classresource|weaponbuff> [player|group|target|focus|weapons|mainhand|offhand] [buff|debuff|buffstacks|debuffstacks|missingbuff|cooldown|reactive|itemstacks] [icon|bar|vbar|shape|text|icontext|icons]",
          help = "create a tracker; the arguments after the first are order-free, and with itemstacks the number is an item", fn = function(a1, a2, a3, a4)
            local spellId = tonumber(a1)
            local unit, shape, kind = nil, nil, "buff"
            for _, a in ipairs({ lc(a1), lc(a2), lc(a3), lc(a4) }) do
                if VALID_UNITS[a] then unit = a end
                if VALID_SHAPES[a] then shape = a end
                if VALID_KINDS[a] then kind = a end
            end
            -- A kind with no spell (classpower, classresource) takes the kind word first.
            if not spellId and addon.ScootAuras.KindNeedsSpell(kind) then return Commands.USAGE end
            local itemId
            if addon.ScootAuras.KindNeedsItem(kind) then
                if not spellId then return Commands.USAGE end
                itemId, spellId = spellId, nil
            end
            unit = unit or addon.ScootAuras.DefaultUnitForKind(kind)
            shape = shape or addon.ScootAuras.DefaultShapeForKind(kind)
            local trackerId, err = addon.ScootAuras.CreateTracker({
                -- Ungated on purpose: a probe tracker that stays invisible until
                -- you pull something reads as a broken probe.
                spellId = spellId, itemId = itemId, kind = kind, unit = unit, shape = shape,
                onlyInCombat = false,
            })
            if trackerId then
                addon:Print((Title("t%d created: %s %s (%s on %s as %s)")):format(
                    trackerId, itemId and "item" or "spell", tostring(itemId or spellId), kind, unit, shape))
                if not addon.ScootAuras.Engine.CanDoStructuralWork() then
                    addon:Print("Wiring queued; it applies when combat or instance restrictions end.")
                end
            else
                addon:Print(Title("add failed: ") .. tostring(err))
            end
        end },
        { word = "del", usage = "del <id>", help = "delete a tracker", fn = function(a1)
            local trackerId = tonumber(a1)
            local ok, err = addon.ScootAuras.DeleteTracker(trackerId or -1)
            addon:Print(ok and (Title("t") .. trackerId .. " deleted.") or ("Delete failed: " .. tostring(err)))
        end },
        { word = "enable", usage = "enable <id>", help = "enable a tracker", fn = function(a1) setTrackerEnabled("enable", a1) end },
        { word = "disable", usage = "disable <id>", help = "disable a tracker", fn = function(a1) setTrackerEnabled("disable", a1) end },
        { word = "genable", usage = "genable <gid> <on|off>", help = "switch a group on or off", fn = setGroupEnabled },
        { word = "export", usage = "export <t<id>|g<gid>>", help = "an aura or a group as an import string; a bare number is a tracker", fn = exportRecord },
        { word = "import", usage = "import <string|last>", help = "create records from an aura string; last re-imports the last export (chat input caps at 255 characters)", fn = importRecord },
        { word = "edit", usage = "edit [id]", help = "open the editor on a tracker, or on a fresh draft", fn = function(a1)
            if not addon.ShowScootAuraEditor then
                addon:Print("Editor unavailable.")
                return
            end
            if not addon.ScootAuras.IsModuleActive() then
                addon:Print(Title("module is disabled (enable it on the Features page, then reload)."))
                return
            end
            local trackerId = tonumber(a1)
            addon.ShowScootAuraEditor(trackerId)
            addon:Print(trackerId and (Title("editor opened for t") .. trackerId)
                or Title("editor opened with a fresh draft."))
        end },
        { word = "gadd", usage = "gadd [name]", help = "create a group", fn = function(a1, a2, a3)
            local name = a1 or ""
            if a2 then name = name .. " " .. a2 end
            if a3 then name = name .. " " .. a3 end
            local gid, err = addon.ScootAuras.CreateGroup(name)
            addon:Print(gid and (Title("g") .. gid .. " created.") or ("Group add failed: " .. tostring(err)))
        end },
        { word = "gdel", usage = "gdel <gid>", help = "delete a group and its members", fn = function(a1)
            local gid = tonumber(a1)
            local ok, err = addon.ScootAuras.DeleteGroup(gid or -1)
            addon:Print(ok and (Title("g") .. gid .. " deleted with its members.") or ("Group delete failed: " .. tostring(err)))
        end },
        { word = "join", usage = "join <id> <gid> [index]", help = "move a tracker into a group", fn = function(a1, a2, a3)
            local trackerId, gid = tonumber(a1), tonumber(a2)
            if not trackerId or not gid then return Commands.USAGE end
            local ok, err = addon.ScootAuras.SetTrackerGroup(trackerId, gid, tonumber(a3))
            addon:Print(ok and (Title("t") .. trackerId .. " joined g" .. gid .. ".") or ("Join failed: " .. tostring(err)))
            if ok and not addon.ScootAuras.Engine.CanDoStructuralWork() then
                addon:Print("The move applies when combat or instance restrictions end.")
            end
        end },
        { word = "leave", usage = "leave <id>", help = "take a tracker out of its group", fn = function(a1)
            local trackerId = tonumber(a1)
            local ok, err = addon.ScootAuras.SetTrackerGroup(trackerId or -1, nil)
            addon:Print(ok and (Title("t") .. trackerId .. " left its group.") or ("Leave failed: " .. tostring(err)))
        end },
        { word = "reconcile", help = "run the active-profile reconcile", fn = function()
            addon.ScootAuras.ReconcileForActiveProfile("debug")
            addon:Print(Title("reconcile ran. See " .. SLASH .. " list"))
        end },
        { word = "flush", help = "attempt an engine flush; a no-op while the structural window is closed", fn = function()
            addon.ScootAuras.Engine.TryFlush("debug")
            addon:Print(Title("flush attempted (no-op while the structural window is closed)."))
        end },
        { word = "methods", usage = "methods <id>", help = "button binding inventory", fn = function(a1)
            local trackerId = tonumber(a1)
            if not trackerId then return Commands.USAGE end
            DumpButtonMethods(trackerId)
        end },
        { word = "bar", usage = "bar <id>", help = "a bar tracker's pieces: the engine's StatusBar, its fill texture, the turned fill, the clip, the backgrounds",
          fn = function(a1)
            local trackerId = tonumber(a1)
            if not trackerId then return Commands.USAGE end
            DumpBar(trackerId)
        end },
        { word = "swipe", usage = "swipe <id> [plain|tint]", help = "icon swipe pieces; plain or tint swaps in a red test swipe until the next restyle",
          fn = function(a1, a2)
            local trackerId = tonumber(a1)
            if not trackerId then return Commands.USAGE end
            DumpIconSwipe(trackerId, a2)
        end },
        { word = "spell", usage = "spell <N|spellId>", help = "include set, CDM entries, picker cell, live aura check; N from a tN row in list",
          fn = function(a1)
            if not tonumber(a1) then return Commands.USAGE end
            SpellDump(a1)
        end },
        { word = "missing", usage = "missing <id>", help = "missing-buff reminder: gate container, clip, secrecy, group scan", fn = function(a1)
            local SAU = addon.ScootAuras
            local trackerId = tonumber(a1)
            if not trackerId or not SAU.Missing then return Commands.USAGE end
            addon.DebugShowWindow(Title("Missing Buff t") .. trackerId, SAU.Missing.DebugInfo(trackerId))
        end },
        { word = "power", usage = "power <id>", help = "class power tracker: display power, secrecy, reads, colors, last paint", fn = function(a1)
            local SAU = addon.ScootAuras
            local trackerId = tonumber(a1)
            if not trackerId or not SAU.ClassPower then return Commands.USAGE end
            addon.DebugShowWindow(Title("Class Power t") .. trackerId, SAU.ClassPower.DebugInfo(trackerId))
        end },
        { word = "stacks", usage = "stacks <id>", help = "stacks tracker: max stacks and its source, the per-id reads, the pieces, the bind results", fn = function(a1)
            local trackerId = tonumber(a1)
            local SAU = addon.ScootAuras
            if not trackerId or not SAU.Stacks then return Commands.USAGE end
            addon.DebugShowWindow(Title("Stacks t") .. trackerId, SAU.Stacks.DebugInfo(trackerId))
        end },
        { word = "resource", usage = "resource <id>", help = "class resource tracker: resolved resource, secrecy, reads, pip count, rune order, last paint", fn = function(a1)
            local SAU = addon.ScootAuras
            local trackerId = tonumber(a1)
            if not trackerId or not SAU.ClassResource then return Commands.USAGE end
            addon.DebugShowWindow(Title("Class Resource t") .. trackerId, SAU.ClassResource.DebugInfo(trackerId))
        end },
        { word = "cooldown", usage = "cooldown <id>", help = "spell cooldown or reactive ability tracker: resolved spell, known gate, secrecy of every read, the usable read, show rule, last paint", fn = function(a1)
            local SAU = addon.ScootAuras
            local trackerId = tonumber(a1)
            if not trackerId or not SAU.Cooldown then return Commands.USAGE end
            addon.DebugShowWindow(Title("Spell Cooldown t") .. trackerId, SAU.Cooldown.DebugInfo(trackerId))
        end },
        { word = "item", usage = "item <id>", help = "item stacks tracker: the item, the bag count read, the rule for a count of 0, last paint", fn = function(a1)
            local SAU = addon.ScootAuras
            local trackerId = tonumber(a1)
            if not trackerId or not SAU.ItemStacks then return Commands.USAGE end
            addon.DebugShowWindow(Title("Item Stacks t") .. trackerId, SAU.ItemStacks.DebugInfo(trackerId))
        end },
        { word = "slots", usage = "slots [on|off]", help = "group slots that follow state: off lays every group out on its plain chain for the session; the chain's state is in list",
          fn = function(a1)
            local Slots = addon.ScootAuras.Slots
            if not Slots then return Commands.USAGE end
            if a1 == "on" or a1 == "off" then
                Slots.SetEnabled(a1 == "on")
            elseif a1 ~= nil and a1 ~= "" then
                return Commands.USAGE
            end
            addon:Print(Title("group slots " .. (Slots.IsEnabled() and "on" or "off") .. "."))
        end },
        { word = "cadence", usage = "cadence <id|spellId> [on|off|set <0..1>|alpha <0..1>|mirror <y|off>]",
          help = "cadence lock record and probes", fn = cadence },
        { word = "create", usage = "create <spellId> [player|target|focus] [buff|debuff]", help = "attach a session-only probe container",
          fn = function(a1, a2, a3) return createProbes(1, a1, a2, a3) end },
        { word = "dupe", usage = "dupe <spellId> [player|target|focus] [buff|debuff]", help = "two probes on one spell",
          fn = function(a1, a2, a3) return createProbes(2, a1, a2, a3) end },
        { word = "park", usage = "park <n>", help = "disable a probe's container", fn = function(a1) setProbeEnabled("park", a1) end },
        { word = "revive", usage = "revive <n>", help = "re-enable a parked probe", fn = function(a1) setProbeEnabled("revive", a1) end },
        { word = "fresh", usage = "fresh <n> <spellId> [unit] [kind]", help = "park the probe's container and attach a new one",
          fn = function(a1, a2, a3, a4)
            local probe = ResolveProbe(lc(a1))
            local spellId = tonumber(a2)
            if not probe or not spellId then return Commands.USAGE end
            a3, a4 = lc(a3), lc(a4)
            local unit = VALID_UNITS[a3] and a3 or "player"
            local kind = (a4 == "debuff" or a3 == "debuff") and "debuff" or "buff"
            addon:Print(Title("fresh ") .. probe.id .. ": " .. FreshContainer(probe, spellId, unit, kind))
        end },
        { word = "repoint", usage = "repoint <n> <spellId>", help = "point the probe's container at another spell", fn = function(a1, a2)
            local probe = ResolveProbe(lc(a1))
            local spellId = tonumber(a2)
            if not probe or not spellId then return Commands.USAGE end
            addon:Print(Title("repoint ") .. probe.id .. ": " .. RepointSpell(probe, spellId))
        end },
        { word = "parkfilter", usage = "parkfilter <n>", help = "set a filter string the slot can never match", fn = function(a1)
            local probe = ResolveProbe(lc(a1))
            if not probe then addon:Print("Unknown probe. See " .. SLASH .. " state") return end
            addon:Print(Title("parkfilter ") .. probe.id .. ": " .. ParkFilter(probe))
        end },
        { word = "setunit", usage = "setunit <n> <player|target|focus>", help = "SetUnit on the probe's container", fn = function(a1, a2)
            local probe = ResolveProbe(lc(a1))
            a2 = lc(a2)
            if not probe or not VALID_UNITS[a2] then return Commands.USAGE end
            addon:Print(Title("setunit ") .. probe.id .. ": " .. ReUnit(probe, a2))
        end },
        { word = "budget", usage = "budget <count> <spellId>", help = "time the creation of N probe containers", fn = function(a1, a2)
            local count = tonumber(a1)
            local spellId = tonumber(a2)
            if not count or not spellId then return Commands.USAGE end
            local summary, err = RunBudget(count, spellId)
            addon:Print(Title("budget: ") .. tostring(summary or err))
        end },
        { word = "clear", help = "park and hide every probe; reload to remove them", fn = function()
            ClearAll()
            addon:Print(Title("probes cleared (parked + hidden; reload to fully remove)."))
        end },
    },
})
