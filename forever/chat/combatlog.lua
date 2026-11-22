--------------------------------------------------------------------------------
-- forever/chat/combatlog.lua
-- The combat log's quick buttons on the replica: one button per filter of
-- Blizzard's own Blizzard_CombatLog_Filters that Blizzard would show on its
-- bar ("My actions" and "What happened to me?" by default), above the combat
-- log twin while the Combat Log tab is selected.
--
-- Blizzard's bar, CombatLogQuickButtonFrame_Custom, is a child of
-- ChatFrame2Tab and is parked with the dock, and only ChatFrame2's OnShow
-- shows it, which never runs under the park. The look is Blizzard's
-- (Blizzard_CombatLog.xml, CombatLogQuickButtonTemplate and the bar's 0.7
-- black). The additional-filter dropdown is not copied; a filter that does
-- not fit the width is left off, as Blizzard's bar does.
--
-- The click. Forever forbids C_CombatLog.ApplyFilterSettings from addon code
-- (ClearEventFilters is protected; question 78, answered 16 November 2026),
-- so a Lua call to Blizzard_CombatLog_QuickButton_OnClick is never made here.
-- Each visible button is display only; over it sits a SecureActionButton of
-- type "click" whose clickbutton is Blizzard's own parked quick button, so the
-- player's click runs Blizzard's OnClick untainted. The secure buttons live on
-- their own UIParent child, placed by screen coordinates and never anchored
-- to the holder: a protected child or anchor would make the holder protected
-- and stop Dynamic Layouts and Edit Mode moving it in combat. The cost is the combat gap: the layer hides as combat
-- starts and is placed again when it ends, so the row takes no click in
-- combat.
--------------------------------------------------------------------------------

local addonName, addon = ...

local CR = addon.ChatReplica

local CombatLog = {}
CR.CombatLog = CombatLog

local OWNER = CR.OWNER

-- CombatLogQuickButtonFrame_Custom's size and Blizzard_CombatLog_Update_QuickButtons'
-- spacing: 3 from the left and between buttons, the text plus 13 wide, 20 high.
local BAR_HEIGHT = 24
local BAR_GAP = 3
local BUTTON_HEIGHT = 20
local BUTTON_PADDING = 13
local BUTTON_GAP = 3
local RESERVED_RIGHT = 31
local BLIZZARD_BUTTON = "CombatLogQuickButtonFrameButton"

local bar
local buttons = {}        -- the visible row, display only
local layer               -- the secure layer, a UIParent child
local clicks = {}         -- secure click buttons, one over each visible button
local hooked = false
local shownCount = 0
local placePending = false
local placedCount = 0
local unmatched = 0

local function filters()
    local store = _G.Blizzard_CombatLog_Filters
    if type(store) ~= "table" or type(store.filters) ~= "table" then return nil end
    return store
end

--- Blizzard's own ShowQuickButton rule, read here so a missing global
--- (the addon not loaded) never errors.
local function showsOnBar(filter)
    if type(filter) ~= "table" or not filter.hasQuickButton then return false end
    local display = filter.quickButtonDisplay
    if type(display) ~= "table" then return false end
    if IsInRaid() then return display.raid and true or false end
    if IsInGroup() then return display.party and true or false end
    return display.solo and true or false
end

local function isCombatLog(entry)
    local combatLog = _G.COMBATLOG
    return entry ~= nil and combatLog ~= nil and entry.source == combatLog
end

--- Blizzard's parked quick button for a filter: its buttons are numbered in
--- bar order and carry the filter's index as their ID.
local function blizzardButtonFor(filterIndex)
    local i = 1
    while true do
        local b = _G[BLIZZARD_BUTTON .. i]
        if not b then return nil end
        if b:GetID() == filterIndex then return b end
        i = i + 1
    end
end

--------------------------------------------------------------------------------
-- The visible row
--------------------------------------------------------------------------------

local function isCurrent(button)
    local store = filters()
    local settings = _G.Blizzard_CombatLog_CurrentSettings
    local isTemp = type(settings) == "table" and settings.isTemp
    return store ~= nil and button.filterIndex ~= nil and store.currentFilter == button.filterIndex and not isTemp
end

local function paintHighlight(button)
    if button.hovered or isCurrent(button) then
        button:LockHighlight()
    else
        button:UnlockHighlight()
    end
end

local function createButton(i)
    local name = (addon.Brand or "Camelot") .. "ChatCombatLogButton" .. tostring(i)
    local button = CreateFrame("Button", name, bar)
    button:SetHeight(BUTTON_HEIGHT)
    button:SetNormalFontObject(_G.GameFontDisable)
    button:SetHighlightFontObject(_G.GameFontHighlight)
    button:SetText(" ")
    -- The secure layer takes the mouse; this one only draws.
    button:EnableMouse(false)
    buttons[i] = button
    return button
end

local function selectedEntry()
    return CR.Display and CR.Display.Selected()
end

--- The combat log twin's top: below the bar while the bar shows, else the
--- holder's top as every other twin.
local function anchorTwin(entry, withBar)
    local twin = entry and entry.twin
    local holder = CR.Style.Frame()
    if not (twin and holder) then return end
    twin:ClearAllPoints()
    twin:SetPoint("TOPLEFT", holder, "TOPLEFT", 0, withBar and -(BAR_HEIGHT + BAR_GAP) or 0)
    twin:SetPoint("BOTTOMRIGHT", holder, "BOTTOMRIGHT", 0, 0)
end

--------------------------------------------------------------------------------
-- The secure layer
--------------------------------------------------------------------------------

local function onClickEnter(click)
    local visual = click.visual
    if not visual then return end
    visual.hovered = true
    paintHighlight(visual)
    if GameTooltip and type(visual.tooltip) == "string" and visual.tooltip ~= "" then
        GameTooltip:SetOwner(click, "ANCHOR_TOPLEFT")
        GameTooltip:SetText(visual.tooltip, nil, nil, nil, nil, true)
        GameTooltip:Show()
    end
end

local function onClickLeave(click)
    local visual = click.visual
    if visual then
        visual.hovered = false
        paintHighlight(visual)
    end
    if GameTooltip then GameTooltip:Hide() end
end

local function createClick(i)
    local name = (addon.Brand or "Camelot") .. "ChatCombatLogClick" .. tostring(i)
    local click = CreateFrame("Button", name, layer, "SecureActionButtonTemplate")
    click:RegisterForClicks("AnyUp")
    click:SetAttribute("type", "click")
    -- A mouse click arrives as an up; pinned so the cast-on-down setting
    -- never swallows it (micro.lua's twin).
    click:SetAttribute("useOnKeyDown", false)
    click:SetScript("OnEnter", onClickEnter)
    click:SetScript("OnLeave", onClickLeave)
    clicks[i] = click
    return click
end

local function hideLayer()
    if not layer or InCombatLockdown() then return end
    layer:Hide()
    placedCount = 0
end

--- Each secure button over its visible button, by screen rect in UIParent's
--- space, its clickbutton Blizzard's own. Out of combat only.
local function placeNow()
    placePending = false
    if not layer or InCombatLockdown() then return end
    if not (bar and bar:IsVisible()) then
        hideLayer()
        return
    end
    local uiScale = UIParent:GetEffectiveScale()
    local used = 0
    unmatched = 0
    for i = 1, shownCount do
        local visual = buttons[i]
        local blizz = visual and visual.filterIndex and blizzardButtonFor(visual.filterIndex)
        local left, bottom, width, height = visual:GetRect()
        if blizz and left and uiScale > 0 then
            used = used + 1
            local click = clicks[used] or createClick(used)
            local s = visual:GetEffectiveScale() / uiScale
            click:SetAttribute("clickbutton", blizz)
            click.visual = visual
            click:ClearAllPoints()
            click:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", left * s, bottom * s)
            click:SetSize(width * s, height * s)
            click:Show()
        else
            unmatched = unmatched + 1
        end
    end
    for i = used + 1, #clicks do
        clicks[i]:Hide()
        clicks[i].visual = nil
    end
    placedCount = used
    layer:SetShown(used > 0)
end

--- Coalesced to the next frame, after the holder's own layout has run.
local function place()
    if placePending then return end
    placePending = true
    C_Timer.After(0, placeNow)
end

--------------------------------------------------------------------------------
-- Refresh
--------------------------------------------------------------------------------

--- Rebuild the row from Blizzard's filters: names, widths, which filter is
--- current. The bar shows only over the selected combat log twin.
function CombatLog.Refresh()
    if not bar then return end
    local entry = selectedEntry()
    local store = filters()
    if not (store and isCombatLog(entry)) then
        bar:Hide()
        shownCount = 0
        hideLayer()
        return
    end

    local maxWidth = bar:GetWidth() - RESERVED_RIGHT
    local used, total, fits = 0, 0, true
    for index, filter in ipairs(store.filters) do
        if fits and showsOnBar(filter) then
            local button = buttons[used + 1] or createButton(used + 1)
            button:SetText(type(filter.name) == "string" and filter.name or ("Filter " .. index))
            local width = button:GetTextWidth() + BUTTON_PADDING
            total = total + width
            if total <= maxWidth or used == 0 then
                used = used + 1
                button.filterIndex = index
                button.tooltip = filter.tooltip
                button:SetWidth(width)
                button:ClearAllPoints()
                if used > 1 then
                    button:SetPoint("LEFT", buttons[used - 1], "RIGHT", BUTTON_GAP, 0)
                else
                    button:SetPoint("LEFT", bar, "LEFT", BUTTON_GAP, 0)
                end
                paintHighlight(button)
                button:Show()
            else
                fits = false
            end
        end
    end
    for i = used + 1, #buttons do
        buttons[i]:Hide()
        buttons[i].filterIndex = nil
    end
    shownCount = used
    bar:SetShown(used > 0)
    anchorTwin(entry, used > 0)
    place()
end

--- The tab strip picked a window: the bar follows the combat log, and a
--- combat log twin left behind takes back the full holder.
function CombatLog.OnSelect(entry, previous)
    if previous and isCombatLog(previous) and not isCombatLog(entry) then
        anchorTwin(previous, false)
    end
    CombatLog.Refresh()
end

local function hookBlizzard()
    if hooked then return end
    if type(_G.Blizzard_CombatLog_Update_QuickButtons) ~= "function" then return end
    hooksecurefunc("Blizzard_CombatLog_Update_QuickButtons", CombatLog.Refresh)
    hooked = true
end

--- The bar on the holder, inside its top edge where Blizzard's sits over
--- ChatFrame2; the secure layer on UIParent; the events that change which
--- buttons show or where the layer stands.
function CombatLog.Build(holder)
    if bar or not holder then return end
    bar = CreateFrame("Frame", nil, holder)
    bar:SetHeight(BAR_HEIGHT)
    bar:SetPoint("TOPLEFT", holder, "TOPLEFT", 0, 0)
    bar:SetPoint("TOPRIGHT", holder, "TOPRIGHT", 0, 0)
    bar:SetFrameLevel(holder:GetFrameLevel() + 5)
    local bg = bar:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0, 0, 0, 0.7)
    bar:SetScript("OnSizeChanged", function() CombatLog.Refresh() end)
    bar:SetScript("OnShow", place)
    bar:SetScript("OnHide", hideLayer)
    bar:Hide()

    layer = CreateFrame("Frame", nil, UIParent)
    layer:SetFrameStrata(holder:GetFrameStrata())
    layer:SetFrameLevel(holder:GetFrameLevel() + 20)
    layer:SetAllPoints(UIParent)
    layer:EnableMouse(false)
    layer:Hide()

    -- The holder is Camelot's own: hooks on its methods follow every move
    -- Edit Mode, the store and Dynamic Layouts make.
    for _, method in ipairs({ "SetPoint", "ClearAllPoints", "SetScale", "SetSize", "SetWidth", "SetHeight" }) do
        hooksecurefunc(holder, method, place)
    end

    hookBlizzard()
    addon.Events.On(OWNER, "GROUP_ROSTER_UPDATE", function() CombatLog.Refresh() end)
    addon.Events.On(OWNER, "UI_SCALE_CHANGED", place)
    addon.Events.On(OWNER, "DISPLAY_SIZE_CHANGED", place)
    -- Combat: the layer cannot follow a holder Dynamic Layouts moves, so it
    -- leaves before the lockdown begins and comes back after it ends.
    addon.Events.On(OWNER, "PLAYER_REGEN_DISABLED", hideLayer)
    addon.Events.On(OWNER, "PLAYER_REGEN_ENABLED", place)
    addon.Events.On(OWNER, "ADDON_LOADED", function(_, name)
        if name == "Blizzard_CombatLog" then
            hookBlizzard()
            C_Timer.After(0, CombatLog.Refresh)
        end
    end)
    CombatLog.Refresh()
end

--- A line for /camelot chat.
function CombatLog.Describe(push)
    local store = filters()
    push("  combat log bar: %s, %d buttons, filters %s, current %s, hooked %s; click layer %s, %d placed, %d without a Blizzard button",
        bar and (bar:IsShown() and "shown" or "hidden") or "unbuilt", shownCount,
        store and tostring(#store.filters) or "absent", store and tostring(store.currentFilter) or "-",
        tostring(hooked), layer and (layer:IsShown() and "shown" or "hidden") or "unbuilt", placedCount, unmatched)
end
