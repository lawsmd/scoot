-- scootauras/events.lua - Init orchestration, Edit Mode callbacks, flush triggers
local addonName, addon = ...

local SAU = addon.ScootAuras
local Engine = SAU.Engine

local containersInitialized = false
--------------------------------------------------------------------------------
-- LibEditMode callbacks (once per session; AddFrame happens per claim)
--------------------------------------------------------------------------------

local function RegisterLEMCallbacks()
    addon.EditMode.OnEditMode("scootAuras", {
        enter = function()
            for trackerId, tracker in pairs(SAU.AllTrackers()) do
                local state = SAU._activeStates[trackerId]
                if state and state.shell and SAU.IsTrackerActive(trackerId, tracker)
                    and SAU.IsModuleActive() then
                    -- Engine content cannot fake an aura; show Scoot-side preview
                    -- art on the frame instead. Grouped shells stay hidden: the
                    -- group frame is the drag unit, and the preview art rides the
                    -- visual inside it.
                    if not (state.entry and state.entry.grouped) then
                        state.shell:Show()
                    end
                    Engine.ApplyAll(trackerId)
                    Engine.ShowEditModePreview(trackerId, tracker, state)
                end
            end
            -- The loop force-shows standalone shells but never a grouped member's
            -- visual, so a member the combat gate hid would stay invisible with
            -- Edit Mode open. The gate reads open while editing, so this shows it.
            SAU.RefreshCombatGates()
            -- Empty groups become visible (and draggable) while editing.
            if SAU.Groups then SAU.Groups.ReflowAll() end
        end,
        exit = function()
            if SAU.Rearrange then SAU.Rearrange.ForceEnd() end
            for trackerId, state in pairs(SAU._activeStates) do
                Engine.HideEditModePreview(state)
                local tracker = SAU.GetTracker(trackerId)
                if tracker and SAU._ApplyStyling then
                    SAU._ApplyStyling(trackerId, tracker)
                end
            end
            -- Re-hide empty groups.
            if SAU.Groups then SAU.Groups.ReflowAll() end
        end,
    })
end

SAU._isEditModeActive = function() return addon.EditMode.IsEditing() end

--------------------------------------------------------------------------------
-- Init
--------------------------------------------------------------------------------

local function InitializeFromProfile()
    Engine.SetInitialized()
    RegisterLEMCallbacks()
    if not SAU.IsModuleActive() then return end
    SAU.ValidateGroupData()
    -- Records migrated from the per-profile stores carry a class token instead
    -- of a spec list, because the migration runs before class data is loaded.
    SAU.ResolvePendingSpecStamps()
    -- On Forever, a class's one spec moves to its talent trees.
    SAU.ResolveTreeStamps()
    SAU.DropStoredAutoNames()
    -- Claims only what loads in this character's current spec; the rest is
    -- listed under Not Loaded and holds no container.
    SAU.ReconcileActivation("pew")
end

--------------------------------------------------------------------------------
-- Events
--------------------------------------------------------------------------------

local SAU_EVENTS = {
    "PLAYER_ENTERING_WORLD",
    "PLAYER_TARGET_CHANGED",
    "PLAYER_FOCUS_CHANGED",
    "PLAYER_REGEN_ENABLED",
    -- Trackers with "Only in Combat" gate on plain combat state: a missing-buff
    -- reminder through its clip window, every other kind by hiding its frame.
    "PLAYER_REGEN_DISABLED",
    -- Missing-buff trackers with "Only in Instances" gate on plain instance state,
    -- which only ever moves across one of these two.
    "ZONE_CHANGED_NEW_AREA",
    -- Spell descriptions (name/icon by CDM override chain) cache a base-to-display
    -- map; these are the moments the catalog behind it can move.
    "COOLDOWN_VIEWER_DATA_LOADED",
    "COOLDOWN_VIEWER_SPELL_OVERRIDE_UPDATED",
    "PLAYER_SPECIALIZATION_CHANGED",
    "TRAIT_CONFIG_UPDATED",
    -- A spell being substituted for another (Shadowform while Voidform is up).
    -- The CDM event covers catalog entries; forms and stances mostly are not
    -- entries, so the two below are what reaches those. A client that does not
    -- know an event name errors on registration; Events.On absorbs that and
    -- returns an inert handle, so the three formerly pcall-guarded names
    -- (COOLDOWN_VIEWER_TABLE_HOTFIXED, UPDATE_SHAPESHIFT_FORM, SPELLS_CHANGED)
    -- sit in the plain list.
    "COOLDOWN_VIEWER_TABLE_HOTFIXED",
    "UPDATE_SHAPESHIFT_FORM",
    "SPELLS_CHANGED",
    -- The group half of a missing-buff reminder: the glow the game shows on its
    -- own action buttons, and the roster the scan is measured against. Both
    -- payloads are plain (SpellActivationOverlayDocumentation.lua).
    "SPELL_ACTIVATION_OVERLAY_GLOW_SHOW",
    "SPELL_ACTIVATION_OVERLAY_GLOW_HIDE",
    "GROUP_ROSTER_UPDATE",
    -- The Spell Cooldown kind (cooldown.lua): the two cooldown events repaint
    -- its values, and a talent change re-resolves the spell and whether the
    -- character knows it. A client without the talent event hands back an
    -- inert handle; the trait and spell events above cover the gate then.
    "SPELL_UPDATE_COOLDOWN",
    "SPELL_UPDATE_CHARGES",
    "PLAYER_TALENT_UPDATE",
    -- Talent trees standing in for specs (Forever): a dual-spec swap. The
    -- talent and trait events above carry a respec or a point spent.
    "ACTIVE_TALENT_GROUP_CHANGED",
    -- The Reactive Ability kind (cooldown.lua): the one signal that a spell
    -- with no aura became castable or stopped being so. No payload
    -- (SpellBookDocumentation.lua), so the handler re-reads each live
    -- tracker's spell.
    "SPELL_UPDATE_USABLE",
    -- The Weapon Buff kind (weaponbuff.lua): a temporary enchantment applied
    -- or removed, a weapon swapped, and any other slot change, which covers a
    -- client that fires the general event for the off hand. None carries a
    -- payload the handler reads; it re-reads the two weapon slots.
    "WEAPON_ENCHANT_CHANGED",
    "WEAPON_SLOT_CHANGED",
    "PLAYER_EQUIPMENT_CHANGED",
    -- The Item Stacks kind (itemstacks.lua): the bags settled after a change,
    -- and an item's data arrived (itemID in arg1), which names a tracker
    -- whose item was not loaded.
    "BAG_UPDATE_DELAYED",
    "ITEM_DATA_LOAD_RESULT",
}

local specResolvePending = false
local overrideResolvePending = false
local zoneResolvePending = false
local treeResolvePending = false

--- Re-runs every tracker's spec gate one frame later: the spec event can
-- arrive before GetSpecialization reports the new spec, and a talent swap
-- fires it more than once. Both calls are plain addon frame work, so this
-- needs no structural gate and no pending queue. The Aura List, when open,
-- moves records between Loaded and Not Loaded in the same pass.
local function RequestSpecResolve()
    if specResolvePending then return end
    specResolvePending = true
    C_Timer.After(0, function()
        specResolvePending = false
        SAU.RebuildAll()
        if SAU.Groups then SAU.Groups.RequestReflow() end
        local ui = addon.ScootAurasUI
        if ui and ui.RefreshList then pcall(ui.RefreshList) end
    end)
end

-- The tree set as a comparable string: "-402" or "-401,-402,-403".
local function TreeSetKey(set)
    if type(set) ~= "table" then return "none" end
    local ids = {}
    for id in pairs(set) do ids[#ids + 1] = id end
    table.sort(ids)
    return table.concat(ids, ",")
end

local lastTreeKey = nil

--- On the tree axis, reads the talents again one frame after a talent event
-- (the config settles after the event) and re-runs the gate only when the
-- set of trees the player counts as has moved. A point spent inside the
-- leading tree costs one read and no rebuild. A dual-spec swap changes the
-- active config, so it lands here like any other talent change.
local function RequestTreeResolve()
    local Specs = addon.Specs
    if treeResolvePending or not (Specs and Specs.InvalidateTrees) then return end
    if not SAU.HasTreeAxis() then return end
    treeResolvePending = true
    C_Timer.After(0, function()
        treeResolvePending = false
        Specs.InvalidateTrees()
        local key = TreeSetKey(Specs.CurrentTrees())
        if key == lastTreeKey then return end
        lastTreeKey = key
        -- A class whose trees were unreadable at login may read now.
        SAU.ResolveTreeStamps()
        RequestSpecResolve()
    end)
end

--- Re-runs every reminder's plain-state gate a moment after a zone change.
-- Deferred and coalesced on purpose: entering a dungeon fires these events
-- several times and not all of the instance data is present on the first, which
-- is why Blizzard's own instance-difficulty display waits 250 ms
-- (InstanceDifficulty.lua:81-96). The synchronous pass beside this one can
-- therefore read the zone the player just left.
local function RefreshGatesSoon()
    if zoneResolvePending or not SAU.Missing then return end
    zoneResolvePending = true
    C_Timer.After(0.25, function()
        zoneResolvePending = false
        if SAU.Missing then SAU.Missing.RefreshGates() end
    end)
end

-- arg1 is the first payload of whichever event arrived: a unit token for
-- PLAYER_SPECIALIZATION_CHANGED, a spell id for the two glow events, a base
-- spell id for the override event, whose arg2 is the spell replacing it.
local function onAuraEvent(event, arg1, arg2)
    if event == "SPELL_UPDATE_COOLDOWN" or event == "SPELL_UPDATE_CHARGES" then
        -- Coalesced inside, and nothing happens while no cooldown tracker is
        -- live; the first arrives on every GCD.
        if SAU.Cooldown then SAU.Cooldown.RequestRepaint() end
        return
    end
    if event == "SPELL_UPDATE_USABLE" then
        -- Arrives on every power tick; returns at once while no Reactive
        -- Ability tracker is live.
        if SAU.Cooldown then SAU.Cooldown.OnUsableChanged() end
        return
    end
    if event == "BAG_UPDATE_DELAYED" then
        -- Coalesced inside, and nothing happens while no item tracker is live.
        if SAU.ItemStacks then SAU.ItemStacks.RequestRepaint() end
        return
    end
    if event == "ITEM_DATA_LOAD_RESULT" then
        if SAU.ItemStacks then SAU.ItemStacks.OnItemLoaded(arg1) end
        return
    end
    if event == "PLAYER_TALENT_UPDATE" then
        if SAU.Cooldown then SAU.Cooldown.RefreshKnown() end
        RequestTreeResolve()
        return
    end
    if event == "ACTIVE_TALENT_GROUP_CHANGED" then
        -- The dual-spec swap: the other spec group's talents are now active.
        RequestTreeResolve()
        return
    end
    if event == "WEAPON_ENCHANT_CHANGED" or event == "WEAPON_SLOT_CHANGED"
        or event == "PLAYER_EQUIPMENT_CHANGED" then
        -- Walks the live trackers and repaints only one whose verdict or
        -- weapon moved, so an armor swap costs the walk and nothing else.
        if SAU.WeaponBuff then SAU.WeaponBuff.Refresh() end
        return
    end
    if event == "SPELL_ACTIVATION_OVERLAY_GLOW_SHOW"
        or event == "SPELL_ACTIVATION_OVERLAY_GLOW_HIDE" then
        if SAU.Missing then
            SAU.Missing.OnOverlayGlow(arg1, event == "SPELL_ACTIVATION_OVERLAY_GLOW_SHOW")
        end
        return
    end
    if event == "PLAYER_SPECIALIZATION_CHANGED" then
        -- Fires for party and raid members too; only the player's own spec
        -- moves the gate.
        if arg1 and arg1 ~= "player" then return end
        SAU.InvalidateSpellDescriptions()
        Engine.MarkStaleFilters(event)
        if addon.Specs and addon.Specs.InvalidateTrees then addon.Specs.InvalidateTrees() end
        RequestSpecResolve()
        RequestTreeResolve()
        return
    end
    if event == "COOLDOWN_VIEWER_SPELL_OVERRIDE_UPDATED" then
        -- One spell substituted or restored: base id in arg1, the spell
        -- replacing it in arg2, nil when the substitution ends. The catalog is
        -- unchanged, so the map is patched for this one base rather than
        -- dropped, which would walk every category again on the next
        -- description each time a player shifts form.
        SAU.NoteSpellOverride(arg1, arg2)
        if SAU.Missing then SAU.Missing.OnOverrideChanged(arg1) end
        if SAU.Cooldown then SAU.Cooldown.RefreshKnown() end
        return
    end
    if event == "UPDATE_SHAPESHIFT_FORM" or event == "SPELLS_CHANGED" then
        -- Both arrive before the state they report has settled (PRD core.lua
        -- records the same of UPDATE_SHAPESHIFT_FORM), and SPELLS_CHANGED
        -- fires repeatedly over a login, so coalesce into one deferred pass.
        -- These run on the shared frame for every user, so bail before any
        -- work when nothing reads them.
        local wantMissing = SAU.Missing and SAU.Missing.AnyLive()
        local wantCooldown = SAU.Cooldown and SAU.Cooldown.AnyLive()
        if overrideResolvePending or not (wantMissing or wantCooldown) then
            return
        end
        overrideResolvePending = true
        C_Timer.After(0, function()
            overrideResolvePending = false
            if SAU.Missing and SAU.Missing.AnyLive() then SAU.Missing.OnOverrideChanged() end
            if SAU.Cooldown then SAU.Cooldown.RefreshKnown() end
        end)
        return
    end
    if event == "COOLDOWN_VIEWER_DATA_LOADED"
        or event == "COOLDOWN_VIEWER_TABLE_HOTFIXED"
        or event == "TRAIT_CONFIG_UPDATED" then
        SAU.InvalidateSpellDescriptions()
        if SAU.Missing then SAU.Missing.RefreshOverrideDependents() end
        if SAU.Cooldown then SAU.Cooldown.RefreshKnown() end
        Engine.MarkStaleFilters(event)
        if event == "TRAIT_CONFIG_UPDATED" then RequestTreeResolve() end
        return
    end

    if event == "PLAYER_ENTERING_WORLD" then
        if not containersInitialized then
            containersInitialized = true
            InitializeFromProfile()
            C_Timer.After(0.5, function()
                SAU.RebuildAll()
            end)
        else
            SAU.RebuildAll()
            Engine.TryFlush("pew")
        end
        RefreshGatesSoon()
        RequestTreeResolve()

    elseif event == "PLAYER_TARGET_CHANGED" then
        -- Containers bound to "target" do not self-refresh on retarget.
        Engine.KickUnit("target", "retarget")
        if SAU.Underlay then SAU.Underlay.RefreshUnit("target") end

    elseif event == "PLAYER_FOCUS_CHANGED" then
        Engine.KickUnit("focus", "refocus")
        if SAU.Underlay then SAU.Underlay.RefreshUnit("focus") end

    elseif event == "PLAYER_REGEN_ENABLED" then
        Engine.TryFlush("regen")
        SAU.RefreshCombatGates()
        if SAU.Missing then SAU.Missing.RefreshGates() end
        if SAU.ItemStacks then SAU.ItemStacks.RefreshUse() end

    elseif event == "PLAYER_REGEN_DISABLED" then
        SAU.RefreshCombatGates()
        if SAU.Missing then SAU.Missing.RefreshGates() end
        -- Lockdown starts after this event, so the item click targets take
        -- their last placement here.
        if SAU.ItemStacks then SAU.ItemStacks.RefreshUse() end

    elseif event == "ZONE_CHANGED_NEW_AREA" then
        -- Restricted-instance exits open the gate without a regen event.
        Engine.TryFlush("zone")
        RefreshGatesSoon()

    elseif event == "GROUP_ROSTER_UPDATE" then
        if SAU.Missing then SAU.Missing.RefreshGroupTrackers() end
    end
end

for _, event in ipairs(SAU_EVENTS) do
    addon.Events.On("ScootAuras", event, onAuraEvent)
end

-- A trainer taught a rank (or the book's ids moved some other way): the
-- include sets now carry it, so re-point every live container whose filter
-- key moved. AuraIds dropped the memo before this runs.
addon.AuraIds.OnRanksChanged(function()
    SAU.InvalidateSpellDescriptions()
    if SAU.Missing then SAU.Missing.RefreshOverrideDependents() end
    Engine.MarkStaleFilters("ranks")
end)

-- 2026-08-29: an in-combat dump caught an Only-in-Combat shell still hidden
-- with every gate input reading true, so the combat edge cannot ride on the
-- regen events alone. This poll re-asserts the gate four times a second;
-- RefreshCombatGates no-ops once converged, so the regen handlers stay the
-- fast path and this catches whatever they miss. The missing-buff gates are
-- heavier and re-run only when the lockdown state actually diverges from the
-- last one applied.
local lastLockdown
C_Timer.NewTicker(0.25, function()
    SAU.RefreshCombatGates()
    local now = InCombatLockdown()
    if now ~= lastLockdown then
        lastLockdown = now
        if SAU.Missing then SAU.Missing.RefreshGates() end
    end
end)

-- The profile-switch reconcile, as a registered step so it runs under either
-- host (core/profiles/restyle.lua, which called it before, is Scoot's file).
-- Order 35: after Scoot's step at 10 and Camelot's component step at 30,
-- before Camelot's Dynamic Layouts step at 40, so the adapters land on
-- re-applied positions. The Initialize pass is skipped as the Scoot step
-- skipped it: the engine is not initialized yet, and the world pass covers it.
if addon.Profiles and addon.Profiles.RegisterApplyStep then
    addon.Profiles.RegisterApplyStep("auras", function(reason, ctx)
        if ctx and ctx.initial then return end
        SAU.ReconcileForActiveProfile(reason)
    end, 35)
end
