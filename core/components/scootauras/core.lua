-- scootauras/core.lua - User-built aura trackers: store, settings, CRUD, reconcile
--
-- Auras are account-wide. One store holds content (spell, kind, unit, shape,
-- name, enabled, grouping, specs), styling keyed by component id, and positions
-- keyed t<id>/g<gid> then by Edit Mode layout: db.global.scootAuras under
-- Scoot, the table the host names under Camelot (addon.AurasHost below). Every
-- character sees every aura; the spec list on each record decides where it
-- loads. Content writes go through the API here so engine consequences route
-- through the structural gate; styling writes go through the normal component
-- setAndApply path, which reaches the store through the component's
-- GetContainer hook.
local addonName, addon = ...

addon.ScootAuras = addon.ScootAuras or {}
local SAU = addon.ScootAuras

local Component = addon.ComponentPrototype
local CopyTable = _G.CopyTable

-- The settings page's nav key. A plain constant: it is never persisted, so
-- both hosts' nav models use the one value.
SAU.NAV_KEY = "auraList"

--------------------------------------------------------------------------------
-- The host
--------------------------------------------------------------------------------
-- Both addons list this file. What differs by host is the store, the editor
-- window's saved position and the two saved-key tokens, and nothing else.
-- addon.AurasHost is optional and read at the moment of use: nil means this
-- addon's own keys on db.global (the addon.ComponentStore convention), so
-- Scoot has no host file. A host file holds values and nothing else.

local function Host()
    local host = addon.AurasHost
    return type(host) == "table" and host or nil
end

--- The component id prefix: "<prefix><trackerId>" keys a tracker's styling.
function SAU.ComponentPrefix()
    local host = Host()
    return host and host.componentPrefix or "scootAura_"
end

--- The module category: the Features switch and the moduleEnabled key.
function SAU.ModuleCategory()
    local host = Host()
    return host and host.moduleCategory or "scootAuras"
end

-- [trackerId] = { container = visualFrame, shell = shellFrame, elements, textFrame }
-- Same table shape the styling/layout layer expects; container is the visual
-- frame all elements and the AuraContainer live under.
SAU._activeStates = {}

--------------------------------------------------------------------------------
-- Store access
--------------------------------------------------------------------------------

-- Read-only: never materializes tables (zero-touch).
function SAU.GetStore()
    local host = Host()
    if host and host.GetStore then
        local store = host.GetStore(false)
        return type(store) == "table" and store or nil
    end
    local global = addon.db and addon.db.global
    return global and rawget(global, "scootAuras") or nil
end

function SAU.EnsureStore()
    local store
    local host = Host()
    if host and host.GetStore then
        store = host.GetStore(true)
        if type(store) ~= "table" then return nil end
    else
        local global = addon.db and addon.db.global
        if not global then return nil end
        store = rawget(global, "scootAuras")
        if type(store) ~= "table" then
            store = {}
            global.scootAuras = store
        end
    end
    store.trackers = store.trackers or {}
    store.groups = store.groups or {}
    store.styling = store.styling or {}
    store.positions = store.positions or {}
    store.nextId = store.nextId or 1
    -- Left behind by the first cadence-lock build; nothing reads it.
    store.learnedDurations = nil
    return store
end

--- The editor window's saved position, { point, relPoint, x, y } or nil.
function SAU.GetEditorPosition()
    local host = Host()
    local pos
    if host and host.GetEditorPosition then
        pos = host.GetEditorPosition()
    else
        local global = addon.db and addon.db.global
        pos = global and global.scootAuraEditorPosition
    end
    return type(pos) == "table" and pos or nil
end

function SAU.SetEditorPosition(pos)
    local host = Host()
    if host and host.SetEditorPosition then
        host.SetEditorPosition(pos)
        return
    end
    local global = addon.db and addon.db.global
    if global then global.scootAuraEditorPosition = pos end
end

--- The table holding every tracker component's settings, handed to the base
-- component layer through each component's GetContainer hook.
function SAU.GetStylingContainer(create)
    local store = create and SAU.EnsureStore() or SAU.GetStore()
    if not store then return nil end
    if create then store.styling = store.styling or {} end
    return rawget(store, "styling")
end

--- The position store, keyed "t<id>"/"g<gid>" then by Edit Mode layout name.
function SAU.GetPositionStore(create)
    local store = create and SAU.EnsureStore() or SAU.GetStore()
    if not store then return nil end
    if create then store.positions = store.positions or {} end
    return rawget(store, "positions")
end

--------------------------------------------------------------------------------
-- Record access
--
-- Auras are account-wide: every character sees every tracker and group, and the
-- spec list on each record decides where it loads. There is no per-character
-- filtering at this layer, so these getters are plain store reads.
--------------------------------------------------------------------------------

function SAU.GetTracker(trackerId)
    local store = SAU.GetStore()
    return store and store.trackers and store.trackers[trackerId] or nil
end

function SAU.GetGroup(gid)
    local store = SAU.GetStore()
    return store and store.groups and store.groups[gid] or nil
end

--- Every tracker as { [id] = tracker }. Fresh table; never materializes the store.
function SAU.AllTrackers()
    local out = {}
    local store = SAU.GetStore()
    if store and store.trackers then
        for id, tracker in pairs(store.trackers) do
            if type(tracker) == "table" then
                out[id] = tracker
            end
        end
    end
    return out
end

function SAU.AllGroups()
    local out = {}
    local store = SAU.GetStore()
    if store and store.groups then
        for gid, group in pairs(store.groups) do
            if type(group) == "table" then
                out[gid] = group
            end
        end
    end
    return out
end

-- Ids are shared between trackers and groups and unique account-wide, which is
-- what keeps the styling key "scootAura_<id>" and the position keys "t<id>" and
-- "g<gid>" unambiguous. Bumping past any id already in use guards a hand-merged
-- store whose nextId lags behind its records.
local function AllocateId(store)
    local id = tonumber(store.nextId) or 1
    while (store.trackers and store.trackers[id]) or (store.groups and store.groups[id]) do
        id = id + 1
    end
    store.nextId = id + 1
    return id
end
SAU._AllocateId = AllocateId

--- Returns a sorted array of { id, tracker } for stable iteration.
function SAU.SortedTrackers()
    local out = {}
    for id, tracker in pairs(SAU.AllTrackers()) do
        table.insert(out, { id = id, tracker = tracker })
    end
    table.sort(out, function(a, b)
        local ao = a.tracker.order or a.id
        local bo = b.tracker.order or b.id
        if ao ~= bo then return ao < bo end
        return a.id < b.id
    end)
    return out
end

--- Returns a sorted array of { id, group } for stable iteration.
function SAU.SortedGroups()
    local out = {}
    for gid, group in pairs(SAU.AllGroups()) do
        table.insert(out, { id = gid, group = group })
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

function SAU.GetComponentId(trackerId)
    return SAU.ComponentPrefix() .. trackerId
end

function SAU.GetDB(trackerId)
    local comp = addon.Components and addon.Components[SAU.GetComponentId(trackerId)]
    return comp and comp.db
end

function SAU.IsModuleActive()
    return addon:IsModuleEnabled(SAU.ModuleCategory())
end

--- The message every write path returns while the module is off.
function SAU.ModuleOffMessage()
    return addon.Brand .. "Auras is turned off. Enable it on the Features page, then reload."
end

--------------------------------------------------------------------------------
-- Spec gate
--------------------------------------------------------------------------------

-- Every tracker and group carries `specs`, an array of numeric spec IDs it
-- loads in, stamped at create with every spec of the creating character's
-- class. The gate fails closed: an empty list loads nowhere, which the Aura
-- List shows as Not Loaded and the spec fly-out fixes. A tracker also
-- carries `homeSpec`, the spec the creating character was in: a kind with no
-- spell is named and crested after it on a character its list does not
-- cover (NamingSpec).

local specNameCache = {}

-- The three readers below sit on addon.Specs (core/specs.lua), the one class
-- and spec catalog, so the gate, the fly-out and the Rules page agree.

--- This character's current spec ID, nil before the talent data loads.
function SAU.CurrentSpecID()
    local Specs = addon.Specs
    if not (Specs and Specs.CurrentSpecID) then return nil end
    local ok, specID = pcall(Specs.CurrentSpecID)
    if ok and type(specID) == "number" and specID > 0 then return specID end
    return nil
end

--- The class token a spec belongs to ("PRIEST" for 258), or nil.
function SAU.ClassTokenForSpec(specID)
    local Specs = addon.Specs
    if not (Specs and Specs.ClassTokenForSpec) then return nil end
    local ok, token = pcall(Specs.ClassTokenForSpec, specID)
    return (ok and type(token) == "string") and token or nil
end

--- Whether talent trees stand in for specs on this client (Forever: one
-- specialization per class, three trees). See core/specs.lua, "Talent trees".
function SAU.HasTreeAxis()
    local Specs = addon.Specs
    if not (Specs and Specs.HasTreeAxis) then return false end
    local ok, on = pcall(Specs.HasTreeAxis)
    return ok and on == true
end

--- Spec IDs for a class token ("PRIEST"), in Blizzard's own order. On the
-- tree axis, the class's talent trees, when they resolve.
function SAU.SpecIDsForClassToken(token)
    local Specs = addon.Specs
    if SAU.HasTreeAxis() and Specs.TreeIDsForClass then
        local ok, trees = pcall(Specs.TreeIDsForClass, token)
        if ok and type(trees) == "table" and #trees > 0 then return trees end
    end
    if not (Specs and Specs.SpecIDsForClass) then return {} end
    local ok, ids = pcall(Specs.SpecIDsForClass, token)
    return (ok and type(ids) == "table") and ids or {}
end

--- The id a new record names as its home and NamingSpec prefers: the
-- winning talent tree on the tree axis, the current spec elsewhere.
function SAU.CurrentLoadID()
    local Specs = addon.Specs
    if SAU.HasTreeAxis() and Specs.CurrentTreeID then
        local ok, id = pcall(Specs.CurrentTreeID)
        if ok and type(id) == "number" then return id end
    end
    return SAU.CurrentSpecID()
end

-- The trees the player counts as now, or nil off the tree axis.
local function CurrentTreeSet()
    local Specs = addon.Specs
    if not (Specs and Specs.CurrentTrees) or not SAU.HasTreeAxis() then return nil end
    local ok, set = pcall(Specs.CurrentTrees)
    return (ok and type(set) == "table") and set or nil
end

--- Every spec of the player's own class, stamped onto records at create.
function SAU.DefaultSpecsForPlayer()
    local token = addon.GetClassTokenForUnit and addon.GetClassTokenForUnit("player") or nil
    local ids = SAU.SpecIDsForClassToken(token)
    if #ids > 0 then return ids end
    -- Class data missing this early is not a reason to write an empty list: an
    -- aura stamped with nothing would load nowhere and read as broken.
    local out = {}
    local Profiles = addon.Profiles
    if Profiles and Profiles.GetSpecOptions then
        local ok, options = pcall(Profiles.GetSpecOptions, Profiles)
        if ok and type(options) == "table" then
            for _, opt in ipairs(options) do
                if type(opt.specID) == "number" then table.insert(out, opt.specID) end
            end
        end
    end
    return out
end

--- Spec name for any class's spec ID. The list rows describe other characters'
-- trackers too, so this cannot go through the current-class list.
function SAU.SpecName(specID)
    if type(specID) ~= "number" then return "?" end
    if specNameCache[specID] then return specNameCache[specID] end
    if specID < 0 then
        -- A talent tree. Not cached while unresolved: another class's tree
        -- may read once a character of that class has logged in.
        local Specs = addon.Specs
        local tree = Specs and Specs.TreeInfo and Specs.TreeInfo(specID)
        if tree and tree.name then
            specNameCache[specID] = tree.name
            return tree.name
        end
        local classID = Specs and Specs.ClassIDForTree and Specs.ClassIDForTree(specID)
        local className = classID and GetClassInfo and GetClassInfo(classID)
        return tostring(className or "Class") .. " tree " .. tostring((-specID) % 100)
    end
    local getter = _G.GetSpecializationInfoByID
    if type(getter) == "function" then
        local ok, _, name = pcall(getter, specID)
        if ok and type(name) == "string" and name ~= "" then
            specNameCache[specID] = name
            return name
        end
    end
    return "Spec " .. tostring(specID)
end

--- Spec names for a stored list, joined for prose: "Shadow",
-- "Discipline & Holy", "Discipline, Holy & Shadow". nil when unrestricted, so
-- callers can skip the clause entirely.
function SAU.DescribeSpecs(specs)
    if type(specs) ~= "table" or #specs == 0 then return nil end
    local names = {}
    for _, id in ipairs(specs) do
        table.insert(names, SAU.SpecName(id))
    end
    if #names == 1 then return names[1] end
    local last = table.remove(names)
    return table.concat(names, ", ") .. " & " .. last
end

--- Whether `record` (a tracker or a group) may load in the current spec. Fails
-- closed: an empty list loads nowhere, and an unresolved spec during early login
-- blocks everything until the PLAYER_ENTERING_WORLD and spec-change passes
-- re-run activation. On the tree axis a listed tree loads while the player
-- counts as it, and a bare class spec (a record no character of that class
-- has migrated yet) loads on any build.
function SAU.SpecAllows(record)
    local specs = record and record.specs
    if type(specs) ~= "table" or #specs == 0 then return false end
    local current = SAU.CurrentSpecID()
    local trees = CurrentTreeSet()
    if not current and not trees then return false end
    for _, id in ipairs(specs) do
        if id == current then return true end
        if trees and trees[id] then return true end
    end
    return false
end

--- The spec a kind with no spell is named and crested after: the player's
-- own while the list carries it, else the one the tracker was created in
-- while the list carries it, else the first listed. So a Shaman's tracker
-- created in Elemental reads "Maelstrom" under the Shaman crest on a Priest,
-- which cannot load it, and "Mana" on the same Shaman in Restoration.
function SAU.NamingSpec(specs, homeSpec)
    if type(specs) ~= "table" or #specs == 0 then return nil end
    local listed = {}
    for _, id in ipairs(specs) do listed[id] = true end
    local current = SAU.CurrentLoadID()
    if current and listed[current] then return current end
    local spec = SAU.CurrentSpecID()
    if spec and listed[spec] then return spec end
    if homeSpec and listed[homeSpec] then return homeSpec end
    return specs[1]
end

--- Whether a spec list carries any spec of a class ("PRIEST").
function SAU.SpecsListClass(specs, token)
    for _, id in ipairs(type(specs) == "table" and specs or {}) do
        if SAU.ClassTokenForSpec(id) == token then return true end
    end
    return false
end

local function CharacterKnowsSpell(id)
    if IsPlayerSpell and IsPlayerSpell(id) then return true end
    local book = C_SpellBook
    if book and book.IsSpellKnownOrInSpellBook and Enum and Enum.SpellBookSpellBank then
        local ok, known = pcall(book.IsSpellKnownOrInSpellBook, id, Enum.SpellBookSpellBank.Player, true)
        if ok and known == true then return true end
    end
    return false
end

--- The strict test: known or in the spellbook, overrides included. The Spell
-- Cooldown kind gates its art on this one; PlayerHasSpell below also passes
-- a talent the Cooldown Manager lists but this character has not taken,
-- which has no cooldown to show.
SAU.CharacterKnowsSpell = CharacterKnowsSpell

-- Every active, castable spell item in the player's spellbook, in book
-- order, to fn(item). The General line only when `withGeneral`. Throws where
-- the spellbook is absent or mid-load.
local function ForEachBookSpell(withGeneral, fn)
    local book = C_SpellBook
    local general = Enum.SpellBookSkillLineIndex and Enum.SpellBookSkillLineIndex.General or 1
    local bank = Enum.SpellBookSpellBank and Enum.SpellBookSpellBank.Player or 0
    local spell = Enum.SpellBookItemType and Enum.SpellBookItemType.Spell or 1
    for line = 1, book.GetNumSpellBookSkillLines() do
        local info = (withGeneral or line ~= general) and book.GetSpellBookSkillLineInfo(line) or nil
        if info and not info.isGuild and not info.shouldHide and info.offSpecID == nil then
            local first = (info.itemIndexOffset or 0) + 1
            for slot = first, first + (info.numSpellBookItems or 0) - 1 do
                local item = book.GetSpellBookItemInfo(slot, bank)
                if item and item.itemType == spell and not item.isPassive and not item.isOffSpec
                    and type(item.actionID) == "number" then
                    fn(item)
                end
            end
        end
    end
end

--- Every active, castable spell in the class's skill lines, appended to
-- `out` by its base id (a read on a spell resolves the override). A later
-- entry under a name takes the earlier one's place, so the highest rank
-- stands for the spell. Throws where the spellbook is absent or mid-load;
-- a caller runs it under pcall and keeps what it had. The All Cooldowns
-- group (bonus.lua) and the Reactive Ability picker both list from this.
function SAU.WalkSpellbook(out)
    local slotOf = {}
    ForEachBookSpell(false, function(item)
        local name = item.name
        local at = type(name) == "string" and slotOf[name] or nil
        if at then
            out[at] = item.actionID
        else
            out[#out + 1] = item.actionID
            if type(name) == "string" then slotOf[name] = #out end
        end
    end)
end

-- Spell name -> the id the spellbook lists last under it, General included.
-- nil until first asked for, and again after SPELLS_CHANGED, which fires when
-- a trainer teaches a rank.
local rankByName = nil

addon.Events.On("ScootAurasRanks", "SPELLS_CHANGED", function() rankByName = nil end)

local function RankMap()
    if rankByName then return rankByName end
    local map = {}
    local ok = pcall(ForEachBookSpell, true, function(item)
        if type(item.name) == "string" then map[item.name] = item.actionID end
    end)
    -- A book read mid-load is not cached: the next ask tries again.
    if ok then rankByName = map end
    return map
end

--- The rank of a spell this character casts now. A client with spell ranks
-- teaches each rank under its own id, and the action bar moves to the new
-- one; a tracker stores the id it was picked with, so every read goes
-- through here. The spellbook's last entry under the spell's name is the
-- rank, the rule WalkSpellbook keeps. Returns `spellId` itself when no other
-- known id carries its name, which is every spell on a client with no ranks.
-- The store is account-wide, so the answer is per character and never
-- written back.
function SAU.CurrentRank(spellId)
    if type(spellId) ~= "number" or not (C_Spell and C_Spell.GetSpellName) then return spellId end
    local ok, name = pcall(C_Spell.GetSpellName, spellId)
    if not ok or type(name) ~= "string" or issecretvalue(name) or name == "" then return spellId end
    local id = RankMap()[name]
    if type(id) == "number" and id ~= spellId and CharacterKnowsSpell(id) then return id end
    return spellId
end

--- Whether this character has a spell: known, in its spellbook, or listed by
-- its Cooldown Manager, which carries the current spec's talents taken or not.
-- These are the sources the spell picker offers. The game has no call naming
-- the class that owns a spell this character lacks, so nothing here guesses.
function SAU.PlayerHasSpell(spellId)
    if type(spellId) ~= "number" then return false end
    if CharacterKnowsSpell(spellId) then return true end
    local AuraIds = addon.AuraIds
    if not AuraIds then return false end
    -- The memoised expansion always holds the spell itself, so it cannot say
    -- whether a CDM entry matched. An empty set only gains ids from a match.
    for id in pairs(AuraIds.GetExpansion(spellId) or {}) do
        if id ~= spellId and CharacterKnowsSpell(id) then return true end
    end
    local matched = {}
    pcall(AuraIds.ExpandFromCDM, matched, spellId)
    return next(matched) ~= nil
end

--- Whether a group loads right now: the manual toggle and the spec list. The
-- list, the group layout, the Edit Mode mirror, and the member gate below all
-- ask this one function. `enabled` is absent on a group that was never
-- switched off, so only an explicit false blocks.
function SAU.IsGroupActive(gid, group)
    group = group or SAU.GetGroup(gid)
    if not group then return false end
    if group.enabled == false then return false end
    return SAU.SpecAllows(group)
end

--- The single "should this tracker render" test: the manual toggle, the
-- tracker's own spec gate, and its group's. Every engine and layout site reads
-- this; tracker.enabled alone stays the Aura List's ON/OFF pill.
function SAU.IsTrackerActive(trackerId, tracker)
    tracker = tracker or SAU.GetTracker(trackerId)
    if not tracker then return false end
    if tracker.enabled == false then return false end
    if not SAU.SpecAllows(tracker) then return false end
    if tracker.groupId then
        local group = SAU.GetGroup(tracker.groupId)
        if group and not SAU.IsGroupActive(tracker.groupId, group) then return false end
    end
    return true
end

--- Whether this tracker is set to show only while the player is in combat.
-- Only a tracker saved before the option existed carries no value: a
-- missing-buff reminder has always been gated by default, and a buff or debuff
-- tracker has always shown whenever its aura was up, which an upgrade must not
-- change under its owner.
function SAU.OnlyInCombat(tracker)
    if not tracker then return false end
    if tracker.onlyInCombat ~= nil then return tracker.onlyInCombat ~= false end
    return tracker.kind == "missingbuff"
end

--- The combat gate: whether an "Only in Combat" tracker may show right now.
-- Edit Mode forces it open, because the preview and the draggable frame live
-- under the frame the gate hides.
--
-- Never fold this into IsTrackerActive. That one drives claim and release, and
-- a release is a teardown whose rebuild waits behind CanDoStructuralWork until
-- the fight ends. This decides visibility only.
function SAU.CombatGateOpen(tracker)
    if not SAU.OnlyInCombat(tracker) then return true end
    if InCombatLockdown() then return true end
    return (SAU._isEditModeActive and SAU._isEditModeActive()) or false
end

-- Numbers only, deduped, sorted. Returns nil for an empty list so "loads
-- nowhere" has one representation rather than two.
local function NormalizeSpecs(ids)
    if type(ids) ~= "table" then return nil end
    local seen, out = {}, {}
    for _, id in ipairs(ids) do
        local n = tonumber(id)
        if n and not seen[n] then
            seen[n] = true
            table.insert(out, n)
        end
    end
    if #out == 0 then return nil end
    table.sort(out)
    return out
end
-- The import path writes spec lists it did not build; same shape as stored.
SAU._NormalizeSpecs = NormalizeSpecs

local function ToggledSpecs(specs, specID)
    local out, found = {}, false
    for _, id in ipairs(specs or {}) do
        if id == specID then found = true else table.insert(out, id) end
    end
    if not found then table.insert(out, specID) end
    return out
end

-- Every id in either list. The group-to-member write adds and never takes
-- away, so a member narrowed to one spec of its group keeps that narrowing.
local function UnionSpecs(a, b)
    local out = {}
    for _, id in ipairs(a or {}) do table.insert(out, id) end
    for _, id in ipairs(b or {}) do table.insert(out, id) end
    return NormalizeSpecs(out)
end

--- Finishes migration V8. Records moved out of the per-profile stores carry
-- `_pendingSpecClass` instead of a spec list, because turning a class token into
-- spec IDs needs class data the migration cannot count on at ADDON_LOADED.
-- `true` means the record had no known owner, so it goes to whoever loads first,
-- the rule the old adoption pass used. Writes nothing when nothing is pending.
function SAU.ResolvePendingSpecStamps()
    local store = SAU.GetStore()
    if not store then return 0 end
    local resolved = 0
    local mine
    for _, record in pairs(store.trackers or {}) do
        if type(record) == "table" and record._pendingSpecClass ~= nil then
            local ids
            if record._pendingSpecClass == true then
                mine = mine or SAU.DefaultSpecsForPlayer()
                ids = mine
            else
                ids = SAU.SpecIDsForClassToken(record._pendingSpecClass)
            end
            if #ids > 0 then
                record.specs = NormalizeSpecs(ids)
                record._pendingSpecClass = nil
                resolved = resolved + 1
            end
        end
    end
    for _, record in pairs(store.groups or {}) do
        if type(record) == "table" and record._pendingSpecClass ~= nil then
            local ids
            if record._pendingSpecClass == true then
                mine = mine or SAU.DefaultSpecsForPlayer()
                ids = mine
            else
                ids = SAU.SpecIDsForClassToken(record._pendingSpecClass)
            end
            if #ids > 0 then
                record.specs = NormalizeSpecs(ids)
                record._pendingSpecClass = nil
                resolved = resolved + 1
            end
        end
    end
    if resolved > 0 and SAU.Engine and SAU.Engine.Record then
        SAU.Engine.Record("specstamp", tostring(resolved))
    end
    return resolved
end

--- Moves records from a class's one specialization to its talent trees, on
-- the tree axis only. A class spec id becomes every tree of that class, so
-- the record keeps loading on any build until the fly-out narrows it. A
-- class whose trees this character cannot read keeps its spec id, which
-- SpecAllows treats as any build, until a character of that class logs in.
-- Idempotent, so it runs at every world pass and talent change with no
-- schema version. Returns the number of records rewritten.
function SAU.ResolveTreeStamps()
    if not SAU.HasTreeAxis() then return 0 end
    local Specs = addon.Specs
    local store = SAU.GetStore()
    if not store then return 0 end
    local _, byId = Specs.Buckets()
    local treesForSpec = {}
    local function TreesFor(id)
        if treesForSpec[id] == nil then
            local entry = byId and byId[id]
            local trees = entry and Specs.TreesForClass(entry.classID) or {}
            local ids = {}
            for _, tree in ipairs(trees) do ids[#ids + 1] = tree.id end
            treesForSpec[id] = ids
        end
        return treesForSpec[id]
    end
    local rewritten = 0
    local function Visit(record)
        if type(record) ~= "table" or type(record.specs) ~= "table" then return end
        local out, changed = {}, false
        for _, id in ipairs(record.specs) do
            local trees = type(id) == "number" and id > 0 and TreesFor(id) or nil
            if trees and #trees > 0 then
                for _, tree in ipairs(trees) do out[#out + 1] = tree end
                changed = true
            else
                out[#out + 1] = id
            end
        end
        if changed then
            record.specs = NormalizeSpecs(out)
            if type(record.homeSpec) == "number" and record.homeSpec > 0 then
                local trees = TreesFor(record.homeSpec)
                if #trees > 0 then record.homeSpec = trees[1] end
            end
            rewritten = rewritten + 1
        end
    end
    for _, record in pairs(store.trackers or {}) do Visit(record) end
    for _, record in pairs(store.groups or {}) do Visit(record) end
    if rewritten > 0 and SAU.Engine and SAU.Engine.Record then
        SAU.Engine.Record("treestamp", tostring(rewritten))
    end
    return rewritten
end

--------------------------------------------------------------------------------
-- Content validation
--------------------------------------------------------------------------------

-- buff/debuff: the aura's duration (the drain, the swipe, the timer text).
-- buffstacks/debuffstacks: the aura's application count (stacks.lua).
-- missingbuff: the visual shows while the player LACKS the buff (missing.lua).
-- classpower: the player's display power as a bar or a number (classpower.lua).
-- classresource: the player's point resource as pips (classresource.lua).
-- cooldown: one spell's cooldown as an icon or a bar (cooldown.lua).
-- reactive: one spell's usability as an icon, for an ability with no aura
-- that the game unlocks on a trigger (cooldown.lua draws it).
-- weaponbuff: the reminder while a wielded weapon carries no temporary
-- enchant, a poison or a stone (weaponbuff.lua reads it, missing.lua draws it).
-- itemstacks: how many of one item the bags hold, as a count on the item's
-- icon (itemstacks.lua).
SAU.VALID_KINDS = {
    buff = true, debuff = true, buffstacks = true, debuffstacks = true,
    missingbuff = true, classpower = true, classresource = true, cooldown = true,
    reactive = true, weaponbuff = true, itemstacks = true,
}

-- Shapes per kind. Buff/debuff trackers display the aura; a missing-buff
-- tracker is a reminder, so it offers icon, text, or both and no bar/shape.
-- A Class Power tracker is the bar, or the number alone (the same "text"
-- token the reminder uses). A Class Resource tracker is the segmented bar,
-- or one shape per point (the "icons" token). A stacks tracker is the icon
-- with the count on it, the segmented bar, one shape per stack, or the count
-- alone (the Floating Number, on the "text" token). A Spell Cooldown tracker
-- is the icon with the swipe, or the bar with the fill. A Reactive Ability
-- tracker is the icon: no API reports how long the ability stays usable, so
-- there is nothing for a bar to fill. A Weapon Buff tracker is the same
-- reminder a missing-buff tracker is, so it offers the same three.
SAU.VALID_SHAPES_BY_KIND = {
    buff        = { icon = true, bar = true, vbar = true, shape = true },
    debuff      = { icon = true, bar = true, vbar = true, shape = true },
    buffstacks  = { icon = true, bar = true, icons = true, text = true },
    debuffstacks = { icon = true, bar = true, icons = true, text = true },
    missingbuff = { icon = true, text = true, icontext = true },
    classpower  = { bar = true, text = true },
    classresource = { bar = true, icons = true },
    cooldown    = { icon = true, bar = true, vbar = true },
    reactive    = { icon = true },
    weaponbuff  = { icon = true, text = true, icontext = true },
    -- The item's icon carrying the count.
    itemstacks  = { icon = true },
}
-- Union, for callers that only need "is this a shape at all".
SAU.VALID_SHAPES = { icon = true, bar = true, vbar = true, shape = true, text = true, icontext = true, icons = true }

-- The two bar tokens share every bar setting and tab; "vbar" stands the bar
-- on its icon (layout.lua). The segmented bars of the stacks and Class
-- Resource kinds and the Class Power bar are "bar" only.
function SAU.IsBarShape(shape)
    return shape == "bar" or shape == "vbar"
end

-- Which side of the bar the icon sits on, from one stored key for both
-- orientations: RIGHT and TOP are the far side, anything else the near side,
-- so a value written on the other orientation still reads as a listed option.
function SAU.BarIconSide(db, vertical)
    local side = db and db.barIconSide
    local far = (side == "RIGHT" or side == "TOP")
    if vertical then
        return far and "TOP" or "BOTTOM"
    end
    return far and "RIGHT" or "LEFT"
end

-- The inside name on a vertical bar reads along the bar, turned a quarter
-- turn clockwise, so its left end is the bar's top: the inner anchor picks
-- the end the string starts from. Returns the justification and the
-- normalized token (TOP, CENTER or BOTTOM; a 9-way token written on a
-- horizontal bar reads by its vertical half).
function SAU.VerticalNameAnchor(token)
    token = type(token) == "string" and token or "CENTER"
    if token:find("TOP", 1, true) then return "LEFT", "TOP" end
    if token:find("BOTTOM", 1, true) then return "RIGHT", "BOTTOM" end
    return "CENTER", "CENTER"
end

-- The friendly-debuff wall: debuff information on friendly units is not
-- acquirable, so Debuff offers hostile-capable units only. Missing-buff
-- trackers offer the player and "group", which is the whole party or raid
-- rather than one token (missing.lua resolves it). Class Power is the
-- player's own resource, so it offers one unit and the editor skips the row,
-- and so are a spell's cooldown and its usability. A Weapon Buff tracker's
-- "unit" is the hand it watches: "weapons" is either hand, and the other two
-- name one (weaponbuff.lua maps them to inventory slots).
SAU.VALID_UNITS = {
    buff        = { player = true, target = true, focus = true },
    debuff      = { target = true, focus = true },
    buffstacks  = { player = true, target = true, focus = true },
    debuffstacks = { target = true, focus = true },
    missingbuff = { player = true, group = true },
    classpower  = { player = true },
    classresource = { player = true },
    cooldown    = { player = true },
    reactive    = { player = true },
    weaponbuff  = { weapons = true, mainhand = true, offhand = true },
    itemstacks  = { player = true },
}

-- Per-kind traits the engine and the editor branch on, so no site outside
-- this table string-matches a kind for them. `spell`: the record carries a
-- spellId and the editor validates one. `container`: the engine builds an
-- AuraContainer for it; a kind without one is Scoot-owned art fed by plain
-- setters and never waits on the structural gate. `gated`: a new tracker
-- starts with Only in Combat on. `polarity`: the aura slot's filter, HELPFUL
-- or HARMFUL. `measure`: what the display is about, the aura's duration or
-- its application count; nil for the kinds that are not about one aura's
-- state (the reminder, the two resource kinds, the cooldown). `showWhen`:
-- the record carries the "Show it..." rule (cooldown.lua). A kind with a
-- spell and no container is Scoot-owned art fed by duration objects.
-- `cooldownArt`: cooldown.lua draws the kind, the icon with the swipe.
-- `usable`: the kind's gate also reads whether the spell can be cast now.
-- `reminder`: missing.lua draws the kind, the icon and text that show while
-- something is absent. The missing-buff kind gates it by an engine-sized
-- container; the Weapon Buff kind by a plain read, with no container at all.
-- `item`: the record carries an itemId in place of a spellId, and the editor
-- picks it from the bags (itemstacks.lua draws the kind). Its `showWhen` is
-- the rule for a count of 0.
local KIND_TRAITS = {
    buff        = { spell = true,  container = true,  gated = true,  polarity = "HELPFUL", measure = "duration" },
    debuff      = { spell = true,  container = true,  gated = true,  polarity = "HARMFUL", measure = "duration" },
    buffstacks  = { spell = true,  container = true,  gated = true,  polarity = "HELPFUL", measure = "stacks" },
    debuffstacks = { spell = true, container = true,  gated = true,  polarity = "HARMFUL", measure = "stacks" },
    missingbuff = { spell = true,  container = true,  gated = true,  polarity = "HELPFUL", reminder = true },
    classpower  = { spell = false, container = false, gated = false },
    classresource = { spell = false, container = false, gated = false },
    cooldown    = { spell = true,  container = false, gated = false, showWhen = true, cooldownArt = true },
    reactive    = { spell = true,  container = false, gated = false, showWhen = true, cooldownArt = true,
                    usable = true },
    weaponbuff  = { spell = false, container = false, gated = false, reminder = true },
    itemstacks  = { spell = false, container = false, gated = false, showWhen = true, item = true },
}

-- Auto names for the kinds with no spell to name them after: a string, or a
-- function of the tracker's spec list and home spec. A Class Power tracker
-- is named after the resource its naming spec runs on (classpower.lua), and
-- stores no name, so the name follows a spec change or a widened spec list.
local KIND_AUTO_NAMES = {
    classpower = function(specs, homeSpec)
        local CP = SAU.ClassPower
        return CP and CP.NameForSpecs(specs, homeSpec) or "Class Power"
    end,
    classresource = function(specs, homeSpec)
        local CR = SAU.ClassResource
        return CR and CR.NameForSpecs(specs, homeSpec) or "Class Resource"
    end,
    weaponbuff = "Weapon Buff",
    -- The name of a record with no item; DisplayName names the rest live.
    itemstacks = "Item Stacks",
}
-- What those kinds stored before they were named live; dropped at load.
local LEGACY_AUTO_NAMES = { classpower = "Class Power", classresource = "Class Resource" }

function SAU.KindNeedsSpell(kind)
    local traits = KIND_TRAITS[kind]
    return traits == nil or traits.spell ~= false
end

--- The kinds whose record carries an itemId (itemstacks.lua).
function SAU.KindNeedsItem(kind)
    local traits = KIND_TRAITS[kind]
    return traits ~= nil and traits.item == true
end

function SAU.KindOwnsContainer(kind)
    local traits = KIND_TRAITS[kind]
    return traits == nil or traits.container ~= false
end

function SAU.KindStartsGated(kind)
    local traits = KIND_TRAITS[kind]
    return traits == nil or traits.gated ~= false
end

--- The kinds whose record carries the "Show it..." rule (cooldown.lua).
function SAU.KindHasShowWhen(kind)
    local traits = KIND_TRAITS[kind]
    return traits ~= nil and traits.showWhen == true
end

--- The kinds cooldown.lua draws: a spell's icon with its cooldown swipe.
function SAU.KindUsesCooldownArt(kind)
    local traits = KIND_TRAITS[kind]
    return traits ~= nil and traits.cooldownArt == true
end

--- The kinds whose gate reads whether the spell can be cast right now.
function SAU.KindWatchesUsable(kind)
    local traits = KIND_TRAITS[kind]
    return traits ~= nil and traits.usable == true
end

--- The kinds missing.lua draws: the reminder that shows while something is
-- absent. A site that needs the aura behind a missing-buff reminder (its
-- container, its include set, the group scan) tests the kind by name.
function SAU.KindIsReminder(kind)
    local traits = KIND_TRAITS[kind]
    return traits ~= nil and traits.reminder == true
end

--- "HELPFUL" or "HARMFUL" for a kind that watches one aura slot, nil for
-- the kinds that own no slot.
function SAU.KindPolarity(kind)
    local traits = KIND_TRAITS[kind]
    return traits and traits.polarity or nil
end

--- "duration" or "stacks" for the kinds that display one aura's state, nil
-- for the reminder and the resource kinds.
function SAU.KindMeasure(kind)
    local traits = KIND_TRAITS[kind]
    return traits and traits.measure or nil
end

--- The kinds whose display is the application count (stacks.lua).
function SAU.KindTracksStacks(kind)
    return SAU.KindMeasure(kind) == "stacks"
end

--- The one unit a kind offers, or nil when it offers a choice. The editor
-- skips the "On..." row for such a kind and seeds this unit instead.
function SAU.SoleUnitForKind(kind)
    local units = SAU.VALID_UNITS[kind]
    if not units then return nil end
    local only, count = nil, 0
    for unit in pairs(units) do
        only = unit
        count = count + 1
    end
    return (count == 1) and only or nil
end

--- The one shape a kind offers, or nil when it offers a choice. The editor
-- seeds it on the kind pick, as it seeds a sole unit.
function SAU.SoleShapeForKind(kind)
    local shapes = SAU.VALID_SHAPES_BY_KIND[kind]
    if not shapes then return nil end
    local only, count = nil, 0
    for shape in pairs(shapes) do
        only = shape
        count = count + 1
    end
    return (count == 1) and only or nil
end

-- Kinds whose fallback unit is neither the player nor the target.
local DEFAULT_UNIT_BY_KIND = { weaponbuff = "weapons" }

--- The unit a kind falls back to when the chosen one is invalid for it: the
-- target for a harmful aura, since the player cannot carry one that is
-- trackable, either hand for a Weapon Buff, the player otherwise.
function SAU.DefaultUnitForKind(kind)
    if DEFAULT_UNIT_BY_KIND[kind] then return DEFAULT_UNIT_BY_KIND[kind] end
    return (SAU.KindPolarity(kind) == "HARMFUL") and "target" or "player"
end

-- Kinds whose fallback shape is not "icon" and not the table's first entry.
local DEFAULT_SHAPE_BY_KIND = { classpower = "bar", classresource = "bar" }

--- The shape a kind falls back to when the chosen one is invalid for it:
-- "icon" wherever a kind offers it, else the kind's first shape.
function SAU.DefaultShapeForKind(kind)
    if DEFAULT_SHAPE_BY_KIND[kind] then return DEFAULT_SHAPE_BY_KIND[kind] end
    local shapes = SAU.VALID_SHAPES_BY_KIND[kind]
    if shapes and not shapes.icon then
        return (next(shapes))
    end
    return "icon"
end

function SAU.ValidateContent(spellId, kind, unit, shape, itemId)
    if not SAU.VALID_KINDS[kind] then
        return nil, "kind must be buff, debuff, buffstacks, debuffstacks, missingbuff, classpower, classresource, cooldown, reactive, weaponbuff, or itemstacks"
    end
    if SAU.KindNeedsSpell(kind) and (type(spellId) ~= "number" or spellId <= 0) then
        return nil, "invalid spell ID"
    end
    if SAU.KindNeedsItem(kind) and (type(itemId) ~= "number" or itemId <= 0) then
        return nil, "invalid item ID"
    end
    local units = SAU.VALID_UNITS[kind]
    if not units[unit] then return nil, kind .. " cannot target unit '" .. tostring(unit) .. "'" end
    local shapes = SAU.VALID_SHAPES_BY_KIND[kind]
    if not shapes or not shapes[shape] then
        return nil, kind .. " cannot use shape '" .. tostring(shape) .. "'"
    end
    return true
end

-- The "When it's missing, show..." options a shape offers. The field is
-- content (tracker.missingVisual); nil means Nothing, so trackers saved before
-- the field existed need no migration. The visuals are reveal-shaped: Scoot
-- art beneath the engine button (underlay.lua), never a presence read. Icon
-- and shape share tokens, so a flip between them carries the choice; a bar
-- token strands on any other shape and coerces to nil like a stranded unit.
SAU.VALID_MISSING_VISUALS_BY_SHAPE = {
    icon  = { desat = true, blink = true, blinkdesat = true },
    bar   = { emptybar = true, blinkemptybar = true, blinkicon = true, blinkdesaticon = true },
    shape = { desat = true, blink = true, blinkdesat = true },
}
-- The vertical bar carries the bar tokens, so a flip between the two bars
-- keeps the choice.
SAU.VALID_MISSING_VISUALS_BY_SHAPE.vbar = SAU.VALID_MISSING_VISUALS_BY_SHAPE.bar

-- "When stacks are 0, show..." on the stacks kinds: Nothing, or one option
-- per shape, which is the default: the empty frame of a segmented bar or a
-- shape row is the 0 reading, the way a Class Resource shows 0 points.
-- Stored explicitly, "none" included, since nil on these kinds reads as the
-- shape's default rather than as Nothing.
local STACK_MISSING_VISUALS_BY_SHAPE = {
    icon  = { desat = true },
    bar   = { emptybar = true },
    icons = { desatpips = true },
    text  = { zero = true },
}
local STACK_MISSING_VISUAL_DEFAULTS = { icon = "desat", bar = "emptybar", icons = "desatpips", text = "zero" }

-- Token traits, so no caller string-matches tokens. art "self" reuses the
-- shape's own art; "emptybar" shows the bar frame with no fill; "baricon"
-- centers an icon on the bar rect; "pips" shows the shape row's backdrops
-- with no stack revealed (stacks.lua); "zero" writes a gray 0 where the
-- Floating Number stands. `opacity` marks the tokens that carry
-- the Opacity sub-option: the editor puts a gear in the selector field for
-- exactly those, and underlay.lua reads missingVisualOpacity for exactly those.
local MISSING_VISUAL_TRAITS = {
    desat          = { desat = true,  blink = false, art = "self", opacity = true },
    blink          = { desat = false, blink = true,  art = "self" },
    blinkdesat     = { desat = true,  blink = true,  art = "self" },
    emptybar       = { desat = false, blink = false, art = "emptybar" },
    blinkemptybar  = { desat = false, blink = true,  art = "emptybar" },
    blinkicon      = { desat = false, blink = true,  art = "baricon" },
    blinkdesaticon = { desat = true,  blink = true,  art = "baricon" },
    desatpips      = { desat = true,  blink = false, art = "pips" },
    zero           = { desat = true,  blink = false, art = "zero" },
}

--- The one scope switch for missing-state visuals: the kinds that display one
-- aura's state, by duration or by stacks. The Missing Buff kind shows only
-- while the aura is absent; a tracker with a visual shows its live art while
-- the aura is up and the reveal while it is not, so the two do not overlap.
function SAU.KindSupportsMissingVisual(kind)
    return SAU.KindMeasure(kind) ~= nil
end

--- The kinds whose icon carries the pandemic border: an aura the player can
-- refresh, shown by its duration. The engine computes the window; this only
-- says who asks for it.
function SAU.KindSupportsPandemic(kind)
    return SAU.KindMeasure(kind) == "duration"
end

--- The tokens a kind offers on a shape, as [token] = true, or nil when the
-- kind carries no missing-state visual on that shape.
function SAU.MissingVisualTokensFor(kind, shape)
    if not SAU.KindSupportsMissingVisual(kind) then return nil end
    if SAU.KindTracksStacks(kind) then
        return STACK_MISSING_VISUALS_BY_SHAPE[shape]
    end
    return SAU.VALID_MISSING_VISUALS_BY_SHAPE[shape]
end

--- The token a kind and shape start on, nil where Nothing is the default
-- (every duration kind).
function SAU.DefaultMissingVisualFor(kind, shape)
    if SAU.KindTracksStacks(kind) then
        return STACK_MISSING_VISUAL_DEFAULTS[shape]
    end
    return nil
end

--- The stored value for a chosen or carried-over token on a kind and shape:
-- the token when the pair offers it; otherwise nil on a duration kind (the
-- absence idiom for Nothing, so trackers saved before the field existed need
-- no migration), and on a stacks kind "none" when Nothing was chosen or the
-- shape's default when the token is nil or stranded. Every write path runs
-- its token through this.
function SAU.CoerceMissingVisual(kind, shape, token)
    local tokens = SAU.MissingVisualTokensFor(kind, shape)
    if not tokens then return nil end
    if tokens[token] then return token end
    if SAU.KindTracksStacks(kind) then
        if token == "none" then return "none" end
        return SAU.DefaultMissingVisualFor(kind, shape)
    end
    return nil
end

--- Resolves a tracker's missing-state visual to a token, or "none". nil, a
-- token the shape does not offer, and an unsupported kind all read as none
-- on a duration kind; on a stacks kind they read as the shape's default and
-- only a stored "none" reads as none.
function SAU.MissingVisualFor(tracker)
    if not tracker then return "none" end
    local token = SAU.CoerceMissingVisual(tracker.kind, tracker.shape, tracker.missingVisual)
    if not token or token == "none" then return "none" end
    return token
end

--- Trait record for a token, or nil for "none" and anything unknown.
function SAU.MissingVisualTraits(token)
    return token and MISSING_VISUAL_TRAITS[token] or nil
end

-- "Show it..." on the Spell Cooldown kind: always, only while the spell is
-- on cooldown, or only while it is ready. cooldown.lua applies it as the
-- root's alpha from the duration object's IsZero, so it holds in every
-- secrecy state. On the Reactive Ability kind: only while the spell is
-- usable and off cooldown, or always. Stored explicitly on both kinds, so
-- the editor row always carries a value; nil reads as the kind's fallback.
-- On the Item Stacks kind the same field answers a count of 0: the icon as
-- it is, the icon gray, or nothing ("held": shown only while one is held).
-- Every other kind stores nil.
local SHOW_WHEN_BY_KIND = {
    cooldown = { fallback = "always", always = true, oncooldown = true, ready = true },
    reactive = { fallback = "usable", usable = true, always = true },
    itemstacks = { fallback = "always", always = true, desat = true, held = true },
}

--- Whether a kind offers a "Show it..." token.
function SAU.KindOffersShowWhen(kind, token)
    local offered = SHOW_WHEN_BY_KIND[kind]
    return offered ~= nil and token ~= "fallback" and offered[token] == true
end

--- The stored value for a chosen or carried-over "Show it..." token: the
-- token when the kind carries the field and offers it, the kind's fallback
-- for anything else on that kind, nil on every other kind. Every write path
-- runs its token through this.
function SAU.CoerceShowWhen(kind, token)
    if not SAU.KindHasShowWhen(kind) then return nil end
    if SAU.KindOffersShowWhen(kind, token) then return token end
    local offered = SHOW_WHEN_BY_KIND[kind]
    return offered and offered.fallback or "always"
end

--- Resolves a tracker's "Show it..." rule: "always", "oncooldown", "ready"
-- or "usable".
function SAU.ShowWhenFor(tracker)
    local token = tracker and SAU.CoerceShowWhen(tracker.kind, tracker.showWhen)
    return token or "always"
end

--- What decides whether a grouped tracker is showing anything, from its
-- content alone, for the group's slots (slots.lua). "fixed": it always shows
-- something and always holds its slot. "aura": an aura kind with no
-- missing-state visual, showing while the aura is up. "bool": a kind whose
-- "Show it..." rule hides one state, showing by its ready or usable state.
-- "missing": the reminder, showing while the aura or the weapon buff is absent.
function SAU.SlotSource(tracker)
    if not tracker then return "fixed" end
    local kind = tracker.kind
    if SAU.KindIsReminder(kind) then return "missing" end
    -- The bag count is plain, so an item hidden at 0 gives its slot up at
    -- layout (ItemStacks.HoldsSlot) and needs no bar.
    if SAU.KindNeedsItem(kind) then return "fixed" end
    if SAU.KindHasShowWhen(kind) then
        return SAU.ShowWhenFor(tracker) == "always" and "fixed" or "bool"
    end
    if SAU.KindOwnsContainer(kind) and SAU.MissingVisualFor(tracker) == "none" then
        return "aura"
    end
    return "fixed"
end

-- Own-cast filtering: a debuff tracker watches the player's own aura on the
-- enemy; buffs accept any source (external buffs on the player are the point).
-- A missing-buff tracker matches the same HELPFUL slot; only its rendering
-- differs (the engine's presence hides the visual instead of showing it). The
-- stacks kinds take their duration sibling's filter.
function SAU.FilterForKind(kind)
    if SAU.KindPolarity(kind) == "HARMFUL" then return "HARMFUL|PLAYER" end
    return "HELPFUL"
end

--------------------------------------------------------------------------------
-- Max stacks (the stacks kinds)
--------------------------------------------------------------------------------

-- The engine's stack bar takes its maximum from the addon
-- (SetApplicationBar's required maxApplications option,
-- Blizzard_CustomAuraButton.lua), so the segment count is Scoot's to find.
-- The spell's static value is C_Spell.GetSpellMaxCumulativeAuraApplications,
-- the DB2 cumulative-aura field Blizzard's own soul-fragment bar reads for
-- its max. It is SecretWhenUnitAuraRestricted, so it is read where the
-- structural gate is open and never cached while it reads secret.
SAU.DEFAULT_MAX_STACKS = 5
SAU.MAX_STACK_PIPS = 20

-- [spellId] = { version = AuraIds epoch, value = n or false }
local maxStacksCache = {}

--- The largest plain cumulative-aura value over the spell's include set (the
-- CDM identity is often a base or talent spell that answers 0 while the
-- linked aura answers the real count), or nil when none reads at least 1.
-- Second return: true when some read came back secret, so the nil is a
-- "not now" rather than a "never".
function SAU.DetectMaxStacks(spellId)
    if type(spellId) ~= "number" then return nil, false end
    local AuraIds = addon.AuraIds
    local version = AuraIds and AuraIds.GetVersion and AuraIds.GetVersion() or 0
    local cached = maxStacksCache[spellId]
    if cached and cached.version == version then
        return cached.value or nil, false
    end
    local getter = C_Spell and C_Spell.GetSpellMaxCumulativeAuraApplications
    if not getter then return nil, false end
    local set = AuraIds and AuraIds.GetExpansion and AuraIds.GetExpansion(spellId) or { [spellId] = true }
    local best, sawSecret = nil, false
    for id in pairs(set) do
        local ok, n = pcall(getter, id)
        if ok and type(n) == "number" then
            if issecretvalue and issecretvalue(n) then
                sawSecret = true
            elseif n >= 1 and (not best or n > best) then
                best = math.floor(n)
            end
        end
    end
    if not sawSecret then
        maxStacksCache[spellId] = { version = version, value = best or false }
    end
    return best, sawSecret
end

--- The segment count a stacks tracker renders with, and where it came from:
-- "set by hand" (tracker.maxStacks), "detected" (the spell), or "default".
-- Clamped to 1..MAX_STACK_PIPS; a count past the max still fills the bar.
function SAU.ResolveMaxStacks(tracker)
    local function clamp(n)
        n = math.floor(n)
        if n < 1 then n = 1 elseif n > SAU.MAX_STACK_PIPS then n = SAU.MAX_STACK_PIPS end
        return n
    end
    local override = tracker and tonumber(tracker.maxStacks)
    if override and override >= 1 then return clamp(override), "set by hand" end
    local detected = SAU.DetectMaxStacks(tracker and tracker.spellId)
    if detected then return clamp(detected), "detected" end
    return SAU.DEFAULT_MAX_STACKS, "default"
end

--- The unit an AuraContainer binds to for a tracker. "group" is not a unit
-- token: a group missing-buff tracker keeps the player container as its own
-- presence gate and reads the rest of the group in plain Lua (missing.lua), so
-- flipping Myself and My Group needs no rebuild.
function SAU.EngineUnitFor(tracker)
    local unit = tracker and tracker.unit
    if unit == "group" then return "player" end
    return unit
end

--------------------------------------------------------------------------------
-- Settings factory
--------------------------------------------------------------------------------

--- The icon swipe line's starting color, a light yellow matched to the default
-- cooldown edge. ApplyIconSwipe and the editor fall back to it.
SAU.SWIPE_LINE_COLOR_DEFAULT = { 0.973, 0.839, 0.604, 1 }

--- The icon swipe's gray-half darkness, 0 (none) to 100 (black), when unset.
-- SAU.SwipeDarkness falls back to it.
SAU.SWIPE_DARKNESS_DEFAULT = 50

--- Fresh settings table for one tracker component. Shape/kind/unit/enabled are
-- content, not settings; everything here is styling.
function SAU.DefaultSettings()
    return {
        scale           = { type = "addon", default = 100 },
        iconMode        = { type = "addon", default = "default" },
        iconSize        = { type = "addon", default = 32 },
        iconShape       = { type = "addon", default = 0 },
        textFont        = { type = "addon", default = "ROBOTO_SEMICOND_BLACK" },
        textStyle       = { type = "addon", default = "OUTLINE" },
        textSize        = { type = "addon", default = 24 },
        textColor       = { type = "addon", default = { 1, 1, 1, 1 } },
        textPosition    = { type = "addon", default = "inside" },
        textOuterAnchor = { type = "addon", default = "RIGHT" },
        textInnerAnchor = { type = "addon", default = "CENTER" },
        hideText        = { type = "addon", default = false },
        -- Duration text in tenths of a second (regions.lua, BindForMode).
        textDecimal     = { type = "addon", default = false },
        textOffsetX     = { type = "addon", default = 0 },
        textOffsetY     = { type = "addon", default = 0 },
        hideStackText   = { type = "addon", default = false },
        stackTextFont        = { type = "addon", default = "ROBOTO_SEMICOND_BLACK" },
        stackTextStyle       = { type = "addon", default = "OUTLINE" },
        stackTextSize        = { type = "addon", default = 14 },
        stackTextColor       = { type = "addon", default = { 1, 1, 1, 1 } },
        stackTextPosition    = { type = "addon", default = "inside" },
        stackTextInnerAnchor = { type = "addon", default = "BOTTOMRIGHT" },
        stackTextOuterAnchor = { type = "addon", default = "TOPRIGHT" },
        stackTextOffsetX     = { type = "addon", default = 0 },
        stackTextOffsetY     = { type = "addon", default = 0 },
        hideNameText        = { type = "addon", default = false },
        nameTextFont        = { type = "addon", default = "ROBOTO_SEMICOND_BLACK" },
        nameTextStyle       = { type = "addon", default = "OUTLINE" },
        nameTextSize        = { type = "addon", default = 10 },
        nameTextColor       = { type = "addon", default = { 1, 1, 1, 1 } },
        nameTextPosition    = { type = "addon", default = "inside" },
        nameTextInnerAnchor = { type = "addon", default = "LEFT" },
        nameTextOuterAnchor = { type = "addon", default = "ABOVE" },
        nameTextOffsetX     = { type = "addon", default = 0 },
        nameTextOffsetY     = { type = "addon", default = 0 },
        borderStyle     = { type = "addon", default = "none" },
        borderThickness = { type = "addon", default = 1 },
        borderInsetH    = { type = "addon", default = 0 },
        borderInsetV    = { type = "addon", default = 0 },
        borderTintEnable = { type = "addon", default = false },
        borderTintColor  = { type = "addon", default = { 1, 1, 1, 1 } },
        -- Pandemic window border on the icon shape (regions.lua, ApplyBorders).
        pandemicBorder  = { type = "addon", default = true },
        barWidth                = { type = "addon", default = 250 },
        barHeight               = { type = "addon", default = 32 },
        barShowIcon             = { type = "addon", default = true },
        barFillMode             = { type = "addon", default = "deplete" },
        barForegroundTexture    = { type = "addon", default = "bevelled" },
        barForegroundColorMode  = { type = "addon", default = "class" },
        barForegroundTint       = { type = "addon", default = { 1, 1, 1, 1 } },
        barBackgroundTexture    = { type = "addon", default = "bevelled" },
        barBackgroundColorMode  = { type = "addon", default = "custom" },
        barBackgroundTint       = { type = "addon", default = { 0, 0, 0, 1 } },
        barBackgroundOpacity    = { type = "addon", default = 50 },
        barBorderStyle          = { type = "addon", default = "none" },
        barBorderThickness      = { type = "addon", default = 1 },
        barBorderInsetH         = { type = "addon", default = 0 },
        barBorderInsetV         = { type = "addon", default = 0 },
        barBorderTintEnable     = { type = "addon", default = false },
        barBorderTintColor      = { type = "addon", default = { 1, 1, 1, 1 } },
        barBorderHiddenEdges    = { type = "addon", default = false },
        -- The bar is the anchor; the icon is an optional addition beside it.
        barIconSide             = { type = "addon", default = "LEFT" },
        barIconGap              = { type = "addon", default = 2 },
        -- Cadence lock (cadence.lua): drain speed pinned to the duration the
        -- aura was assigned with; extensions add fill instead of refilling.
        barLockCadence          = { type = "addon", default = false },
        shapeStyle      = { type = "addon", default = "border:SquareMask" },
        shapeColorMode  = { type = "addon", default = "class" },
        shapeTint       = { type = "addon", default = { 1, 1, 1, 1 } },
        shapeShowDrain  = { type = "addon", default = true },
        -- Icon trackers: the full-color swipe over a shaded desaturated copy,
        -- the line on its edge, and the gray half's darkness (styling.lua
        -- ApplyIconSwipe).
        iconShowSwipe   = { type = "addon", default = true },
        iconSwipeLineColor = { type = "addon", default = CopyTable(SAU.SWIPE_LINE_COLOR_DEFAULT) },
        iconSwipeDarkness  = { type = "addon", default = SAU.SWIPE_DARKNESS_DEFAULT },
        opacityInCombat         = { type = "addon", default = 100 },
        opacityWithTarget       = { type = "addon", default = 100 },
        opacityOutOfCombat      = { type = "addon", default = 100 },
        -- Missing-state visual on a buff or debuff tracker (underlay.lua). Read only
        -- for tokens whose traits carry `opacity`. The underlay root is a
        -- child of the visual, so this multiplies with the tracker's own
        -- opacity rather than replacing it.
        missingVisualOpacity    = { type = "addon", default = 100 },
        -- Missing-buff kind (missing.lua): text suffix and blink; and
        -- whether a click casts the buff out of combat (missingcast.lua).
        missingSuffix           = { type = "addon", default = false },
        blinkWhenShown          = { type = "addon", default = false },
        clickToCast             = { type = "addon", default = true },
        -- Item Stacks kind (itemstacks.lua): whether a click uses the item.
        clickToUse              = { type = "addon", default = true },
        -- Class Power kind (classpower.lua): the number as a percentage, the
        -- bar's interpolation, and the number's color mode (default is white,
        -- power the class power color, custom the textColor tint; the aura
        -- kinds read textColor alone). The number shape starts on power
        -- (ClassPowerNumberStartingValues below).
        powerTextPercent        = { type = "addon", default = false },
        barSmoothFill           = { type = "addon", default = true },
        textColorMode           = { type = "addon", default = "default" },
        -- Class Resource kind (classresource.lua): the bar's segment ticks,
        -- the icon row's glyph, geometry, color and backdrop, and the combo
        -- point tail (the last two points in their own colors). The Bar
        -- shape reads the bar* keys above.
        tickThickness           = { type = "addon", default = 2 },
        tickColor               = { type = "addon", default = { 0, 0, 0, 1 } },
        pipStyle                = { type = "addon", default = "border:SquareMask" },
        pipSize                 = { type = "addon", default = 16 },
        pipSpacing              = { type = "addon", default = 2 },
        pipColorMode            = { type = "addon", default = "power" },
        pipTint                 = { type = "addon", default = { 1, 1, 1, 1 } },
        pipBackdropTint         = { type = "addon", default = { 0, 0, 0, 1 } },
        pipBackdropOpacity      = { type = "addon", default = 100 },
        variedLastPoints        = { type = "addon", default = true },
        -- Spell Cooldown kind (cooldown.lua): desaturate the icon while the
        -- spell is on cooldown. The swipe, the countdown and the charge
        -- count read the icon, duration and stack keys above.
        cooldownDesaturate      = { type = "addon", default = true },
        -- The Visibility tab's Priority System rows, on the Cooldown
        -- Manager's keys: dim the art and the text by cooldown state
        -- ("onCooldown" or "offCooldown"), competing with the state opacity
        -- above; the stronger dim wins (cooldown.lua, ResolveAlphas).
        cooldownOpacityMode     = { type = "addon", default = "onCooldown" },
        opacityOnCooldown       = { type = "addon", default = 100 },
        opacityOnCooldownText   = { type = "addon", default = 100 },
        -- Reactive Ability kind, Animations tab (cooldown.lua, LayoutGlow):
        -- the action button's proc glow on the icon while the spell is
        -- usable and off cooldown.
        procGlow                = { type = "addon", default = false },
    }
end

--------------------------------------------------------------------------------
-- Bar-shape starting values
--------------------------------------------------------------------------------

-- Keys whose starting point differs by shape. The statics in DefaultSettings
-- stay icon-appropriate; these are stamped into the component db when a
-- tracker becomes a bar (unwritten keys only, so user choices always win) and
-- removed again when it stops being one (still-pristine keys only).
--
-- The geometry, textures, border and text size start every new bar of every
-- kind thin and flat: 200 x 18, Flat 1 on both sides, a square border 2
-- thick, the text at 12pt. The registered defaults (250 x 32, bevelled, no
-- border, 24pt) still stand behind bars stamped before these keys existed.
SAU.BarShapeStartingValues = {
    textInnerAnchor      = "RIGHT",
    textSize             = 12,
    stackTextPosition    = "outside",
    stackTextSize        = 18,
    stackTextColor       = { 1, 0, 0, 1 },
    barWidth             = 200,
    barHeight            = 18,
    barForegroundTexture = "a1",
    barBackgroundTexture = "a1",
    barBorderStyle       = "square",
    barBorderThickness   = 2,
}

-- Vertical bar shape: the Tracked Bars vertical look (cooldowns/trackedbars/
-- vertical.lua) at the horizontal bar's length. A 30 x 200 bar standing on
-- a 30 px icon, the timer above the bar, the name rotated along it, a square
-- border 2 thick like the horizontal bar's. Textures and fill color keep the
-- registered defaults (bevelled, class color). Same stamp/unstamp rules as
-- the horizontal values.
SAU.VerticalBarShapeStartingValues = {
    barWidth            = 30,
    barHeight           = 200,
    iconSize            = 30,
    textPosition        = "outside",
    textOuterAnchor     = "ABOVE",
    textSize            = 12,
    nameTextInnerAnchor = "CENTER",
    nameTextSize        = 12,
    barBorderStyle      = "square",
    barBorderThickness  = 2,
}

local function StampEqual(a, b)
    if type(a) == "table" and type(b) == "table" then
        for i = 1, 4 do
            if (a[i] or 1) ~= (b[i] or 1) then return false end
        end
        return true
    end
    return a == b
end

-- Missing-buff kind: the name text is the whole reminder (or sits beside the
-- icon), so it starts larger and to the icon's right instead of the bar's
-- small "above" label. Same stamp/unstamp rules as the bar values.
SAU.MissingKindStartingValues = {
    nameTextOuterAnchor = "RIGHT",
    nameTextSize        = 14,
}

local function ApplyStartingValues(trackerId, values)
    local db = addon:EnsureComponentDB(SAU.GetComponentId(trackerId))
    if not db then return end
    for key, value in pairs(values) do
        if rawget(db, key) == nil then
            db[key] = (type(value) == "table") and CopyTable(value) or value
        end
    end
end

local function RemoveStartingValues(trackerId, values)
    local db = addon:EnsureComponentDB(SAU.GetComponentId(trackerId))
    if not db then return end
    for key, value in pairs(values) do
        if StampEqual(rawget(db, key), value) then
            db[key] = nil
        end
    end
end

-- Class Power kind: the number starts on Crisp Shadow Thick Outline (the
-- registered font, Roboto SemiCond Black, stands), and the bar fills in the
-- power color (the registered default is the aura bars' class color). Same
-- stamp/unstamp rules as the bar values.
SAU.ClassPowerStartingValues = {
    textStyle              = "SHADOWTHICKOUTLINESLUG",
    barForegroundColorMode = "power",
}

-- Class Power number shape, on top of the kind's values: the number alone is
-- the tracker, so it starts in the class power color and in the unit frames'
-- Anton Wide 1.5x. The bar's number sits on a fill already in that color, so
-- it keeps the registered Default (white) and Roboto SemiCond Black.
SAU.ClassPowerNumberStartingValues = {
    textFont      = "ANTON_WIDE_150",
    textColorMode = "power",
}

-- Class Resource kind: the segments fill in the resource's color (the
-- registered default is the aura bars' class color). Same stamp/unstamp
-- rules as the bar values; a bar of this kind takes the bar values too.
SAU.ClassResourceStartingValues = {
    barForegroundColorMode = "power",
}

-- Stacks kinds, Icon shape: the count is the whole display, so it starts
-- centered on the icon at the duration text's size instead of small in a
-- corner. Same stamp/unstamp rules as the bar values.
SAU.StackIconStartingValues = {
    stackTextInnerAnchor = "CENTER",
    stackTextSize        = 24,
}

-- Stacks kinds, Bar and Group of Shapes: the segments are the count, so the
-- number starts hidden (the Stacks tab brings it back), and the shapes start
-- in the class color, the only non-custom mode these kinds offer.
SAU.StackSegmentStartingValues = {
    hideStackText = true,
    pipColorMode  = "class",
}

-- Stacks kinds, Floating Number: the count alone, centered at the duration
-- text's size. The number always shows on this shape (layout.lua), so the
-- hide flag is cleared for a flip back to a shape that honors it.
SAU.StackNumberStartingValues = {
    hideStackText = false,
    stackTextSize = 24,
}

-- The stamps a tracker of this kind and shape carries, in the order they are
-- read: the host's, then the bar shape's (horizontal or vertical), then the
-- kind's, then the kind's for the shape. A stamp writes only keys still
-- unwritten, so the first to
-- name a key wins, and the host's look (AurasHost.StartingValues) leads. The
-- editor walks the same list for a draft, so its controls and preview show
-- what materialization writes. The Spell Cooldown kind carries no stamp of
-- its own: the icon defaults already put the countdown at the center and the
-- charge count inside bottom-right, and a bar takes the bar shape's.
function SAU.StartingValueStamps(kind, shape)
    local stamps = {}
    local h = addon.AurasHost
    local hostStamps = h and h.StartingValues and h.StartingValues(kind, shape)
    if type(hostStamps) == "table" then
        for _, values in ipairs(hostStamps) do stamps[#stamps + 1] = values end
    end
    if shape == "bar" then
        stamps[#stamps + 1] = SAU.BarShapeStartingValues
    elseif shape == "vbar" then
        stamps[#stamps + 1] = SAU.VerticalBarShapeStartingValues
    end
    if SAU.KindIsReminder(kind) then
        stamps[#stamps + 1] = SAU.MissingKindStartingValues
    elseif kind == "classpower" then
        stamps[#stamps + 1] = SAU.ClassPowerStartingValues
        if shape == "text" then
            stamps[#stamps + 1] = SAU.ClassPowerNumberStartingValues
        end
    elseif kind == "classresource" then
        stamps[#stamps + 1] = SAU.ClassResourceStartingValues
    elseif SAU.KindTracksStacks(kind) then
        if shape == "icon" then
            stamps[#stamps + 1] = SAU.StackIconStartingValues
        elseif shape == "text" then
            stamps[#stamps + 1] = SAU.StackNumberStartingValues
        else
            stamps[#stamps + 1] = SAU.StackSegmentStartingValues
        end
    end
    return stamps
end

function SAU.ApplyStartingValuesFor(trackerId, kind, shape)
    for _, values in ipairs(SAU.StartingValueStamps(kind, shape)) do
        ApplyStartingValues(trackerId, values)
    end
end

local function HasStamp(stamps, values)
    for _, v in ipairs(stamps) do
        if v == values then return true end
    end
    return false
end

-- A kind or shape change: unstamp what the old pair carried and the new one
-- does not, then stamp what the new pair adds. Removals go first because two
-- stamps can share a key (barForegroundColorMode on both class kinds): a
-- removal after the addition would clear the value the addition had kept.
function SAU.RestampStartingValues(trackerId, oldKind, oldShape, kind, shape)
    local old = SAU.StartingValueStamps(oldKind, oldShape)
    local new = SAU.StartingValueStamps(kind, shape)
    for _, values in ipairs(old) do
        if not HasStamp(new, values) then
            RemoveStartingValues(trackerId, values)
        end
    end
    for _, values in ipairs(new) do
        if not HasStamp(old, values) then
            ApplyStartingValues(trackerId, values)
        end
    end
end

--------------------------------------------------------------------------------
-- Component registration
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- Spell descriptions (name and icon as the player knows the spell)
--------------------------------------------------------------------------------

-- Cooldown Manager entries key on a base spell that a talent may override:
-- Flame Shock's entries carry base 470411, shown as Voltaic Blaze (470057)
-- while that talent is taken. Blizzard's own CDM settings tooltip the entry by
-- the override, so a stored spell ID is described the same way here: the
-- CDM's `overrideSpellID` for a base spell, else the player's own override,
-- else the spell itself. Name and icon always come from the same resolved
-- ID, so they agree (the first cut named cells by the base and iconed them by
-- the override-resolved texture, and "Flame Shock" wore the Voltaic Blaze
-- icon). `overrideTooltipSpellID` is deliberately not in this map: it is a
-- per-entry identity (several tracked entries share one base and differ only
-- there), and the picker stores it as the cell's spell ID instead.

local cdmDisplayByBase   -- [baseSpellId] = displaySpellId; nil until built

local function PlainNumber(v)
    if type(v) == "number" and not issecretvalue(v) and v > 0 then return v end
    return nil
end

local function BuildCDMDisplayMap()
    local map = {}
    local enum = Enum and Enum.CooldownViewerCategory
    if not enum or not C_CooldownViewer
        or not C_CooldownViewer.GetCooldownViewerCategorySet
        or not C_CooldownViewer.GetCooldownViewerCooldownInfo then
        return map, 0
    end
    local count = 0
    for _, category in pairs(enum) do
        if type(category) == "number" then
            local ok, ids = pcall(C_CooldownViewer.GetCooldownViewerCategorySet, category, true)
            if ok and type(ids) == "table" and not issecretvalue(ids) then
                for _, cooldownID in ipairs(ids) do
                    if not issecretvalue(cooldownID) then
                        local iok, info = pcall(C_CooldownViewer.GetCooldownViewerCooldownInfo, cooldownID)
                        if iok and type(info) == "table" and not issecretvalue(info) then
                            local base = PlainNumber(info.spellID)
                            if base then
                                count = count + 1
                                local shown = PlainNumber(info.overrideSpellID)
                                -- Several entries share one base (cooldown and
                                -- tracked-aura rows); the talent override is a
                                -- property of the base, so any entry that
                                -- reports it wins over the bare base.
                                if shown and shown ~= base then
                                    map[base] = shown
                                elseif map[base] == nil then
                                    map[base] = base
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return map, count
end

--- Drops the cached CDM base-to-display map; rebuilt on the next description.
-- Called when the catalog itself moves: data loads, hotfixes, spec changes,
-- and talent edits. A runtime substitution goes through NoteSpellOverride.
function SAU.InvalidateSpellDescriptions()
    cdmDisplayByBase = nil
end

--- Records one runtime substitution against the cached map.
-- The catalog does not move when a spell is substituted, but the entry's own
-- overrideSpellID does: Blizzard patches it in place the moment this event
-- lands (CooldownViewerItemDataMixin:SetOverrideSpell), and the map above is
-- built from that field, so leaving the map alone freezes the substitution out
-- of every answer this file gives. Patch the one base instead of dropping the
-- whole map, which would walk every category again on the next description.
-- The removal branch also repairs a map built while a substitution was already
-- live, which is what a reload in Voidform produces.
function SAU.NoteSpellOverride(baseSpellID, overrideSpellID)
    local base = PlainNumber(baseSpellID)
    if not base or not cdmDisplayByBase then return end
    local shown = PlainNumber(overrideSpellID)
    if shown and shown ~= base then
        cdmDisplayByBase[base] = shown
    elseif cdmDisplayByBase[base] and cdmDisplayByBase[base] ~= base then
        cdmDisplayByBase[base] = base
    end
end

-- The ID the game resolves a stored ID to right now: CDM override chain, else
-- the player's own override, else the ID itself. What DisplaySpellFor used to
-- return outright, before the substitution test below.
local function DisplayCandidate(spellId)
    if not cdmDisplayByBase then
        local map, count = BuildCDMDisplayMap()
        -- An empty catalog means the CDM data has not loaded yet; keep
        -- looking until it has.
        if count > 0 then cdmDisplayByBase = map end
        local mapped = map[spellId]
        if mapped then return mapped end
    else
        local mapped = cdmDisplayByBase[spellId]
        if mapped then return mapped end
    end
    local ok, override = pcall(C_Spell.GetOverrideSpell, spellId)
    override = ok and PlainNumber(override) or nil
    if override then return override end
    return spellId
end

--- The override the engine's own candidate filter cannot match, or nil.
-- A talent override is unioned into the include set by ExpandFromCDM, so it
-- never escapes and the container matches its aura as usual. A form swap is
-- reachable from no CDM entry, so the container stays blind to it and its
-- geometry stops answering the question the caller thinks it answers.
function SAU.EscapingOverrideFor(spellId)
    if type(spellId) ~= "number" then return nil end
    local candidate = DisplayCandidate(spellId)
    if candidate == spellId then return nil end
    if addon.AuraIds and addon.AuraIds.IncludesId(spellId, candidate) then
        return nil
    end
    return candidate
end

--- The spell ID a stored ID is shown as. Never an ID the engine's filter
-- cannot match: a spell the game has substituted (Shadowform while Voidform is
-- up) is a replacement for what the user picked, not a description of it, and
-- describing by it renames trackers, repaints icons, and can be stamped into a
-- saved auto name.
function SAU.DisplaySpellFor(spellId)
    if type(spellId) ~= "number" then return spellId end
    local candidate = DisplayCandidate(spellId)
    if candidate == spellId then return spellId end
    if addon.AuraIds and addon.AuraIds.IncludesId(spellId, candidate) then
        return candidate
    end
    return spellId
end

--- The ID the game resolves this one to, matchable by the engine's filter or
-- not. Only the debug readout wants this: every display path goes through
-- DisplaySpellFor, which hides a substitution the filter cannot match.
function SAU.ResolvedSpellFor(spellId)
    if type(spellId) ~= "number" then return spellId end
    return DisplayCandidate(spellId)
end

--- Name, icon (fileID), and the ID they came from, for a stored spell ID.
-- Name falls back to "Aura <id>", icon to the question mark.
function SAU.DescribeSpell(spellId)
    local shown = SAU.DisplaySpellFor(spellId)
    local name, icon
    local nok, sname = pcall(C_Spell.GetSpellName, shown)
    if nok and type(sname) == "string" and not issecretvalue(sname) and sname ~= "" then
        name = sname
    elseif shown ~= spellId then
        nok, sname = pcall(C_Spell.GetSpellName, spellId)
        if nok and type(sname) == "string" and not issecretvalue(sname) and sname ~= "" then
            name = sname
        end
    end
    -- originalIconID is the described spell's own art; iconID would resolve
    -- overrides a second time through a different ID.
    local tok, iconID, originalIconID = pcall(C_Spell.GetSpellTexture, shown)
    if tok then icon = PlainNumber(originalIconID) or PlainNumber(iconID) end
    if not icon and shown ~= spellId then
        tok, iconID, originalIconID = pcall(C_Spell.GetSpellTexture, spellId)
        if tok then icon = PlainNumber(originalIconID) or PlainNumber(iconID) end
    end
    return name or ("Aura " .. tostring(spellId)), icon or 134400, shown
end

local function PlainSpellName(spellId)
    return (SAU.DescribeSpell(spellId))
end

SAU._PlainSpellName = PlainSpellName

--- The name a tracker gets when its owner has not named it: the spell as the
-- player knows it, or for a kind with no spell its own name, which reads the
-- tracker's spec list and home spec.
function SAU.AutoName(kind, spellId, specs, homeSpec)
    if not SAU.KindNeedsSpell(kind) then
        local auto = KIND_AUTO_NAMES[kind]
        if type(auto) == "function" then return auto(specs, homeSpec) end
        return auto or "Tracker"
    end
    return PlainSpellName(spellId)
end

--- Records of a live-named kind that still carry the fixed name the kind
-- stored before it was named live drop it, so DisplayName resolves them.
function SAU.DropStoredAutoNames()
    local store = SAU.EnsureStore()
    if not store then return end
    for _, tracker in pairs(store.trackers or {}) do
        local legacy = tracker.kind and LEGACY_AUTO_NAMES[tracker.kind]
        if legacy and tracker.name == legacy then
            tracker.name = nil
        end
    end
end

--- Name and icon (fileID) for a stored item ID. The name falls back to
-- "Item <id>" while the item's data is not loaded, the icon to the question
-- mark.
function SAU.DescribeItem(itemId)
    local name, icon
    if type(itemId) == "number" and C_Item then
        if C_Item.GetItemNameByID then
            local ok, iname = pcall(C_Item.GetItemNameByID, itemId)
            if ok and type(iname) == "string" and not issecretvalue(iname) and iname ~= "" then
                name = iname
            end
        end
        if C_Item.GetItemIconByID then
            local ok, iicon = pcall(C_Item.GetItemIconByID, itemId)
            if ok then icon = PlainNumber(iicon) end
        end
    end
    return name or ("Item " .. tostring(itemId)), icon or 134400
end

--- Icon fileID for a stored spell ID (see DescribeSpell).
function SAU._SpellIcon(spellId)
    local _, icon = SAU.DescribeSpell(spellId)
    return icon
end

--- The texture a tracker's icon element starts on, before any engine binding
-- stamps a matched aura's own: the spell's icon, or for a Weapon Buff tracker
-- the weapon it is about (nil with nothing in that hand).
function SAU.StaticIcon(tracker)
    if tracker and tracker.kind == "weaponbuff" then
        return SAU.WeaponBuff and SAU.WeaponBuff.Icon(tracker.unit) or nil
    end
    if tracker and SAU.KindNeedsItem(tracker.kind) then
        local _, icon = SAU.DescribeItem(tracker.itemId)
        return icon
    end
    return SAU._SpellIcon(tracker and tracker.spellId)
end

--- The art the Aura List row, a group member badge, and the drag ghosts show
-- for a tracker: the spell's icon, the wielded weapon for a Weapon Buff, or
-- for any other kind with no spell the crest of the class its naming spec
-- belongs to (the player's own class when the list is empty). A number is a
-- texture file id, a string an atlas name.
function SAU.TrackerIcon(tracker)
    if tracker and tracker.kind == "weaponbuff" then
        -- Falls through to the crest on a character with that hand empty.
        local weapon = SAU.WeaponBuff and SAU.WeaponBuff.Icon(tracker.unit)
        if weapon then return weapon end
    end
    if tracker and SAU.KindNeedsItem(tracker.kind) then
        local _, icon = SAU.DescribeItem(tracker.itemId)
        return icon
    end
    if tracker and not SAU.KindNeedsSpell(tracker.kind) then
        local token = SAU.ClassTokenForSpec(SAU.NamingSpec(tracker.specs, tracker.homeSpec))
            or (addon.GetClassTokenForUnit and addon.GetClassTokenForUnit("player")) or nil
        local atlas = token and GetClassAtlas and GetClassAtlas(token) or nil
        return atlas or 134400
    end
    return SAU._SpellIcon(tracker and tracker.spellId)
end

--- Paints a TrackerIcon value onto a texture: a file id is cropped the way
-- every spell icon in the addon is, an atlas keeps its own coordinates.
function SAU.PaintTrackerIcon(tex, icon)
    if type(icon) == "string" then
        tex:SetTexCoord(0, 1, 0, 1)
        if not pcall(tex.SetAtlas, tex, icon) then
            tex:SetTexture(134400)
        end
    else
        tex:SetTexture(icon or 134400)
        tex:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    end
end

--- Registers the settings component for one tracker. Idempotent; respects the
-- module gate (RegisterComponent no-ops while the category is disabled).
function SAU.RegisterTrackerComponent(trackerId)
    local componentId = SAU.GetComponentId(trackerId)
    if addon.Components and addon.Components[componentId] then
        return addon.Components[componentId]
    end
    local comp = Component:New({
        id = componentId,
        name = addon.Brand .. "Aura: " .. trackerId,
        settings = SAU.DefaultSettings(),
        -- Auras are account-wide, so their styling lives beside their content in
        -- the store (SAU.GetStylingContainer) rather than in profile.components.
        GetContainer = SAU.GetStylingContainer,
        ApplyStyling = function()
            local tracker = SAU.GetTracker(trackerId)
            if tracker and SAU._ApplyStyling then
                SAU._ApplyStyling(trackerId, tracker)
            end
        end,
        RefreshOpacity = function()
            local tracker = SAU.GetTracker(trackerId)
            if tracker and SAU._RefreshOpacity then
                SAU._RefreshOpacity(trackerId, tracker)
            end
        end,
    })
    addon:RegisterComponent(comp)
    return addon.Components and addon.Components[componentId] or nil
end

-- Registered at init so LinkComponentsToDB picks up persisted styling tables.
-- Gated inline rather than by category: the category is a host token, and a
-- read of it at file scope would force the host file's load order (the
-- unitFramesZ pattern, core/modules.lua).
addon:RegisterComponentInitializer(function(self)
    if not SAU.IsModuleActive() then return end
    for trackerId in pairs(SAU.AllTrackers()) do
        SAU.RegisterTrackerComponent(trackerId)
    end
end)

--------------------------------------------------------------------------------
-- CRUD (content writes)
--------------------------------------------------------------------------------

--- Creates a tracker and brings it live (or queues its wiring when combat or
-- instance restrictions block structural work). Returns trackerId or nil, err.
function SAU.CreateTracker(spec)
    if not SAU.IsModuleActive() then
        return nil, SAU.ModuleOffMessage()
    end
    local kind = spec and spec.kind or "buff"
    local spellId = SAU.KindNeedsSpell(kind) and tonumber(spec and spec.spellId) or nil
    local unit = spec and spec.unit or SAU.DefaultUnitForKind(kind)
    local shape = spec and spec.shape or SAU.DefaultShapeForKind(kind)
    local itemId = SAU.KindNeedsItem(kind) and tonumber(spec and spec.itemId) or nil
    local ok, err = SAU.ValidateContent(spellId, kind, unit, shape, itemId)
    if not ok then return nil, err end

    local store = SAU.EnsureStore()
    if not store then return nil, "profile not ready" end

    local trackerId = AllocateId(store)
    store.trackers[trackerId] = {
        itemId = itemId,
        -- Every spec of this character's class. The aura is listed on every
        -- character on the account and loads only where its specs say.
        specs = SAU.DefaultSpecsForPlayer(),
        -- The spec this character is in: a kind with no spell is named and
        -- crested after it where the list does not carry the viewer's spec.
        homeSpec = SAU.CurrentLoadID(),
        spellId = spellId,
        kind = kind,
        unit = unit,
        shape = shape,
        -- A spell kind stores its auto name; a kind with no spell stores
        -- nothing and is named live from its specs (DisplayName).
        name = spec.name or (SAU.KindNeedsSpell(kind) and SAU.AutoName(kind, spellId) or nil),
        enabled = true,
        order = trackerId,
    }
    -- Content, not styling: they decide when the tracker may show at all. Every
    -- kind carries the combat gate. A new tracker of a gated kind starts on
    -- Yes unless the editor says otherwise (a My Group reminder passes false,
    -- since raid buffs go up between pulls); a kind that starts ungated (Class
    -- Power, watched between pulls as much as in them) starts on No. The
    -- instance gate is a reminder field.
    if SAU.KindStartsGated(kind) then
        store.trackers[trackerId].onlyInCombat = (spec.onlyInCombat ~= false)
    else
        store.trackers[trackerId].onlyInCombat = (spec.onlyInCombat == true)
    end
    if SAU.KindIsReminder(kind) then
        store.trackers[trackerId].onlyInInstances = (spec.onlyInInstances == true)
    end
    -- nil on a duration kind, the shape's default on a stacks kind when the
    -- editor passed nothing.
    store.trackers[trackerId].missingVisual = SAU.CoerceMissingVisual(kind, shape, spec.missingVisual)
    -- "Show it..." on the Spell Cooldown kind, stored explicitly; nil on
    -- every other kind.
    store.trackers[trackerId].showWhen = SAU.CoerceShowWhen(kind, spec.showWhen)
    -- Content, not styling: the segment count binds into the engine's stack
    -- bar, and it belongs to the spell (SetTrackerContent clears it with one).
    if SAU.KindTracksStacks(kind) and tonumber(spec.maxStacks) then
        store.trackers[trackerId].maxStacks = math.floor(tonumber(spec.maxStacks))
    end

    SAU.RegisterTrackerComponent(trackerId)
    addon:EnsureComponentDB(SAU.GetComponentId(trackerId))
    SAU.ApplyStartingValuesFor(trackerId, kind, shape)
    SAU.Engine.ClaimForTracker(trackerId)
    return trackerId
end

--- Deletes a tracker: parks its container, hides its frames, and clears every
-- persisted trace. The pruner never reclaims unregistered components' data, so
-- the cleanup here is explicit.
function SAU.DeleteTracker(trackerId)
    local store = SAU.GetStore()
    local tracker = SAU.GetTracker(trackerId)
    if not tracker then return nil, "no such tracker" end

    if tracker.groupId then
        local group = SAU.GetGroup(tracker.groupId)
        if group and group.memberOrder then
            for i, id in ipairs(group.memberOrder) do
                if id == trackerId then
                    table.remove(group.memberOrder, i)
                    break
                end
            end
        end
    end

    SAU.Engine.ReleaseForTracker(trackerId)

    local componentId = SAU.GetComponentId(trackerId)
    if addon.Components then addon.Components[componentId] = nil end

    local styling = SAU.GetStylingContainer(false)
    if styling then styling[componentId] = nil end
    local positions = SAU.GetPositionStore(false)
    if positions then positions["t" .. trackerId] = nil end
    store.trackers[trackerId] = nil
    if SAU.Groups then SAU.Groups.RequestReflow() end
    return true
end

-- A grouped member given content this character has, while it or its group
-- does not load in this spec, loads both for every spec of this class. Picking
-- the spell is the statement that the aura is for this character. The group
-- spec edit never writes the other way: a group shared across classes holds
-- auras that exist for one class only.
local function LoadGroupedTrackerHere(tracker)
    local group = tracker.groupId and SAU.GetGroup(tracker.groupId)
    if not group then return false end
    if SAU.SpecAllows(tracker) and SAU.SpecAllows(group) then return false end
    if SAU.KindNeedsSpell(tracker.kind) and not SAU.PlayerHasSpell(tracker.spellId) then
        return false
    end
    local mine = SAU.DefaultSpecsForPlayer()
    if #mine == 0 then return false end
    tracker.specs = UnionSpecs(tracker.specs, mine)
    group.specs = UnionSpecs(group.specs, mine)
    return true
end

--- Applies content edits (spellId/kind/unit/shape/onlyInCombat/onlyInInstances/
-- missingVisual) to a live tracker and routes the engine consequence: shape and gate edits
-- restyle in place, spell/unit/kind edits park the mismatched container
-- immediately and rebuild through the gate.
function SAU.SetTrackerContent(trackerId, changes)
    local tracker = SAU.GetTracker(trackerId)
    if not tracker then return nil, "no such tracker" end
    local spellId = tonumber(changes.spellId) or tracker.spellId
    local kind = changes.kind or tracker.kind
    local unit = changes.unit or tracker.unit
    local shape = changes.shape or tracker.shape
    -- A kind flip can strand the current unit (debuff+player) or shape
    -- (missingbuff+bar); fall to the kind's default rather than rejecting.
    if not SAU.VALID_UNITS[kind] or not SAU.VALID_UNITS[kind][unit] then
        unit = SAU.DefaultUnitForKind(kind)
    end
    local shapes = SAU.VALID_SHAPES_BY_KIND[kind]
    if not shapes or not shapes[shape] then
        shape = SAU.DefaultShapeForKind(kind)
    end
    -- The item belongs to the kind that reads it; a flip away drops it.
    local itemId = SAU.KindNeedsItem(kind) and (tonumber(changes.itemId) or tracker.itemId) or nil
    local ok, err = SAU.ValidateContent(spellId, kind, unit, shape, itemId)
    if not ok then return nil, err end

    tracker.itemId = itemId
    local oldSpellId = tracker.spellId
    local oldShape = tracker.shape
    local oldKind = tracker.kind
    tracker.spellId = spellId
    tracker.kind = kind
    tracker.unit = unit
    tracker.shape = shape
    if changes.onlyInCombat ~= nil then
        tracker.onlyInCombat = (changes.onlyInCombat ~= false)
    elseif tracker.onlyInCombat == nil then
        -- A tracker saved before its kind carried this field. Freeze the
        -- reading it has been running on rather than seeding a default, so
        -- editing a legacy buff or debuff tracker's spell does not silently
        -- start hiding it. The kind read here is already the new one, which is
        -- what a flip to missingbuff wants.
        tracker.onlyInCombat = SAU.OnlyInCombat(tracker)
    end
    if SAU.KindIsReminder(kind) then
        -- Backfills to false, not true: this gate defaults off, so a tracker
        -- that predates it keeps showing outside instances as it always has.
        if changes.onlyInInstances ~= nil then
            tracker.onlyInInstances = (changes.onlyInInstances == true)
        elseif tracker.onlyInInstances == nil then
            tracker.onlyInInstances = false
        end
    else
        tracker.onlyInInstances = nil
    end
    if changes.missingVisual ~= nil then
        -- Explicit write, since the `changes.X or tracker.X` idiom cannot
        -- clear a field. "none" stores as nil on a duration kind and as the
        -- literal on a stacks kind, where nil would read as the default.
        tracker.missingVisual = changes.missingVisual
    end
    -- One coercion covers every flip: a kind that does not carry the field
    -- and a token the new shape does not offer both clear it on a duration
    -- kind, and fall to the shape's default on a stacks kind.
    tracker.missingVisual = SAU.CoerceMissingVisual(kind, shape, tracker.missingVisual)
    -- "Show it..." on the kinds that carry it: explicit write, then one
    -- coercion clears it on a flip to any other kind. The tokens read
    -- differently on each kind, so a flip between two that carry it starts
    -- from the new kind's fallback.
    if changes.showWhen ~= nil then
        tracker.showWhen = changes.showWhen
    elseif kind ~= oldKind then
        tracker.showWhen = nil
    end
    tracker.showWhen = SAU.CoerceShowWhen(kind, tracker.showWhen)
    -- The segment count override belongs to the spell it was set for; a new
    -- spell starts from detection again. `false` clears it by hand.
    if changes.maxStacks ~= nil then
        tracker.maxStacks = tonumber(changes.maxStacks) and math.floor(tonumber(changes.maxStacks)) or nil
    elseif spellId ~= oldSpellId then
        tracker.maxStacks = nil
    end
    if not SAU.KindTracksStacks(kind) then
        tracker.maxStacks = nil
    end
    if type(changes.name) == "string" and changes.name ~= "" then
        tracker.name = changes.name
    elseif spellId ~= oldSpellId or kind ~= oldKind then
        -- The name was the auto name (or a Duplicate / Copy from Global of
        -- one, where the point is to swap the spell next); follow the new
        -- spell, or the new kind's own name. Custom names stay.
        local oldAuto = SAU.AutoName(oldKind, oldSpellId, tracker.specs, tracker.homeSpec)
        if tracker.name == nil or tracker.name == oldAuto or tracker.name == oldAuto .. " copy" then
            tracker.name = SAU.KindNeedsSpell(kind) and SAU.AutoName(kind, spellId) or nil
        end
    end

    SAU.RestampStartingValues(trackerId, oldKind, oldShape, kind, shape)

    SAU.Engine.ClaimForTracker(trackerId)
    SAU.Engine.UpdateEditModeName(trackerId)
    if (spellId ~= oldSpellId or kind ~= oldKind) and LoadGroupedTrackerHere(tracker) then
        SAU.ReconcileActivation("content:t" .. tostring(trackerId))
        if SAU.Groups then SAU.Groups.RequestReflow() end
    end
    return true
end

--- Duplicates a tracker: new id, deep-copied styling and positions (offset so
-- the copy is visibly separate), a stored name suffixed. A kind with no spell
-- follows the character: a copy made on a class the source's specs do not
-- list takes this character's specs and home spec, the way a new tracker
-- does, so a Shaman's Maelstrom number duplicated on a Priest is that
-- Priest's Insanity number with the same styling. A live-named source gives
-- a live-named copy. `exact` keeps the source's specs on any character (a
-- group copy, whose group specs are copied as they are).
function SAU.DuplicateTracker(trackerId, exact)
    local source = SAU.GetTracker(trackerId)
    if not source then return nil, "no such tracker" end
    local store = SAU.EnsureStore()
    if not store then return nil, "profile not ready" end

    local specs = source.specs and CopyTable(source.specs) or nil
    local homeSpec = source.homeSpec
    local name = source.name and (source.name .. " copy") or nil
    if SAU.KindNeedsSpell(source.kind) then
        name = name or (SAU.AutoName(source.kind, source.spellId) .. " copy")
    elseif not exact then
        local playerClass = addon.GetClassTokenForUnit and addon.GetClassTokenForUnit("player") or nil
        if playerClass and not SAU.SpecsListClass(source.specs, playerClass) then
            specs = SAU.DefaultSpecsForPlayer()
            homeSpec = SAU.CurrentLoadID()
        end
    end

    local newId = AllocateId(store)
    store.trackers[newId] = {
        spellId = source.spellId,
        itemId = source.itemId,
        kind = source.kind,
        unit = source.unit,
        shape = source.shape,
        name = name,
        enabled = source.enabled ~= false,
        order = newId,
        onlyInCombat = source.onlyInCombat,
        onlyInInstances = source.onlyInInstances,
        missingVisual = source.missingVisual,
        showWhen = source.showWhen,
        maxStacks = source.maxStacks,
        specs = specs,
        homeSpec = homeSpec,
    }

    -- Styling copy must land in the container BEFORE EnsureComponentDB links
    -- the new component, or the copy arrives as defaults.
    local styling = SAU.GetStylingContainer(true)
    local sourceStyling = styling and styling[SAU.GetComponentId(trackerId)]
    if styling and sourceStyling and next(sourceStyling) then
        styling[SAU.GetComponentId(newId)] = CopyTable(sourceStyling)
    end
    local positions = SAU.GetPositionStore(true)
    local sourcePos = positions and positions["t" .. trackerId]
    if positions and sourcePos then
        local copy = {}
        for layoutName, pos in pairs(sourcePos) do
            copy[layoutName] = { point = pos.point, x = (pos.x or 0) + 20, y = (pos.y or 0) - 20 }
        end
        positions["t" .. newId] = copy
    end

    SAU.RegisterTrackerComponent(newId)
    addon:EnsureComponentDB(SAU.GetComponentId(newId))
    SAU.ApplyStartingValuesFor(newId, source.kind, source.shape)
    SAU.Engine.ClaimForTracker(newId)
    return newId
end

--- Duplicates a tracker that belongs to a group, placing the copy in the same
-- group directly after it. A tracker outside a group gets a plain duplicate.
function SAU.DuplicateTrackerInGroup(trackerId)
    local source = SAU.GetTracker(trackerId)
    if not source then return nil, "no such tracker" end
    local gid = source.groupId
    local newId, err = SAU.DuplicateTracker(trackerId)
    if not newId then return nil, err end

    local group = gid and SAU.GetGroup(gid)
    local order = group and group.memberOrder
    if not order then return newId end
    local at = #order + 1
    for i, id in ipairs(order) do
        if id == trackerId then at = i + 1; break end
    end
    SAU.SetTrackerGroup(newId, gid, at)
    return newId
end

function SAU.SetTrackerEnabled(trackerId, enabled)
    local tracker = SAU.GetTracker(trackerId)
    if not tracker then return nil, "no such tracker" end
    tracker.enabled = not not enabled
    SAU.ReconcileActivation("enable:" .. tostring(trackerId))
    return true
end

--- Sets the specs a tracker loads in. An empty or nil list means it loads
-- nowhere. Activation is the whole consequence: claiming and releasing are both
-- combat-legal, and a released tracker leaves Edit Mode with its frame.
function SAU.SetTrackerSpecs(trackerId, ids)
    local tracker = SAU.GetTracker(trackerId)
    if not tracker then return nil, "no such tracker" end
    tracker.specs = NormalizeSpecs(ids)
    SAU.ReconcileActivation("specs:t" .. tostring(trackerId))
    if SAU.Groups then SAU.Groups.RequestReflow() end
    return true
end

function SAU.ToggleTrackerSpec(trackerId, specID)
    local tracker = SAU.GetTracker(trackerId)
    if not tracker then return nil, "no such tracker" end
    return SAU.SetTrackerSpecs(trackerId, ToggledSpecs(tracker.specs, specID))
end

--- Writes styling keys on the tracker's component db and restyles. The
-- editor's setAndApply ends in the same two steps (component db write, then
-- the component's ApplyStyling), so a second surface writing through here
-- (the Edit Mode mirror) cannot drift from the Sizing tab.
function SAU.SetTrackerStyling(trackerId, changes)
    local tracker = SAU.GetTracker(trackerId)
    if not tracker then return nil, "no such tracker" end
    local comp = SAU.RegisterTrackerComponent(trackerId)
    if not comp then return nil, "no component" end
    if addon.EnsureComponentDB then addon:EnsureComponentDB(comp) end
    if not comp.db then return nil, "no component db" end
    for key, value in pairs(changes or {}) do
        comp.db[key] = value
    end
    if SAU._ApplyStyling then SAU._ApplyStyling(trackerId, tracker) end
    return true
end

--- Writes every key in `keys` from `values` onto the tracker's component db,
-- nil clearing the key, then restyles. The editor's copy-to-group button
-- goes through here: a key the source has not set must read as the default
-- on the target too, which SetTrackerStyling's pairs() walk cannot express.
function SAU.WriteTrackerStyling(trackerId, keys, values)
    local tracker = SAU.GetTracker(trackerId)
    if not tracker then return nil, "no such tracker" end
    local comp = SAU.RegisterTrackerComponent(trackerId)
    if not comp then return nil, "no component" end
    if addon.EnsureComponentDB then addon:EnsureComponentDB(comp) end
    if not comp.db then return nil, "no component db" end
    values = values or {}
    for _, key in ipairs(keys or {}) do
        comp.db[key] = values[key]
    end
    if SAU._ApplyStyling then SAU._ApplyStyling(trackerId, tracker) end
    return true
end

function SAU.RenameTracker(trackerId, name)
    local tracker = SAU.GetTracker(trackerId)
    if not tracker or type(name) ~= "string" or name == "" then return nil, "bad rename" end
    -- A live-named kind renamed to its own auto name goes back to live naming.
    if not SAU.KindNeedsSpell(tracker.kind)
        and name == SAU.AutoName(tracker.kind, tracker.spellId, tracker.specs, tracker.homeSpec) then
        tracker.name = nil
    else
        tracker.name = name
    end
    SAU.Engine.UpdateEditModeName(trackerId)
    return true
end

--- Display name shared by the editor title, its carousel, and the list rows.
function SAU.DisplayName(tracker)
    if not tracker then return "" end
    if tracker.name then return tracker.name end
    -- An Item Stacks tracker is named after its item, read live.
    if SAU.KindNeedsItem(tracker.kind) and tracker.itemId then
        return (SAU.DescribeItem(tracker.itemId))
    end
    return SAU.AutoName(tracker.kind, tracker.spellId, tracker.specs, tracker.homeSpec)
end

--------------------------------------------------------------------------------
-- Group CRUD (content writes)
--------------------------------------------------------------------------------

SAU.GROUP_SETTING_DEFAULTS = { spacing = 4, grow = "RIGHT", scale = 100 }

-- A new group's name: the first "Aura Group N" no group on the account holds,
-- counting from 1. Group ids share the trackers' id space, so naming by the id
-- (as the first build did) skipped every number a tracker had taken.
local function NextGroupName(store)
    local taken = {}
    for _, group in pairs(store.groups or {}) do
        if type(group.name) == "string" then taken[group.name] = true end
    end
    local n = 1
    while taken["Aura Group " .. n] do n = n + 1 end
    return "Aura Group " .. n
end

function SAU.CreateGroup(name)
    if not SAU.IsModuleActive() then
        return nil, SAU.ModuleOffMessage()
    end
    local store = SAU.EnsureStore()
    if not store then return nil, "profile not ready" end

    local defaultName = NextGroupName(store)
    local gid = AllocateId(store)
    store.groups[gid] = {
        name = (type(name) == "string" and name ~= "") and name or defaultName,
        settings = CopyTable(SAU.GROUP_SETTING_DEFAULTS),
        memberOrder = {},
        specs = SAU.DefaultSpecsForPlayer(),
    }
    SAU.Groups.ClaimForGroup(gid)
    SAU.Groups.LayoutGroup(gid)
    return gid
end

--- Deletes a group and every tracker in it. Members used to return to the
-- individual list, which left a group duplicated by mistake to be emptied by
-- hand one aura at a time.
function SAU.DeleteGroup(gid)
    local store = SAU.GetStore()
    local group = SAU.GetGroup(gid)
    if not group then return nil, "no such group" end

    -- DeleteTracker removes each id from memberOrder, so walk a copy.
    for _, trackerId in ipairs(CopyTable(group.memberOrder or {})) do
        local tracker = SAU.GetTracker(trackerId)
        if tracker and tracker.groupId == gid then
            SAU.DeleteTracker(trackerId)
        end
    end
    store.groups[gid] = nil
    SAU.Groups.ReleaseForGroup(gid)

    local positions = SAU.GetPositionStore(false)
    if positions then positions["g" .. gid] = nil end
    SAU.Groups.ApplyMembership()
    return true
end

function SAU.RenameGroup(gid, name)
    local group = SAU.GetGroup(gid)
    if not group or type(name) ~= "string" or name == "" then return nil, "bad rename" end
    group.name = name
    SAU.Groups.UpdateEditModeName(gid)
    return true
end

--- The group's ON/OFF switch, the shape of SetTrackerEnabled. IsGroupActive
-- reads it, so activation releases every member and the group frame, and the
-- reflow closes the layout behind them; ON claims them back.
function SAU.SetGroupEnabled(gid, enabled)
    local group = SAU.GetGroup(gid)
    if not group then return nil, "no such group" end
    group.enabled = not not enabled
    SAU.ReconcileActivation("enable:g" .. tostring(gid))
    if SAU.Groups then SAU.Groups.RequestReflow() end
    return true
end

--- Applies layout settings (spacing, grow direction, scale) to a group.
function SAU.SetGroupSettings(gid, changes)
    local group = SAU.GetGroup(gid)
    if not group then return nil, "no such group" end
    group.settings = group.settings or CopyTable(SAU.GROUP_SETTING_DEFAULTS)
    if changes.spacing ~= nil then
        local s = tonumber(changes.spacing)
        if s then group.settings.spacing = math.max(0, math.min(s, 100)) end
    end
    if changes.scale ~= nil then
        local s = tonumber(changes.scale)
        if s then group.settings.scale = math.max(25, math.min(s, 200)) end
    end
    if changes.grow ~= nil and SAU.Groups.VALID_GROW[changes.grow] then
        group.settings.grow = changes.grow
        -- A user-chosen direction is final: the first-member default below
        -- never overrides it.
        group.settings.growTouched = true
    end
    SAU.Groups.LayoutGroup(gid)
    return true
end

--- Restricts a group to a set of spec IDs. Members gate on their own list and
-- their group's, so a blocked group lays out zero members and hides its frame
-- outside Edit Mode (groups.lua).
--
-- Members keep their own lists. A group shared across classes holds auras
-- that exist for one class only, and no API names the class that owns a spell
-- this character lacks, so there is no telling which members a new class
-- should load. A content edit on a member loads it (LoadGroupedTrackerHere).
function SAU.SetGroupSpecs(gid, ids)
    local group = SAU.GetGroup(gid)
    if not group then return nil, "no such group" end
    group.specs = NormalizeSpecs(ids)
    SAU.ReconcileActivation("specs:g" .. tostring(gid))
    if SAU.Groups then SAU.Groups.RequestReflow() end
    return true
end

function SAU.ToggleGroupSpec(gid, specID)
    local group = SAU.GetGroup(gid)
    if not group then return nil, "no such group" end
    return SAU.SetGroupSpecs(gid, ToggledSpecs(group.specs, specID))
end

-- Starting grow direction from the group's first member: a horizontal bar
-- stacks DOWN to keep the bars apart; everything else, a vertical bar
-- included, reads best in a row growing RIGHT.
local function ApplyDefaultGrow(group, tracker)
    if group.settings and group.settings.growTouched then return end
    group.settings = group.settings or CopyTable(SAU.GROUP_SETTING_DEFAULTS)
    group.settings.grow = (tracker.shape == "bar") and "DOWN" or "RIGHT"
end

--- Moves a tracker into a group (at index, default the end), between groups,
-- within a group (reorder; index counts positions AFTER the removal), or out
-- of every group (gid = nil, the shell snaps to where the visual renders).
-- The single entry point drag-and-drop uses.
function SAU.SetTrackerGroup(trackerId, gid, index)
    local tracker = SAU.GetTracker(trackerId)
    if not tracker then return nil, "no such tracker" end
    local store = SAU.GetStore()
    local group = (gid ~= nil) and SAU.GetGroup(gid) or nil
    if gid ~= nil and not group then
        return nil, "no such group"
    end

    local oldGid = tracker.groupId
    if oldGid then
        local oldGroup = store and store.groups and store.groups[oldGid]
        if oldGroup and oldGroup.memberOrder then
            for i, id in ipairs(oldGroup.memberOrder) do
                if id == trackerId then
                    table.remove(oldGroup.memberOrder, i)
                    break
                end
            end
        end
    end

    if gid then
        group.memberOrder = group.memberOrder or {}
        local wasEmpty = #group.memberOrder == 0
        local at = tonumber(index) or (#group.memberOrder + 1)
        at = math.max(1, math.min(at, #group.memberOrder + 1))
        table.insert(group.memberOrder, at, trackerId)
        tracker.groupId = gid
        if wasEmpty then
            ApplyDefaultGrow(group, tracker)
        end
    else
        if oldGid then
            SAU.Groups.SnapShellToVisual(trackerId)
        end
        tracker.groupId = nil
    end

    SAU.Groups.ApplyMembership()
    return true
end

--- Duplicates a group and a copy of every member. The copies join the new
-- group in the same order; the new group lands offset from the source.
--
-- A copy made on a class the source loads in nowhere is the start of that
-- class's version of the group, so the group copy takes this character's
-- specs. Member copies keep the source's lists (SetGroupSpecs says why); a
-- member loads here when it is checked for this class or given a spell this
-- character has.
function SAU.DuplicateGroup(gid)
    local source = SAU.GetGroup(gid)
    if not source then return nil, "no such group" end
    local store = SAU.EnsureStore()
    if not store then return nil, "profile not ready" end

    local specs = source.specs and CopyTable(source.specs) or nil
    local playerClass = addon.GetClassTokenForUnit and addon.GetClassTokenForUnit("player") or nil
    if playerClass and not SAU.SpecsListClass(source.specs, playerClass) then
        local mine = SAU.DefaultSpecsForPlayer()
        -- Class data missing this early is not a reason to write an empty
        -- list: the source's specs beat a copy that loads nowhere.
        if #mine > 0 then
            specs = mine
        end
    end

    local newGid = AllocateId(store)
    local newGroup = {
        name = (source.name or NextGroupName(store)) .. " copy",
        enabled = source.enabled ~= false,
        settings = CopyTable(source.settings or SAU.GROUP_SETTING_DEFAULTS),
        memberOrder = {},
        specs = specs,
    }
    store.groups[newGid] = newGroup

    for _, memberId in ipairs(source.memberOrder or {}) do
        if SAU.GetTracker(memberId) then
            local newId = SAU.DuplicateTracker(memberId, true)
            if newId then
                local copy = SAU.GetTracker(newId)
                copy.groupId = newGid
                table.insert(newGroup.memberOrder, newId)
            end
        end
    end

    local positions = SAU.GetPositionStore(true)
    local sourcePos = positions and positions["g" .. gid]
    if positions and sourcePos then
        local copy = {}
        for layoutName, pos in pairs(sourcePos) do
            copy[layoutName] = { point = pos.point, x = (pos.x or 0) + 20, y = (pos.y or 0) - 20 }
        end
        positions["g" .. newGid] = copy
    end

    SAU.Groups.ClaimForGroup(newGid)
    SAU.Groups.ApplyMembership()
    return newGid
end

--- Repairs tracker/group cross-references. Normal writes keep both sides in
-- step; this guards against manual saved-variable edits and bugs, because a
-- dangling groupId hides the tracker from both panes of the Aura List.
function SAU.ValidateGroupData()
    local store = SAU.GetStore()
    if not store then return end
    local trackers = store.trackers or {}
    local groups = store.groups or {}

    -- A dangling groupId hides the tracker from both panes of the Aura List:
    -- it is filtered out of the individual column and its group is gone.
    for _, tracker in pairs(trackers) do
        local group = tracker.groupId ~= nil and groups[tracker.groupId] or nil
        if tracker.groupId ~= nil and not group then
            tracker.groupId = nil
        end
    end

    for gid, group in pairs(groups) do
        local order = group.memberOrder or {}
        local seen, cleaned = {}, {}
        for _, trackerId in ipairs(order) do
            local tracker = trackers[trackerId]
            if tracker and tracker.groupId == gid and not seen[trackerId] then
                seen[trackerId] = true
                table.insert(cleaned, trackerId)
            end
        end
        group.memberOrder = cleaned
        for trackerId, tracker in pairs(trackers) do
            if tracker.groupId == gid and not seen[trackerId] then
                table.insert(group.memberOrder, trackerId)
            end
        end
    end
end

--------------------------------------------------------------------------------
-- Profile / Edit Mode layout reconcile
--------------------------------------------------------------------------------

-- Switching Edit Mode layout switches profile, which no longer decides which
-- auras exist: the store is account-wide. What it can change is the module
-- toggle and the active layout name, so this re-runs activation and re-applies
-- positions last, because the LibEditMode layout callback and the AceDB profile
-- callback race on the same user action.
function SAU.ReconcileForActiveProfile(reason)
    local Engine = SAU.Engine
    if not Engine or not Engine.IsInitialized() then return end

    SAU.ValidateGroupData()
    -- Cheap when nothing is pending, and the PEW pass is skipped entirely while
    -- the module is off, so this is the second chance after it is turned on.
    SAU.ResolvePendingSpecStamps()
    SAU.ResolveTreeStamps()
    SAU.ReconcileActivation("reconcile:" .. tostring(reason))
    Engine.ApplyPositionsForActiveLayout()
    if Engine.Record then Engine.Record("reconcile", tostring(reason)) end
end

--- Claims every tracker that should be live and releases every one that should
-- not. With account-wide auras most records are gated out on any given
-- character, and a released tracker holds no pool entry and no container.
--
-- This is also what makes the ON/OFF pill work from a cold start: _ApplyStyling
-- early-returns without an active state, so a tracker that was never claimed
-- could not be switched on by a restyle alone.
function SAU.ReconcileActivation(reason)
    local Engine = SAU.Engine
    if not Engine or not Engine.IsInitialized() then return end

    local active = {}
    if SAU.IsModuleActive() then
        for trackerId, tracker in pairs(SAU.AllTrackers()) do
            -- Every tracker gets a component, loaded or not: the editor opens on
            -- unloaded auras too, and without a registered component its reads
            -- resolve to nil and its writes go nowhere. Linking (rather than
            -- EnsureComponentDB) leaves an unconfigured aura on the defaults
            -- proxy instead of materializing an empty styling table for it.
            SAU.RegisterTrackerComponent(trackerId)
            local comp = addon.Components and addon.Components[SAU.GetComponentId(trackerId)]
            if comp and not comp.db then addon:LinkComponent(comp) end
            if SAU.IsTrackerActive(trackerId, tracker) then
                active[trackerId] = tracker
            end
        end
    end

    Engine.ReleaseAllExcept(active)

    for trackerId in pairs(active) do
        Engine.ClaimForTracker(trackerId)
    end

    -- Groups after trackers: membership reparents claimed visuals.
    if SAU.Groups then SAU.Groups.ApplyAll() end

    if SAU._ApplyStyling then
        for trackerId, tracker in pairs(active) do
            SAU._ApplyStyling(trackerId, tracker)
        end
    end

    if Engine.Record then Engine.Record("activation", tostring(reason)) end
end

--- Re-runs the whole gate. Kept under its old name because the engine, the
-- editor, and the spec handler all call it.
function SAU.RebuildAll(reason)
    SAU.ReconcileActivation(reason or "rebuild")
end
