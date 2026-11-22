-- ItemPicker.lua - Bag item grid for the aura editor's Item Stacks kind
--
-- Lists one cell per item the bags hold when the picker is refreshed, with a
-- search box over the grid that narrows it by name. The cells and the scroll
-- region are the Cooldown Manager picker's (CDMPicker.lua). The list is read
-- once per refresh: it is the bags as they stood when the kind was picked,
-- and does not follow bag events while the editor is open.
local addonName, addon = ...

addon.UI = addon.UI or {}
addon.UI.ScootAuraItemPicker = {}
local ItemPicker = addon.UI.ScootAuraItemPicker

local SEARCH_DEBOUNCE_KEY = "auraItemPickerSearch"
local LOAD_DEBOUNCE_KEY = "auraItemPickerLoad"

local function IsSecret(v)
    return issecretvalue ~= nil and issecretvalue(v)
end

--------------------------------------------------------------------------------
-- The bags
--------------------------------------------------------------------------------

-- The last bag index held on the character: the backpack is 0, and the count
-- of equipped bag slots includes the reagent bag where the client has one.
local function LastBag()
    return _G.NUM_TOTAL_EQUIPPED_BAG_SLOTS or _G.NUM_BAG_SLOTS or 4
end

--- One entry per distinct item in the bags, alphabetical by name:
-- { itemId, name, icon, count, badge, loaded, tooltip }. `loaded` is false
-- for an item whose name the client has not loaded yet.
local function BuildEntries(showTooltip)
    local entries, byId = {}, {}
    local SAU = addon.ScootAuras
    local container = C_Container
    if not (SAU and container and container.GetContainerNumSlots and container.GetContainerItemInfo) then
        return entries
    end
    for bag = 0, LastBag() do
        local okN, slots = pcall(container.GetContainerNumSlots, bag)
        if okN and type(slots) == "number" and not IsSecret(slots) then
            for slot = 1, slots do
                local ok, info = pcall(container.GetContainerItemInfo, bag, slot)
                if ok and type(info) == "table" and not IsSecret(info) then
                    local itemId = info.itemID
                    if type(itemId) == "number" and not IsSecret(itemId) then
                        local stack = info.stackCount
                        if type(stack) ~= "number" or IsSecret(stack) then stack = 1 end
                        local entry = byId[itemId]
                        if entry then
                            entry.count = entry.count + stack
                        else
                            local name, icon = SAU.DescribeItem(itemId)
                            local loaded = C_Item.GetItemNameByID(itemId) ~= nil
                            entry = {
                                itemId = itemId,
                                name = name,
                                icon = icon,
                                count = stack,
                                loaded = loaded,
                                tooltip = showTooltip,
                            }
                            byId[itemId] = entry
                            entries[#entries + 1] = entry
                        end
                    end
                end
            end
        end
    end
    for _, entry in ipairs(entries) do
        entry.badge = tostring(entry.count)
    end
    table.sort(entries, function(a, b)
        local an, bn = a.name:lower(), b.name:lower()
        if an ~= bn then return an < bn end
        return a.itemId < b.itemId
    end)
    return entries
end

-- Blizzard's own item tooltip, with the ID line the spell cells carry.
local function ShowItemTooltip(cell, entry)
    GameTooltip:SetOwner(cell, "ANCHOR_RIGHT")
    GameTooltip:SetItemByID(entry.itemId)
    local comp = addon.Components and addon.Components.tooltip
    if not (comp and comp.db and comp.db.showTooltipIDs) then
        GameTooltip:AddDoubleLine("Item ID:", tostring(entry.itemId), 0.5, 0.5, 1.0, 1, 1, 1)
    end
    GameTooltip:Show()
end

--------------------------------------------------------------------------------
-- Public: attach the picker to a region
--------------------------------------------------------------------------------

--- Builds the search box and the grid inside `parent`. opts.onPick(itemId,
-- name, icon) fires on a cell click. Returns { Refresh = fn(), Redraw = fn() }:
-- Refresh re-reads the bags and clears the search, Redraw lays the list read
-- last out again under the current search.
function ItemPicker.Attach(parent, opts)
    local Controls = addon.UI.Controls
    local CDM = addon.UI.ScootAuraCDMPicker
    local onPick = opts and opts.onPick or function() end
    local CELL_W, CELL_H = CDM.CELL_W, CDM.CELL_H

    local picker = {}
    local entries = {}
    local widgets = {}

    -- The skin's search box height where it draws one from a template, the
    -- flat box's otherwise.
    local metric = Controls.Metrics().searchBox
    local searchH = (metric and metric.height) or 22
    local search = Controls:CreateSearchBox({
        parent = parent,
        width = 220,
        height = searchH,
        fontSize = 11,
        placeholder = "Search your bags...",
    })
    search:SetPoint("TOP", parent, "TOP", 0, 0)

    local scrollFrame, child = CDM.CreateScrollRegion(parent)
    scrollFrame:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, -(searchH + 10))
    scrollFrame:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 0, 0)

    local empty = Controls.CreateEmptyState({ parent = parent })
    if empty then
        empty:SetPoint("TOPLEFT", scrollFrame, "TOPLEFT", 0, 0)
        empty:SetPoint("BOTTOMRIGHT", scrollFrame, "BOTTOMRIGHT", 0, 0)
        empty:Hide()
    end

    local function Query()
        local text = search:GetText()
        if type(text) ~= "string" then return "" end
        return (text:match("^%s*(.-)%s*$") or ""):lower()
    end

    function picker.Redraw()
        CDM.HideTooltip()
        for _, w in ipairs(widgets) do
            w:Hide()
            w:SetParent(nil)
        end
        widgets = {}

        local query = Query()
        local shown = {}
        for _, entry in ipairs(entries) do
            if query == "" or entry.name:lower():find(query, 1, true) then
                shown[#shown + 1] = entry
            end
        end

        local width = child:GetWidth()
        if not width or width < CELL_W then width = parent:GetWidth() or 400 end
        local columns = math.max(3, math.floor(width / CELL_W))
        for i, entry in ipairs(shown) do
            local col = (i - 1) % columns
            local rowIdx = math.floor((i - 1) / columns)
            local cell = CDM.CreateCell(child, entry, function(_, picked)
                onPick(picked.itemId, picked.name, picked.icon)
            end)
            cell:SetPoint("TOPLEFT", child, "TOPLEFT", 4 + col * CELL_W, -4 - rowIdx * CELL_H)
            widgets[#widgets + 1] = cell
        end
        child:SetHeight(math.max(8 + math.ceil(#shown / columns) * CELL_H, 1))
        scrollFrame.ResetScroll()

        if empty then
            if #shown == 0 then
                empty:SetMessage(#entries == 0 and "Your bags are empty."
                    or "No item in your bags matches that search.")
                empty:Show()
            else
                empty:Hide()
            end
        end
    end

    local function ReadBags()
        entries = BuildEntries(ShowItemTooltip)
        -- An item the client has not loaded reads "Item <id>"; ask for it and
        -- read the bags again once, when the data has had time to arrive.
        local pending = false
        for _, entry in ipairs(entries) do
            if not entry.loaded and C_Item.RequestLoadItemDataByID then
                pcall(C_Item.RequestLoadItemDataByID, entry.itemId)
                pending = true
            end
        end
        return pending
    end

    function picker.Refresh()
        Controls.CancelDebounce(SEARCH_DEBOUNCE_KEY)
        search:SetText("")
        local pending = ReadBags()
        picker.Redraw()
        if pending then
            Controls.Debounce(LOAD_DEBOUNCE_KEY, 0.5, function()
                if not parent:IsVisible() then return end
                ReadBags()
                picker.Redraw()
            end)
        end
    end

    local editBox = search._editBox
    -- HookScript: the control's own OnTextChanged drives its placeholder.
    -- userInput alone, because the control re-asserts its text on show.
    editBox:HookScript("OnTextChanged", function(_, userInput)
        if not userInput then return end
        Controls.Debounce(SEARCH_DEBOUNCE_KEY, 0.15, picker.Redraw)
    end)
    -- The stock handler reverts to the text the box had when it took focus;
    -- a search box clears instead.
    editBox:SetScript("OnEscapePressed", function()
        Controls.CancelDebounce(SEARCH_DEBOUNCE_KEY)
        local had = search:GetText() ~= ""
        search:SetText("")
        search:ClearFocus()
        if had then picker.Redraw() end
    end)
    -- The clear button empties the box with no userInput.
    search:SetOnClear(function()
        Controls.CancelDebounce(SEARCH_DEBOUNCE_KEY)
        picker.Redraw()
    end)

    return picker
end

return ItemPicker
