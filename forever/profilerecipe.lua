--------------------------------------------------------------------------------
-- forever/profilerecipe.lua
-- A profile recipe: a layout made from one of Blizzard's Edit Mode presets,
-- with a list of settings and positions written over the preset's start.
--
-- A recipe is data, where a Scoot preset is a captured profile:
--
--   { name = "My Layout", preset = "Gamepad", start = "camelot",
--     settings = { ["chat.height"] = 60 },
--     positions = { chat = { point = "BOTTOMLEFT", x = 16, y = 36 } } }
--
-- `settings` are profile paths, the ones DB.Get reads. `preset` names the Edit
-- Mode layout that is copied. `start` says which values the profile begins
-- with: absent, the ones a copy of that preset begins with; "camelot",
-- Camelot's own, as a New Layout begins, on the preset's Edit Mode layout. A
-- gamepad layout takes the gamepad layer either way.
--
-- `positions` are records for positionable keys, stored under the recipe's
-- layout name the way each feature's own store writes them
-- (layout[key].positions[layoutName]); a record may carry `scale` where the
-- feature's store keeps one. The caller works the numbers out, so a recipe can
-- be fitted to the screen it is applied on.
--
-- Applying makes the layout and its profile through the engine's own clone
-- (Profiles:ClonePresetLayout), so the profile starts exactly as "save a copy
-- of this preset" starts it, or as a New Layout does under a "camelot" start,
-- and the recipe is written over that. Where the name is taken,
-- `opts.overwrite` puts the profile back to the same start first and leaves
-- the Edit Mode layout as it stands. Both ways end at the reload prompt: a
-- feature's switch is read once a session, and a profile switch needs the
-- reload in any case.
--
-- The values are written into the profile's table, not through DB.Set, which
-- reaches the active profile only. The login pass in startingpoints.lua fills
-- absent paths and keeps stored ones, so a recipe's values stay.
--------------------------------------------------------------------------------

local _, addon = ...

local DB = addon.DB
local Profiles = addon.Profiles
local StartingPoints = addon.StartingPoints
if not (DB and Profiles and StartingPoints) then return end

local function copyValue(value)
    return type(value) == "table" and CopyTable(value) or value
end

local function layoutExists(name)
    return Profiles._layoutLookup and Profiles._layoutLookup[name] and true or false
end

-- The profile back at its preset start, in the table AceDB already holds: the
-- active profile is that table, so it is refilled and never replaced.
local function restart(name, origin)
    local profiles = addon.db.profiles
    local kept = profiles[name]
    local fresh = Profiles:_createProfile(name, origin)
    if type(kept) ~= "table" then return fresh end
    for k in pairs(kept) do kept[k] = nil end
    for k, v in pairs(fresh) do kept[k] = v end
    profiles[name] = kept
    return kept
end

local function write(profile, name, recipe)
    DB.EnsureContainers(profile)
    for path, value in pairs(recipe.settings or {}) do
        profile.settings[path] = copyValue(value)
    end
    for key, record in pairs(recipe.positions or {}) do
        local entry = profile.layout[key]
        if type(entry) ~= "table" then
            entry = {}
            profile.layout[key] = entry
        end
        entry.positions = type(entry.positions) == "table" and entry.positions or {}
        entry.positions[name] = {
            point = record.point, x = record.x, y = record.y, scale = record.scale,
        }
    end
end

--- Makes the recipe's layout and profile, or with `opts.overwrite` resets the
--- profile of a layout that is already there, and asks for the reload. True,
--- or false and a reason; the reason is "exists" when the name is taken and
--- `overwrite` was not passed.
function Profiles:ApplyRecipe(recipe, opts)
    if type(recipe) ~= "table" or type(recipe.name) ~= "string" or strtrim(recipe.name) == "" then
        return false, "A recipe needs a name."
    end
    if InCombatLockdown() then
        return false, "Cannot modify layouts during combat."
    end
    if not (addon.db and addon.db.profiles and self:IsReady()) then
        return false, "Edit Mode layouts are not ready yet."
    end
    local name = strtrim(recipe.name)
    local presetName = StartingPoints.PresetName(recipe.preset)
    if not presetName then
        return false, "The client has no preset by that name."
    end
    if self:IsProtectedProfileName(name) then
        return false, "A preset cannot be written."
    end
    if recipe.start ~= nil and recipe.start ~= "camelot" then
        return false, "A recipe's start is Camelot's or its preset's."
    end
    local camelot = recipe.start == "camelot"
    local origin = camelot and { kind = "new" } or { kind = "preset", preset = presetName }

    if not layoutExists(name) then
        local ok, err = self:ClonePresetLayout({ presetName = presetName }, name)
        if not ok then return false, err end
        local profile = addon.db.profiles[name]
        if type(profile) ~= "table" then return false, "The profile was not created." end
        -- The clone seeded the preset's start.
        if camelot then profile = restart(name, origin) end
        write(profile, name, recipe)
        return true
    end

    if not (opts and opts.overwrite) then
        return false, "exists"
    end
    write(restart(name, origin), name, recipe)
    if addon.db:GetCurrentProfile() == name then
        -- Already the active profile: nothing to switch, and the reload is
        -- still owed for the switches read once a session.
        self:PromptReloadToProfile(name, { reason = "Recipe" })
    else
        self:SwitchToProfile(name, { reason = "Recipe", force = true })
    end
    return true
end
