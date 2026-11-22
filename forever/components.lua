--------------------------------------------------------------------------------
-- forever/components.lua
-- Camelot's host for the component system (core/components/base/core.lua).
--
-- A component ported from the other addon reads component.db.<key> and its
-- settings page reads the same table through ui/v2/settings/Helpers.lua. This
-- file answers that table from forever/db.lua, so nothing a component stores
-- leaves the flat settings container:
--
--   component.db.tooltipScale     -> settings["tooltip.tooltipScale"]
--   component.db.textTitle.size   -> settings["tooltip.textTitle.size"]
--
-- A key is a group, and reads as a table of its own, when its registered
-- default is a table that is not a color. Groups nest as deep as the default
-- does. A group with no registered default has no shape to read back, so a
-- component that needs one registers the default.
--
-- Defaults stay in the component's own settings table: the first link walks it
-- into DB.RegisterDefaults. A component is on or off by its Features switch,
-- read for the session, and an enabled component applies its defaults. There
-- is no unconfigured state here.
--------------------------------------------------------------------------------

local addonName, addon = ...

local DB = addon.DB

--------------------------------------------------------------------------------
-- The features this host offers
--------------------------------------------------------------------------------

-- component id -> the category its Features switch carries. The minimap left
-- this list 11 October 2026: Camelot's minimap is the replica under
-- forever/minimap/, whose style.lua registers its own row on the same path.
local CATEGORY = {
    tooltip = "tooltip",
    -- The damage meter keeps the other addon's tokens (forever/meters/host.lua).
    damageMeterV2 = "damageMeter",
    bags = "bags",
}

-- A row sits under Interface unless it names a group of its own. The aura
-- tracker's row reads its category off the host table, so
-- forever/auras/host.lua precedes this file on the TOC. A row is on by
-- default unless it says default = false. The damage meter ships off: it was
-- to switch on with its look (CAMELOT_LOOKS below), and the owner left it off
-- when that look was set, 5 November 2026.
local FEATURES = {
    { category = "tooltip", label = "Tooltip" },
    { category = addon.AurasHost.moduleCategory, label = addon.Brand .. "Auras",
      group = "auras", groupLabel = "Auras" },
    { category = "damageMeter", label = addon.Brand .. " Meters", default = false },
    -- The bag window ships off until it has been judged on Forever. Retail
    -- loads this TOC too, and the other addon's copy of the window would
    -- draw beside this one.
    { category = "bags", label = "Bags", default = false },
}
-- Notes have no row: the component carries no category, so its initializer
-- always runs, and nothing draws until a player makes a note.

local function switchPath(category)
    return category .. ".enabled"
end

-- On while the beta reads saved variables too late for ADDON_LOADED: nothing a
-- player switches there survives the reload, so an off default can never be
-- turned on. Stand-in; the value that goes back is false. A row that says
-- default = false is off on every client, and on one that keeps no saved
-- variable it stays off.
for _, row in ipairs(FEATURES) do
    DB.RegisterDefaults({ [switchPath(row.category)] = row.default ~= false })
    addon.Features.Register({ group = row.group or "interface", groupLabel = row.groupLabel or "Interface",
        id = row.category, label = row.label, path = switchPath(row.category) })
end

--------------------------------------------------------------------------------
-- The module gate
--------------------------------------------------------------------------------

-- A tracker component's id is the host's prefix and a number, one per
-- tracker, so the exact lookup falls back to the prefix.
function addon:GetComponentCategory(componentId)
    local category = CATEGORY[componentId]
    if category then return category end
    local host = addon.AurasHost
    if host and type(componentId) == "string"
        and componentId:sub(1, #host.componentPrefix) == host.componentPrefix then
        return host.moduleCategory
    end
    return nil
end

-- Held for the session: the Features page changes it at the reload. A category
-- this host does not offer is off.
function addon:IsModuleEnabled(category)
    for _, row in ipairs(FEATURES) do
        if row.category == category then
            return DB.SessionGet(switchPath(category)) == true
        end
    end
    return false
end

--------------------------------------------------------------------------------
-- The store
--------------------------------------------------------------------------------

local function isColor(t)
    local n = #t
    if n < 3 or n > 4 then return false end
    for i = 1, n do
        if type(t[i]) ~= "number" then return false end
    end
    return true
end

local function isGroup(value)
    return type(value) == "table" and not isColor(value)
end

local function registerDefaults(prefix, value, out)
    if isGroup(value) then
        for k, v in pairs(value) do
            registerDefaults(prefix .. "." .. tostring(k), v, out)
        end
    elseif value ~= nil then
        out[prefix] = value
    end
end

local proxies = {}   -- dotted prefix -> proxy

-- shape: key -> registered default, for telling a group from a value.
local function proxyFor(prefix, shape)
    local proxy = proxies[prefix]
    if proxy then return proxy end

    proxy = setmetatable({}, {
        __index = function(_, key)
            local path = prefix .. "." .. tostring(key)
            local default = shape and shape[key]
            if isGroup(default) then
                return proxyFor(path, default)
            end
            return DB.Get(path)
        end,
        __newindex = function(_, key, value)
            local path = prefix .. "." .. tostring(key)
            if isGroup(value) then
                -- A group written whole is written field by field.
                local default = shape and shape[key]
                local group = proxyFor(path, isGroup(default) and default or value)
                for k, v in pairs(value) do group[k] = v end
                return
            end
            DB.Set(path, value)
        end,
    })
    proxies[prefix] = proxy
    return proxy
end

local shapes = {}    -- component id -> key -> default

-- Camelot's departures from a shared component's own defaults, by path under
-- the component's id: the owner's tooltip of 22 October 2026. A preset start
-- keeps the component's value.
local CAMELOT_DEFAULTS = {
    tooltip = {
        ["textTitle.size"] = 18,
        ["textTitle.style"] = "SHADOWTHICKOUTLINESLUG",
        hideHealthBar = true,
        showTooltipIDs = true,
    },
}

-- A look this addon gives a shared component on every start, by path under
-- the component's id. The paths replace the component's own defaults and no
-- preset keeps the old value. The damage meter's is the owner's of 5 November
-- 2026: the Character pane's title plate over its rock, both seen through,
-- a thin bronze line around the window and under the title bar, the Cooldown
-- Manager fill on the bars, and every string on Friz Quadrata in the crisp
-- thick outline. Thin bars are the component's own default.
local METER_FACE, METER_STYLE = "FRIZQT__", "THICKOUTLINESLUG"
local CAMELOT_LOOKS = {
    damageMeterV2 = {
        windowBackdropTexture = "rock",
        windowBackdropOpacity = 50,
        windowBorderStyle = "bronzeLine",
        titleBarBackdropTexture = "titlePlate",
        titleBarBackdropOpacity = 65,
        barTexture = "blizzardCooldownManager",
        ["textNames.fontFace"] = METER_FACE,   ["textNames.fontStyle"] = METER_STYLE,
        ["textValues.fontFace"] = METER_FACE,  ["textValues.fontStyle"] = METER_STYLE,
        ["textTitle.fontFace"] = METER_FACE,   ["textTitle.fontStyle"] = METER_STYLE,
        ["textTimer.fontFace"] = METER_FACE,   ["textTimer.fontStyle"] = METER_STYLE,
        ["textHeaders.fontFace"] = METER_FACE, ["textHeaders.fontStyle"] = METER_STYLE,
    },
    -- The Notes windows take the meter's window: the rock, the title plate
    -- behind a note's title row and the bronze line, at the meter's opacities
    -- (15 November 2026). The text stays the Tooltip's; the title is white
    -- (16 November 2026), with no control on the page yet.
    notes = {
        titleColor = { 1, 1, 1, 1 },
        windowBackdropTexture = "rock",
        windowBackdropOpacity = 50,
        windowBorderStyle = "bronzeLine",
        titleBarBackdropTexture = "titlePlate",
        titleBarBackdropOpacity = 65,
    },
}

local function shapeOf(component)
    local shape = shapes[component.id]
    if shape then return shape end

    shape = {}
    local flat = {}
    for key, meta in pairs(component.settings or {}) do
        if type(meta) == "table" and meta.default ~= nil then
            shape[key] = meta.default
            registerDefaults(component.id .. "." .. key, meta.default, flat)
        end
    end
    local stock = {}
    for key, value in pairs(CAMELOT_DEFAULTS[component.id] or {}) do
        local path = component.id .. "." .. key
        stock[path] = flat[path]
        flat[path] = value
    end
    for key, value in pairs(CAMELOT_LOOKS[component.id] or {}) do
        flat[component.id .. "." .. key] = value
    end
    DB.RegisterStock(stock)
    DB.RegisterDefaults(flat)
    shapes[component.id] = shape
    return shape
end

addon.ComponentStore = {
    link = function(component)
        return proxyFor(component.id, shapeOf(component))
    end,
    sub = function(component, key)
        local shape = shapeOf(component)
        local default = shape[key]
        return proxyFor(component.id .. "." .. key, isGroup(default) and default or nil)
    end,
}

--------------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------------

-- category -> true once its initializers have run this session.
local built = {}
-- True once the first pass below has run.
local ready = false

-- What the nav and the search read to grey out a page whose feature is off
-- (ui/v2/Navigation.lua, IsNavModuleActive).
local function snapshotGate()
    addon._activeModules = addon._activeModules or {}
    for _, row in ipairs(FEATURES) do
        addon._activeModules[row.category] = addon:IsModuleEnabled(row.category)
    end
end

-- forever/db.lua is listed first, so addon.db exists by the time this runs.
addon.Events.OnAddonLoaded(addonName, function()
    snapshotGate()
    addon:InitializeComponents()
    for _, row in ipairs(FEATURES) do
        if addon._activeModules[row.category] then built[row.category] = true end
    end
    addon:LinkComponentsToDB()
    ready = true
end)

-- The profile open at ADDON_LOADED is the one AceDB has on record for the
-- character, and the engine may move to another once the world loads: the
-- profile follows the Edit Mode layout. The gate is read again after every
-- pass, and a category that reads on for the first time this session runs its
-- initializers then. A category that reads off after it was built keeps its
-- components until the reload; each gates its own styling.
addon.Profiles.RegisterApplyStep("camelotComponents", function(_, ctx)
    if ctx.initial then return end
    if ready then
        snapshotGate()
        local opened = false
        for _, row in ipairs(FEATURES) do
            if addon._activeModules[row.category] and not built[row.category] then
                built[row.category] = true
                addon:InitializeComponentCategory(row.category)
                opened = true
            end
        end
        if opened then addon:LinkComponentsToDB() end
    end
    addon:ApplyStyles()
end, 30)

addon.Events.OnWorldEntered(function()
    addon:ApplyStyles()
    addon.Opacity.RefreshComponents()
end)

-- The state opacity of a component (in combat, with a target, out of combat)
-- is re-read on the edges the other addon's entry file uses: the pull one
-- frame late so the state reads settle, the regen a tenth of a second late,
-- the target change at once, and the world entry above. SetAlpha is
-- unprotected, so the combat edge runs in combat.
local function refreshOpacity()
    addon.Opacity.RefreshComponents()
end

addon.Events.On("Components", "PLAYER_REGEN_DISABLED", function()
    C_Timer.After(0, refreshOpacity)
end)
addon.Events.On("Components", "PLAYER_REGEN_ENABLED", function()
    C_Timer.After(0.1, refreshOpacity)
end)
addon.Events.On("Components", "PLAYER_TARGET_CHANGED", refreshOpacity)
