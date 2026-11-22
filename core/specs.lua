--------------------------------------------------------------------------------
-- core/specs.lua
-- The class and specialization catalog: every class's specs in Blizzard's
-- order, the player's current spec, and the walks between a spec and its
-- class. One enumeration for the Rules page, the aura tracker's spec gate and
-- its spec fly-out; before this each kept a copy of the walk.
--
-- Buckets caches only once the build is non-empty: an empty build captured
-- before login would stick for the session and strand every caller.
-- HasSpecAxis is the question a client with no specializations answers
-- false; a caller that reads false before the world pass asks again.
--------------------------------------------------------------------------------
local addonName, addon = ...

addon.Specs = addon.Specs or {}
local Specs = addon.Specs

local SPEC_CACHE = nil
local SPEC_BY_ID = nil
local MAX_CLASS_ID_GAP = 8

-- The spec getters moved under C_SpecializationInfo in 12.x. The bare
-- globals are Blizzard's deprecation aliases, loaded only on the standard and
-- classic game types with loadDeprecationFallbacks on, so Forever never has
-- them; the namespaced call is tried first.
local function specAPI(name)
    local fn = C_SpecializationInfo and C_SpecializationInfo[name] or _G[name]
    return type(fn) == "function" and fn or nil
end

--- Every class with its specs, sorted by class name, and the same spec entries
-- keyed by id:
--   { { classID, name, file, specs = { { classID, className, file, specID, name, icon } } } },
--   { [specID] = specEntry }
function Specs.Buckets()
    if SPEC_CACHE then
        return SPEC_CACHE, SPEC_BY_ID
    end
    SPEC_BY_ID = {}
    SPEC_CACHE = {}

    local numForClass = specAPI("GetNumSpecializationsForClassID")
    local infoForClass = specAPI("GetSpecializationInfoForClassID")
    if type(GetNumClasses) ~= "function" or type(GetClassInfo) ~= "function" then
        return SPEC_CACHE, SPEC_BY_ID
    end

    -- GetClassInfo takes a class ID, and the IDs have gaps where a ruleset
    -- lacks a class: vanilla's nine skip 6 (Death Knight) and end at 11
    -- (Druid), and on Forever GetNumClasses answers 9, so a walk to 9 found
    -- eight and dropped the Druid. The walk runs until it has
    -- found that many classes, with a cap in case the count and the IDs
    -- disagree.
    local totalClasses = GetNumClasses() or 0
    local found = 0
    local classIndex = 0
    while found < totalClasses and classIndex < totalClasses + MAX_CLASS_ID_GAP do
        classIndex = classIndex + 1
        local className, classFile, classID = GetClassInfo(classIndex)
        if classID then
            found = found + 1
            local classEntry = {
                classID = classID,
                name = className or ("Class " .. tostring(classIndex)),
                file = classFile,
                specs = {},
            }

            local count = numForClass and infoForClass and numForClass(classID) or 0
            for specIndex = 1, count do
                local specID, specName, _, specIcon = infoForClass(classID, specIndex)
                if specID then
                    local specEntry = {
                        classID = classID,
                        className = classEntry.name,
                        file = classFile,
                        specID = specID,
                        name = specName or ("Spec " .. tostring(specIndex)),
                        icon = specIcon,
                    }
                    table.insert(classEntry.specs, specEntry)
                    SPEC_BY_ID[specID] = specEntry
                end
            end

            table.insert(SPEC_CACHE, classEntry)
        end
    end

    table.sort(SPEC_CACHE, function(a, b)
        return tostring(a.name) < tostring(b.name)
    end)

    -- Cache only once the class data is really there: an empty build captured
    -- before login would stick for the session and strand every caller.
    if #SPEC_CACHE == 0 then
        local empty, emptyById = SPEC_CACHE, SPEC_BY_ID
        SPEC_CACHE, SPEC_BY_ID = nil, nil
        return empty, emptyById
    end

    return SPEC_CACHE, SPEC_BY_ID
end

--- The class token a spec belongs to ("PRIEST" for 258), or nil. A talent
-- tree id (negative, below) decodes to its class without any game data.
function Specs.ClassTokenForSpec(specID)
    if type(specID) ~= "number" then return nil end
    if specID < 0 then
        local classID = Specs.ClassIDForTree(specID)
        if classID and type(GetClassInfo) == "function" then
            local ok, _, file = pcall(GetClassInfo, classID)
            if ok and type(file) == "string" then return file end
        end
        return nil
    end
    local _, byId = Specs.Buckets()
    local entry = byId and byId[specID]
    return entry and entry.file or nil
end

--- Spec ids for a class token ("PRIEST"), in Blizzard's order; empty when the
-- token is unknown or the class data has not loaded.
function Specs.SpecIDsForClass(token)
    local out = {}
    if type(token) ~= "string" then return out end
    local buckets = Specs.Buckets()
    for _, classEntry in ipairs(buckets) do
        if classEntry.file == token then
            for _, spec in ipairs(classEntry.specs) do
                if type(spec.specID) == "number" then out[#out + 1] = spec.specID end
            end
            break
        end
    end
    return out
end

--- The player's current spec id, nil before the talent data loads.
function Specs.CurrentSpecID()
    local getSpec, getInfo = specAPI("GetSpecialization"), specAPI("GetSpecializationInfo")
    if not getSpec or not getInfo then return nil end
    local ok, specIndex = pcall(getSpec)
    if not ok or type(specIndex) ~= "number" then return nil end
    local infoOk, specID = pcall(getInfo, specIndex)
    if infoOk and type(specID) == "number" and specID > 0 then return specID end
    return nil
end

--- Whether this client has specializations at all: true when any class
-- reports one. False before the class data loads as well, so a caller that
-- reads false before the world pass asks again.
function Specs.HasSpecAxis()
    local buckets = Specs.Buckets()
    for _, classEntry in ipairs(buckets) do
        if #classEntry.specs > 0 then return true end
    end
    return false
end

--------------------------------------------------------------------------------
-- Talent trees
--
-- Forever gives each class one specialization and one talent tree split into
-- groups, the vanilla trees, each with its own points (Forever's talent frame
-- draws a header per group). A tree stands in for a spec where the spec axis
-- cannot tell builds apart. Its id is negative, -(classID * 100 + n), with n
-- the tree's place after sorting by orderIndex: never a Blizzard spec id, it
-- survives export and decodes to its class with no game data.
--
-- The functions above stay as they are: the PRD style, the meters export and
-- the Rules page read real specs. Only a caller that asks for trees gets them.
--------------------------------------------------------------------------------

local TREES_BY_CLASS = {}          -- classID -> { tree entries }, cached once non-empty
local TREE_BY_ID = {}              -- tree id -> entry
local tieWinner = {}               -- spec group -> tree id that led before a tie

local function TreeID(classID, n)
    return -(classID * 100 + n)
end

--- The class a tree id belongs to, or nil for any other number.
function Specs.ClassIDForTree(id)
    if type(id) ~= "number" or id >= 0 then return nil end
    local classID = math.floor(-id / 100)
    return classID > 0 and classID or nil
end

local function ClassSpecID(classID)
    local infoForClass = specAPI("GetSpecializationInfoForClassID")
    if not infoForClass then return nil end
    local ok, specID = pcall(infoForClass, classID, 1)
    return (ok and type(specID) == "number") and specID or nil
end

local function GroupsOfTree(treeID)
    local traits = C_Traits
    if type(treeID) ~= "number" or not (traits and traits.GetGroupDisplayInfoByTreeID) then return nil end
    local ok, infos = pcall(traits.GetGroupDisplayInfoByTreeID, treeID)
    if not ok or type(infos) ~= "table" or #infos == 0 then return nil end
    local groups = {}
    for _, info in ipairs(infos) do
        if type(info) == "table" and type(info.groupID) == "number" then
            groups[#groups + 1] = info
        end
    end
    table.sort(groups, function(a, b)
        return (tonumber(a.orderIndex) or 0) < (tonumber(b.orderIndex) or 0)
    end)
    return #groups > 0 and groups or nil
end

--- A class's talent trees, in order: { { id, classID, n, name, icon, groupID,
-- treeID } }. Empty when the client has no trait tree for the class or will not
-- read another class's tree from this character.
function Specs.TreesForClass(classID)
    if type(classID) ~= "number" then return {} end
    if TREES_BY_CLASS[classID] then return TREES_BY_CLASS[classID] end
    local talents = C_ClassTalents
    local specID = ClassSpecID(classID)
    if not (specID and talents and talents.GetTraitTreeForSpec) then return {} end
    local ok, treeID = pcall(talents.GetTraitTreeForSpec, specID)
    if not ok then return {} end
    local groups = GroupsOfTree(treeID)
    if not groups then return {} end
    local trees = {}
    for n, info in ipairs(groups) do
        local entry = {
            id = TreeID(classID, n),
            classID = classID,
            n = n,
            name = (type(info.displayName) == "string" and info.displayName ~= "") and info.displayName or nil,
            icon = info.icon,
            groupID = info.groupID,
            treeID = treeID,
        }
        trees[n] = entry
        TREE_BY_ID[entry.id] = entry
    end
    TREES_BY_CLASS[classID] = trees
    return trees
end

local function PlayerClassID()
    if type(UnitClass) ~= "function" then return nil end
    local _, _, classID = UnitClass("player")
    return type(classID) == "number" and classID or nil
end

--- True where trees stand in for specs: every class has at most one
-- specialization and the player's own class has two or more trees. False on
-- retail, and before the class data loads.
function Specs.HasTreeAxis()
    local buckets = Specs.Buckets()
    if #buckets == 0 then return false end
    for _, classEntry in ipairs(buckets) do
        if #classEntry.specs > 1 then return false end
    end
    return #Specs.TreesForClass(PlayerClassID()) >= 2
end

--- Buckets() with each class's specs replaced by its trees, in the same entry
-- shape (specID, name, icon, file, classID, className). A class whose trees do
-- not resolve keeps its one class spec, so it still lists and still loads.
function Specs.TreeBuckets()
    local out = {}
    for _, classEntry in ipairs(Specs.Buckets()) do
        local trees = Specs.TreesForClass(classEntry.classID)
        if #trees > 0 then
            local specs = {}
            for _, tree in ipairs(trees) do
                specs[#specs + 1] = {
                    classID = classEntry.classID,
                    className = classEntry.name,
                    file = classEntry.file,
                    specID = tree.id,
                    name = tree.name or (tostring(classEntry.name) .. " tree " .. tree.n),
                    icon = tree.icon,
                    isTree = true,
                }
            end
            out[#out + 1] = {
                classID = classEntry.classID,
                name = classEntry.name,
                file = classEntry.file,
                specs = specs,
                hasTrees = true,
            }
        else
            out[#out + 1] = classEntry
        end
    end
    return out
end

--- The tree entry for a negative id, or nil when its class's trees have not
-- been read from this character.
function Specs.TreeInfo(id)
    if TREE_BY_ID[id] then return TREE_BY_ID[id] end
    local classID = Specs.ClassIDForTree(id)
    if not classID then return nil end
    Specs.TreesForClass(classID)
    return TREE_BY_ID[id]
end

--- Tree ids for a class token ("ROGUE"), in order; empty when the trees do not
-- resolve.
function Specs.TreeIDsForClass(token)
    local out = {}
    for _, classEntry in ipairs(Specs.Buckets()) do
        if classEntry.file == token then
            for _, tree in ipairs(Specs.TreesForClass(classEntry.classID)) do
                out[#out + 1] = tree.id
            end
            break
        end
    end
    return out
end

local function ActiveSpecGroup()
    local fn = specAPI("GetActiveSpecGroup")
    if not fn then return 1 end
    local ok, group = pcall(fn)
    return (ok and type(group) == "number") and group or 1
end

-- The config the active talents live in. Forever's own talent frame reads the
-- active spec group's combat config, so a dual-spec swap moves this answer.
local function ActiveConfigID(group)
    local fn = specAPI("GetCombatConfigIDForSpecGroup")
    if fn then
        local ok, configID = pcall(fn, group)
        if ok and type(configID) == "number" and configID > 0 then return configID end
    end
    local talents = C_ClassTalents
    if talents and talents.GetActiveConfigID then
        local ok, configID = pcall(talents.GetActiveConfigID)
        if ok and type(configID) == "number" and configID > 0 then return configID end
    end
    return nil
end

-- Points per group from the group currencies: groupID -> spent, or nil.
local function SpentByCurrency(configID, trees)
    local traits = C_Traits
    if not (traits and traits.GetGroupCurrencyInfo) then return nil end
    local ids = {}
    for _, tree in ipairs(trees) do ids[#ids + 1] = tree.groupID end
    local ok, infos = pcall(traits.GetGroupCurrencyInfo, configID, ids)
    if not ok or type(infos) ~= "table" or #infos == 0 then return nil end
    local spent = {}
    for _, info in ipairs(infos) do
        local total = 0
        for _, currency in ipairs(type(info.currencyInfos) == "table" and info.currencyInfos or {}) do
            total = total + (tonumber(currency.spent) or 0)
        end
        if type(info.traitNodeGroupID) == "number" then spent[info.traitNodeGroupID] = total end
    end
    return next(spent) and spent or nil
end

-- Points per group from the nodes: every purchased rank counted against each
-- group its node belongs to. groupID -> spent, or nil.
local function SpentByNodes(configID, trees)
    local traits = C_Traits
    if not (traits and traits.GetTreeNodes and traits.GetNodeInfo) then return nil end
    local treeID = trees[1] and trees[1].treeID
    local ok, nodes = pcall(traits.GetTreeNodes, treeID)
    if not ok or type(nodes) ~= "table" then return nil end
    local wanted, spent = {}, {}
    for _, tree in ipairs(trees) do
        wanted[tree.groupID] = true
        spent[tree.groupID] = 0
    end
    for _, nodeID in ipairs(nodes) do
        local okInfo, info = pcall(traits.GetNodeInfo, configID, nodeID)
        local ranks = okInfo and type(info) == "table" and tonumber(info.ranksPurchased) or 0
        if ranks > 0 then
            for _, groupID in ipairs(type(info.groupIDs) == "table" and info.groupIDs or {}) do
                if wanted[groupID] then spent[groupID] = spent[groupID] + ranks end
            end
        end
    end
    return spent
end

--- Everything the tree reading is made of, for the debug window and for
-- CurrentTrees: { group, configID, trees, currency, nodes, spent, winner,
-- set }. nil when the reading cannot be made yet. The node walk runs only
-- when the currencies answer nothing, or when `withBoth` asks for both.
-- This is the one place the tie winner moves, so call it on a talent change,
-- not per tracker: CurrentTrees reads the cached result.
function Specs.ReadTrees(withBoth)
    local trees = Specs.TreesForClass(PlayerClassID())
    if #trees < 2 then return nil end
    local group = ActiveSpecGroup()
    local configID = ActiveConfigID(group)
    if not configID then return nil end
    local reading = { group = group, configID = configID, trees = trees, held = tieWinner[group] }
    reading.currency = SpentByCurrency(configID, trees)
    if withBoth or not reading.currency then
        reading.nodes = SpentByNodes(configID, trees)
    end
    local spent = reading.currency or reading.nodes
    if not spent then return nil end
    reading.spent = spent

    -- No points: every tree. Otherwise the most points; a tie keeps the tree
    -- that led before it in this spec group, else the first in order.
    local best, total = -1, 0
    for _, tree in ipairs(trees) do
        local points = spent[tree.groupID] or 0
        total = total + points
        if points > best then best = points end
    end
    local set = {}
    if total == 0 then
        for _, tree in ipairs(trees) do set[tree.id] = true end
        reading.set = set
        return reading
    end
    local leaders, held = {}, tieWinner[group]
    for _, tree in ipairs(trees) do
        if (spent[tree.groupID] or 0) == best then leaders[#leaders + 1] = tree.id end
    end
    local winner = leaders[1]
    for _, id in ipairs(leaders) do
        if id == held then winner = held break end
    end
    tieWinner[group] = winner
    set[winner] = true
    reading.winner = winner
    reading.set = set
    return reading
end

-- The last reading, kept until a talent event drops it. A failed reading is
-- not kept, so the next ask tries again.
local cachedReading = nil

local function Reading()
    if cachedReading then return cachedReading end
    local ok, reading = pcall(Specs.ReadTrees)
    if ok and reading then cachedReading = reading end
    return cachedReading
end

--- Drops the cached reading. A talent change, a dual-spec swap and the world
-- pass call this; the next ask reads the talents again.
function Specs.InvalidateTrees()
    cachedReading = nil
end

--- The trees the player counts as now, { [treeId] = true }, or nil when the
-- reading cannot be made (no tree axis, talent data not loaded).
function Specs.CurrentTrees()
    local reading = Reading()
    return reading and reading.set or nil
end

--- The one tree to name and crest a tracker after: the winner, else the
-- first tree of the set in order. nil off the tree axis.
function Specs.CurrentTreeID()
    local reading = Reading()
    if not reading then return nil end
    if reading.winner then return reading.winner end
    for _, tree in ipairs(reading.trees) do
        if reading.set[tree.id] then return tree.id end
    end
    return nil
end
