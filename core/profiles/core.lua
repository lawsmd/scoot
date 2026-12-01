-- core.lua - Profile activation and reload sequencing
local addonName, addon = ...

addon.Profiles = addon.Profiles or {}
local Profiles = addon.Profiles

local LEO = LibStub and LibStub("LibEditModeOverride-1.0")

local function Debug(...)
    if not addon or not addon._dbgProfiles then return end
    local messages = {}
    for i = 1, select("#", ...) do
        messages[#messages + 1] = tostring(select(i, ...))
    end
    local msg = table.concat(messages, " ")
    -- A channel name tag, not a severity mark: this file has no red or orange
    -- counterpart, so the accent is free to recolor it. Built here rather than
    -- at file scope; Debug only runs once the user sets _dbgProfiles. The tag
    -- carries the brand because both addons load this file.
    local tag = addon.Brand .. "Profiles"
    local hex = addon.GetAccentHex and addon.GetAccentHex()
    local prefix = hex and ("|cff" .. hex .. tag .. "|r") or tag
    addon:Print(prefix .. " " .. msg)
end

-- Persistent debug log that survives /reload (stored in addon.db.global)
local function LogReload(event, data)
    local global = addon and addon.db and addon.db.global
    if not global then return end
    if not global._profileSwitchLog then global._profileSwitchLog = {} end
    local entry = { t = GetTime and string.format("%.3f", GetTime()) or "?", e = event }
    if data then
        for k, v in pairs(data) do entry[k] = tostring(v) end
    end
    table.insert(global._profileSwitchLog, entry)
    while #global._profileSwitchLog > 50 do table.remove(global._profileSwitchLog, 1) end
end

local function deepCopy(tbl)
    if not tbl then return {} end
    return CopyTable(tbl)
end

local function ensureLayoutsLoaded()
    if not LEO then return false end
    if not (LEO.IsReady and LEO:IsReady()) then
        return false
    end
    if LEO.AreLayoutsLoaded and not LEO:AreLayoutsLoaded() then
        if LEO.LoadLayouts then
            local ok = pcall(LEO.LoadLayouts, LEO)
            if not ok then
                return false
            end
        else
            return false
        end
    end
    return true
end

local layoutTypeLabels = {}
if Enum and Enum.EditModeLayoutType then
    layoutTypeLabels[Enum.EditModeLayoutType.Preset] = "Preset"
    layoutTypeLabels[Enum.EditModeLayoutType.Character] = "Character"
    layoutTypeLabels[Enum.EditModeLayoutType.Account] = "Account"
    layoutTypeLabels[Enum.EditModeLayoutType.Override] = "Override"
end

local function LayoutTypeName(layoutType)
    if not layoutType then return "Unknown" end
    return layoutTypeLabels[layoutType] or ("Type" .. tostring(layoutType))
end

-- prepareManager() REMOVED — calling methods on EditModeManagerFrame from addon context
-- taints ALL registered system frames at once (via UpdateSystems → secureexecuterange).
-- All callers replaced with direct C_EditMode API reads (GetLayouts/SaveLayouts).

-- What happens on screen after the active profile's contents change is the
-- host addon's business, not this file's. A host registers steps; the engine
-- runs them in order from every path that changes the contents: the three
-- AceDB callbacks, _setActiveProfile (which switches with the callback
-- suppressed and runs them directly), the deferred SwitchToProfile branch,
-- and once from Initialize with ctx.initial set. Each path runs them exactly
-- once. fn(reason, ctx): reason names the caller; ctx.initial marks the
-- Initialize pass, ctx.switch a pass from _setActiveProfile, and ctx.resync
-- the subset of those whose profile was already active: Edit Mode's exit and
-- SaveLayouts resync passes land here three times each, with nothing changed.
local applySteps = {}

function Profiles.RegisterApplyStep(name, fn, order)
    if type(name) ~= "string" or type(fn) ~= "function" then return false end
    for i = #applySteps, 1, -1 do
        if applySteps[i].name == name then table.remove(applySteps, i) end
    end
    applySteps[#applySteps + 1] = { name = name, fn = fn, order = tonumber(order) or 100 }
    table.sort(applySteps, function(a, b)
        if a.order ~= b.order then return a.order < b.order end
        return a.name < b.name
    end)
    return true
end

local function onProfileContentsChanged(reason, ctx)
    ctx = ctx or {}
    for _, step in ipairs(applySteps) do
        step.fn(reason, ctx)
    end
end

local function getLayouts()
    if not C_EditMode or not C_EditMode.GetLayouts then return nil end
    return C_EditMode.GetLayouts()
end

function Profiles:FindLayoutIndex(layoutName)
    local data = getLayouts()
    if not data or not data.layouts then return nil end
    for index, layout in ipairs(data.layouts) do
        if layout.layoutName == layoutName then
            return index, layout
        end
    end
end

function Profiles:RestoreDropdownSelection(dropdown, key, displayText)
    if not dropdown then return end
    UIDropDownMenu_SetSelectedValue(dropdown, key)
    UIDropDownMenu_SetText(dropdown, displayText or key or "Select a layout")
end

local function addLayoutToCache(self, layoutName)
    if not layoutName then return end
    self._layoutLookup = self._layoutLookup or {}
    self._layoutLookup[layoutName] = true
    -- Record that Scoot created this layout during this session. A layout just made
    -- cannot have been deleted outside Scoot, and must not be swept up by the orphan
    -- auto-heal if the client's layout list is briefly out of step.
    self._sessionCreatedProfiles = self._sessionCreatedProfiles or {}
    self._sessionCreatedProfiles[layoutName] = true
    self._sortedEditableLayouts = self._sortedEditableLayouts or {}
    for _, existing in ipairs(self._sortedEditableLayouts) do
        if existing == layoutName then
            return
        end
    end
    table.insert(self._sortedEditableLayouts, layoutName)
    table.sort(self._sortedEditableLayouts, function(a, b)
        return tostring(a) < tostring(b)
    end)
end

-- The spec reads live on C_SpecializationInfo. The globals of the same names
-- are Blizzard's deprecation shims, and Forever ships without them.
local function specAPI(name)
    local fn = C_SpecializationInfo and C_SpecializationInfo[name] or _G[name]
    return type(fn) == "function" and fn or nil
end
Profiles._specAPI = specAPI

local function getCurrentSpecID()
    local getSpec, getInfo = specAPI("GetSpecialization"), specAPI("GetSpecializationInfo")
    if not getSpec or not getInfo then
        return nil
    end
    local specIndex = getSpec()
    if not specIndex then
        return nil
    end
    local specID = select(1, getInfo(specIndex))
    return specID
end

-- Records the player's current spec to distinguish true mid-session spec changes
-- from incidental events (like PLAYER_ENTERING_WORLD during loading screens).
function Profiles:RecordCurrentSpec()
    local specID = getCurrentSpecID()
    if not specID then
        return
    end
    self._lastKnownSpecID = specID
end

local function buildDefaultProfile()
    -- Zero‑Touch policy: new profiles should start empty so Scoot does not
    -- implicitly "force defaults" into SavedVariables. AceDB defaults still exist
    -- via metatable fallback when reading unset keys.
    return {}
end

local function isCombatLocked()
    return InCombatLockdown and InCombatLockdown()
end

local function normalizeName(name)
    if type(name) ~= "string" then return nil end
    name = strtrim(name)
    if name == "" then return nil end
    return name
end

local function notifyUI()
    -- Deferred re-render of the Manage Profiles page after mutations (copy, rename, delete, create).
    -- Delay ensures postMutationSync has completed. Visibility guards prevent spurious re-renders.
    if not (C_Timer and C_Timer.After) then return end
    C_Timer.After(0.4, function()
        local manage = addon and addon.UI and addon.UI.Settings
            and addon.UI.Settings.Profiles and addon.UI.Settings.Profiles.Manage
        if not manage or not manage._state or not manage._state.refreshCallback then return end
        local panel = addon.UI and addon.UI.SettingsPanel
        if not panel or panel._currentCategoryKey ~= "profilesManage" then return end
        if not (panel.frame and panel.frame:IsShown()) then return end
        manage._state.refreshCallback()
    end)
end

-- Multi-pass sync after layout mutations to avoid stale lists
local function postMutationSync(self, reason)
    if LEO and LEO.LoadLayouts then pcall(LEO.LoadLayouts, LEO) end
    self._postCopySuppressUntil = GetTime() + 0.3
    if C_Timer and C_Timer.After then
        C_Timer.After(0.05, function()
            if LEO and LEO.LoadLayouts then pcall(LEO.LoadLayouts, LEO) end
            if self and self.RefreshFromEditMode and ensureLayoutsLoaded() then
                self:RefreshFromEditMode(reason or "PostMutation")
            else
                self:RequestSync(reason or "PostMutation")
            end
        end)
        C_Timer.After(0.2, function()
            if LEO and LEO.LoadLayouts then pcall(LEO.LoadLayouts, LEO) end
            if self and self.RefreshFromEditMode and ensureLayoutsLoaded() then
                self:RefreshFromEditMode((reason or "PostMutation") .. "+retry")
            end
        end)
        -- After suppression window, try to apply any pending layout to EM
        C_Timer.After(0.35, function()
            if LEO and LEO.LoadLayouts then pcall(LEO.LoadLayouts, LEO) end
            if self and self.RefreshFromEditMode and ensureLayoutsLoaded() then
                self:RefreshFromEditMode((reason or "PostMutation") .. "+final")
            end
        end)
    end
end

-- clearDropdownTaint() REMOVED — dead code (defined but never called).

-- Edit Mode uses two different index spaces and they are easy to mix up:
--   C_EditMode.GetLayouts().layouts -- saved layouts only, presets excluded
--   layoutInfo.activeLayout         -- indexes the presets-prepended list that
--                                      EditModeManagerFrame builds in UpdateLayoutInfo
-- The same prepended space is what C_EditMode.OnLayoutAdded/OnLayoutDeleted expect.
-- Converting a position in the first space to the second means adding this offset.
local function presetLayoutOffset()
    local meta = Enum and Enum.EditModePresetLayoutsMeta
    return (meta and meta.NumValues) or 2
end

-- Short suppression window after copy/clone to avoid Edit Mode writes while opening the EM UI
function Profiles:IsPostCopySuppressed()
    local untilTs = self and self._postCopySuppressUntil
    if not untilTs then return false end
    local now = GetTime and GetTime() or 0
    return now > 0 and now < untilTs
end

local function buildPendingActivation(layoutName, meta)
    local p = { layoutName = layoutName }
    if type(meta) == "table" then
        for k, v in pairs(meta) do
            if k ~= "layoutName" then
                p[k] = v
            end
        end
    end
    return p
end

local function persistAceProfileKeyForChar(db, layoutName)
    if not (db and layoutName) then return end
    local sv = rawget(db, "sv")
    local charKey = db.keys and db.keys.char
    if sv and sv.profileKeys and charKey then
        sv.profileKeys[charKey] = layoutName
    end
end

local function persistEditModeActiveLayoutByName(layoutName)
    if not layoutName then return end
    if not (C_EditMode and C_EditMode.GetLayouts and C_EditMode.SaveLayouts) then return end
    local li = C_EditMode.GetLayouts()
    if not (li and li.layouts) then return end
    for idx, layout in ipairs(li.layouts) do
        if layout and layout.layoutName == layoutName then
            -- li.layouts has no presets; activeLayout indexes the presets-prepended list.
            li.activeLayout = idx + presetLayoutOffset()
            break
        end
    end
    pcall(C_EditMode.SaveLayouts, li)
end

function Profiles:PromptReloadToProfile(layoutName, meta)
    if not (self.db and self.db.global) then
        return false
    end
    if not addon or not addon.Dialogs or not addon.Dialogs.Show then
        return false
    end
    -- Stash pending activation now; ReloadUI() itself must come from a hardware event.
    self.db.global.pendingProfileActivation = buildPendingActivation(layoutName, meta)
    -- Choose appropriate dialog based on reason
    local dialogName = "SCOOT_PROFILE_RELOAD"
    if meta and meta.reason == "SpecChanged" then
        dialogName = "SCOOT_SPEC_PROFILE_RELOAD"
    end
    addon.Dialogs:Show(dialogName, {
        data = { layoutName = layoutName },
        -- The dialog reloads after onAccept, from a secure /reload where it can
        reload = true,
        onAccept = function()
            -- Persist selection right before reloading.
            -- Do this here so Cancel doesn't accidentally make the choice "stick" for next reload.
            if addon and addon.db then
                persistAceProfileKeyForChar(addon.db, layoutName)
            end
            LogReload("onAccept", { target = layoutName })
            persistEditModeActiveLayoutByName(layoutName)
        end,
        onCancel = function()
            -- Abandon: clear pending activation to avoid a surprise-reload on next load.
            if addon and addon.db and addon.db.global then
                addon.db.global.pendingProfileActivation = nil
            end
        end,
    })
    return true
end

function Profiles:DebugDumpLayouts(context)
    if not addon or not addon._dbgProfiles then return end
    if not C_EditMode or not C_EditMode.GetLayouts then return end
    local layoutData = C_EditMode.GetLayouts()
    if not layoutData or not layoutData.layouts then return end

    local lines = {}
    for index, layout in ipairs(layoutData.layouts) do
        local name = layout.layoutName or ("<unnamed " .. tostring(index) .. ">")
        local lType = LayoutTypeName(layout.layoutType)
        local modifier = layout.isPreset and "preset" or (layout.layoutType == Enum.EditModeLayoutType.Preset and "preset" or "custom")
        local dirty = layout.isModified and "modified" or "clean"
        lines[#lines + 1] = string.format("[%d] %s (%s, %s, %s)", index, name, lType, modifier, dirty)
    end

    local activeIndex = layoutData.activeLayout
    local activeLayout = layoutData.layouts[activeIndex]
    if activeLayout then
        Debug(string.format("Layouts(%s): active index=%d name=%s type=%s %s", context or "?", activeIndex or -1, tostring(activeLayout.layoutName), LayoutTypeName(activeLayout.layoutType), activeLayout.isModified and "modified" or "clean"))
    else
        Debug(string.format("Layouts(%s): active index=%s (missing entry)", context or "?", tostring(activeIndex)))
    end
    Debug("Layouts detail:", table.concat(lines, " | "))
end

function Profiles:Initialize()
    if self._initialized then
        return
    end

    if not addon or not addon.db then
        return
    end

    self.db = addon.db
    self._knownLayouts = {}
    self._layoutLookup = {}
    self._presetLookup = {}
    self._sessionCreatedProfiles = {}
    self._profileTemplate = buildDefaultProfile()
    self._pendingActiveLayout = nil
    self._pendingRefreshReason = "Initialize"
    self._lastPendingApply = 0
    self._lastRequestedLayout = nil
    self._pendingSpecReload = nil
    self._lastKnownSpecID = nil
    self._reloadActivationLock = nil
    self._reloadActivationLockUntil = nil
    self._specChangeLock = nil
    self._specChangeLockUntil = nil
    self._initialized = true
    Debug("Initialize")
    self:InstallOriginHooks()

    if self.db.RegisterCallback then
        self.db.RegisterCallback(self, "OnProfileChanged", "OnProfileChanged")
        self.db.RegisterCallback(self, "OnProfileCopied", "OnProfileCopied")
        self.db.RegisterCallback(self, "OnProfileReset", "OnProfileReset")
        self.db.RegisterCallback(self, "OnProfileDeleted", "OnProfileDeleted")
        self.db.RegisterCallback(self, "OnNewProfile", "OnNewProfile")
    end

    -- Consume pending profile activation as early as possible (immediately after DB exists).
    -- Ensures that the very first post-reload session starts on the new profile/layout
    -- before any styling passes run, preventing "sticky" old-profile visuals.
    LogReload("Init:start", { aceProfile = self.db:GetCurrentProfile(), pending = self.db.global and self.db.global.pendingProfileActivation and self.db.global.pendingProfileActivation.layoutName })
    do
        local global = self.db and self.db.global
        local p = global and global.pendingProfileActivation
        if p and p.layoutName then
            local pendingCopy = p
            -- Switch immediately; if Edit Mode layouts aren't ready yet, SwitchToProfile will
            -- still set the AceDB profile and queue the layout apply for when layouts load.
            self:SwitchToProfile(p.layoutName, { reason = "PendingProfileActivation", force = true })
            global.pendingProfileActivation = nil
            -- Prevent RefreshFromEditMode from overriding the profile while LEO cache may be stale
            self._reloadActivationLock = p.layoutName
            self._reloadActivationLockUntil = (GetTime and GetTime() or 0) + 3
            LogReload("Init:afterSwitch", { aceProfile = self.db:GetCurrentProfile(), pendingActive = self._pendingActiveLayout, lock = p.layoutName })
            -- Note: no chat message is printed for spec-triggered reloads.
        end
    end

    -- PLAYER_SPECIALIZATION_CHANGED can fire during initial login. The host's
    -- OnEnteringWorld clears this guard; until then a spec event never prompts.
    self._specLoginGuard = true

    -- The host's initial pass: what it arms at ADDON_LOADED, before any world
    -- state exists. No restyle here; that follows the first world entry.
    onProfileContentsChanged("Initialize", { initial = true })

    self:RequestSync("Initialize")
end

--------------------------------------------------------------------------------
-- Host entry points. The host calls these from its own event handlers so it
-- keeps its own ordering around them (Scoot runs EditMode.Initialize before the
-- first RefreshSyncAndNotify). Combat-end handling is the engine's own listener.
--------------------------------------------------------------------------------

function Profiles:OnEnteringWorld(isInitialLogin, isReloadingUi)
    if addon.EditMode and addon.EditMode.RefreshSyncAndNotify then
        pcall(addon.EditMode.RefreshSyncAndNotify, "PLAYER_ENTERING_WORLD")
    end
    self:TryPendingSync()
    -- On initial world entry, spec profiles may need to switch to an assigned
    -- layout. Do this without a reload only on a real login or reload.
    self:OnPlayerSpecChanged({ fromLogin = not not (isInitialLogin or isReloadingUi) })

    if isInitialLogin or isReloadingUi then
        -- Clear the login guard shortly after login, then record a baseline
        -- spec so loading screens later in the session are not read as changes.
        if C_Timer and C_Timer.After then
            C_Timer.After(0.5, function()
                self._specLoginGuard = false
                self:RecordCurrentSpec()
            end)
        else
            self._specLoginGuard = false
            self:RecordCurrentSpec()
        end
    end
end

function Profiles:OnLayoutsUpdated()
    if addon.EditMode and addon.EditMode.RefreshSyncAndNotify then
        pcall(addon.EditMode.RefreshSyncAndNotify, "EDIT_MODE_LAYOUTS_UPDATED")
    end
    self:RequestSync("EDIT_MODE_LAYOUTS_UPDATED")
end

function Profiles:OnSpecChanged()
    self:OnPlayerSpecChanged({ fromLogin = not not self._specLoginGuard })
end

-- Prompts queued while combat-locked. ReloadUI() itself only ever runs from
-- the dialog's click, so nothing here reloads.
addon.Events.On("Profiles", "PLAYER_REGEN_ENABLED", function()
    C_Timer.After(0.1, function()
        local pendingSpec = Profiles._pendingSpecReload
        if pendingSpec then
            Profiles._pendingSpecReload = nil
            local specName = (pendingSpec.specID and GetSpecializationNameByID
                and GetSpecializationNameByID(pendingSpec.specID)) or "unknown"
            if pendingSpec.profile then
                Profiles:PromptReloadToProfile(pendingSpec.profile,
                    { reason = "SpecChanged", specID = pendingSpec.specID, specName = specName })
            end
        end
        local pending = Profiles._pendingReloadToProfile
        if pending then
            Profiles._pendingReloadToProfile = nil
            if pending.layoutName then
                Profiles:PromptReloadToProfile(pending.layoutName, pending.meta)
            end
        end
    end)
end)

function Profiles:OnNewProfile(_, profileKey)
    if not profileKey then
        return
    end
    self:EnsureProfileExists(profileKey)
end

function Profiles:OnProfileChanged(_, _, newProfileKey)
    if self._suppressProfileCallback then
        return
    end
    onProfileContentsChanged("OnProfileChanged")
    self._lastActiveLayout = newProfileKey
    self:RequestSync("ProfileChanged")
end

function Profiles:OnProfileCopied(_, _, sourceKey)
    onProfileContentsChanged("OnProfileCopied")
    self:RequestSync("ProfileCopied")
end

function Profiles:OnProfileReset()
    onProfileContentsChanged("OnProfileReset")
    self:RequestSync("ProfileReset")
end

function Profiles:OnProfileDeleted(_, _, profileKey)
    if profileKey and self._layoutLookup then
        self._layoutLookup[profileKey] = nil
    end
    self:RequestSync("ProfileDeleted")
end

function Profiles:IsReady()
    return self._initialized and ensureLayoutsLoaded()
end

function Profiles:RequestSync(reason)
    if ensureLayoutsLoaded() then
        self:RefreshFromEditMode(reason or "RequestSync")
        self._pendingRefreshReason = nil
        return
    end
    self._pendingRefreshReason = reason or self._pendingRefreshReason or "RequestSync"
end

function Profiles:TryPendingSync()
    if self._pendingRefreshReason and ensureLayoutsLoaded() then
        local reason = self._pendingRefreshReason
        self._pendingRefreshReason = nil
        self:RefreshFromEditMode(reason or "PendingSync")
    end
end

function Profiles:GetAvailableLayouts()
    local editable = {}
    local presets = {}
    for _, name in ipairs(self._sortedEditableLayouts or {}) do
        table.insert(editable, name)
    end
    for _, name in ipairs(self._sortedPresetLayouts or {}) do
        table.insert(presets, name)
    end
    return editable, presets
end

function Profiles:GetLayoutMenuEntries()
    local entries = {}
    local editable, presets = self:GetAvailableLayouts()

    for _, name in ipairs(editable) do
        table.insert(entries, {
            key = name,
            text = name,
            preset = false,
        })
    end

    for _, name in ipairs(presets) do
        table.insert(entries, {
            key = name,
            text = string.format("%s (Preset)", name),
            preset = true,
        })
    end

    return entries
end

function Profiles:IsPreset(profileKey)
    return self._presetLookup[profileKey] or false
end

-- Names the orphan sweep and the external-deletion check never touch: AceDB's
-- shared "Default" and every Blizzard preset. The presets are read from the
-- client's list rather than named, because Forever ships a third one
-- (Gamepad) beside Modern and Classic. Valid once RefreshFromEditMode has
-- rebuilt the lookups, which is where both callers run.
function Profiles:IsProtectedProfileName(name)
    if name == "Default" then return true end
    return (self._presetLookup and self._presetLookup[name]) and true or false
end

-- The preset a new layout is cloned from when nothing better is available:
-- Modern where the client has it, else the first preset by name.
function Profiles:DefaultPresetName()
    if self._presetLookup and self._presetLookup["Modern"] then return "Modern" end
    return self._sortedPresetLayouts and self._sortedPresetLayouts[1] or nil
end

--------------------------------------------------------------------------------
-- Where a new profile comes from. Every new layout made in Blizzard's Edit Mode
-- passes through EditModeManagerFrame:ShowNewLayoutDialog(source): nil from
-- "New Layout" and from Save on an edited preset, the layout itself from the
-- gear's copy. Post-hooks record the source, and the next profile a sync
-- creates consumes it. The hooks call no manager method.
--
-- An origin is { kind = "new" | "preset" | "copy" | "rename" | "import" },
-- with preset = the preset's name, or source = the copied or renamed layout.
-- A profile with no copy or rename source copies the last active profile, as
-- it always has; a host's create hook decides what else to do with it.
--------------------------------------------------------------------------------

local createHooks, renameHooks = {}, {}

-- fn(name, origin, profileTable) runs once on each profile the engine creates,
-- before it is activated. A host fills a new profile here.
function Profiles.RegisterCreateHook(name, fn)
    if type(name) ~= "string" or type(fn) ~= "function" then return false end
    createHooks[name] = fn
    return true
end

-- fn(profileTable, oldName, newName) runs on a profile copied or renamed from
-- another layout, for data the host keys by layout name.
function Profiles.RegisterRenameHook(name, fn)
    if type(name) ~= "string" or type(fn) ~= "function" then return false end
    renameHooks[name] = fn
    return true
end

local function runRenameHooks(profileTable, oldName, newName)
    if type(profileTable) ~= "table" or not oldName or oldName == newName then return end
    for _, fn in pairs(renameHooks) do
        fn(profileTable, oldName, newName)
    end
end
Profiles._runRenameHooks = runRenameHooks

local pendingOrigin

-- The active layout's name when it is a preset. activeLayout indexes the
-- presets-prepended list, so an index inside the offset is a preset.
local function activePresetName()
    local info = C_EditMode and C_EditMode.GetLayouts and C_EditMode.GetLayouts()
    local index = info and info.activeLayout
    if not index or index > presetLayoutOffset() then return nil end
    local manager = _G.EditModePresetLayoutManager
    local presets = manager and manager.GetCopyOfPresetLayouts and manager:GetCopyOfPresetLayouts()
    return presets and presets[index] and presets[index].layoutName or nil
end

function Profiles:InstallOriginHooks()
    local mgr = _G.EditModeManagerFrame
    if self._originHooked or not mgr then return end
    self._originHooked = true
    local presetType = Enum and Enum.EditModeLayoutType and Enum.EditModeLayoutType.Preset
    hooksecurefunc(mgr, "ShowNewLayoutDialog", function(_, source)
        if type(source) == "table" and source.layoutName then
            if source.layoutType == presetType then
                pendingOrigin = { kind = "preset", preset = source.layoutName }
            else
                pendingOrigin = { kind = "copy", source = source.layoutName }
            end
        else
            pendingOrigin = { kind = "new" }
        end
    end)
    -- Runs after the ShowNewLayoutDialog call inside it: Save on an edited
    -- preset opens the same dialog as "New Layout", and copies that preset.
    hooksecurefunc(mgr, "SaveLayoutChanges", function()
        if pendingOrigin and pendingOrigin.kind == "new" then
            local preset = activePresetName()
            if preset then pendingOrigin = { kind = "preset", preset = preset } end
        end
    end)
    hooksecurefunc(mgr, "ShowRenameLayoutDialog", function(_, _, layoutInfo)
        pendingOrigin = layoutInfo and layoutInfo.layoutName
            and { kind = "rename", source = layoutInfo.layoutName } or nil
    end)
    hooksecurefunc(mgr, "ShowImportLayoutDialog", function()
        pendingOrigin = { kind = "import" }
    end)
    -- A record no create consumed (a cancelled dialog) dies with Edit Mode.
    -- The delay lets the SaveLayouts passes of a layout made on the way out
    -- consume it first.
    hooksecurefunc(mgr, "ExitEditMode", function()
        C_Timer.After(1, function() pendingOrigin = nil end)
    end)
    if EventRegistry and EventRegistry.RegisterCallback then
        EventRegistry:RegisterCallback("EditMode.NewLayoutCancel", function() pendingOrigin = nil end, Profiles)
    end
end

-- Creates profileKey from origin and runs the create hooks. The one place a
-- profile is born, for the engine's own create paths and for the sync.
function Profiles:_createProfile(profileKey, origin, fallbackCopyFrom)
    local source = origin and (origin.kind == "copy" or origin.kind == "rename") and origin.source or nil
    local copyFrom = source or fallbackCopyFrom
    local template
    if copyFrom and self.db.profiles[copyFrom] then
        template = deepCopy(self.db.profiles[copyFrom])
    else
        template = deepCopy(self._profileTemplate)
    end
    self.db.profiles[profileKey] = template
    if source then runRenameHooks(template, source, profileKey) end
    for _, fn in pairs(createHooks) do
        fn(profileKey, origin, template)
    end
    Debug("Profile created", profileKey, "origin=" .. tostring(origin and origin.kind),
        tostring(origin and (origin.preset or origin.source) or copyFrom or ""))
    return template
end

function Profiles:EnsureProfileExists(profileKey, opts)
    if not profileKey or not self.db or not self.db.profiles then
        return
    end
    if self.db.profiles[profileKey] then
        if opts and opts.preset then
            self.db.profiles[profileKey].__preset = true
        end
        Debug("EnsureProfileExists reuse", profileKey, opts and opts.preset and "(preset)" or "")
        return
    end

    local origin
    if opts and opts.preset then
        -- A preset's own mirror profile starts as that preset.
        origin = { kind = "preset", preset = profileKey, mirror = true }
    elseif opts and opts.origin then
        origin = opts.origin
    elseif pendingOrigin then
        -- An import is Blizzard's own string and starts as the copy it always was.
        if pendingOrigin.kind ~= "import" then origin = pendingOrigin end
        pendingOrigin = nil
    end

    local template = self:_createProfile(profileKey, origin, opts and opts.copyFrom)
    if opts and opts.preset then
        template.__preset = true
    end
end

function Profiles:_setActiveProfile(profileKey, opts)
    if not profileKey or not self.db then
        return
    end
    opts = opts or {}
    local current = self.db:GetCurrentProfile()
    Debug("_setActiveProfile", profileKey, "current=" .. tostring(current), opts.skipLayout and "[skipLayout]" or "", opts.force and "[force]" or "")
    LogReload("setActive", { target = profileKey, current = current, skipLayout = opts.skipLayout })

    self:EnsureProfileExists(profileKey, { preset = self:IsPreset(profileKey) })

    -- Suppress SCT font change popup during profile switches
    addon._profileSwitchInProgress = true

    if current ~= profileKey or opts.force then
        self._suppressProfileCallback = true
        self.db:SetProfile(profileKey)
        self._suppressProfileCallback = false
    else
    end

    onProfileContentsChanged("_setActiveProfile", { switch = true, resync = current == profileKey })

    -- Clear the suppression flag after profile switch completes
    addon._profileSwitchInProgress = false

    self._lastRequestedLayout = profileKey

    if not opts.skipLayout and ensureLayoutsLoaded() and self._layoutLookup[profileKey] then
        -- Suppress EM writes during the brief post-copy window to avoid blocked-action warnings
		if self:IsPostCopySuppressed() then
			self._pendingActiveLayout = profileKey
			Debug("_setActiveProfile suppressed EM write; pending set", profileKey)
			return
		end
		-- Ensure library state is current before switching layouts
		if LEO and LEO.LoadLayouts then pcall(LEO.LoadLayouts, LEO) end
		local names = (LEO and LEO.GetEditableLayoutNames and LEO:GetEditableLayoutNames()) or {}
		local found = false
		for _, n in ipairs(names) do if n == profileKey then found = true break end end
		if not found then
			self._pendingActiveLayout = profileKey
			Debug("Library missing target layout; deferring EM apply", profileKey)
			return
		end
		local active = LEO:GetActiveLayout()
        if active ~= profileKey then
            self._pendingActiveLayout = profileKey
            LEO:SetActiveLayout(profileKey)
            if addon.EditMode and addon.EditMode.SaveOnly then
                addon.EditMode.SaveOnly()
            end
            Debug("_setActiveProfile queued layout apply", profileKey, "previousActive=" .. tostring(active))
        else
            self._pendingActiveLayout = nil
            Debug("_setActiveProfile layout already active", profileKey)
        end
    end

    if opts.skipLayout and not self._pendingActiveLayout
       and self._layoutLookup and not next(self._layoutLookup) then
        self._pendingActiveLayout = profileKey
        Debug("_setActiveProfile safety-net pending set (empty layout lookup)", profileKey)
    end

    if addon and addon._dbgProfiles and C_Timer and C_Timer.After then
        local targetName = profileKey
        C_Timer.After(0.2, function()
            if addon and addon._dbgProfiles and LEO and LEO.GetActiveLayout then
                local nowActive = LEO:GetActiveLayout()
                Debug("Active layout after switch", "target=" .. tostring(targetName), "current=" .. tostring(nowActive))
            end
        end)
    end

    self._lastActiveLayout = profileKey
end

function Profiles:SwitchToProfile(profileKey, opts)
    if not profileKey then
        return
    end
    opts = opts or {}
    Debug("SwitchToProfile", profileKey, opts.reason and ("reason=" .. tostring(opts.reason)) or "", opts.skipLayout and "[skipLayout]" or "")

    -- Avoid reload loops / unnecessary reloads:
    -- - PendingProfileActivation is consumed on load; the switch must happen immediately without reloading.
    -- - PresetActivationOnLoad similarly must not trigger another reload.
    local skipReload = opts.skipReload
        or opts.reason == "PendingProfileActivation"
        or opts.reason == "PresetActivationOnLoad"
        or opts.reason == "Initialize"

    -- If this is a genuine switch (different profile) and not in a safe on-load path,
    -- force a reload so Blizzard can reinitialize baselines correctly.
    if not skipReload and self.db and self.db.GetCurrentProfile then
        local current = self.db:GetCurrentProfile()
        if current ~= profileKey then
            if isCombatLocked() then
                if addon and addon.Print then addon:Print("Cannot switch profiles during combat.") end
                return
            end
            -- Carry a small amount of metadata for debugging/UX on next load
            local pendingMeta = opts.pendingMeta or { reason = opts.reason }
            -- ReloadUI() is protected unless triggered by a hardware event (e.g. a click).
            -- SwitchToProfile can be reached from non-hardware events, so a prompt is needed.
            self:PromptReloadToProfile(profileKey, pendingMeta)
            return
        end
    end

    if not ensureLayoutsLoaded() then
        self:EnsureProfileExists(profileKey)
        self._suppressProfileCallback = true
        self.db:SetProfile(profileKey)
        self._suppressProfileCallback = false
        onProfileContentsChanged("DeferredSwitch")
        self._pendingActiveLayout = profileKey
        self._pendingRefreshReason = "DeferredSwitch"
        Debug("SwitchToProfile deferred pending sync", profileKey)
        return
    end
    if not self._layoutLookup[profileKey] then
        -- Allow switching to existing AceDB profile even if layout is missing,
        -- but do not try to adjust Edit Mode.
        opts.skipLayout = true
        self._pendingActiveLayout = profileKey
        Debug("SwitchToProfile missing layout lookup entry, skipping EM interaction; pending set", profileKey)
    end
    self:_setActiveProfile(profileKey, opts)
    self:PruneSpecAssignments()
end

function Profiles:RefreshFromEditMode(origin)
    if not ensureLayoutsLoaded() then
        Debug("RefreshFromEditMode aborted layouts not ready", origin or "?")
        return
    end

    local editableLayouts = LEO:GetEditableLayoutNames() or {}
    local presetLayouts = LEO:GetPresetLayoutNames() or {}
    local activeLayout = LEO:GetActiveLayout()
    Debug("RefreshFromEditMode", origin or "?", "active=" .. tostring(activeLayout), "pending=" .. tostring(self._pendingActiveLayout))
    LogReload("Refresh:" .. tostring(origin or "?"), { leoActive = activeLayout, pending = self._pendingActiveLayout, profile = self.db:GetCurrentProfile(), lock = self._reloadActivationLock })

    table.sort(editableLayouts, function(a, b) return tostring(a) < tostring(b) end)
    table.sort(presetLayouts, function(a, b) return tostring(a) < tostring(b) end)

    wipe(self._layoutLookup)
    wipe(self._presetLookup)

    self._sortedEditableLayouts = {}
    self._sortedPresetLayouts = {}

    for _, name in ipairs(editableLayouts) do
        self._layoutLookup[name] = true
        table.insert(self._sortedEditableLayouts, name)
        self:EnsureProfileExists(name, { copyFrom = self._lastActiveLayout })
    end

    for _, name in ipairs(presetLayouts) do
        self._layoutLookup[name] = true
        self._presetLookup[name] = true
        table.insert(self._sortedPresetLayouts, name)
        self:EnsureProfileExists(name, { preset = true })
    end

    -- Auto-heal: if AceDB contains profiles that don't exist as layouts, remove them
    -- so they can't block preset creation or cause cross-machine desync confusion.
    self:CleanupOrphanedProfiles()

    -- Detect if the current profile's Edit Mode layout was deleted externally (via Blizzard's Edit Mode UI).
    -- If so, prompt the user to reload so state can be properly synchronized.
    self:CheckForExternalDeletion()

    self:PruneSpecAssignments()
    if addon and addon._dbgProfiles then
        Debug("Editable:" , table.concat(self._sortedEditableLayouts, ", "))
        Debug("Presets:" , table.concat(self._sortedPresetLayouts, ", "))
    end

    self:DebugDumpLayouts(origin or "Refresh")

    local pending = self._pendingActiveLayout
    if pending and not self._layoutLookup[pending] then
        self._pendingActiveLayout = nil
        pending = nil
        Debug("Pending layout cleared; no lookup entry")
    end
    local currentProfile = self.db:GetCurrentProfile()
    Debug("Refresh state", "profile=" .. tostring(currentProfile), "active=" .. tostring(activeLayout), "pending=" .. tostring(pending))
    if pending and self._layoutLookup[pending] and activeLayout ~= pending then
        if currentProfile ~= pending then
            self:_setActiveProfile(pending, { skipLayout = true, force = true })
            Debug("Applied pending profile while awaiting EM", pending)
        end
        local now = GetTime and GetTime() or 0
        if not self:IsPostCopySuppressed() and (now == 0 or (now - (self._lastPendingApply or 0)) > 0.5) then
            if LEO and LEO.SetActiveLayout then
                pcall(LEO.SetActiveLayout, LEO, pending)
            end
            if addon.EditMode and addon.EditMode.SaveOnly then
                addon.EditMode.SaveOnly()
            end
            self._lastPendingApply = now
            Debug("Re-applied pending layout to Edit Mode", pending)
        else
            Debug("Suppressed EM re-apply during post-copy window", pending)
        end
        self._pendingActiveLayout = nil
        Debug("Cleared pending flag after resolution", pending)
        return
    end

    if activeLayout and self._layoutLookup[activeLayout] then
        -- If a pending profile activation was recently consumed, don't let stale LEO override it
        local now = GetTime and GetTime() or 0
        if self._reloadActivationLock and self._reloadActivationLockUntil then
            if activeLayout == self._reloadActivationLock then
                -- LEO agrees with target; proceed normally but keep lock active
                -- (LEO can report stale data again in subsequent calls within the same frame)
                Debug("Reload activation lock: LEO confirms target, lock stays", activeLayout)
                LogReload("Refresh:lockConfirmed", { lock = activeLayout })
            elseif now < self._reloadActivationLockUntil then
                -- LEO disagrees with the target and the lock has not expired; do not override
                Debug("RefreshFromEditMode blocked by reload lock",
                      "lock=" .. tostring(self._reloadActivationLock),
                      "LEO=" .. tostring(activeLayout))
                LogReload("Refresh:locked", { lock = self._reloadActivationLock, leoActive = activeLayout })
                return
            else
                -- Lock expired; clear and fall through to normal behavior
                self._reloadActivationLock = nil
                self._reloadActivationLockUntil = nil
                Debug("Reload activation lock expired")
                LogReload("Refresh:lockExpired", { leoActive = activeLayout })
            end
        end
        -- Spec-change lock: prevent Blizzard's C++ per-spec layout memory from
        -- hot-swapping the profile without the required reload.
        if self._specChangeLock and self._specChangeLockUntil then
            if activeLayout == self._specChangeLock then
                -- LEO agrees with the intended profile; clear lock
                self._specChangeLock = nil
                self._specChangeLockUntil = nil
                Debug("Spec-change lock cleared: LEO matches target", activeLayout)
            elseif now < self._specChangeLockUntil then
                -- LEO reports a different layout (Blizzard's per-spec switch); block it
                Debug("RefreshFromEditMode blocked by spec-change lock",
                      "lock=" .. tostring(self._specChangeLock),
                      "LEO=" .. tostring(activeLayout))
                LogReload("Refresh:specLocked", { lock = self._specChangeLock, leoActive = activeLayout })
                return
            else
                -- Lock expired; clear and fall through
                self._specChangeLock = nil
                self._specChangeLockUntil = nil
                Debug("Spec-change lock expired")
                LogReload("Refresh:specLockExpired", { leoActive = activeLayout })
            end
        end
        local options = { skipLayout = true }
        if self._pendingActiveLayout and self._pendingActiveLayout ~= activeLayout then
            options.skipLayout = self:IsPostCopySuppressed() and true or false
            options.force = true
        end
        self:_setActiveProfile(activeLayout, options)
        Debug("Synced active layout from Edit Mode", activeLayout)
    else
        local current = self.db:GetCurrentProfile()
        if current and self._layoutLookup[current] then
            if activeLayout ~= current then
                self:_setActiveProfile(current, { force = true })
                Debug("Forced Edit Mode to current profile", current, "was", tostring(activeLayout))
            end
        elseif self._sortedEditableLayouts[1] then
            self:SwitchToProfile(self._sortedEditableLayouts[1], { force = true })
            Debug("Fallback to first editable layout", self._sortedEditableLayouts[1])
        end
    end

    if activeLayout and self._pendingActiveLayout == activeLayout then
        self._pendingActiveLayout = nil
        Debug("Cleared pending flag; layout now active", activeLayout)
    end
end

function Profiles:GetActiveProfile()
    return self.db and self.db:GetCurrentProfile()
end

function Profiles:IsActiveProfilePreset()
    local active = self:GetActiveProfile()
    if not active then
        return false
    end
    return self:IsPreset(active)
end

function addon.DumpReloadDebugLog()
    local log = addon.db and addon.db.global and addon.db.global._profileSwitchLog
    if not log or #log == 0 then
        if addon.DebugShowWindow then
            addon.DebugShowWindow("Profile Switch Log", "(no entries)")
        end
        return
    end
    local lines = {}
    for i, entry in ipairs(log) do
        local parts = {}
        for k, v in pairs(entry) do
            parts[#parts + 1] = k .. "=" .. tostring(v)
        end
        table.sort(parts)
        lines[#lines + 1] = "[" .. i .. "] " .. table.concat(parts, " | ")
    end
    addon.DebugShowWindow("Profile Switch Log (" .. #log .. " entries)", lines)
end

-- Expose internals for sibling profiles files
addon.Profiles._Debug = Debug
addon.Profiles._deepCopy = deepCopy
addon.Profiles._ensureLayoutsLoaded = ensureLayoutsLoaded
addon.Profiles._isCombatLocked = isCombatLocked
addon.Profiles._normalizeName = normalizeName
addon.Profiles._notifyUI = notifyUI
addon.Profiles._postMutationSync = postMutationSync
addon.Profiles._addLayoutToCache = addLayoutToCache
addon.Profiles._getCurrentSpecID = getCurrentSpecID
addon.Profiles._presetLayoutOffset = presetLayoutOffset

return Profiles
