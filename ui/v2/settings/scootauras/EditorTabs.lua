-- EditorTabs.lua - Styling tab bodies for the ScootAura editor
--
-- Generalized from the retired Class Auras renderer's per-aura tabs. Every body reads
-- and writes through ctx (draft-aware), never through component helpers
-- directly, so the same tabs serve a materialized tracker and an unsaved
-- draft.
--
-- ctx = {
--   get(key)              -> value        (draft table or component db)
--   setAndApply(key, v)                   (writes + restyles when live)
--   refresh()                             (deferred editor re-render; use for
--                                          sets that add, remove, or disable
--                                          other rows)
--   refreshPreview()                      (preview-only re-render; use for
--                                          value edits, so the tab body is
--                                          not rebuilt under the cursor)
--   shape()               -> "icon"|"bar"|"shape"|"text"|"icontext"|"icons"
--   kind()                -> "buff"|"debuff"|"buffstacks"|"debuffstacks"|"missingbuff"|
--                            "classpower"|"classresource"|"cooldown"|"reactive"|
--                            "weaponbuff"|"itemstacks"
--   missingVisual()       -> resolved missing-state token, "none" when unset
--   showWhen()            -> "always"|"oncooldown"|"ready" (the Spell Cooldown kind),
--                            "usable"|"always" (the Reactive Ability kind),
--                            "always"|"desat"|"held" (the Item Stacks kind, at a count of 0)
-- }
local addonName, addon = ...

addon.UI = addon.UI or {}
addon.UI.Settings = addon.UI.Settings or {}
addon.UI.Settings.ScootAuraEditorTabs = {}

local Tabs = addon.UI.Settings.ScootAuraEditorTabs

local OUTSIDE_ANCHOR_VALUES = { LEFT = "Left", RIGHT = "Right", ABOVE = "Above", BELOW = "Below" }
local OUTSIDE_ANCHOR_ORDER = { "LEFT", "RIGHT", "ABOVE", "BELOW" }
-- A vertical bar's inside name reads along the bar, so its inside list is
-- the bar's two ends and the middle (SAU.VerticalNameAnchor).
local VERTICAL_INSIDE_VALUES = { TOP = "Top of Bar", CENTER = "Center of Bar", BOTTOM = "Bottom of Bar" }
local VERTICAL_INSIDE_ORDER = { "TOP", "CENTER", "BOTTOM" }

-- Text placement inside the host: the nine points; stack text outside: the
-- eight edges and corners. Both are the shared catalogs.
local INSIDE = addon.Catalogs.Anchor9
local OUTSIDE_8 = addon.Catalogs.Anchor8

--------------------------------------------------------------------------------
-- Copy keys: what each tab writes, for the editor's copy-to-group button
--------------------------------------------------------------------------------

-- BuildTabSet returns, beside the tabs and their builders, the styling keys
-- each tab shows for the ctx's kind and shape; the editor copies a tab onto
-- the group members whose same tab shows the key too. Each list sits beside
-- the builder it mirrors, and a row added to a tab is added to its list.

-- Never copied: a member's hide toggles are its own, and Show Icon decides
-- whether a bar is a target at all rather than travelling with the tab.
Tabs.NEVER_COPY = { hideText = true, hideStackText = true, hideNameText = true, barShowIcon = true }

-- Two tabs are another tab relabelled for a kind, on the same keys.
local TAB_FAMILY = { spellName = "auraName", charges = "stacks", count = "stacks" }

function Tabs.TabFamily(tabKey)
    return TAB_FAMILY[tabKey] or tabKey
end

-- A tab's key list, resolved: a list, or a function of ctx where the keys
-- follow a value or the shape.
function Tabs.TabKeys(keySets, tabKey, ctx)
    local keys = keySets and keySets[tabKey]
    if type(keys) == "function" then return keys(ctx) end
    return keys or {}
end

-- A key list from lists and single keys, in order; a nil part is skipped.
local function Keys(...)
    local out = {}
    for i = 1, select("#", ...) do
        local part = select(i, ...)
        if type(part) == "table" then
            for _, k in ipairs(part) do out[#out + 1] = k end
        elseif part then
            out[#out + 1] = part
        end
    end
    return out
end

local function ColorGet(ctx, key, fallback)
    return function()
        local c = ctx.get(key)
        if type(c) == "table" then
            return c[1] or 1, c[2] or 1, c[3] or 1, c[4] or 1
        end
        local f = fallback or { 1, 1, 1, 1 }
        return f[1], f[2], f[3], f[4]
    end
end

local function ColorSet(ctx, key)
    return function(r, g, b, a)
        ctx.setAndApply(key, { r, g, b, a })
        ctx.refreshPreview()
    end
end

-- Standalone X/Y offset pair over two flat ctx keys
local function AddCtxOffsetPair(tabBuilder, ctx, keyX, keyY)
    tabBuilder:AddOffsetPair({
        range = 50, minLabel = "-50", maxLabel = "+50",
        get = function(axis) return ctx.get(axis == "x" and keyX or keyY) end,
        set = function(axis, v) ctx.setAndApply(axis == "x" and keyX or keyY, v) end,
        apply = ctx.refreshPreview,
    })
end

--------------------------------------------------------------------------------
-- Icon tab (icon trackers always; bar trackers behind the Show Icon toggle)
--------------------------------------------------------------------------------

-- The Icon tab's controls serve a bar only while its icon is in use: Show
-- Icon on, or a bar-icon missing visual, which paints the centered icon from
-- the same settings (underlay.lua). An icon or shape tracker always.
local function IconInUse(ctx)
    if not addon.ScootAuras.IsBarShape(ctx.shape()) then return true end
    if ctx.get("barShowIcon") then return true end
    local traits = ctx.missingVisual
        and addon.ScootAuras.MissingVisualTraits(ctx.missingVisual())
    return (traits and traits.art == "baricon") and true or false
end

-- Copy keys for the Icon tab. Empty while the icon is not in use, so such a
-- bar is neither a source nor a target; the side and gap row exists only
-- with Show Icon on.
local function IconTabKeys(ctx)
    if not IconInUse(ctx) then return {} end
    local keys = { "iconSize", "iconShape", "borderStyle", "borderThickness", "borderInsetH", "borderInsetV",
        "borderTintEnable", "borderTintColor" }
    if addon.ScootAuras.IsBarShape(ctx.shape()) and ctx.get("barShowIcon") then
        keys[#keys + 1] = "barIconSide"
        keys[#keys + 1] = "barIconGap"
    end
    if ctx.kind and addon.ScootAuras.KindUsesCooldownArt(ctx.kind()) then
        keys[#keys + 1] = "cooldownDesaturate"
        if not addon.ScootAuras.KindWatchesUsable(ctx.kind()) then
            keys[#keys + 1] = "cooldownHeldGlow"
        end
    end
    return keys
end

function Tabs.BuildIconTab(tabBuilder, ctx)
    local Helpers = addon.UI.Settings.Helpers
    local isBar = addon.ScootAuras.IsBarShape(ctx.shape())

    if ctx.kind and addon.ScootAuras.KindUsesCooldownArt(ctx.kind()) then
        -- The Spell Cooldown kind: the icon grays while the spell cools, the
        -- Cooldown Manager look, through a boolean curve on the cooldown
        -- object so it holds in combat. On the Reactive Ability kind the
        -- same key also grays the icon while the spell cannot be cast, which
        -- is what "Always" shows in place of hiding it.
        local reactive = addon.ScootAuras.KindWatchesUsable(ctx.kind())
        tabBuilder:AddToggle({
            label = reactive and "Desaturate while not Ready" or "Desaturate while on Cooldown",
            description = reactive and "Gray the icon while the ability is unusable or on cooldown."
                or "Gray the icon while the spell is on cooldown.",
            get = function() return ctx.get("cooldownDesaturate") ~= false end,
            set = function(v) ctx.setAndApply("cooldownDesaturate", v and true or false) end,
        })
        -- The Spell Cooldown kind alone: the proc glow while the cooldown
        -- waits on the spell's own buff (Nature's Swiftness, Cold Blood).
        if not reactive then
            tabBuilder:AddToggle({
                label = "Glow while Active",
                get = function() return ctx.get("cooldownHeldGlow") ~= false end,
                set = function(v) ctx.setAndApply("cooldownHeldGlow", v and true or false) end,
            })
        end
    end

    if isBar then
        tabBuilder:AddToggle({
            label = "Show Icon",
            description = "Show the aura's icon beside the bar.",
            emphasized = true,
            get = function() return ctx.get("barShowIcon") or false end,
            set = function(v)
                ctx.setAndApply("barShowIcon", v)
                ctx.refresh()   -- gates the icon controls and the side/gap row
            end,
        })
    end

    if isBar and ctx.get("barShowIcon") then
        -- The bar is the anchor; these place the icon beside it. One scaffold
        -- row: the icon-position mini selector and the gap mini slider. Show
        -- Icon rebuilds the tab, so the row is simply absent while the icon
        -- is off.
        local content = tabBuilder._scrollContent
        local Controls = addon.UI.Controls
        local theme = addon.UI.Theme
        local dimR, dimG, dimB
        if tabBuilder._useLightDim then
            dimR, dimG, dimB = theme:GetDimTextLightColor()
        else
            dimR, dimG, dimB = theme:GetDimTextColor()
        end
        local row = CreateFrame("Frame", nil, content)
        -- One key for both orientations (SAU.BarIconSide): a vertical bar
        -- stands on its icon or hangs from it.
        local vertical = ctx.shape() == "vbar"
        local sideOpts = {
            values = vertical and { BOTTOM = "Below the Bar", TOP = "Above the Bar" }
                or { LEFT = "Left of Bar", RIGHT = "Right of Bar" },
            order = vertical and { "BOTTOM", "TOP" } or { "LEFT", "RIGHT" },
            get = function()
                return addon.ScootAuras.BarIconSide({ barIconSide = ctx.get("barIconSide") }, vertical)
            end,
            set = function(v) ctx.setAndApply("barIconSide", v) ctx.refreshPreview() end,
        }
        local _, slotFrames = Controls.BuildSlotRow(row, {
            rowWidth = (tabBuilder._rowWidth and tabBuilder._rowWidth > 0)
                and tabBuilder._rowWidth or (content:GetWidth() or 0),
            dimColor = { dimR, dimG, dimB },
            slots = {
                { kind = "selector", label = "Icon Position", need = Controls.MiniSelectorNeed(sideOpts) },
                { kind = "slider", label = "Bar/Icon Gap" },
            },
        })
        local sideSel = Controls._CreateMiniSelector(sideOpts, slotFrames[1], theme, tabBuilder._useLightDim)
        sideSel:SetAllPoints(slotFrames[1])
        local gapSlider = Controls._CreateMiniSlider({
            min = 0, max = 30, step = 1,
            get = function() return ctx.get("barIconGap") or 2 end,
            set = function(v) ctx.setAndApply("barIconGap", v) ctx.refreshPreview() end,
        }, slotFrames[2], theme, tabBuilder._useLightDim)
        gapSlider:SetAllPoints(slotFrames[2])
        row.Cleanup = function()
            if sideSel._syncLockTimer then sideSel._syncLockTimer:Cancel() end
            if sideSel._dropdown then sideSel._dropdown:Destroy() end
        end
        tabBuilder:PlaceCustom(row, { fullBleed = true, dividerAfter = true })
    end

    local function iconControlsDisabled()
        return not IconInUse(ctx)
    end

    tabBuilder:AddSlider({
        label = "Icon Size",
        description = "Base size of the icon in pixels.",
        min = 16, max = 64, step = 1,
        get = function() return ctx.get("iconSize") or 32 end,
        set = function(v) ctx.setAndApply("iconSize", v) ctx.refreshPreview() end,
        minLabel = "16", maxLabel = "64",
        disabled = iconControlsDisabled,
    })

    tabBuilder:AddSlider({
        label = "Icon Shape",
        description = "Adjust icon aspect ratio. Center = square icons.",
        min = -67, max = 67, step = 1,
        get = function() return ctx.get("iconShape") or 0 end,
        set = function(v) ctx.setAndApply("iconShape", v) ctx.refreshPreview() end,
        minLabel = "Wide", maxLabel = "Tall",
        disabled = iconControlsDisabled,
    })

    local get, set = Helpers.CreateIconBorderAccessors(ctx.get, ctx.setAndApply, "border")
    tabBuilder:AddIconBorderBlock({
        get = get, set = set, apply = ctx.refreshPreview,
        refresh = ctx.refresh,   -- the thickness row appears per style
        disabled = iconControlsDisabled,
        style = { prefixEntries = { { "none", "None" } }, default = "none", description = "Choose the visual style for icon borders." },
        tint = { description = "Apply a custom tint color to the icon border." },
        thickness = { description = "Thickness of the border in pixels." },
    })

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Bar tab
--------------------------------------------------------------------------------

-- Copy keys for the Bar tabs below: the size row, the style and border
-- blocks, and each builder's own rows.
local BAR_SIZE_KEYS = { "barWidth", "barHeight" }
local BAR_STYLE_KEYS = {
    "barForegroundTexture", "barForegroundColorMode", "barForegroundTint",
    "barBackgroundTexture", "barBackgroundColorMode", "barBackgroundTint", "barBackgroundOpacity",
    "barBorderStyle", "barBorderHiddenEdges", "barBorderTintEnable", "barBorderTintColor",
    "barBorderThickness", "barBorderInsetH", "barBorderInsetV",
}
local BAR_TAB_KEYS = Keys(BAR_SIZE_KEYS, "barFillMode", "barLockCadence", BAR_STYLE_KEYS)
local COOLDOWN_BAR_TAB_KEYS = Keys(BAR_SIZE_KEYS, "barFillMode", BAR_STYLE_KEYS)
local CLASS_POWER_BAR_TAB_KEYS = Keys(BAR_SIZE_KEYS, "barSmoothFill", BAR_STYLE_KEYS)
-- The Class Resource and stacks bars: size, style and border alone
local PLAIN_BAR_TAB_KEYS = Keys(BAR_SIZE_KEYS, BAR_STYLE_KEYS)

-- Bar Size, shared by the aura bar and the Class Power bar. The long axis
-- runs 20 to 400 and the thickness 4 to 48; a vertical bar swaps which
-- slider carries which.
-- Kept off Builder:AddOffsetPair: the pair is bar width and bar height, each with its own range.
local function AddBarSizeRow(tabBuilder, ctx)
    local vertical = ctx.shape() == "vbar"
    local LONG, THICK = { min = 20, max = 400 }, { min = 4, max = 48 }
    local wRange = vertical and THICK or LONG
    local hRange = vertical and LONG or THICK
    tabBuilder:AddDualSlider({
        label = "Bar Size",
        sliderA = {
            axisLabel = "W", min = wRange.min, max = wRange.max, step = 1,
            get = function() return ctx.get("barWidth") or 250 end,
            set = function(v) ctx.setAndApply("barWidth", v) ctx.refreshPreview() end,
            minLabel = tostring(wRange.min), maxLabel = tostring(wRange.max),
        },
        sliderB = {
            axisLabel = "H", min = hRange.min, max = hRange.max, step = 1,
            get = function() return ctx.get("barHeight") or 32 end,
            set = function(v) ctx.setAndApply("barHeight", v) ctx.refreshPreview() end,
            minLabel = tostring(hRange.min), maxLabel = tostring(hRange.max),
        },
    })
end

-- The style and border blocks, shared by the aura bar and the Class Power
-- bar. `foreground` is the fill's color-mode list; `mapFillMode`, when given,
-- coerces a stored mode onto that list.
local function AddBarStyleAndBorderBlocks(tabBuilder, ctx, foreground, mapFillMode)
    local Helpers = addon.UI.Settings.Helpers
    local rawGet, barWrite = Helpers.CreateFlatAccessors(ctx.get, ctx.setAndApply, {
        texture = "barForegroundTexture", colorMode = "barForegroundColorMode", color = "barForegroundTint",
        bgTexture = "barBackgroundTexture", bgColorMode = "barBackgroundColorMode", bgColor = "barBackgroundTint",
        bgOpacity = "barBackgroundOpacity",
        style = "barBorderStyle", hiddenEdges = "barBorderHiddenEdges",
        tintEnabled = "barBorderTintEnable", tintColor = "barBorderTintColor",
        thickness = "barBorderThickness", insetH = "barBorderInsetH", insetV = "barBorderInsetV",
    })
    local function barGet(field)
        local v = rawGet(field)
        if field == "colorMode" and mapFillMode then return mapFillMode(v) end
        return v
    end
    -- ctx.setAndApply writes and applies. A color mode, border style, or tint
    -- toggle change re-renders the tab (the swatch and edge controls follow
    -- it); anything else refreshes the preview.
    local REFRESHES_TAB = { colorMode = true, bgColorMode = true, style = true, tintEnabled = true }
    local function barSet(field, value)
        barWrite(field, value)
        if REFRESHES_TAB[field] then ctx.refresh() else ctx.refreshPreview() end
    end

    tabBuilder:AddBarStyleBlock({
        get = barGet, set = barSet,
        atlases = true,
        foreground = foreground,
        background = {
            values = { custom = "Custom", original = "Texture Original" },
            order = { "custom", "original" },
            textureDefault = "bevelled", colorModeDefault = "custom",
        },
        opacity = { minLabel = "0%", maxLabel = "100%" },
    })

    tabBuilder:AddBarBorderBlock({
        get = barGet, set = barSet,
        style = { default = "none" },
        thickness = { clamp = false, minLabel = "1", maxLabel = "8" },
    })
end

function Tabs.BuildBarTab(tabBuilder, ctx)
    AddBarSizeRow(tabBuilder, ctx)

    tabBuilder:AddSelector({
        label = "Fill Direction",
        description = "Deplete drains the bar as time runs out. Fill grows it as time passes.",
        values = { deplete = "Deplete", fill = "Fill" },
        order = { "deplete", "fill" },
        get = function() return ctx.get("barFillMode") or "deplete" end,
        set = function(v) ctx.setAndApply("barFillMode", v) ctx.refreshPreview() end,
    })

    -- Cadence lock (scootauras/cadence.lua).
    tabBuilder:AddToggle({
        label = "Lock Drain to Original Duration",
        description = "Keeps the drain speed tied to the duration the aura was applied with. Refreshes and extensions add to the bar instead of refilling it. If the new duration is longer than the original, the bar still refills and drains at that longer speed. Takes effect the next time the aura is freshly applied.",
        get = function() return ctx.get("barLockCadence") or false end,
        set = function(v) ctx.setAndApply("barLockCadence", v) end,
    })

    AddBarStyleAndBorderBlocks(tabBuilder, ctx, {
        values = { custom = "Custom", class = "Class Color", original = "Texture Original" },
        order = { "custom", "class", "original" },
        infoIcons = false, textureDefault = "bevelled", colorModeDefault = "class",
    })

    tabBuilder:Finalize()
end

--- The Spell Cooldown kind's Bar tab: the aura Bar tab without the cadence
-- lock, which rides an aura's duration and has nothing to lock here.
function Tabs.BuildCooldownBarTab(tabBuilder, ctx)
    AddBarSizeRow(tabBuilder, ctx)

    tabBuilder:AddSelector({
        label = "Fill Direction",
        description = "Fill grows the bar as the cooldown recovers and is full when the spell is ready. Deplete starts full and empties as it recovers.",
        values = { deplete = "Deplete", fill = "Fill" },
        order = { "deplete", "fill" },
        get = function() return ctx.get("barFillMode") or "deplete" end,
        set = function(v) ctx.setAndApply("barFillMode", v) ctx.refreshPreview() end,
    })

    AddBarStyleAndBorderBlocks(tabBuilder, ctx, {
        values = { custom = "Custom", class = "Class Color", original = "Texture Original" },
        order = { "custom", "class", "original" },
        infoIcons = false, textureDefault = "bevelled", colorModeDefault = "class",
    })

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Aura Name tab (bar trackers: the name renders on the bar)
--------------------------------------------------------------------------------

-- Copy keys for the Aura Name tab: the reminder's suffix and placement on a
-- missing buff, the name's placement on a bar; the hide toggle stays off it.
local NAME_TEXT_STYLE_KEYS = { "nameTextFont", "nameTextStyle", "nameTextSize", "nameTextColor" }
-- The reminder kinds: a missing buff and a Weapon Buff share every tab.
local function IsReminder(ctx)
    local SAU = addon.ScootAuras
    return ctx.kind ~= nil and SAU ~= nil and SAU.KindIsReminder(ctx.kind())
end

local function AuraNameTabKeys(ctx)
    if IsReminder(ctx) then
        return Keys("missingSuffix", NAME_TEXT_STYLE_KEYS,
            ctx.shape() == "icontext" and { "nameTextOuterAnchor", "nameTextOffsetX", "nameTextOffsetY" } or nil)
    end
    return Keys(NAME_TEXT_STYLE_KEYS, "nameTextPosition", "nameTextInnerAnchor", "nameTextOuterAnchor",
        "nameTextOffsetX", "nameTextOffsetY")
end

-- opts.noun relabels the tab's strings for a kind whose text is not an aura's
-- name (the Spell Cooldown kind passes "Spell Name").
function Tabs.BuildAuraNameTab(tabBuilder, ctx, opts)
    local Helpers = addon.UI.Settings.Helpers
    local noun = (opts and opts.noun) or "Aura Name"
    local lowerNoun = noun:lower()
    -- Reminder trackers: the name IS the reminder, so there is no hide
    -- toggle; instead the text can carry a "missing!" suffix. It sits beside
    -- the icon (Icon & Text) or alone (Text), never on a bar. A Weapon Buff
    -- reminder has no aura to name it and reads the tracker's own name.
    local isMissing = IsReminder(ctx)
    local isWeapon = isMissing and ctx.kind() == "weaponbuff"

    if isMissing then
        tabBuilder:AddToggle({
            label = 'Add "___ missing!" to the text',
            description = isWeapon
                and 'The text is the tracker\'s name, so renaming the tracker changes it. On, it reads "<name> missing!".'
                or 'Show the reminder as "<Aura Name> missing!" instead of the name alone.',
            get = function() return ctx.get("missingSuffix") == true end,
            set = function(v) ctx.setAndApply("missingSuffix", v) ctx.refreshPreview() end,
        })
    end

    -- Scoot Aura text is Scoot-drawn, so the paired Deep Shadow styles are
    -- offered on every text tab. The font default mirrors the registered
    -- component default, not a panel-local fallback.
    local get, set = Helpers.CreateFlatAccessors(ctx.get, ctx.setAndApply, {
        hidden = "hideNameText",
        fontFace = "nameTextFont",
        style = "nameTextStyle",
        size = "nameTextSize",
        color = "nameTextColor",
    })
    -- A vertical bar turns its name on its side, where the crisp styles draw
    -- spikes (FontStyles.Uncrisp): none offered, and a stored one reads as
    -- the base style the bar draws.
    local turnable = (not isMissing) and ctx.shape() == "vbar"
    tabBuilder:AddTextStyleBlock({
        -- The hide toggle defaults on: nil reads as hidden
        get = function(field)
            if field == "hidden" then return ctx.get("hideNameText") ~= false end
            if field == "style" and turnable then
                return addon.FontStyles.Uncrisp(get(field))
            end
            return get(field)
        end,
        set = set,
        apply = ctx.refreshPreview,
        defaults = { fontFace = "ROBOTO_SEMICOND_BLACK", size = 10 },
        hideToggle = (not isMissing) and {
            label = "Hide " .. noun,
            description = "Hide the " .. lowerNoun .. " text on the bar.",
        } or nil,
        font = { description = "The font used for the " .. lowerNoun .. "." },
        -- Deep Shadow needs a FontString Scoot both creates and writes: the
        -- copy is fed by hooks on SetText. Only the missing-buff reminder
        -- qualifies. On a buff or debuff tracker the aura container writes the
        -- spell name natively, so the copy would stay empty.
        style = { order = isMissing and Helpers.fontStyleOrderPaired
            or turnable and Helpers.fontStyleOrderUncrisp
            or Helpers.fontStyleOrder },
        size = { min = 6, max = 48, minLabel = "6pt", maxLabel = "48pt" },
        color = { kind = "plain" },
        offset = false,
    })

    if isMissing then
        -- Text alone has nothing to position against; Icon & Text places the
        -- name on one side of the icon.
        if ctx.shape() == "icontext" then
            tabBuilder:AddSelector({
                label = "Position",
                description = "Which side of the icon the name sits on.",
                values = OUTSIDE_ANCHOR_VALUES,
                order = OUTSIDE_ANCHOR_ORDER,
                get = function() return ctx.get("nameTextOuterAnchor") or "RIGHT" end,
                set = function(v) ctx.setAndApply("nameTextOuterAnchor", v) ctx.refreshPreview() end,
            })

            AddCtxOffsetPair(tabBuilder, ctx, "nameTextOffsetX", "nameTextOffsetY")
        end

        tabBuilder:Finalize()
        return
    end

    local vertical = ctx.shape() == "vbar"
    local insideValues = vertical and VERTICAL_INSIDE_VALUES or INSIDE.values
    local insideOrder = vertical and VERTICAL_INSIDE_ORDER or INSIDE.order
    local currentPos = ctx.get("nameTextPosition") or "inside"
    local bValues = currentPos == "outside" and OUTSIDE_ANCHOR_VALUES or insideValues
    local bOrder = currentPos == "outside" and OUTSIDE_ANCHOR_ORDER or insideOrder

    tabBuilder:AddDualSelector({
        label = "Position",
        key = "saNameTextPositionDual",
        selectorA = {
            values = { inside = "Inside the Bar", outside = "Outside of Bar" },
            order = { "inside", "outside" },
            get = function() return ctx.get("nameTextPosition") or "inside" end,
            set = function(v)
                ctx.setAndApply("nameTextPosition", v)
                local dual = tabBuilder:GetControl("saNameTextPositionDual")
                if dual then
                    if v == "outside" then
                        dual:SetOptionsB(OUTSIDE_ANCHOR_VALUES, OUTSIDE_ANCHOR_ORDER)
                    else
                        dual:SetOptionsB(insideValues, insideOrder)
                    end
                end
                ctx.refreshPreview()
            end,
        },
        selectorB = {
            values = bValues,
            order = bOrder,
            get = function()
                if (ctx.get("nameTextPosition") or "inside") == "outside" then
                    return ctx.get("nameTextOuterAnchor") or "ABOVE"
                end
                local inner = ctx.get("nameTextInnerAnchor") or "LEFT"
                if vertical then
                    local _, token = addon.ScootAuras.VerticalNameAnchor(inner)
                    return token
                end
                return inner
            end,
            set = function(v)
                if (ctx.get("nameTextPosition") or "inside") == "outside" then
                    ctx.setAndApply("nameTextOuterAnchor", v)
                else
                    ctx.setAndApply("nameTextInnerAnchor", v)
                end
                ctx.refreshPreview()
            end,
        },
    })

    AddCtxOffsetPair(tabBuilder, ctx, "nameTextOffsetX", "nameTextOffsetY")

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Duration tab (remaining-time text)
--------------------------------------------------------------------------------

local AddTextPositionControls

-- Copy keys for the Duration tab, and the duration-slot text's placement
-- (AddTextPositionControls), which the Class Power Text tab's bar shares.
local TEXT_POSITION_KEYS = { "textPosition", "textInnerAnchor", "textOuterAnchor", "textOffsetX", "textOffsetY" }
local DURATION_TAB_KEYS = Keys("textDecimal", "textFont", "textStyle", "textSize", "textColor", TEXT_POSITION_KEYS)

function Tabs.BuildDurationTab(tabBuilder, ctx)
    local Helpers = addon.UI.Settings.Helpers

    -- Scoot Aura text is Scoot-drawn, so the paired Deep Shadow styles are
    -- offered here.
    local get, set = Helpers.CreateFlatAccessors(ctx.get, ctx.setAndApply, {
        fontFace = "textFont",
        style = "textStyle",
        size = "textSize",
        color = "textColor",
    })

    -- The hide toggle is built here instead of by the text style block, so
    -- the decimal toggle can sit directly beneath it.
    tabBuilder:AddToggle({
        label = "Hide Duration Text",
        description = "Hide the remaining-time text.",
        get = function() return ctx.get("hideText") == true end,
        set = function(v) ctx.setAndApply("hideText", v and true or false) ctx.refreshPreview() end,
    })

    tabBuilder:AddToggle({
        label = "Show One Decimal Place",
        description = "Show tenths of a second on the timer, such as 4.7.",
        get = function() return ctx.get("textDecimal") == true end,
        set = function(v) ctx.setAndApply("textDecimal", v) ctx.refreshPreview() end,
    })

    tabBuilder:AddTextStyleBlock({
        get = get, set = set, apply = ctx.refreshPreview,
        defaults = { fontFace = "ROBOTO_SEMICOND_BLACK", size = 24 },
        font = { description = "The font used for the duration text." },
        -- Engine-written text: no Deep Shadow (see the aura name block).
        style = { order = Helpers.fontStyleOrder },
        size = { min = 6, max = 48, minLabel = "6pt", maxLabel = "48pt",
            description = "Size of the duration text in points." },
        color = { kind = "plain" },
        offset = false,
    })

    AddTextPositionControls(tabBuilder, ctx)

    tabBuilder:Finalize()
end

-- Position (inside or outside the host, with the anchor) and the offset pair
-- for the duration-slot text: the aura Duration tab and the Class Power
-- number on a bar.
function AddTextPositionControls(tabBuilder, ctx)
    local shape = ctx.shape()
    local host = addon.ScootAuras.IsBarShape(shape) and "Bar" or (shape == "shape") and "Shape" or "Icon"
    local currentPos = ctx.get("textPosition") or "inside"
    local bValues = currentPos == "outside" and OUTSIDE_ANCHOR_VALUES or INSIDE.values
    local bOrder = currentPos == "outside" and OUTSIDE_ANCHOR_ORDER or INSIDE.order

    tabBuilder:AddDualSelector({
        label = "Position",
        key = "saTextPositionDual",
        selectorA = {
            values = { inside = "Inside the " .. host, outside = "Outside of " .. host },
            order = { "inside", "outside" },
            get = function() return ctx.get("textPosition") or "inside" end,
            set = function(v)
                ctx.setAndApply("textPosition", v)
                local dual = tabBuilder:GetControl("saTextPositionDual")
                if dual then
                    if v == "outside" then
                        dual:SetOptionsB(OUTSIDE_ANCHOR_VALUES, OUTSIDE_ANCHOR_ORDER)
                    else
                        dual:SetOptionsB(INSIDE.values, INSIDE.order)
                    end
                end
                ctx.refreshPreview()
            end,
        },
        selectorB = {
            values = bValues,
            order = bOrder,
            get = function()
                if (ctx.get("textPosition") or "inside") == "outside" then
                    return ctx.get("textOuterAnchor") or "RIGHT"
                end
                return ctx.get("textInnerAnchor") or "CENTER"
            end,
            set = function(v)
                if (ctx.get("textPosition") or "inside") == "outside" then
                    ctx.setAndApply("textOuterAnchor", v)
                else
                    ctx.setAndApply("textInnerAnchor", v)
                end
                ctx.refreshPreview()
            end,
        },
    })

    AddCtxOffsetPair(tabBuilder, ctx, "textOffsetX", "textOffsetY")
end

--------------------------------------------------------------------------------
-- Stacks tab (stack counter text)
--------------------------------------------------------------------------------

-- Copy keys for the Stacks tab: the Floating Number has no host to place
-- the count against, so its list carries the offsets alone.
local function StacksTabKeys(ctx)
    return Keys("stackTextFont", "stackTextStyle", "stackTextSize", "stackTextColor",
        ctx.shape() ~= "text" and { "stackTextPosition", "stackTextInnerAnchor", "stackTextOuterAnchor" } or nil,
        "stackTextOffsetX", "stackTextOffsetY")
end

-- opts.noun and opts.singular relabel the tab's strings for a kind whose
-- number is not a stack count (the Spell Cooldown kind passes "Charges" and
-- "charge").
function Tabs.BuildStacksTab(tabBuilder, ctx, opts)
    local Helpers = addon.UI.Settings.Helpers
    local noun = (opts and opts.noun) or "Stacks"
    local singular = (opts and opts.singular) or "stack"
    -- The Floating Number is the count alone: it cannot be hidden, has no
    -- host to sit inside or outside of, and may run larger.
    local floating = ctx.shape() == "text"

    -- Scoot Aura text is Scoot-drawn, so the paired Deep Shadow styles are
    -- offered here.
    local get, set = Helpers.CreateFlatAccessors(ctx.get, ctx.setAndApply, {
        hidden = "hideStackText",
        fontFace = "stackTextFont",
        style = "stackTextStyle",
        size = "stackTextSize",
        color = "stackTextColor",
    })
    tabBuilder:AddTextStyleBlock({
        get = get, set = set, apply = ctx.refreshPreview,
        defaults = { fontFace = "ROBOTO_SEMICOND_BLACK", size = 14 },
        hideToggle = (not floating) and {
            label = "Hide " .. noun .. " Text",
            description = "Hide the " .. singular .. " counter.",
        } or nil,
        font = { description = "The font used for the " .. singular .. " counter." },
        -- Engine-written text: no Deep Shadow (see the aura name block).
        style = { order = Helpers.fontStyleOrder },
        size = { min = 6, max = floating and 96 or 48, minLabel = "6pt",
            maxLabel = floating and "96pt" or "48pt",
            description = "Size of the " .. singular .. " counter in points." },
        color = { kind = "plain" },
        offset = false,
    })

    if floating then
        AddCtxOffsetPair(tabBuilder, ctx, "stackTextOffsetX", "stackTextOffsetY")
        tabBuilder:Finalize()
        return
    end

    local shape = ctx.shape()
    -- On a vertical bar with its icon shown the count sits on the icon
    -- (layout.lua), so the labels name that rect.
    local host = (shape == "bar") and "Bar"
        or (shape == "vbar") and (ctx.get("barShowIcon") and "Icon" or "Bar")
        or (shape == "shape") and "Shape"
        or (shape == "icons") and "Shapes" or "Icon"
    local currentPos = ctx.get("stackTextPosition") or "inside"
    local bValues = currentPos == "outside" and OUTSIDE_8.values or INSIDE.values
    local bOrder = currentPos == "outside" and OUTSIDE_8.order or INSIDE.order

    tabBuilder:AddDualSelector({
        label = "Position",
        key = "saStackPositionDual",
        selectorA = {
            values = { inside = "Inside the " .. host, outside = "Outside of " .. host },
            order = { "inside", "outside" },
            get = function() return ctx.get("stackTextPosition") or "inside" end,
            set = function(v)
                ctx.setAndApply("stackTextPosition", v)
                local dual = tabBuilder:GetControl("saStackPositionDual")
                if dual then
                    if v == "outside" then
                        dual:SetOptionsB(OUTSIDE_8.values, OUTSIDE_8.order)
                    else
                        dual:SetOptionsB(INSIDE.values, INSIDE.order)
                    end
                end
                ctx.refreshPreview()
            end,
        },
        selectorB = {
            values = bValues,
            order = bOrder,
            get = function()
                if (ctx.get("stackTextPosition") or "inside") == "outside" then
                    return ctx.get("stackTextOuterAnchor") or "TOPRIGHT"
                end
                return ctx.get("stackTextInnerAnchor") or "BOTTOMRIGHT"
            end,
            set = function(v)
                if (ctx.get("stackTextPosition") or "inside") == "outside" then
                    ctx.setAndApply("stackTextOuterAnchor", v)
                else
                    ctx.setAndApply("stackTextInnerAnchor", v)
                end
                ctx.refreshPreview()
            end,
        },
    })

    AddCtxOffsetPair(tabBuilder, ctx, "stackTextOffsetX", "stackTextOffsetY")

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Shape tab (shape trackers)
--------------------------------------------------------------------------------

-- Bespoke row: atlas preview + a button that opens the shared icon picker.
-- The picker hides its Animated tab and the "spell" entry for this caller
-- (the callback rejects both as a backstop): shape trackers need a plain
-- atlas (animated shapes ride scripts, which never fire on denied button
-- subtrees in combat). `opts` names the key, label, button text and default
-- so the Class Resource Icons tab can share the row.
local function CreateShapeStyleRow(parent, ctx, opts)
    opts = opts or {}
    local key = opts.key or "shapeStyle"
    local default = opts.default or "border:SquareMask"
    local theme = addon.UI.Theme
    local row = CreateFrame("Frame", nil, parent)
    row:SetHeight(36)

    local label = row:CreateFontString(nil, "OVERLAY")
    label:SetFont(theme:GetFont("LABEL"), 13, "")
    label:SetPoint("LEFT", row, "LEFT", 8, 0)
    label:SetText(opts.label or "Shape")
    label:SetTextColor(theme:GetAccentColor())

    local preview = row:CreateTexture(nil, "ARTWORK")
    preview:SetSize(26, 26)
    preview:SetPoint("LEFT", row, "LEFT", 120, 0)

    local name = row:CreateFontString(nil, "OVERLAY")
    theme:ApplyValueFont(name, 12)
    name:SetPoint("LEFT", preview, "RIGHT", 10, 0)

    local function UpdatePreview()
        local shapeKey = ctx.get(key) or default
        local atlas = addon.ScootAuras._AtlasFromShapeKey(shapeKey) or "SquareMask"
        local ok = pcall(preview.SetAtlas, preview, atlas)
        preview:SetShown(ok)
        name:SetText(addon.IconPickerLabel and addon.IconPickerLabel(shapeKey) or shapeKey)
    end
    UpdatePreview()

    local btn = CreateFrame("Button", nil, row)
    btn:SetSize(160, 24)
    btn:SetPoint("LEFT", name, "RIGHT", 12, 0)
    local btnBg = btn:CreateTexture(nil, "BACKGROUND")
    btnBg:SetAllPoints()
    local ar, ag, ab = theme:GetAccentColor()
    btnBg:SetColorTexture(ar, ag, ab, 0.12)
    local btnText = btn:CreateFontString(nil, "OVERLAY")
    btnText:SetFont(theme:GetFont("BUTTON"), 12, "")
    btnText:SetPoint("CENTER", 0, 0)
    btnText:SetText(opts.button or "Change Shape")
    btnText:SetTextColor(ar, ag, ab, 1)
    btn:SetScript("OnEnter", function() btnBg:SetColorTexture(ar, ag, ab, 0.25) end)
    btn:SetScript("OnLeave", function() btnBg:SetColorTexture(ar, ag, ab, 0.12) end)
    btn:SetScript("OnClick", function(self)
        if not addon.ShowIconPicker then return end
        -- The picker hides the "use the spell's icon" entry and the Animated
        -- tab for this caller; the callback rejection stays as the backstop.
        addon.ShowIconPicker(self, ctx.get(key) or default, function(selectedKey)
            if type(selectedKey) ~= "string" then return end
            if selectedKey == "spell" or selectedKey:sub(1, 5) == "anim:" then return end
            ctx.setAndApply(key, selectedKey)
            UpdatePreview()
            ctx.refreshPreview()
        end, { hideSpellEntry = true, hideAnimatedTab = true })
    end)

    return row
end

-- Splices a bespoke row into the builder's flow.
local function SpliceRow(tabBuilder, row)
    tabBuilder:PlaceCustom(row, { fullBleed = true })
end

local SHAPE_TAB_KEYS = { "shapeStyle", "shapeColorMode", "shapeTint", "shapeShowDrain" }

function Tabs.BuildShapeTab(tabBuilder, ctx)
    SpliceRow(tabBuilder, CreateShapeStyleRow(tabBuilder._scrollContent, ctx))

    tabBuilder:AddSelectorColorPicker({
        label = "Color",
        values = addon.Catalogs.ColorMode.ClassCustom.values,
        order = addon.Catalogs.ColorMode.ClassCustom.order,
        get = function() return ctx.get("shapeColorMode") or "class" end,
        set = function(v) ctx.setAndApply("shapeColorMode", v) ctx.refreshPreview() end,
        getColor = ColorGet(ctx, "shapeTint"),
        setColor = ColorSet(ctx, "shapeTint"),
        hasAlpha = true,
    })

    tabBuilder:AddToggle({
        label = "Show Drain Sweep",
        description = "Darken the shape progressively as the aura's remaining time runs out.",
        get = function() return ctx.get("shapeShowDrain") ~= false end,
        set = function(v) ctx.setAndApply("shapeShowDrain", v) ctx.refreshPreview() end,
    })

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Class Power tabs (scootauras/classpower.lua): the bar and the number
--------------------------------------------------------------------------------

local POWER_COLOR_VALUES = { power = "Power Color", custom = "Custom" }
local POWER_COLOR_ORDER = { "power", "custom" }
-- The number adds Default (white) and names the power color the way the
-- power texts do (core/catalogs.lua).
local POWER_TEXT_COLOR_VALUES = { default = "Default", power = "Class Power Color", custom = "Custom" }
local POWER_TEXT_COLOR_ORDER = { "default", "power", "custom" }

-- Any mode but Custom reads as Power Color on this kind: the fill key's
-- registered default is the aura bars' Class Color, and a value a spell
-- tracker set before a kind flip must not leave the selector on an option
-- it lacks.
local function PowerOrCustom(mode)
    return (mode == "custom") and "custom" or "power"
end

-- The number's three modes; anything else reads as Default.
local function DefaultPowerOrCustom(mode)
    if mode == "custom" or mode == "power" then return mode end
    return "default"
end

function Tabs.BuildClassPowerBarTab(tabBuilder, ctx)
    AddBarSizeRow(tabBuilder, ctx)

    tabBuilder:AddToggle({
        label = "Smooth Fill",
        description = "Ease the bar toward each new value instead of snapping to it.",
        get = function() return ctx.get("barSmoothFill") ~= false end,
        set = function(v) ctx.setAndApply("barSmoothFill", v) end,
    })

    AddBarStyleAndBorderBlocks(tabBuilder, ctx, {
        values = POWER_COLOR_VALUES,
        order = POWER_COLOR_ORDER,
        infoIcons = false, textureDefault = "bevelled", colorModeDefault = "power",
    }, PowerOrCustom)

    tabBuilder:Finalize()
end

-- Copy keys for the Class Power Text tab: placement on the bar, offsets
-- alone on the number.
local function ClassPowerTextTabKeys(ctx)
    return Keys("textFont", "textStyle", "textSize", "textColorMode", "textColor",
        ctx.shape() == "bar" and TEXT_POSITION_KEYS or { "textOffsetX", "textOffsetY" })
end

function Tabs.BuildClassPowerTextTab(tabBuilder, ctx)
    local Helpers = addon.UI.Settings.Helpers
    local isBar = ctx.shape() == "bar"

    local rawGet, set = Helpers.CreateFlatAccessors(ctx.get, ctx.setAndApply, {
        hidden = "hideText",
        fontFace = "textFont",
        style = "textStyle",
        size = "textSize",
        colorMode = "textColorMode",
        color = "textColor",
    })
    local function get(field)
        local v = rawGet(field)
        if field == "colorMode" then return DefaultPowerOrCustom(v) end
        return v
    end
    tabBuilder:AddTextStyleBlock({
        get = get, set = set, apply = ctx.refreshPreview,
        -- The number alone starts in Anton Wide 1.5x and the power color
        -- (SAU.ClassPowerNumberStartingValues); the bar's number in the
        -- registered face and white.
        defaults = { fontFace = isBar and "ROBOTO_SEMICOND_BLACK" or "ANTON_WIDE_150",
            style = "SHADOWTHICKOUTLINESLUG", size = isBar and 12 or 24,
            colorMode = isBar and "default" or "power" },
        -- The number alone is the whole tracker; only on the bar can it hide.
        hideToggle = isBar and {
            label = "Hide Number",
            description = "Hide the number on the bar.",
        } or nil,
        font = { description = "The font used for the number." },
        -- Scoot writes this string itself (classpower.lua), so the paired
        -- Deep Shadow styles render here.
        style = { order = Helpers.fontStyleOrderPaired },
        size = { min = 6, max = 48, minLabel = "6pt", maxLabel = "48pt",
            description = "Size of the number in points." },
        color = { kind = "selector", values = POWER_TEXT_COLOR_VALUES, order = POWER_TEXT_COLOR_ORDER },
        offset = false,
    })

    if isBar then
        AddTextPositionControls(tabBuilder, ctx)
    else
        AddCtxOffsetPair(tabBuilder, ctx, "textOffsetX", "textOffsetY")
    end

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Class Resource tabs (scootauras/classresource.lua): the segmented bar and
-- its ticks, or the icon row and its backdrop; the fill list follows the
-- character's resource
--------------------------------------------------------------------------------

-- The fill: the resource's own color, the class color, or a tint. Class Power
-- keeps its two-entry list above.
local RESOURCE_COLOR_VALUES = { power = "Power Color", class = "Class Color", custom = "Custom" }
local RESOURCE_COLOR_ORDER = { "power", "class", "custom" }

-- Any other stored mode reads as Power Color: a value a spell tracker set
-- before a kind flip must not leave the selector on an option it lacks.
local function PowerClassOrCustom(mode)
    if mode == "class" or mode == "custom" then return mode end
    return "power"
end

-- Combo Points have no power color of their own: the fill is the class color
-- or a tint, and the list offers those two alone. A stored `power` (the
-- kind's starting value) reads here, and paints in the engine, as Class
-- Color.
local COMBO_COLOR_VALUES = { class = "Class Color", custom = "Custom" }
local COMBO_COLOR_ORDER = { "class", "custom" }

local function ClassOrCustom(mode)
    if mode == "custom" then return "custom" end
    return "class"
end

-- Sub-option on the Combo Points fill selectors, opened by the gear inside
-- the field (ui/v2/controls/SelectorGear.lua): the last two points in their
-- own colors. One page for both options, since the tail applies whatever the
-- base color is. The toggle writes through ctx.setAndApply and refreshes the
-- preview alone; a page that re-rendered the tab would destroy the gear its
-- own fly-out is anchored to.
local function VariedTailGear(ctx)
    local page = {
        tooltip = "Options for the combo point colors",
        width = 340,
        height = 96,
        build = function(content)
            local Controls = addon.UI.Controls
            local theme = addon.UI.Theme
            local toggle = Controls:CreateToggle({
                parent = content,
                label = "Varied Color for Last 2 Combo Points",
                get = function() return ctx.get("variedLastPoints") ~= false end,
                set = function(v)
                    ctx.setAndApply("variedLastPoints", v and true or false)
                    ctx.refreshPreview()
                end,
            })
            if not toggle then return end
            toggle:SetPoint("TOPLEFT", content, "TOPLEFT", 0, 0)
            toggle:SetPoint("TOPRIGHT", content, "TOPRIGHT", 0, 0)

            local hint = content:CreateFontString(nil, "OVERLAY")
            hint:SetFont(theme:GetFont("VALUE"), 11, "")
            hint:SetPoint("TOPLEFT", toggle, "BOTTOMLEFT", 12, -2)
            hint:SetPoint("TOPRIGHT", toggle, "BOTTOMRIGHT", -12, -2)
            hint:SetJustifyH("LEFT")
            hint:SetWordWrap(true)
            hint:SetText("The last point is crimson; the one before it sits halfway between the fill color and that crimson.")
            local dimR, dimG, dimB = theme:GetDimTextColor()
            hint:SetTextColor(dimR, dimG, dimB, 1)
        end,
    }
    return { direction = "DOWN", gap = 8, pages = { class = page, custom = page } }
end

-- The character's resource decides the fill list, the coercion of a stored
-- mode, and the gear: Combo Points offer Class Color and Custom with the
-- varied-tail gear on both; every other resource offers Power Color, Class
-- Color and Custom with none.
local function ResourceColorOptions(ctx)
    local CR = addon.ScootAuras and addon.ScootAuras.ClassResource
    local rec = CR and CR.CurrentResource and CR.CurrentResource()
    local res = rec and rec.res
    if res and res.classColor then
        local gear = res.variedTail and VariedTailGear(ctx) or nil
        return COMBO_COLOR_VALUES, COMBO_COLOR_ORDER, ClassOrCustom, gear
    end
    return RESOURCE_COLOR_VALUES, RESOURCE_COLOR_ORDER, PowerClassOrCustom, nil
end

function Tabs.BuildClassResourceBarTab(tabBuilder, ctx)
    AddBarSizeRow(tabBuilder, ctx)

    local values, order, coerce, gear = ResourceColorOptions(ctx)
    AddBarStyleAndBorderBlocks(tabBuilder, ctx, {
        values = values,
        order = order,
        colorGear = gear,
        infoIcons = false, textureDefault = "bevelled", colorModeDefault = order[1],
    }, coerce)

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Stacks tabs (scootauras/stacks.lua): the segmented bar, the shape row
--------------------------------------------------------------------------------

-- The stacks kinds fill in the class color or a tint. Any other stored mode
-- (a duration bar's Texture Original after a kind flip) reads as Class Color,
-- the rule stacks.lua and the shared bar fill apply.
local STACK_COLOR_VALUES = { class = "Class Color", custom = "Custom" }
local STACK_COLOR_ORDER = { "class", "custom" }

local function StackColorOptions()
    return STACK_COLOR_VALUES, STACK_COLOR_ORDER, ClassOrCustom, nil
end

function Tabs.BuildStacksBarTab(tabBuilder, ctx)
    AddBarSizeRow(tabBuilder, ctx)

    -- No Fill Direction and no cadence lock: the engine fills this bar from
    -- the count, which has no direction of time.
    AddBarStyleAndBorderBlocks(tabBuilder, ctx, {
        values = STACK_COLOR_VALUES,
        order = STACK_COLOR_ORDER,
        infoIcons = false, textureDefault = "bevelled", colorModeDefault = "class",
    }, ClassOrCustom)

    tabBuilder:Finalize()
end

local TICKS_TAB_KEYS = { "tickThickness", "tickColor" }

function Tabs.BuildClassResourceTicksTab(tabBuilder, ctx)
    tabBuilder:AddSlider({
        label = "Tick Thickness",
        description = "Width of the line between segments, in pixels. 0 draws no ticks.",
        min = 0, max = 8, step = 1,
        get = function() return ctx.get("tickThickness") or 2 end,
        set = function(v) ctx.setAndApply("tickThickness", v); ctx.refreshPreview() end,
        minLabel = "None", maxLabel = "8",
    })

    tabBuilder:AddColorPicker({
        label = "Tick Color",
        description = "Color of the lines between segments.",
        hasAlpha = true,
        get = ColorGet(ctx, "tickColor", { 0, 0, 0, 1 }),
        set = ColorSet(ctx, "tickColor"),
    })

    tabBuilder:Finalize()
end

-- Copy keys for the Shapes tabs; the Class Resource one adds the Combo
-- Points gear's toggle.
local SHAPES_TAB_KEYS = { "pipStyle", "pipSize", "pipSpacing", "pipColorMode", "pipTint" }
local CLASS_RESOURCE_SHAPES_TAB_KEYS = Keys(SHAPES_TAB_KEYS, "variedLastPoints")

-- The row of shapes, one per point or per stack: the glyph, its size and
-- spacing, its color. "Shapes" on screen, since an icon in this editor is
-- the aura's own art. The stacks kinds floor spacing at 0: their row is
-- revealed by one fill, and a negative gap would cut a shape in half.
local function BuildShapesTab(tabBuilder, ctx, colorOptions, minSpacing)
    SpliceRow(tabBuilder, CreateShapeStyleRow(tabBuilder._scrollContent, ctx, {
        key = "pipStyle", label = "Shape", button = "Change Shape", default = "border:SquareMask",
    }))

    tabBuilder:AddSlider({
        label = "Shape Size",
        description = "Size of each shape in pixels.",
        min = 8, max = 48, step = 1,
        get = function() return ctx.get("pipSize") or 16 end,
        set = function(v) ctx.setAndApply("pipSize", v); ctx.refreshPreview() end,
        minLabel = "8", maxLabel = "48",
    })

    tabBuilder:AddSlider({
        label = "Shape Spacing",
        description = (minSpacing < 0)
            and "Gap between shapes in pixels. Negative values overlap them."
            or "Gap between shapes in pixels.",
        min = minSpacing, max = 20, step = 1,
        get = function() return math.max(minSpacing, tonumber(ctx.get("pipSpacing")) or 2) end,
        set = function(v) ctx.setAndApply("pipSpacing", v); ctx.refreshPreview() end,
        minLabel = tostring(minSpacing), maxLabel = "20",
    })

    local values, order, coerce, gear = colorOptions(ctx)
    tabBuilder:AddSelectorColorPicker({
        label = "Color",
        values = values,
        order = order,
        get = function() return coerce(ctx.get("pipColorMode")) end,
        set = function(v) ctx.setAndApply("pipColorMode", v) ctx.refreshPreview() end,
        getColor = ColorGet(ctx, "pipTint"),
        setColor = ColorSet(ctx, "pipTint"),
        hasAlpha = true,
        gear = gear,
    })

    tabBuilder:Finalize()
end

function Tabs.BuildClassResourceIconsTab(tabBuilder, ctx)
    BuildShapesTab(tabBuilder, ctx, ResourceColorOptions, -4)
end

function Tabs.BuildStacksShapesTab(tabBuilder, ctx)
    BuildShapesTab(tabBuilder, ctx, StackColorOptions, 0)
end

local BACKDROP_TAB_KEYS = { "pipBackdropTint", "pipBackdropOpacity" }

function Tabs.BuildClassResourceBackdropTab(tabBuilder, ctx)
    tabBuilder:AddColorPicker({
        label = "Backdrop Color",
        description = "Drawn beneath every shape; an empty point shows it alone.",
        hasAlpha = false,
        get = ColorGet(ctx, "pipBackdropTint", { 0, 0, 0, 1 }),
        set = ColorSet(ctx, "pipBackdropTint"),
    })

    tabBuilder:AddSlider({
        label = "Backdrop Opacity",
        description = "Opacity of the backdrop beneath the shapes.",
        min = 0, max = 100, step = 1,
        get = function() return ctx.get("pipBackdropOpacity") or 100 end,
        set = function(v) ctx.setAndApply("pipBackdropOpacity", v); ctx.refreshPreview() end,
        minLabel = "0%", maxLabel = "100%",
    })

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Sizing and Visibility tabs
--------------------------------------------------------------------------------

local SIZING_TAB_KEYS = { "scale" }

function Tabs.BuildSizingTab(tabBuilder, ctx)
    tabBuilder:AddSlider({
        label = "Scale",
        description = "Overall scale of the tracker frame (25-200%).",
        min = 25, max = 200, step = 5,
        get = function() return ctx.get("scale") or 100 end,
        set = function(v) ctx.setAndApply("scale", v); ctx.refreshPreview() end,
        minLabel = "25%", maxLabel = "200%",
    })

    tabBuilder:Finalize()
end

-- Copy keys for the Visibility tab: the three state opacities, and the
-- cooldown dim on the Spell Cooldown kind.
local function VisibilityTabKeys(ctx)
    local K = addon.Opacity.Keys.InCombat
    return Keys(K.combat, K.target, K.ooc,
        ctx.kind() == "cooldown" and { "cooldownOpacityMode", "opacityOnCooldown", "opacityOnCooldownText" } or nil)
end

function Tabs.BuildVisibilityTab(tabBuilder, ctx)
    local Helpers = addon.UI.Settings.Helpers
    if ctx.kind() == "cooldown" then
        -- The Cooldown Manager's Priority System rows: a dim by cooldown
        -- state that competes with the state opacity below (the stronger dim
        -- wins; cooldown.lua divides the state alpha out of it). "Show it..."
        -- hides a state outright; these rows dim what it shows.
        local mode = ctx.get("cooldownOpacityMode") or "onCooldown"
        local isOff = (mode == "offCooldown")
        local modeWord = isOff and "Off Cooldown" or "On Cooldown"
        local artWord = (ctx.shape() == "icon") and "Icon" or "Bar"
        tabBuilder:AddDescription("Priority System", { color = { 1, 0.82, 0 }, fontSize = 14, topPadding = 4 })
        tabBuilder:AddDescription("In Combat > With Target > Out of Combat. Only the highest active condition applies. "
            .. modeWord .. " competes with the result: whichever is the stronger dim takes effect. "
            .. "\"Show it...\" hides a state outright; these rows dim what it shows.", { color = { 1, 0.82, 0 } })
        tabBuilder:AddSelector({
            label = "Reduce Opacity While...",
            values = { onCooldown = "On Cooldown", offCooldown = "Off Cooldown" },
            order = { "onCooldown", "offCooldown" },
            get = function() return ctx.get("cooldownOpacityMode") or "onCooldown" end,
            set = function(v)
                ctx.setAndApply("cooldownOpacityMode", v)
                ctx.refresh()   -- the slider row below changes with the mode
            end,
        })
        if isOff then
            tabBuilder:AddSlider({
                label = "Opacity While off Cooldown",
                description = "Dim the tracker while the spell is ready.",
                min = 0, max = 100, step = 1,
                minLabel = "Hidden", maxLabel = "100%",
                get = function() return tonumber(ctx.get("opacityOnCooldown")) or 100 end,
                set = function(v) ctx.setAndApply("opacityOnCooldown", v) end,
            })
        else
            -- Kept off Builder:AddOffsetPair: the two sliders are art opacity and text opacity on one cooldown state.
            tabBuilder:AddDualSlider({
                label = "Opacity While on Cooldown",
                description = "Dim the " .. artWord:lower()
                    .. " while the spell is on cooldown. The Text slider keeps the countdown readable.",
                sliderA = {
                    axisLabel = artWord,
                    min = 0, max = 100, step = 1,
                    minLabel = "Hidden", maxLabel = "100%",
                    get = function() return tonumber(ctx.get("opacityOnCooldown")) or 100 end,
                    set = function(v) ctx.setAndApply("opacityOnCooldown", v) end,
                },
                sliderB = {
                    axisLabel = "Text",
                    min = 0, max = 100, step = 1,
                    minLabel = "Hidden", maxLabel = "100%",
                    get = function() return tonumber(ctx.get("opacityOnCooldownText")) or 100 end,
                    set = function(v) ctx.setAndApply("opacityOnCooldownText", v) end,
                },
            })
        end
    end
    local get, set = Helpers.CreateFlatAccessors(ctx.get, ctx.setAndApply, addon.Opacity.Keys.InCombat)
    tabBuilder:AddStateOpacityBlock({ get = get, set = set, min = 0 })

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Tab assembly per shape
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- Animations tab (missing-buff trackers)
--------------------------------------------------------------------------------

local MISSING_ANIMATIONS_TAB_KEYS = { "blinkWhenShown", "clickToCast" }
-- A Weapon Buff's click applies a poison, stone or oil the player is holding.
local WEAPON_ANIMATIONS_TAB_KEYS = { "blinkWhenShown", "clickToCast" }

function Tabs.BuildAnimationsTab(tabBuilder, ctx)
    tabBuilder:AddToggle({
        label = "Make the tracker blink when present",
        description = "Pulse the reminder while it is showing, so a missing buff is harder to overlook.",
        get = function() return ctx.get("blinkWhenShown") == true end,
        set = function(v) ctx.setAndApply("blinkWhenShown", v) ctx.refreshPreview() end,
    })

    local weapon = ctx.kind and ctx.kind() == "weaponbuff"
    tabBuilder:AddToggle({
        label = weapon and "Click to apply a held poison or oil out of combat"
            or "Click to cast the buff out of combat",
        get = function() return ctx.get("clickToCast") ~= false end,
        set = function(v) ctx.setAndApply("clickToCast", v) end,
    })

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Animations tab (buff and debuff icon trackers)
--------------------------------------------------------------------------------

local ICON_ANIMATIONS_TAB_KEYS = { "iconShowSwipe", "iconSwipeLineColor", "iconSwipeDarkness" }

function Tabs.BuildIconAnimationsTab(tabBuilder, ctx)
    -- Icon swipe, the line on its edge, and the gray half's darkness
    -- (styling.lua ApplyIconSwipe); both previews draw them.
    tabBuilder:AddToggleColorRow({
        label = "Duration Swipe",
        description = "The icon sweeps away clockwise as the aura runs out, uncovering a darkened, desaturated copy. A line marks the edge of the sweep.",
        toggle = {
            label = "Enable",
            get = function() return ctx.get("iconShowSwipe") ~= false end,
            set = function(v)
                ctx.setAndApply("iconShowSwipe", v)
                ctx.refresh()   -- adds or removes the Swipe Darkness row
            end,
        },
        color = {
            label = "Swipe Line Color",
            hasAlpha = true,
            get = ColorGet(ctx, "iconSwipeLineColor", addon.ScootAuras.SWIPE_LINE_COLOR_DEFAULT),
            set = ColorSet(ctx, "iconSwipeLineColor"),
        },
    })

    if ctx.get("iconShowSwipe") ~= false then
        tabBuilder:AddSlider({
            label = "Swipe Darkness",
            description = "How dark the desaturated copy under the swipe is. With a Desaturated missing visual, the missing-state icon keeps its own look.",
            min = 0, max = 100, step = 1,
            get = function()
                return tonumber(ctx.get("iconSwipeDarkness")) or addon.ScootAuras.SWIPE_DARKNESS_DEFAULT
            end,
            set = function(v) ctx.setAndApply("iconSwipeDarkness", v); ctx.refreshPreview() end,
            minLabel = "None", maxLabel = "Black",
        })
    end

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Animations tab (Reactive Ability trackers)
--------------------------------------------------------------------------------

local REACTIVE_ANIMATIONS_TAB_KEYS = { "procGlow" }

function Tabs.BuildReactiveAnimationsTab(tabBuilder, ctx)
    -- The action button's proc glow on the icon (cooldown.lua, LayoutGlow);
    -- the preview draws its loop.
    tabBuilder:AddToggle({
        label = "Proc Glow",
        get = function() return ctx.get("procGlow") == true end,
        set = function(v) ctx.setAndApply("procGlow", v) ctx.refreshPreview() end,
    })

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Misc tab (buff and debuff icon trackers)
--------------------------------------------------------------------------------

local MISC_TAB_KEYS = { "pandemicBorder" }

function Tabs.BuildMiscTab(tabBuilder, ctx)
    -- Pandemic border (styling.lua ApplyBorders, regions.lua PreCreatePandemic):
    -- the engine's own refresh window on a buff or debuff icon. No preview
    -- refresh: neither preview draws it.
    tabBuilder:AddToggle({
        label = "Pandemic Border",
        description = "Pulse a red border during the pandemic window.",
        get = function() return ctx.get("pandemicBorder") ~= false end,
        set = function(v) ctx.setAndApply("pandemicBorder", v) end,
    })

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Misc tab (Item Stacks trackers)
--------------------------------------------------------------------------------

local ITEM_MISC_TAB_KEYS = { "clickToUse" }

function Tabs.BuildItemMiscTab(tabBuilder, ctx)
    -- The secure click target over the icon (itemstacks.lua, SyncUse). No
    -- preview refresh: neither preview draws it.
    tabBuilder:AddToggle({
        label = "Click the icon to use the item",
        get = function() return ctx.get("clickToUse") ~= false end,
        set = function(v) ctx.setAndApply("clickToUse", v) end,
    })

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Misc tab (missing-buff and Weapon Buff reminders)
--------------------------------------------------------------------------------

local REMINDER_MISC_TAB_KEYS = { "reshowAfterEnabled", "reshowAfterHours", "reshowOnLogin" }

-- "1 Hour" through "8 Hours", keyed by string so the selector's lookups stay
-- plain; the stored value is the number.
local RESHOW_HOUR_VALUES, RESHOW_HOUR_ORDER = {}, {}
for h = 1, 8 do
    local key = tostring(h)
    RESHOW_HOUR_VALUES[key] = (h == 1) and "1 Hour" or (h .. " Hours")
    RESHOW_HOUR_ORDER[h] = key
end

function Tabs.BuildReminderMiscTab(tabBuilder, ctx)
    -- When a reminder dismissed with its X shows again (dismiss.lua). It
    -- always does when the buff returns; these bring it back sooner. No
    -- preview refresh: neither preview draws the dismissal.
    tabBuilder:AddSelectorToggleRow({
        label = "Show Again After",
        selector = {
            values = RESHOW_HOUR_VALUES,
            order = RESHOW_HOUR_ORDER,
            get = function()
                local h = math.floor(tonumber(ctx.get("reshowAfterHours")) or 1)
                return tostring(math.max(1, math.min(8, h)))
            end,
            set = function(v) ctx.setAndApply("reshowAfterHours", tonumber(v) or 1) end,
        },
        toggle = {
            label = "Enable",
            get = function() return ctx.get("reshowAfterEnabled") == true end,
            set = function(v) ctx.setAndApply("reshowAfterEnabled", v and true or false) end,
        },
    })

    tabBuilder:AddToggle({
        label = "Show Again at Each Login",
        get = function() return ctx.get("reshowOnLogin") == true end,
        set = function(v) ctx.setAndApply("reshowOnLogin", v and true or false) end,
    })

    tabBuilder:Finalize()
end

--------------------------------------------------------------------------------
-- Tab assembly per shape
--------------------------------------------------------------------------------

--- Returns tabs, buildContent and keySets for the editor's tabbed section:
-- the tab list, each tab's content builder, and each tab's copy keys (a
-- list, or a function of ctx; Tabs.TabKeys resolves either).
function Tabs.BuildTabSet(ctx)
    local shape = ctx.shape()
    local kind = ctx.kind and ctx.kind() or "buff"
    local tabs = {}
    local buildContent = {}
    local keySets = {}

    local function add(key, label, buildFn, keys)
        table.insert(tabs, { key = key, label = label })
        buildContent[key] = function(tabContent, tabBuilder)
            buildFn(tabBuilder, ctx)
        end
        keySets[key] = keys
    end

    add("sizing", "Sizing", Tabs.BuildSizingTab, SIZING_TAB_KEYS)

    if IsReminder(ctx) then
        -- A reminder has no duration or stacks. Icon and/or Aura Name follow
        -- the shape; Animations carries the blink. A Weapon Buff's text is the
        -- tracker's name and no aura's, so its tab is plain "Text".
        local weapon = (kind == "weaponbuff")
        if shape ~= "text" then
            add("icon", "Icon", Tabs.BuildIconTab, IconTabKeys)
        end
        if shape ~= "icon" then
            if weapon then
                add("auraName", "Text", function(b, c)
                    Tabs.BuildAuraNameTab(b, c, { noun = "Text" })
                end, AuraNameTabKeys)
            else
                add("auraName", "Aura Name", Tabs.BuildAuraNameTab, AuraNameTabKeys)
            end
        end
        add("animations", "Animations", Tabs.BuildAnimationsTab,
            weapon and WEAPON_ANIMATIONS_TAB_KEYS or MISSING_ANIMATIONS_TAB_KEYS)
        add("misc", "Misc", Tabs.BuildReminderMiscTab, REMINDER_MISC_TAB_KEYS)
        return tabs, buildContent, keySets
    end

    if kind == "classpower" then
        -- No aura: the bar (Bar shape) and the number, then Visibility, since
        -- the frame is up whether or not anything is happening to it.
        if shape == "bar" then
            add("bar", "Bar", Tabs.BuildClassPowerBarTab, CLASS_POWER_BAR_TAB_KEYS)
        end
        add("text", "Text", Tabs.BuildClassPowerTextTab, ClassPowerTextTabKeys)
        add("visibility", "Visibility", Tabs.BuildVisibilityTab, VisibilityTabKeys)
        return tabs, buildContent, keySets
    end

    if kind == "classresource" then
        -- One point per pip: the segmented bar and its ticks, or the icon
        -- row over its backdrop; then Visibility, since the frame is up
        -- regardless.
        if shape == "icons" then
            add("icons", "Shapes", Tabs.BuildClassResourceIconsTab, CLASS_RESOURCE_SHAPES_TAB_KEYS)
            add("backdrop", "Backdrop", Tabs.BuildClassResourceBackdropTab, BACKDROP_TAB_KEYS)
        else
            add("bar", "Bar", Tabs.BuildClassResourceBarTab, PLAIN_BAR_TAB_KEYS)
            add("ticks", "Ticks", Tabs.BuildClassResourceTicksTab, TICKS_TAB_KEYS)
        end
        add("visibility", "Visibility", Tabs.BuildVisibilityTab, VisibilityTabKeys)
        return tabs, buildContent, keySets
    end

    if addon.ScootAuras.KindUsesCooldownArt(kind) then
        -- One spell's cooldown: the icon with the swipe or the bar with the
        -- fill, the countdown, the charge count, then Visibility, since the
        -- frame is up whether or not the spell is cooling. The Stacks tab
        -- styles the charge count and the Aura Name tab the spell name. A
        -- Reactive Ability tracker is the same icon and takes the same tabs,
        -- with Animations for its proc glow; its Visibility tab has no
        -- Priority System rows.
        if addon.ScootAuras.IsBarShape(shape) then
            add("bar", "Bar", Tabs.BuildCooldownBarTab, COOLDOWN_BAR_TAB_KEYS)
            add("icon", "Icon", Tabs.BuildIconTab, IconTabKeys)
            add("spellName", "Spell Name", function(b, c)
                Tabs.BuildAuraNameTab(b, c, { noun = "Spell Name" })
            end, AuraNameTabKeys)
        else
            add("icon", "Icon", Tabs.BuildIconTab, IconTabKeys)
        end
        add("duration", "Duration", Tabs.BuildDurationTab, DURATION_TAB_KEYS)
        add("charges", "Charges", function(b, c)
            Tabs.BuildStacksTab(b, c, { noun = "Charges", singular = "charge" })
        end, StacksTabKeys)
        if addon.ScootAuras.KindWatchesUsable(kind) then
            add("animations", "Animations", Tabs.BuildReactiveAnimationsTab, REACTIVE_ANIMATIONS_TAB_KEYS)
        end
        add("visibility", "Visibility", Tabs.BuildVisibilityTab, VisibilityTabKeys)
        return tabs, buildContent, keySets
    end

    if addon.ScootAuras.KindNeedsItem(kind) then
        -- The item's icon and the bag count on it, then Visibility, since the
        -- frame is up whether or not the bags hold the item. The Stacks tab
        -- styles the count.
        add("icon", "Icon", Tabs.BuildIconTab, IconTabKeys)
        add("count", "Count", function(b, c)
            Tabs.BuildStacksTab(b, c, { noun = "Count", singular = "item" })
        end, StacksTabKeys)
        add("visibility", "Visibility", Tabs.BuildVisibilityTab, VisibilityTabKeys)
        add("misc", "Misc", Tabs.BuildItemMiscTab, ITEM_MISC_TAB_KEYS)
        return tabs, buildContent, keySets
    end

    if addon.ScootAuras.KindTracksStacks(kind) then
        -- The count: the number on the icon, the engine-fed segments with
        -- their ticks, the shape row over its backdrop, or the number alone.
        -- No duration, swipe or pandemic; the Stacks tab styles the number on
        -- every shape.
        if shape == "bar" then
            add("bar", "Bar", Tabs.BuildStacksBarTab, PLAIN_BAR_TAB_KEYS)
            add("ticks", "Ticks", Tabs.BuildClassResourceTicksTab, TICKS_TAB_KEYS)
            add("icon", "Icon", Tabs.BuildIconTab, IconTabKeys)
            add("auraName", "Aura Name", Tabs.BuildAuraNameTab, AuraNameTabKeys)
        elseif shape == "icons" then
            add("icons", "Shapes", Tabs.BuildStacksShapesTab, SHAPES_TAB_KEYS)
            add("backdrop", "Backdrop", Tabs.BuildClassResourceBackdropTab, BACKDROP_TAB_KEYS)
        elseif shape == "text" then
            add("stacks", "Stacks", Tabs.BuildStacksTab, StacksTabKeys)
            return tabs, buildContent, keySets
        else
            add("icon", "Icon", Tabs.BuildIconTab, IconTabKeys)
        end
        add("stacks", "Stacks", Tabs.BuildStacksTab, StacksTabKeys)
        return tabs, buildContent, keySets
    end

    if addon.ScootAuras.IsBarShape(shape) then
        add("bar", "Bar", Tabs.BuildBarTab, BAR_TAB_KEYS)
        add("icon", "Icon", Tabs.BuildIconTab, IconTabKeys)
        add("auraName", "Aura Name", Tabs.BuildAuraNameTab, AuraNameTabKeys)
    elseif shape == "shape" then
        add("shapeTab", "Shape", Tabs.BuildShapeTab, SHAPE_TAB_KEYS)
    else
        add("icon", "Icon", Tabs.BuildIconTab, IconTabKeys)
    end

    add("duration", "Duration", Tabs.BuildDurationTab, DURATION_TAB_KEYS)
    add("stacks", "Stacks", Tabs.BuildStacksTab, StacksTabKeys)
    if shape == "icon" then
        add("animations", "Animations", Tabs.BuildIconAnimationsTab, ICON_ANIMATIONS_TAB_KEYS)
        add("misc", "Misc", Tabs.BuildMiscTab, MISC_TAB_KEYS)
    end
    -- No Visibility tab for buff/debuff tracking: an aura is its own
    -- visibility condition. BuildVisibilityTab serves the kinds whose frame
    -- is always up (Class Power, Class Resource and Spell Cooldown above).

    return tabs, buildContent, keySets
end

return Tabs
