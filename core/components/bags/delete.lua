--------------------------------------------------------------------------------
-- core/components/bags/delete.lua
-- The delete button: one small close button, Blizzard's x, that moves to the
-- top-right corner of the cell under the mouse, in either window. It is
-- parented to that cell, so it takes the window's scale and hides with it.
-- The setting showDelete turns it off.
--
-- It takes two clicks. At rest the x is gray. The first click arms it: the x
-- turns red and the cell takes a red wash. The second click picks the item up
-- and deletes it. Leaving the cell, moving to another cell, or the slot's item
-- changing puts it back to gray. The tooltip names the step.
--
-- An item the game guards with typed DELETE (Rare and above, not Heirloom,
-- the rule HandleDeleteItemConfirm applies) opens Blizzard's DELETE_GOOD_ITEM
-- dialog on the second click instead, with the item on the cursor; its cancel
-- puts the item back.
--
-- Delete Cheapest Item (the trash can in the window's header, window.lua)
-- ends in the same delete: it finds the stack in the held bags that sells for
-- the least, asks in a prompt on the bag window's top edge that shows its
-- icon, name and the stack's price worked out, and deletes it on Yes. Ignore
-- This Item puts the item on a list the search skips. The gear in the
-- prompt's title bar opens that list beside the prompt, each item with an x
-- that takes it off.
--------------------------------------------------------------------------------

local _, addon = ...

local Bags = addon.Bags

local Delete = {}
Bags.Delete = Delete

local SIZE = 14

local button
local target   -- the cell the button sits on
local armed    -- the item link the first click armed, on target

local function NeedsTypedConfirm(quality)
    if not quality or not Enum.ItemQuality then return false end
    return quality >= Enum.ItemQuality.Rare and quality ~= Enum.ItemQuality.Heirloom
end

local function ShowDialog(name, link)
    if StaticPopupDialogs and StaticPopupDialogs[name] then
        StaticPopup_Show(name, link)
        return true
    end
    return false
end

-- Set once the client has refused this addon's DeleteCursorItem. Forever
-- refused it on 17 November 2026, from a mouse click, on both delete paths,
-- until DeleteItem took the order noted in it. A refused call raises no Lua
-- error; the item is still on the cursor after it. From then on
-- the item is left on the cursor and the player is told to click the game
-- world, where the game asks to delete it in its own code.
local refused = false

local function AskForWorldClick()
    if UIErrorsFrame then
        UIErrorsFrame:AddMessage("Click the game world to delete the item on your cursor.", 1, 0.82, 0)
    end
end

--- True when the item was deleted on this call.
local function DeleteItem(bag, slot)
    local info = C_Container.GetContainerItemInfo(bag, slot)
    if not info or info.isLocked then return end
    -- The order another addon uses to delete on Forever: nothing between the
    -- click and the pickup, and no frame hidden before the delete. The cursor
    -- is cleared only when it holds something.
    if GetCursorInfo() then ClearCursor() end
    C_Container.PickupContainerItem(bag, slot)
    if not CursorHasItem() then return end

    if refused then
        AskForWorldClick()
        return
    end

    if NeedsTypedConfirm(info.quality) then
        local quest = C_Container.GetContainerItemQuestInfo and C_Container.GetContainerItemQuestInfo(bag, slot)
        local startsQuest = quest and quest.questID ~= nil
        if startsQuest and ShowDialog("DELETE_GOOD_QUEST_ITEM", info.hyperlink) then return end
        if ShowDialog("DELETE_GOOD_ITEM", info.hyperlink) then return end
        if ShowDialog("DELETE_ITEM", info.hyperlink) then return end
        ClearCursor()
        return
    end
    DeleteCursorItem()
    if CursorHasItem() then
        refused = true
        AskForWorldClick()
        return
    end
    return true
end

local function ItemLink(cell)
    local info = C_Container.GetContainerItemInfo(cell:GetBagID(), cell:GetID())
    return info and info.hyperlink, info
end

local function PaintStep()
    if not button then return end
    local isArmed = armed ~= nil
    for _, tex in ipairs({ button:GetNormalTexture(), button:GetPushedTexture(), button:GetHighlightTexture() }) do
        if tex then tex:SetDesaturated(not isArmed) end
    end
    button._wash:SetShown(isArmed)
end

local function ShowTooltip()
    if not button or not button:IsMouseOver() then return end
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    GameTooltip_SetTitle(GameTooltip, DELETE or "Delete", HIGHLIGHT_FONT_COLOR)
    if armed then
        GameTooltip_AddErrorLine(GameTooltip, "Click again to delete.")
    else
        GameTooltip_AddNormalLine(GameTooltip, "Click twice to delete.")
    end
    GameTooltip:Show()
end

local function OnClick()
    if not target then return end
    local link = ItemLink(target)
    if not link then
        Delete.Hide()
        return
    end
    if armed ~= link then
        armed = link
        PaintStep()
        ShowTooltip()
        return
    end
    local cell = target
    DeleteItem(cell:GetBagID(), cell:GetID())
    Delete.Hide()
end

local function Build()
    if button then return end
    button = CreateFrame("Button", nil, UIParent, "UIPanelCloseButtonNoScripts")
    button:SetSize(SIZE, SIZE)
    -- The armed wash over the cell: a texture of the button's, anchored to
    -- the cell, so it draws over the item's icon.
    local wash = button:CreateTexture(nil, "BACKGROUND")
    wash:SetColorTexture(0.9, 0.05, 0.05, 0.35)
    wash:Hide()
    button._wash = wash
    button:SetScript("OnClick", OnClick)
    button:SetScript("OnEnter", ShowTooltip)
    button:SetScript("OnLeave", function(self)
        if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
        Delete.MaybeHide()
    end)
    button:Hide()
end

--- Put the button on a cell that holds an item it can delete. Coming back to
--- the armed cell from its button keeps the step.
--- over: a frame of a higher strata lying on the cell (the Pick Lock overlay);
--- the button goes over it, so it still takes the mouse.
function Delete.Attach(cell, over)
    if Bags.Get("showDelete") == false then return end
    local link, info = ItemLink(cell)
    if not info or info.isLocked then
        Delete.Hide()
        return
    end
    Build()
    if cell ~= target or link ~= armed then armed = nil end
    target = cell
    button:SetParent(cell)
    if over then
        button:SetFrameStrata(over:GetFrameStrata())
        button:SetFrameLevel(over:GetFrameLevel() + 5)
    else
        button:SetFrameStrata(cell:GetFrameStrata())
        button:SetFrameLevel(cell:GetFrameLevel() + 5)
    end
    button:ClearAllPoints()
    button:SetPoint("TOPRIGHT", cell, "TOPRIGHT", 3, 3)
    button._wash:ClearAllPoints()
    button._wash:SetAllPoints(cell)
    PaintStep()
    button:Show()
end

function Delete.Hide()
    target = nil
    armed = nil
    if not button then return end
    if GameTooltip:GetOwner() == button then GameTooltip:Hide() end
    PaintStep()
    button:Hide()
end

--- Hide once the mouse is on neither the cell nor the button. A frame later,
--- so moving from the cell onto the button does not count as leaving.
function Delete.MaybeHide()
    C_Timer.After(0, function()
        if not button or not button:IsShown() then return end
        if button:IsMouseOver() then return end
        if target and target:IsMouseOver() then return end
        Delete.Hide()
    end)
end

--------------------------------------------------------------------------------
-- Delete Cheapest Item
--------------------------------------------------------------------------------

local LAST_HELD_BAG = (Constants and Constants.InventoryConstants and Constants.InventoryConstants.NumBagSlots) or 4

-- The ignore list: item ids the player told the prompt never to offer again.
-- Account-wide, beside the window's saved position.
local IGNORED_KEY = "bagsCheapestIgnored"

local function Ignored(create)
    local global = addon.db and addon.db.global
    if not global then return nil end
    if create and type(global[IGNORED_KEY]) ~= "table" then global[IGNORED_KEY] = {} end
    local list = global[IGNORED_KEY]
    return type(list) == "table" and list or nil
end

function Delete.IgnoredCount()
    local n = 0
    for _ in pairs(Ignored() or {}) do n = n + 1 end
    return n
end

function Delete.ClearIgnored()
    local list = Ignored()
    if list then wipe(list) end
end

--- The stack in the backpack and the held bags that sells for the least:
--- bag, slot, its container info, the stack's price and the price of one
--- item. Nil when no item has a
--- vendor price. An item with none is skipped, or the answer would always be
--- the hearthstone or a quest item. An ignored item is skipped. The reagent
--- bag and the keyring are left out: a slot freed there holds no ordinary item.
function Delete.FindCheapest()
    local ignored = Ignored() or {}
    local bestBag, bestSlot, bestInfo, bestTotal, bestUnit
    for bag = 0, LAST_HELD_BAG do
        for slot = 1, C_Container.GetContainerNumSlots(bag) or 0 do
            local info = C_Container.GetContainerItemInfo(bag, slot)
            if info and info.hyperlink and not info.isLocked and not info.hasNoValue
                    and not (info.itemID and ignored[info.itemID]) then
                local price = select(11, C_Item.GetItemInfo(info.hyperlink))
                if type(price) == "number" and price > 0 then
                    local total = price * math.max(1, info.stackCount or 1)
                    if not bestTotal or total < bestTotal then
                        bestBag, bestSlot, bestInfo, bestTotal, bestUnit = bag, slot, info, total, price
                    end
                end
            end
        end
    end
    return bestBag, bestSlot, bestInfo, bestTotal, bestUnit
end

local function MoneyText(amount)
    if GetMoneyString then return GetMoneyString(amount, true) end
    return tostring(amount)
end

-- The whole stack is deleted, so the line gives its price worked out: one
-- item's icon and price, times the count, equals the total, the total in
-- white and the working in gray. One item reads "Sells for" and its price.
local GRAY = "|cff9d9d9d"

local function PriceText(iconFileID, unit, stack, total)
    if stack <= 1 then return "Sells for " .. MoneyText(total) end
    local icon = iconFileID and ("|T" .. iconFileID .. ":14:14|t ") or ""
    return icon .. MoneyText(unit) .. GRAY .. "  \195\151 " .. stack .. "  =|r  " .. MoneyText(total)
end

-- The prompt: a frame of the bag window's, on its top edge, so it moves,
-- scales and hides with the window. DefaultPanelFlatTemplate is the bag
-- window's template without the portrait: the same border, title bar and
-- background. Named, because the template names its background after it.
-- Kept off addon.Dialogs: the bag window is in Blizzard's art, and
-- addon.Dialogs draws the skin's dialog in the middle of the screen.
local PROMPT_W, PROMPT_H = 320, 112
local PROMPT_PAD = 14
local TITLE_BAR = 21
local ICON_SIZE = 36
-- The window's portrait stands above its top left corner and reaches this
-- far along the top edge; the prompt starts past it.
local PORTRAIT_REACH = 60
-- How long the prompt waits for the bags to report a deleted slot empty.
local DELETE_WAIT = 2

local prompt
local offered   -- { bag, slot, link, itemID } of the stack the prompt shows
local list      -- the ignore list panel, a child of the prompt

local function HidePrompt()
    offered = nil
    -- Hidden by hand: a shown child would come back with the prompt.
    if list then list:Hide() end
    if prompt then prompt:Hide() end
end

--------------------------------------------------------------------------------
-- The ignore list: a panel beside the prompt, three prompts tall, that lists
-- the ignored items by name and scrolls. Each row shows the item's tooltip and
-- has an x that takes the item off the list.
-- Kept off addon.Controls.CreateScrollList: the panel is in Blizzard's art,
-- like the prompt and the bag window, and that list draws the settings skin.
--------------------------------------------------------------------------------

local LIST_W, LIST_H = PROMPT_W, PROMPT_H * 3
local ROW_H = 22
local ROW_ICON = 18
local GEAR_SIZE = 14

local refreshQueued

-- Sorted by name; an item the client has not loaded yet sorts last, by id,
-- until GET_ITEM_INFO_RECEIVED refreshes the list.
local function SortedIgnored()
    local entries = {}
    for itemID in pairs(Ignored() or {}) do
        local name = C_Item.GetItemNameByID(itemID)
        if not name and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(itemID) end
        entries[#entries + 1] = { itemID = itemID, name = name }
    end
    table.sort(entries, function(a, b)
        if a.name and b.name then
            if a.name ~= b.name then return a.name < b.name end
        elseif a.name or b.name then
            return a.name ~= nil
        end
        return a.itemID < b.itemID
    end)
    return entries
end

local function RefreshList()
    if not list or not list:IsShown() then return end
    local entries = SortedIgnored()
    list._scrollBox:SetDataProvider(CreateDataProvider(entries), ScrollBoxConstants.RetainScrollPosition)
    list._empty:SetShown(#entries == 0)
end

local function Unignore(itemID)
    local ignored = Ignored()
    if ignored and itemID then ignored[itemID] = nil end
    RefreshList()
    -- The item may now be the cheapest stack.
    if offered and not offered.deleted then Delete.PromptCheapest() end
end

local function BuildRow(row)
    row:SetHeight(ROW_H)
    local icon = row:CreateTexture(nil, "ARTWORK")
    icon:SetSize(ROW_ICON, ROW_ICON)
    icon:SetPoint("LEFT", row, "LEFT", 4, 0)
    row._icon = icon

    local remove = CreateFrame("Button", nil, row, "UIPanelCloseButtonNoScripts")
    remove:SetSize(18, 18)
    remove:SetPoint("RIGHT", row, "RIGHT", -2, 0)
    remove:SetScript("OnClick", function(self) Unignore(self:GetParent()._itemID) end)
    remove:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip_SetTitle(GameTooltip, "Stop Ignoring", HIGHLIGHT_FONT_COLOR)
        GameTooltip_AddNormalLine(GameTooltip, "Delete Cheapest Item can offer this item again.", true)
        GameTooltip:Show()
    end)
    remove:SetScript("OnLeave", GameTooltip_Hide)

    local name = row:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    name:SetPoint("LEFT", icon, "RIGHT", 6, 0)
    name:SetPoint("RIGHT", remove, "LEFT", -4, 0)
    name:SetJustifyH("LEFT")
    name:SetWordWrap(false)
    row._name = name

    local hl = row:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.08)

    row:SetScript("OnEnter", function(self)
        if not self._itemID then return end
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:SetItemByID(self._itemID)
        GameTooltip:Show()
    end)
    row:SetScript("OnLeave", GameTooltip_Hide)
end

local function InitRow(row, entry)
    if not row._name then BuildRow(row) end
    local itemID = entry.itemID
    row._itemID = itemID
    row._icon:SetTexture(C_Item.GetItemIconByID(itemID))
    row._name:SetText(entry.name or ("Item " .. itemID))
    local quality = C_Item.GetItemQualityByID(itemID)
    local color = quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality]
    if color then
        row._name:SetTextColor(color.r, color.g, color.b)
    else
        row._name:SetTextColor(1, 1, 1)
    end
end

local function BuildList()
    if list then return end
    list = CreateFrame("Frame", addon.Brand .. "BagWindowIgnoreList", prompt, "DefaultPanelFlatTemplate")
    list:SetSize(LIST_W, LIST_H)
    -- A strata above the window's MEDIUM and the Pick Lock overlays' HIGH:
    -- the list lies over the window, whose border sits at level 500 and
    -- whose cells sit above the list's background (level 0 in the template).
    list:SetFrameStrata("DIALOG")
    list:SetClampedToScreen(true)
    list:EnableMouse(true)
    if list.SetTitle then list:SetTitle("Ignored Items") end
    list:Hide()

    local scrollBox = CreateFrame("Frame", nil, list, "WowScrollBoxList")
    scrollBox:SetPoint("TOPLEFT", list, "TOPLEFT", 10, -(TITLE_BAR + 6))
    scrollBox:SetPoint("BOTTOMRIGHT", list, "BOTTOMRIGHT", -24, 8)
    local scrollBar = CreateFrame("EventFrame", nil, list, "MinimalScrollBar")
    scrollBar:SetPoint("TOPLEFT", scrollBox, "TOPRIGHT", 6, 0)
    scrollBar:SetPoint("BOTTOMLEFT", scrollBox, "BOTTOMRIGHT", 6, 0)
    local view = CreateScrollBoxListLinearView()
    view:SetElementExtent(ROW_H)
    view:SetElementInitializer("Button", InitRow)
    ScrollUtil.InitScrollBoxListWithScrollBar(scrollBox, scrollBar, view)
    list._scrollBox = scrollBox

    local empty = list:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    empty:SetPoint("CENTER", scrollBox, "CENTER")
    empty:SetText("No ignored items.")
    list._empty = empty

    -- Names that arrive late: one refresh a frame later covers a burst.
    Bags.component:On("GET_ITEM_INFO_RECEIVED", function()
        if refreshQueued or not list:IsShown() then return end
        refreshQueued = true
        C_Timer.After(0, function()
            refreshQueued = false
            RefreshList()
        end)
    end)
end

-- Beside the prompt on the right, on the left where the screen has no room.
-- Down from the prompt's top, up from its bottom where the screen has no room
-- below.
local function PlaceList()
    list:ClearAllPoints()
    local scale = prompt:GetEffectiveScale()
    local screenRight = UIParent:GetRight() * UIParent:GetEffectiveScale() / scale
    local right, top = prompt:GetRight(), prompt:GetTop()
    local side = (right and right + LIST_W > screenRight) and "LEFT" or "RIGHT"
    local other = side == "RIGHT" and "LEFT" or "RIGHT"
    if top and top - LIST_H < 0 then
        list:SetPoint("BOTTOM" .. other, prompt, "BOTTOM" .. side, 0, 0)
    else
        list:SetPoint("TOP" .. other, prompt, "TOP" .. side, 0, 0)
    end
end

local function ToggleList()
    BuildList()
    if list:IsShown() then
        list:Hide()
        return
    end
    PlaceList()
    list:Show()
    RefreshList()
end

-- The gear in the prompt's title bar, right corner: the same gear icon as
-- the bag window's header, at the size of the title bar.
local function BuildGear()
    local gear = CreateFrame("Button", nil, prompt)
    gear:SetSize(GEAR_SIZE, GEAR_SIZE)
    gear:SetPoint("TOPRIGHT", prompt, "TOPRIGHT", -7, -3)
    -- Above the template's border and title, which sit at fixed levels (the
    -- NineSlice at 500, the title at 510) and drew over a gear at the
    -- prompt's level plus a few.
    local title = prompt.TitleContainer or prompt.NineSlice
    gear:SetFrameLevel((title and title:GetFrameLevel() or prompt:GetFrameLevel()) + 5)
    local icon = gear:CreateTexture(nil, "ARTWORK")
    icon:SetAllPoints()
    icon:SetTexture("Interface/Icons/INV_Misc_Gear_01")
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    local hl = gear:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetTexture("Interface/Buttons/ButtonHilight-Square")
    hl:SetBlendMode("ADD")
    gear:SetScript("OnMouseDown", function() icon:SetPoint("TOPLEFT", 1, -1); icon:SetPoint("BOTTOMRIGHT", 1, -1) end)
    gear:SetScript("OnMouseUp", function() icon:SetAllPoints() end)
    gear:SetScript("OnClick", ToggleList)
    gear:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip_SetTitle(GameTooltip, "Ignored Items", HIGHLIGHT_FONT_COLOR)
        GameTooltip_AddNormalLine(GameTooltip,
            "The items Ignore This Item took out of the search. The x beside one puts it back.", true)
        GameTooltip:Show()
    end)
    gear:SetScript("OnLeave", GameTooltip_Hide)
end

local function PromptButton(label, onClick)
    local btn = CreateFrame("Button", nil, prompt, "UIPanelButtonTemplate")
    btn:SetText(label)
    local fs = btn:GetFontString()
    btn:SetSize(math.max(60, math.ceil((fs and fs:GetStringWidth() or 40) + 24)), 22)
    btn:SetScript("OnClick", onClick)
    return btn
end

local function BuildPrompt(window)
    if prompt then return end
    prompt = CreateFrame("Frame", addon.Brand .. "BagWindowDeletePrompt", window, "DefaultPanelFlatTemplate")
    prompt:SetSize(PROMPT_W, PROMPT_H)
    prompt:SetFrameLevel(window:GetFrameLevel() + 50)
    prompt:EnableMouse(true)
    if prompt.SetTitle then prompt:SetTitle("Delete this item?") end
    -- Closed with the window, it stays closed when the window opens again.
    prompt:SetScript("OnHide", HidePrompt)
    -- A press anywhere off the prompt and its ignore list closes it. A press
    -- on the trash can closes it too, and the trash can's click opens it again.
    Bags.component:On("GLOBAL_MOUSE_DOWN", function()
        if not prompt:IsShown() or prompt:IsMouseOver() then return end
        if list and list:IsShown() and list:IsMouseOver() then return end
        HidePrompt()
    end)
    prompt:Hide()
    BuildGear()

    -- The icon shows the item's tooltip.
    local icon = CreateFrame("Frame", nil, prompt)
    icon:SetSize(ICON_SIZE, ICON_SIZE)
    icon:SetPoint("TOPLEFT", prompt, "TOPLEFT", PROMPT_PAD, -(TITLE_BAR + 9))
    local tex = icon:CreateTexture(nil, "ARTWORK")
    tex:SetAllPoints()
    prompt._icon = tex
    -- The stack's count in the corner, as a bag slot draws it.
    local count = icon:CreateFontString(nil, "OVERLAY", "NumberFontNormal")
    count:SetPoint("BOTTOMRIGHT", icon, "BOTTOMRIGHT", -2, 2)
    count:SetJustifyH("RIGHT")
    prompt._count = count
    icon:SetScript("OnEnter", function(self)
        if not offered then return end
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:SetBagItem(offered.bag, offered.slot)
        GameTooltip:Show()
    end)
    icon:SetScript("OnLeave", GameTooltip_Hide)

    local name = prompt:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    name:SetPoint("TOPLEFT", icon, "TOPRIGHT", 8, -3)
    name:SetPoint("RIGHT", prompt, "RIGHT", -PROMPT_PAD, 0)
    name:SetJustifyH("LEFT")
    name:SetWordWrap(false)
    prompt._name = name

    local price = prompt:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    price:SetPoint("BOTTOMLEFT", icon, "BOTTOMRIGHT", 8, 3)
    price:SetJustifyH("LEFT")
    prompt._price = price

    -- The Yes click is the hardware event the delete needs. The slot is read
    -- again: the item may have moved while the prompt was open. After a
    -- delete the prompt stays up, and CheckPrompt offers the next stack once
    -- the bags report the slot empty. Anything else closes it: a Rare item
    -- has gone on to Blizzard's dialog.
    local yes = PromptButton(YES, function()
        local data = offered
        if not data or data.deleted then return end
        local info = C_Container.GetContainerItemInfo(data.bag, data.slot)
        if info and info.hyperlink == data.link and DeleteItem(data.bag, data.slot) then
            data.deleted = true
            C_Timer.After(DELETE_WAIT, function()
                if offered == data then HidePrompt() end
            end)
            return
        end
        HidePrompt()
    end)
    yes:SetPoint("BOTTOMLEFT", prompt, "BOTTOMLEFT", PROMPT_PAD, 10)

    local no = PromptButton(NO, HidePrompt)
    no:SetPoint("LEFT", yes, "RIGHT", 4, 0)

    -- Ignore puts the item on the list and offers the next cheapest.
    local ignore = PromptButton("Ignore This Item", function()
        local data = offered
        local ignored = Ignored(true)
        if data and data.itemID and ignored then ignored[data.itemID] = true end
        RefreshList()
        Delete.PromptCheapest()
    end)
    ignore:SetPoint("BOTTOMRIGHT", prompt, "BOTTOMRIGHT", -(PROMPT_PAD - 4), 10)
    ignore:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip_SetTitle(GameTooltip, "Ignore This Item", HIGHLIGHT_FONT_COLOR)
        GameTooltip_AddNormalLine(GameTooltip,
            "Never offer this item again. The gear on this prompt lists ignored items and puts them back.", true)
        GameTooltip:Show()
    end)
    ignore:SetScript("OnLeave", GameTooltip_Hide)
end

-- On the window's top edge at its left, past the portrait. Under the window
-- where the screen has no room above it.
local function PlacePrompt(window)
    prompt:ClearAllPoints()
    local top = window:GetTop()
    local screenTop = UIParent:GetTop() * UIParent:GetEffectiveScale() / window:GetEffectiveScale()
    if top and top + PROMPT_H > screenTop then
        prompt:SetPoint("TOPLEFT", window, "BOTTOMLEFT", 0, 0)
    else
        prompt:SetPoint("BOTTOMLEFT", window, "TOPLEFT", PORTRAIT_REACH, 0)
    end
end

--- Ask to delete the cheapest stack, or say that no item has a vendor price.
function Delete.PromptCheapest()
    local window = Bags.Window.Frame()
    if not window then return end
    local bag, slot, info, total, unit = Delete.FindCheapest()
    if not bag then
        HidePrompt()
        if UIErrorsFrame then
            UIErrorsFrame:AddMessage("No item with a vendor price to delete.", 1, 0.1, 0.1)
        end
        return
    end
    BuildPrompt(window)
    local stack = info.stackCount or 1
    prompt._icon:SetTexture(info.iconFileID)
    prompt._count:SetText(stack > 1 and stack or "")
    prompt._name:SetText(info.hyperlink)
    prompt._price:SetText(PriceText(info.iconFileID, unit, stack, total))
    PlacePrompt(window)
    prompt:Show()
    -- After Show: the prompt's OnHide clears it.
    offered = { bag = bag, slot = slot, link = info.hyperlink, itemID = info.itemID, count = info.stackCount }
end

--- Run on every refresh. When the offered stack has changed or left its
--- slot: offer the next one after a Yes, close the prompt otherwise.
function Delete.CheckPrompt()
    if not offered then return end
    local info = C_Container.GetContainerItemInfo(offered.bag, offered.slot)
    if info and info.hyperlink == offered.link and info.stackCount == offered.count then return end
    if offered.deleted then
        Delete.PromptCheapest()
    else
        HidePrompt()
    end
end
