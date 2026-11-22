--------------------------------------------------------------------------------
-- forever/unitframes/harness.lua
-- The game-facing half of an addon-owned unit frame: lifecycle, the secure
-- click child, combat-deferred work, and unit visibility.
--
-- Nothing here decides how a frame looks. The painter builds its widgets into
-- inst.frame and registers workers by name; this file decides when they are
-- allowed to run.
--
-- This is a second implementation of a shape that already works elsewhere in
-- the tree. It is written out rather than borrowed because the original is
-- welded to its own painter and its own config schema, and because two working
-- copies are what make the common file measurable instead of predicted. The
-- diff is the deliverable.
--------------------------------------------------------------------------------

local addonName, addon = ...

local Harness = {}
addon.UnitFrames.Harness = Harness

--------------------------------------------------------------------------------
-- Combat-deferred work
--------------------------------------------------------------------------------
-- The secure click child calls SetAllPoints on the outer frame, which makes the
-- frame anchor-protected: in combat, insecure code cannot move, resize or
-- rescale it. Its visibility is protected by the same relationship, because
-- hiding the parent would hide the protected child. So every worker that
-- touches protected state queues itself here and pays on PLAYER_REGEN_ENABLED.
--
-- Flags only, never values. The drain re-runs the worker, which recomputes from
-- whatever is true at drain time rather than replaying a stale argument.

local pendingRegen = {}
local regenActions = {}

-- Drained in this order: a restored position lands before the resize around it,
-- the Dynamic Layouts re-derive lands on both (its endpoints read the final
-- size), the watch settles before the visibility pass that trusts it, and the
-- Edit Mode stand-in paints last, onto a frame the pass before it has shown.
local REGEN_ORDER = {
    "position", "geometry", "dynamic", "click", "clickShown", "watch", "visibility", "preview",
}

local drainInst

drainInst = function(inst)
    local flags = pendingRegen[inst]
    if not flags then return end
    if InCombatLockdown() then
        -- Still in lockdown at drain time. Re-queue for the next edge rather
        -- than run protected work now.
        addon.Events.RunOutOfCombat(function() drainInst(inst) end, inst)
        return
    end
    -- Cleared before the workers run, so a worker's own re-queue starts a fresh
    -- flag set for the next cycle instead of being wiped by this one.
    pendingRegen[inst] = nil
    for _, name in ipairs(REGEN_ORDER) do
        if flags[name] and regenActions[name] then
            regenActions[name](inst)
        end
    end
end

--- Defer one named worker for this instance until combat drops.
function Harness.QueueRegen(inst, what)
    if not inst then return end
    local flags = pendingRegen[inst]
    if not flags then
        flags = {}
        pendingRegen[inst] = flags
    end
    flags[what] = true
    -- Keyed on the instance table, so repeat queues coalesce onto one drain
    -- that pays this instance's flags out in REGEN_ORDER.
    addon.Events.RunOutOfCombat(function() drainInst(inst) end, inst)
end

--- Bind a worker to a regen slot. The painter calls this for its own geometry.
function Harness.RegisterAction(name, fn)
    regenActions[name] = fn
end

--- What is still owed, for the state dump.
function Harness.PendingFlags(inst)
    return pendingRegen[inst]
end

--------------------------------------------------------------------------------
-- Visibility
--------------------------------------------------------------------------------

-- RegisterUnitWatch hands show and hide to Blizzard's secure manager, which is
-- the one channel that stays legal in combat for a frame whose visibility is
-- protected by the click child. The player unit always exists, so a player
-- frame never registers. Neither does a frame Edit Mode is holding on screen:
-- the manager would hide a targetless frame out from under the drag.
--
-- A frame whose show rule is more than "the unit exists" carries a macro
-- conditional in inst.visibilityDriver, and a state driver takes the watch's
-- place. The state driver is the same secure manager's other channel, equally
-- legal in combat.
local function unregister(inst)
    if inst.watchDriver then
        UnregisterStateDriver(inst.frame, "visibility")
    else
        UnregisterUnitWatch(inst.frame)
    end
    inst.watchRegistered = nil
    inst.watchUnit = nil
    inst.watchDriver = nil
end

function Harness.ApplyUnitWatch(inst)
    local frame = inst.frame
    if not frame then return end

    local wantWatch = inst.enabled and inst.unit ~= "player" and not inst.previewActive

    if InCombatLockdown() then
        -- Steady state needs nothing. Only a real transition queues.
        if (not wantWatch) == (not inst.watchRegistered)
            and (not wantWatch or inst.watchUnit == inst.unit) then
            return
        end
        Harness.QueueRegen(inst, "watch")
        return
    end

    if wantWatch then
        -- The manager resolves the unit from the watched frame itself, so the
        -- attribute has to be on the frame and not only on the click child.
        frame:SetAttribute("unit", inst.unit)
        local driver = inst.visibilityDriver
        if inst.watchRegistered and inst.watchDriver ~= driver then
            unregister(inst)
        end
        if driver then
            RegisterStateDriver(frame, "visibility", driver)
        else
            RegisterUnitWatch(frame)
        end
        inst.watchRegistered = true
        inst.watchUnit = inst.unit
        inst.watchDriver = driver
    elseif inst.watchRegistered then
        unregister(inst)
    end
end
regenActions.watch = Harness.ApplyUnitWatch

--- Camelot's own Show/Hide on the outer frame, for the enable transitions and
--- for the always-present player unit. Blocked in lockdown by the click child,
--- so a combat call queues a fresh visibility pass instead of dropping.
function Harness.SetShownSafe(inst, show)
    local frame = inst.frame
    if not frame then return end
    if frame:IsShown() == show then return end
    if InCombatLockdown() then
        Harness.QueueRegen(inst, "visibility")
        return
    end
    if show then frame:Show() else frame:Hide() end
end

function Harness.UpdateVisibility(inst)
    Harness.ApplyUnitWatch(inst)
    if inst.unit == "player" or not inst.watchRegistered then
        Harness.SetShownSafe(inst, inst.enabled and true or false)
    end
end
regenActions.visibility = function(inst) Harness.UpdateVisibility(inst) end

--------------------------------------------------------------------------------
-- The secure click child
--------------------------------------------------------------------------------

-- The fallback unit menu. SECURE_ACTIONS.togglemenu (SecureTemplates.lua)
-- picks a menu by what the unit is: the player, a vehicle, a pet, a player,
-- or the current target. An NPC in targettarget is none of those, so the
-- secure action opens nothing, and the restricted environment has no
-- UnitIsUnit to route around it. This menu opens from addon code, so it
-- carries only entries that are not protected: the unit's name and the raid
-- target icons. Set Focus and the other protected entries stay with
-- Blizzard's menus.
local RAID_ICON_FILE = "Interface\\TargetingFrame\\UI-RaidTargetingIcons"

-- A secret answer reads as no icon, which leaves every radio unchecked.
local function raidTargetIndex(unit)
    local ok, index = pcall(GetRaidTargetIndex, unit)
    if not ok or issecretvalue(index) then return 0 end
    return index or 0
end

local function addRaidTargetRadio(parent, unit, index)
    local text = index > 0 and _G["RAID_TARGET_" .. index] or RAID_TARGET_NONE or "None"
    local radio = parent:CreateRadio(text,
        function() return raidTargetIndex(unit) == index end,
        function()
            SetRaidTargetIcon(unit, index)
            return MenuResponse.Close
        end)
    -- Blizzard's layout (UnitPopupRaidTargetBaseMixin): the icon on the
    -- right, the label ending at it, and a size given by hand because of it.
    radio:AddInitializer(function(button)
        local icon = button:AttachTexture()
        icon:SetPoint("RIGHT")
        icon:SetSize(16, 16)
        if index > 0 then
            icon:SetTexture(RAID_ICON_FILE)
            icon:SetSpriteSheetCell(index, RAID_TARGET_TEXTURE_ROWS or 4, RAID_TARGET_TEXTURE_COLUMNS or 4)
        else
            icon:SetTexture("")
        end
        button.fontString:SetPoint("RIGHT", icon, "LEFT")
        return button.fontString:GetUnboundedStringWidth() + 60, 20
    end)
end

-- PostClick runs after the secure action. Blizzard's menu manager closes every
-- open menu on the mouse-down, so a menu open at the release is the one
-- togglemenu just opened. A right button bound to anything else (a click
-- binding, a spell) is left alone.
function Harness.OpenFallbackMenu(inst, click, button)
    if not (MenuUtil and MenuUtil.CreateContextMenu and Menu and Menu.GetManager) then return end
    if SecureButton_GetModifiedAttribute(click, "type", button) ~= "togglemenu" then return end
    if Menu.GetManager():IsAnyMenuOpen() then return end
    local unit = inst.unit
    if not UnitExists(unit) then return end
    MenuUtil.CreateContextMenu(click, function(_, root)
        local name = UnitName(unit)
        if type(name) == "string" and not issecretvalue(name) then
            root:CreateTitle(name)
        end
        local icons = root:CreateButton(RAID_TARGET_ICON or "Raid Target Icon")
        for index = 8, 1, -1 do
            addRaidTargetRadio(icons, unit, index)
        end
        addRaidTargetRadio(icons, unit, 0)
    end)
end

-- Click-enabled and motion-disabled, so a click targets the unit while hover
-- falls through to whatever sits under the frame. No mouse button is written
-- here beyond the two Blizzard's own loader sets, so the player's click
-- bindings are consulted first.
function Harness.ApplyClickAttributes(inst)
    local click = inst.clickButton
    if not click then return end
    if InCombatLockdown() then
        Harness.QueueRegen(inst, "click")
        return
    end
    -- Anchored here rather than at creation: SetAllPoints on the protected
    -- button is itself blocked in lockdown, so a frame born in combat pays its
    -- anchors and its attributes together on the drain. Idempotent out of it.
    click:SetAllPoints(inst.frame)
    if SecureUnitButton_OnLoad then
        SecureUnitButton_OnLoad(click, inst.unit)
    else
        click:RegisterForClicks("AnyUp")
        click:SetAttribute("*type1", "target")
        click:SetAttribute("unit", inst.unit)
    end
    -- togglemenu resolves the right unit menu on its own and opens it, so no
    -- menu-function attribute is needed. For a unit it cannot place it opens
    -- nothing, and the PostClick hook below opens the fallback instead.
    click:SetAttribute("*type2", "togglemenu")
    if not inst.menuFallbackHooked then
        inst.menuFallbackHooked = true
        click:HookScript("PostClick", function(self, button)
            Harness.OpenFallbackMenu(inst, self, button)
        end)
    end
    -- *type1 = "target" is the value the 12.0.7 guard in SecureUnitButton_OnClick
    -- refuses while a modifier is held; Small Fixes routes a modified left click
    -- through a delegate. No-op unless the player turned a modifier on.
    if addon.SmallFixes and addon.SmallFixes.ApplyModifierProxies then
        addon.SmallFixes.ApplyModifierProxies(click)
    end
end
regenActions.click = function(inst) Harness.ApplyClickAttributes(inst) end

-- Every instance this file made, both styles of every unit, parked or not.
local allInstances = setmetatable({}, { __mode = "k" })

-- A Small Fixes toggle re-applies the delegates on every click child; a write
-- in combat queues through ApplyClickAttributes like any other.
if addon.SmallFixes and addon.SmallFixes.RegisterClickRefresher then
    addon.SmallFixes.RegisterClickRefresher(function()
        for inst in pairs(allInstances) do
            Harness.ApplyClickAttributes(inst)
        end
    end)
end

--- The click child yields the mouse to the Edit Mode selection for as long as
--- Edit Mode is open, so a drag wins over a target click. Edit Mode opens and
--- closes in combat, and Hide and Show on the protected button are blocked
--- there, so this queues like every other protected worker.
function Harness.ApplyClickShown(inst)
    local click = inst.clickButton
    if not click then return end
    local want = not addon.EditMode.IsEditing()
    if click:IsShown() == want then return end
    if InCombatLockdown() then
        Harness.QueueRegen(inst, "clickShown")
        return
    end
    click:SetShown(want)
end
regenActions.clickShown = function(inst) Harness.ApplyClickShown(inst) end

--------------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------------

--- def = { unit, frameName, width, height, hitInsets, strataLevel,
---         visibilityDriver }
--- Returns the instance. The painter fills inst.frame and sets inst.enabled.
function Harness.New(def)
    local inst = {
        unit = def.unit,
        frameName = def.frameName,
        visibilityDriver = def.visibilityDriver,
        enabled = false,
    }

    -- A plain Frame, not a Button. The outer frame carries no mouse of its own:
    -- unit interactivity belongs to the secure child below, and leaving the
    -- insecure frame out of the hit test keeps the two from competing.
    local frame = CreateFrame("Frame", def.frameName, UIParent)
    frame:SetSize(def.width, def.height)
    local point = def.point or "CENTER"
    frame:SetPoint(point, UIParent, def.relPoint or point, def.x or 0, def.y or 0)
    frame:Hide()

    -- Strata and the mouse setting both go on before the click child exists.
    -- Once that child calls SetAllPoints the frame is protected, and these
    -- become combat-blocked writes on a frame that may already be in a fight.
    -- MEDIUM rather than HIGH, with an explicit level, because a child of
    -- UIParent otherwise lands at the floor of the band.
    addon.Strata.ApplyHUD(frame, def.strataLevel or 10)
    frame:EnableMouse(false)

    inst.frame = frame

    local click = CreateFrame("Button", def.frameName .. "Click", frame, "SecureUnitButtonTemplate")
    click:SetFrameLevel(frame:GetFrameLevel() + 1)
    click:SetMouseMotionEnabled(false)
    -- The insets ride the child, because the child is what holds the mouse. The
    -- vanilla frame puts them on its own button for the same reason: the art is
    -- a good deal smaller than the rect around it.
    if def.hitInsets then
        local h = def.hitInsets
        click:SetHitRectInsets(h.left, h.right, h.top, h.bottom)
    end
    inst.clickButton = click
    allInstances[inst] = true

    Harness.ApplyClickAttributes(inst)

    return inst
end
