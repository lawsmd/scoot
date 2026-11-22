-- scootauras/styling.lua - Apply* styling layer for tracker elements
--
-- Everything in ApplyStyling proper is Tier 1 (Scoot shell/visual only, always
-- legal). Element styling runs inside Engine.ApplyAll behind the structural
-- gate because the elements live under the engine-managed button.
local addonName, addon = ...

local SAU = addon.ScootAuras

--------------------------------------------------------------------------------
-- Element styling (gated: called from Engine.ApplyAll only)
--------------------------------------------------------------------------------

local function ApplyIconMode(trackerId, tracker, state)
    local db = SAU.GetDB(trackerId)
    if not db then return end
    local vis = SAU.ResolveVisibility(tracker, db)

    for _, elem in ipairs(state.elements or {}) do
        if elem.type == "texture" then
            if not vis.showIcon then
                elem.widget:Hide()
            elseif tracker.shape == "shape" then
                -- Atlas art painted by ApplyShapeStyling below.
                elem.widget:Show()
            else
                -- The engine's SetIcon binding stamps the matched aura's real
                -- icon; this static paint is the pre-match backdrop, drawn as
                -- the Aura List and picker show the spell. A Weapon Buff
                -- reminder paints the weapon it is about here and nowhere else.
                elem.widget:SetTexture(SAU.StaticIcon(tracker) or 134400)
                elem.widget:SetTexCoord(0.08, 0.92, 0.08, 0.92)
                -- Undo any shape-mode tint from a prior binding of this element.
                elem.widget:SetVertexColor(1, 1, 1, 1)
                elem.widget:SetDesaturated(false)
                elem.widget:Show()
            end
        end
    end
end

-- Kept off addon.ResolveColorRGBA: two-mode dialect, class default; delegating adds a mode coercion and saves nothing.
local function ResolveShapeColor(db)
    local mode = db.shapeColorMode or "class"
    if mode == "class" then
        local r, g, b = addon.GetClassColorRGB("player")
        return r or 1, g or 1, b or 1, 1
    end
    local c = db.shapeTint or { 1, 1, 1, 1 }
    return c[1] or 1, c[2] or 1, c[3] or 1, c[4] or 1
end

-- Picker keys may carry a presentation prefix ("border:CircleMask",
-- "wide:bags-glow-white"); the atlas name is the part after the colon.
local function AtlasFromShapeKey(key)
    if type(key) ~= "string" or key == "" then return nil end
    local prefix, rest = key:match("^(%w+):(.+)$")
    if prefix and rest then return rest end
    return key
end

SAU._AtlasFromShapeKey = AtlasFromShapeKey

--- Whether a picker key asks for the bordered variant: a black copy of the
-- shape behind it, the shape inset inside.
function SAU._ShapeKeyIsBordered(key)
    return type(key) == "string" and key:sub(1, 7) == "border:"
end
-- The underlay's desaturated-shape variant grays this resolved tint.
SAU._ResolveShapeColor = ResolveShapeColor

local function ApplyShapeStyling(trackerId, tracker, state)
    if tracker.shape ~= "shape" then
        for _, elem in ipairs(state.elements or {}) do
            if elem.type == "texture" and elem.silhouette then
                elem.silhouette:Hide()
            end
            if elem.type == "cooldown" then
                pcall(elem.widget.SetDrawSwipe, elem.widget, false)
            end
        end
        return
    end
    local db = SAU.GetDB(trackerId)
    if not db then return end

    -- The silhouette parents to the engine button so it hides with the aura;
    -- this function only runs inside the structural gate (Engine.ApplyAll).
    local button = state.entry and state.entry.button
    local atlas = AtlasFromShapeKey(db.shapeStyle) or "SquareMask"
    for _, elem in ipairs(state.elements or {}) do
        if elem.type == "texture" then
            elem.widget:SetTexCoord(0, 1, 0, 1)
            local ok = pcall(elem.widget.SetAtlas, elem.widget, atlas)
            if ok then
                elem.widget:SetVertexColor(ResolveShapeColor(db))
                elem.widget:SetDesaturated(false)
            end
            -- Same-atlas black silhouette one pixel proud behind the shape, so
            -- the art reads against any background.
            if not elem.silhouette and button then
                local sil = button:CreateTexture(nil, "ARTWORK", nil, -1)
                elem.silhouette = sil
            end
            if not elem.silhouette then
                return
            end
            local sil = elem.silhouette
            local sok = pcall(sil.SetAtlas, sil, atlas)
            if sok then
                sil:SetDesaturated(true)
                sil:SetVertexColor(0, 0, 0, 1)
                sil:ClearAllPoints()
                sil:SetPoint("TOPLEFT", elem.widget, "TOPLEFT", -1, 1)
                sil:SetPoint("BOTTOMRIGHT", elem.widget, "BOTTOMRIGHT", 1, -1)
                sil:Show()
            else
                sil:Hide()
            end
        end
    end

    -- Shaped drain swipe: the same atlas resolved to its file and texcoords,
    -- so the Cooldown's swipe is clipped to the glyph instead of a square.
    local texElem
    for _, elem in ipairs(state.elements or {}) do
        if elem.type == "texture" then texElem = elem end
    end
    for _, elem in ipairs(state.elements or {}) do
        if elem.type == "cooldown" then
            local cd = elem.widget
            if db.shapeShowDrain ~= false then
                if texElem then
                    if elem.clip then
                        elem.clip:ClearAllPoints()
                        elem.clip:SetAllPoints(texElem.widget)
                    end
                    pcall(cd.ClearAllPoints, cd)
                    pcall(cd.SetAllPoints, cd, texElem.widget)
                end
                -- The icon swipe shares this Cooldown and runs it forward;
                -- the drain runs reversed, so a flip back must restore it.
                pcall(cd.SetReverse, cd, true)
                pcall(cd.SetDrawSwipe, cd, true)
                pcall(cd.SetSwipeColor, cd, 0, 0, 0, 0.6)
                local info = C_Texture and C_Texture.GetAtlasInfo and C_Texture.GetAtlasInfo(atlas)
                if info and (info.file or info.filename) then
                    pcall(cd.SetSwipeTexture, cd, info.file or info.filename)
                    pcall(cd.SetTexCoordRange, cd,
                        { x = info.leftTexCoord, y = info.topTexCoord },
                        { x = info.rightTexCoord, y = info.bottomTexCoord })
                end
            else
                pcall(cd.SetDrawSwipe, cd, false)
            end
        end
    end
end

--------------------------------------------------------------------------------
-- The Square border's inward reach
--------------------------------------------------------------------------------
-- Frame alpha is applied to every region on its own, with no group
-- compositing, so a border drawn over the icon's edge lets that edge show
-- through once the frame fades (the missing-buff blink, a reveal blink, a
-- tracker below full opacity). The icon art therefore stops at the border's
-- inner edge: the bar's inner-rect rule (ApplyBarStyling), cut here by a mask
-- (ApplyIconArtMask) because the icon texture is the layout rect every other
-- element anchors to. Settings only, no geometry reads.

local BORDER_THICKNESS_MIN, BORDER_THICKNESS_MAX = 1, 16
-- The expandClamp ApplyBorders passes to the dispatcher.
local BORDER_EXPAND_CLAMP = 12

local function Clamp(v, lo, hi)
    if v < lo then return lo elseif v > hi then return hi end
    return v
end

--- Per-side reach of the Square border into a w x h icon: l, r, t, b. Zero
-- on the Shape shape, on no border, on a style that is not Square, and on an
-- axis the border fills entirely.
local function IconBorderReach(tracker, db, iconW, iconH)
    if not db or tracker.shape == "shape" then return 0, 0, 0, 0 end
    local style = db.borderStyle or "none"
    if style == "none" then return 0, 0, 0, 0 end
    local styleDef = addon.IconBorders and addon.IconBorders.GetStyle and addon.IconBorders.GetStyle(style)
    if styleDef and styleDef.type ~= "square" then return 0, 0, 0, 0 end

    local thickness = Clamp(tonumber(db.borderThickness) or 1, BORDER_THICKNESS_MIN, BORDER_THICKNESS_MAX)
    -- The slider is outward-positive on this dispatcher. An unknown style
    -- falls to the dispatcher's plain square at expand 0.
    local insetH, insetV = 0, 0
    if styleDef then
        insetH = Clamp(tonumber(db.borderInsetH) or 0, -BORDER_EXPAND_CLAMP, BORDER_EXPAND_CLAMP)
        insetV = Clamp(tonumber(db.borderInsetV) or 0, -BORDER_EXPAND_CLAMP, BORDER_EXPAND_CLAMP)
    end
    local reachH = math.max(0, thickness - insetH)
    local reachV = math.max(0, thickness - insetV)
    -- A border thicker than the icon leaves nothing to cut on that axis.
    if iconW and reachH * 2 >= iconW then reachH = 0 end
    if iconH and reachV * 2 >= iconH then reachV = 0 end
    return reachH, reachH, reachV, reachV
end

--------------------------------------------------------------------------------
-- Icon swipe (Icon trackers)
--------------------------------------------------------------------------------
-- The drain Cooldown draws the spell icon in full color as its swipe, run
-- forward, so the colored wedge covers the remaining share and recedes
-- clockwise. A desaturated copy of the icon, shaded darker, sits in the
-- Cooldown's BACKGROUND layer, under the swipe, and the Cooldown's edge draws
-- a tinted line where the two halves meet. The engine hides the Cooldown for an aura
-- with no duration, and the copy with it, so a permanent aura shows the live
-- icon in full color. SetSwipeTexture takes no secret file, so the swipe and
-- the copy use the picked spell's icon rather than the matched aura's.
--
-- The edge line never leaves the circle inside its Cooldown, and
-- SetEdgeScale does not change that. So the Cooldown is a square as wide as
-- the icon's diagonal, centered on the icon, which puts every point of the
-- icon's rim inside that circle, and its clip frame (regions.lua) cuts the
-- overhang back to the icon. The swipe's crop scales out to match, so its
-- art stays on the live icon's.
--
-- With a Desaturated missing visual (the token carrying the Opacity gear) the
-- copy stays hidden and the Cooldown's transparent mask is added to the live
-- icon: while a duration runs the mask hides the live icon, and the elapsed
-- share uncovers the underlay at its own opacity (underlay.lua). The Edit Mode
-- preview has no underlay beneath it, so it shows the copy at that opacity.

local ICON_CROP_LOW = { x = 0.08, y = 0.08 }
local ICON_CROP_HIGH = { x = 0.92, y = 0.92 }

-- The icon crop spread across a side x side square on a w x h icon, the
-- square's center dx right of and dy above the icon's. Coordinates past 0..1
-- fall only in the overhang the clip hides.
local function SwipeCropRange(w, h, side, dx, dy)
    local spanU = ICON_CROP_HIGH.x - ICON_CROP_LOW.x
    local spanV = ICON_CROP_HIGH.y - ICON_CROP_LOW.y
    -- A square moved right or up takes its art from further right or up.
    local cu = (ICON_CROP_LOW.x + ICON_CROP_HIGH.x) / 2 + (dx or 0) * spanU / w
    local cv = (ICON_CROP_LOW.y + ICON_CROP_HIGH.y) / 2 - (dy or 0) * spanV / h
    local su = spanU / 2 * side / w
    local sv = spanV / 2 * side / h
    return { x = cu - su, y = cv - sv }, { x = cu + su, y = cv + sv }
end

-- Distance from the origin to the segment (x1, y1)-(x2, y2).
local function SegmentDistance(x1, y1, x2, y2)
    local vx, vy = x2 - x1, y2 - y1
    local len2 = vx * vx + vy * vy
    local t = len2 > 0 and -(x1 * vx + y1 * vy) / len2 or 0
    t = Clamp(t, 0, 1)
    local px, py = x1 + t * vx, y1 + t * vy
    return math.sqrt(px * px + py * py)
end

--- The swipe Cooldown's square on a w x h icon: its side, and its center's
-- offset right of and above the icon's center. The edge line ends on the
-- circle inside the square. With plain corners the side is the icon's
-- diagonal, so the line reaches them. A border style whose frame art cuts its
-- corners (cornerCut, core/iconborders.lua) centers the square on the frame,
-- which the style's adjusts set off the icon's center, and sizes it to the
-- cut, so the line ends under the corner stroke and never past it.
local function SwipeSquare(db, w, h)
    local diagonal = math.sqrt(w * w + h * h)
    local style = db.borderStyle or "none"
    local def = style ~= "none" and addon.IconBorders and addon.IconBorders.GetStyle
        and addon.IconBorders.GetStyle(style)
    local cut = def and def.type == "atlas" and tonumber(def.cornerCut)
    if not cut or cut <= 0 then return diagonal, 0, 0 end

    -- The frame art's rect around the icon, as ApplyBorders places it.
    local ex = Clamp((def.expandX or 0) - (tonumber(db.borderInsetH) or 0),
        -BORDER_EXPAND_CLAMP, BORDER_EXPAND_CLAMP)
    local ey = Clamp((def.expandY or def.expandX or 0) - (tonumber(db.borderInsetV) or 0),
        -BORDER_EXPAND_CLAMP, BORDER_EXPAND_CLAMP)
    local adjL, adjR = def.adjustLeft or 0, def.adjustRight or 0
    local adjT, adjB = def.adjustTop or 0, def.adjustBottom or 0
    local fw, fh = w + 2 * ex + adjL + adjR, h + 2 * ey + adjT + adjB
    if fw <= 0 or fh <= 0 then return diagonal, 0, 0 end
    local dx, dy = (adjR - adjL) / 2, (adjT - adjB) / 2

    local reach = SegmentDistance(fw / 2 - cut * fw, fh / 2, fw / 2, fh / 2 - cut * fh)
    -- At least the icon, which the swipe has to cover, and at most the
    -- icon's far corner.
    local ax, ay = math.abs(dx), math.abs(dy)
    local low = math.max(w + 2 * ax, h + 2 * ay)
    local high = 2 * math.sqrt((w / 2 + ax) ^ 2 + (h / 2 + ay) ^ 2)
    return Clamp(2 * reach, low, high), dx, dy
end

-- A white line from the texture's center to its top edge, widening from a
-- point to full width at 55% of its length, then even out to the edge: a
-- wide icon's top and bottom sit near halfway along it. The Cooldown turns
-- it with the swipe and tints it.
local SWIPE_LINE_TEXTURE = addon.MediaPath .. "media\\scootauras\\swipe-line.png"

SAU.SWIPE_LINE_TEXTURE = SWIPE_LINE_TEXTURE

--- The swipe line's color from a stored { r, g, b, a }, the default when unset.
function SAU.SwipeLineColor(c)
    if type(c) ~= "table" then c = SAU.SWIPE_LINE_COLOR_DEFAULT end
    return c[1] or 1, c[2] or 1, c[3] or 1, c[4] or 1
end

--- The gray half's darkness as a fraction, 0 (none) to 1 (black), from a
-- stored 0-100, the default when unset.
function SAU.SwipeDarkness(pct)
    pct = tonumber(pct) or SAU.SWIPE_DARKNESS_DEFAULT
    if pct < 0 then pct = 0 elseif pct > 100 then pct = 100 end
    return pct / 100
end

--- Whether a tracker's drain Cooldown carries the icon swipe. BindForMode and
-- the Edit Mode preview ask the same question.
function SAU.WantsIconSwipe(tracker, db, vis)
    if not (tracker and db and vis and vis.showIcon) then return false end
    -- The swipe is the duration; a stacks tracker's icon carries the count.
    return SAU.KindMeasure(tracker.kind) == "duration"
        and tracker.shape == "icon"
        and (db.iconMode or "default") == "default"
        and db.iconShowSwipe ~= false
end

-- The reveal's opacity for a token that carries the Opacity sub-option, nil
-- for every other token (underlay.lua RevealAlpha reads the same setting).
local function RevealOpacity(db, token)
    local traits = SAU.MissingVisualTraits(token)
    if not (traits and traits.opacity) then return nil end
    local pct = tonumber(db.missingVisualOpacity) or 100
    if pct < 0 then pct = 0 elseif pct > 100 then pct = 100 end
    return pct / 100
end

local function ApplyIconSwipe(trackerId, tracker, state, isPreview)
    local db = SAU.GetDB(trackerId)
    if not db then return end
    local vis = SAU.ResolveVisibility(tracker, db)
    local on = SAU.WantsIconSwipe(tracker, db, vis)
    local shapeDrain = tracker.shape == "shape" and db.shapeShowDrain ~= false

    local iconTex
    for _, elem in ipairs(state.elements or {}) do
        if elem.type == "texture" then iconTex = elem.widget end
    end

    for _, elem in ipairs(state.elements or {}) do
        if elem.type == "cooldown" then
            local cd, backdrop, mask, shade = elem.widget, elem.backdrop, elem.mask, elem.shade
            -- A mask added on an earlier pass comes off first; the pass below
            -- adds it back when it still applies.
            if elem.maskedIcon then
                pcall(elem.maskedIcon.RemoveMaskTexture, elem.maskedIcon, mask)
                elem.maskedIcon = nil
            end

            local result
            if not (on and iconTex) then
                if backdrop then backdrop:Hide() end
                if shade then shade:Hide() end
                if not shapeDrain then pcall(cd.SetDrawSwipe, cd, false) end
                pcall(cd.SetDrawEdge, cd, false)
                result = "off"
            else
                local icon = SAU._SpellIcon(tracker.spellId)
                local w, h = SAU.IconDimensions(db, vis)
                w, h = math.max(w, 1), math.max(h, 1)
                local side, dx, dy = SwipeSquare(db, w, h)
                if elem.clip then
                    -- The clip stops where the icon art does, at the Square
                    -- border's inner edge: the wedge, the gray half and the
                    -- line never sit under the border.
                    local l, r, t, b = IconBorderReach(tracker, db, w, h)
                    elem.clip:ClearAllPoints()
                    elem.clip:SetPoint("TOPLEFT", iconTex, "TOPLEFT", l, -t)
                    elem.clip:SetPoint("BOTTOMRIGHT", iconTex, "BOTTOMRIGHT", -r, b)
                end
                pcall(cd.ClearAllPoints, cd)
                pcall(cd.SetPoint, cd, "CENTER", iconTex, "CENTER", dx, dy)
                pcall(cd.SetSize, cd, side, side)
                pcall(cd.SetReverse, cd, false)
                -- Off, as Blizzard's aura button leaves it: the engine feeds a
                -- duration object, which carries its own time base.
                pcall(cd.SetUseAuraDisplayTime, cd, false)
                pcall(cd.SetDrawSwipe, cd, true)
                if icon then
                    pcall(cd.SetSwipeTexture, cd, icon, 1, 1, 1, 1)
                    pcall(cd.SetTexCoordRange, cd, SwipeCropRange(w, h, side, dx, dy))
                end
                pcall(cd.SetSwipeColor, cd, 1, 1, 1, 1)

                -- SetEdgeTexture can turn edge drawing back on, so the flag
                -- goes last.
                local lr, lg, lb, la = SAU.SwipeLineColor(db.iconSwipeLineColor)
                pcall(cd.SetEdgeTexture, cd, SWIPE_LINE_TEXTURE, lr, lg, lb, la)
                pcall(cd.SetEdgeScale, cd, 1)
                pcall(cd.SetDrawEdge, cd, true)

                -- A failed AddMaskTexture leaves the backdrop on: full
                -- opacity while ticking, the fallback.
                local token = SAU.MissingVisualFor(tracker)
                local reveal = RevealOpacity(db, token)
                local masked = false
                if reveal and not isPreview and mask then
                    masked = pcall(iconTex.AddMaskTexture, iconTex, mask)
                    if masked then elem.maskedIcon = iconTex end
                end

                local dark = SAU.SwipeDarkness(db.iconSwipeDarkness)
                if backdrop then
                    -- On the icon, not the Cooldown: the Cooldown overhangs it.
                    backdrop:ClearAllPoints()
                    backdrop:SetAllPoints(iconTex)
                    if icon then backdrop:SetTexture(icon) end
                    backdrop:SetTexCoord(0.08, 0.92, 0.08, 0.92)
                    backdrop:SetVertexColor(1 - dark, 1 - dark, 1 - dark, 1)
                    backdrop:SetDesaturated(true)
                    backdrop:SetAlpha((isPreview and reveal) or 1)
                    backdrop:SetShown(not masked)
                end
                if shade then
                    -- Under the mask the gray half is the underlay's art,
                    -- which also shows once the aura drops. Black on the
                    -- Cooldown hides with it, so only the swipe darkens.
                    -- Scaled by the reveal's opacity, so Hidden stays hidden.
                    shade:ClearAllPoints()
                    shade:SetAllPoints(iconTex)
                    shade:SetAlpha(dark * (reveal or 1))
                    shade:SetShown(masked)
                end
                result = masked and "on+mask" or "on"
            end

            local Engine = SAU.Engine
            if not isPreview and Engine and Engine._SetResult then
                Engine._SetResult("swipe.t" .. trackerId, result)
            end
        end
    end
end

SAU._ApplyIconSwipe = ApplyIconSwipe

-- Which text a kind writes itself through Lua SetText. The engine writes
-- every other string natively, and a Deep Shadow companion copy (fed by
-- SetText hooks) would never see that text.
local function ScootWritesText(tracker, source)
    if SAU.KindIsReminder(tracker.kind) then return source == "name" end
    if tracker.kind == "classpower" then return source == "duration" end
    if SAU.KindNeedsItem(tracker.kind) then return source == "applications" end
    return false
end

-- The Class Power kind's colors: the display power's color for the fill, and
-- for the number the same with mana lightened, as the unit frame power texts
-- do. Re-resolved every pass, since a form change moves the power type.
local POWER_FILL_COLOR_OPTS = { barKind = "power", unitForPower = "player" }
local POWER_TEXT_COLOR_OPTS = { classPowerMode = true, lightenMana = true, unitForPower = "player" }

--- The Class Power number's color: white on Default, the class power color on
-- power, the textColor tint on Custom (nil when none is stored). The percent
-- sign (classpower.lua) paints the same.
function SAU._ClassPowerTextColor(db)
    local mode = db and db.textColorMode
    if mode == "custom" then
        local c = db.textColor
        if type(c) ~= "table" then return nil end
        return c[1] or 1, c[2] or 1, c[3] or 1, c[4] or 1
    end
    if mode == "power" then
        local r, g, b = addon.ResolveColorRGBA("classPower", nil, POWER_TEXT_COLOR_OPTS)
        return r or 1, g or 1, b or 1, 1
    end
    return 1, 1, 1, 1
end

local function ApplyTextStyling(trackerId, tracker, state)
    local db = SAU.GetDB(trackerId)
    if not db then return end

    for _, elem in ipairs(state.elements or {}) do
        if elem.type == "text" then
            local source = elem.def.source
            local fontKey, fontStyle, size, color
            if source == "name" then
                fontKey = db.nameTextFont
                fontStyle = db.nameTextStyle
                size = db.nameTextSize or elem.def.baseSize or 10
                color = db.nameTextColor
            elseif source == "applications" then
                fontKey = db.stackTextFont
                fontStyle = db.stackTextStyle
                size = db.stackTextSize or elem.def.baseSize or 14
                color = db.stackTextColor
            else
                fontKey = db.textFont
                fontStyle = db.textStyle
                size = db.textSize or elem.def.baseSize or 24
                color = db.textColor
            end
            -- No local fallback: these keys register ROBOTO_SEMICOND_BLACK as
            -- their default and the component DB resolves it, so substituting
            -- FRIZQT__ here would only reintroduce the fresh-profile mismatch
            -- between what the settings panel shows and what the HUD renders.
            local fontFace = addon.ResolveFontFace(fontKey)
            -- The aura container writes duration, stack count, and on buff and
            -- debuff trackers the spell name into these FontStrings natively.
            -- A Deep Shadow copy is fed by hooks on Lua SetText, so it would
            -- never see that text. The missing-buff reminder writes its own
            -- name (missing.lua) and the Class Power kind its own number
            -- (classpower.lua); those keep the copy, every other style drops
            -- to its base.
            local style = fontStyle or "OUTLINE"
            if not ScootWritesText(tracker, source) then
                style = addon.FontStyles.Unpaired(style)
            end
            -- A vertical bar's name turns on its side (FontStyles.Uncrisp).
            if source == "name" and tracker.shape == "vbar" then
                style = addon.FontStyles.Uncrisp(style)
            end
            addon.ApplyFontStyle(elem.widget, fontFace, size, style)

            if source == "duration" and tracker.kind == "classpower" then
                -- Re-resolved every pass: a form change moves the power type.
                local r, g, b, a = SAU._ClassPowerTextColor(db)
                if r then elem.widget:SetTextColor(r, g, b, a) end
            elseif color and type(color) == "table" then
                elem.widget:SetTextColor(color[1] or 1, color[2] or 1, color[3] or 1, color[4] or 1)
            end
        end
    end
end

-- Pandemic border: the dim layer under the pulsing bright one; the square
-- thickness stands in when the tracker draws no border of its own.
local PANDEMIC_SQUARE_THICKNESS = 2
local PANDEMIC_DIM = { 0.55, 0.05, 0.05, 1 }
local PANDEMIC_BRIGHT = { 1.00, 0.15, 0.15, 1 }

-- Whether the tracker's icon carries the pandemic border: a buff or debuff
-- tracker, the icon shape, and the toggle on. BindForMode reads the same
-- predicate, so the art and the binding cannot disagree.
local function WantPandemic(tracker, db)
    return SAU.KindSupportsPandemic(tracker.kind)
        and tracker.shape == "icon"
        and db.pandemicBorder ~= false
end
SAU._WantPandemic = WantPandemic

-- One pandemic layer: the border style in a fixed red through the shared
-- dispatcher, drawn through the art's alpha so the red is at full brightness
-- on dark frame art too.
local function PaintPandemicLayer(frame, style, thickness, insetH, insetV, color)
    addon.ApplyIconBorderStyle(frame, style, {
        thickness = thickness,
        insetH = insetH,
        insetV = insetV,
        tintEnabled = true,
        color = color,
        simpleTint = true,
        maskTint = true,
        styleAdjusts = true,
        expandClamp = 12,
    })
    frame:Show()
end

-- Cuts the icon art at the Square border's inner edge (IconBorderReach): a
-- solid white mask with clamp-to-black wrap, so the icon is hidden outside the
-- mask's rect, which sits inside the icon by the reach. The mask is created
-- with the border host (regions.lua PreCreateIconBorder); it is added to the
-- icon here when the reach is above zero and removed when it is not, with the
-- attach state tracked on the element rather than read off the mask.
local function ApplyIconArtMask(elem, l, r, t, b)
    local mask = elem.artMask
    if not mask then return end
    if l + r + t + b > 0 then
        mask:ClearAllPoints()
        mask:SetPoint("TOPLEFT", elem.widget, "TOPLEFT", l, -t)
        mask:SetPoint("BOTTOMRIGHT", elem.widget, "BOTTOMRIGHT", -r, b)
        mask:Show()
        if not elem.artMaskOn and pcall(elem.widget.AddMaskTexture, elem.widget, mask) then
            elem.artMaskOn = true
        end
    elseif elem.artMaskOn then
        pcall(elem.widget.RemoveMaskTexture, elem.widget, mask)
        elem.artMaskOn = nil
        mask:Hide()
    end
end

local function ApplyBorders(trackerId, tracker, state)
    local db = SAU.GetDB(trackerId)
    if not db then return end
    -- Borders apply to the spell-icon texture only; shape art carries its own
    -- silhouette edge.
    local wantBorder = (tracker.shape ~= "shape")
    local iconW, iconH = SAU.IconDimensions(db, SAU.ResolveVisibility(tracker, db))

    for _, elem in ipairs(state.elements or {}) do
        if elem.type == "texture" and elem.borderFrame then
            local style = db.borderStyle or "none"
            local bf = elem.borderFrame
            bf:ClearAllPoints()
            bf:SetAllPoints(elem.widget)

            if not wantBorder or style == "none" then
                if addon.Borders and addon.Borders.HideAll then
                    addon.Borders.HideAll(bf)
                end
                bf:Hide()
                addon.ClearIconMask(elem.widget)
                ApplyIconArtMask(elem, 0, 0, 0, 0)
            else
                bf:Show()
                local insetH = tonumber(db.borderInsetH) or 0
                local insetV = tonumber(db.borderInsetV) or 0

                -- This dispatcher's square branch has always been outward-positive;
                -- the shared dispatcher is inward-positive, so square styles negate.
                -- Atlas styles were inward-positive here already.
                local styleDef = addon.IconBorders and addon.IconBorders.GetStyle and addon.IconBorders.GetStyle(style)
                if not styleDef or styleDef.type == "square" then
                    insetH, insetV = -insetH, -insetV
                end

                local tinted = (db.borderTintEnable and db.borderTintColor) and true or false

                addon.ApplyIconBorderStyle(bf, style, {
                    thickness = db.borderThickness,
                    insetH = insetH,
                    insetV = insetV,
                    tintEnabled = tinted,
                    color = tinted and db.borderTintColor or nil,
                    simpleTint = true,
                    styleAdjusts = true,
                    expandClamp = 12,
                    -- The tracker owns its icon: a rounded style (Blizzard
                    -- Default, the action button frame) rounds it to match.
                    -- The mask lives on the icon's own frame.
                    maskTarget = elem.widget,
                    maskOwner = elem.widget:GetParent(),
                    -- From the settings: the bound icon reads its size secret.
                    maskWidth = iconW,
                    maskHeight = iconH,
                })
                ApplyIconArtMask(elem, IconBorderReach(tracker, db, iconW, iconH))
            end

            -- The pandemic pair: the same style, thickness and insets in red on
            -- two Scoot-owned children of the engine-toggled holder (regions.lua
            -- PreCreatePandemic). Only the children are painted, shown or hidden
            -- here; the holder belongs to the engine from the bind on, and
            -- nothing under it is ever read.
            local p = elem.pandemic
            if p then
                if WantPandemic(tracker, db) then
                    local pStyle = (style ~= "none") and style or "square"
                    local pThickness = (style ~= "none") and db.borderThickness or PANDEMIC_SQUARE_THICKNESS
                    local pH = tonumber(db.borderInsetH) or 0
                    local pV = tonumber(db.borderInsetV) or 0
                    local pDef = addon.IconBorders and addon.IconBorders.GetStyle and addon.IconBorders.GetStyle(pStyle)
                    if not pDef or pDef.type == "square" then
                        pH, pV = -pH, -pV
                    end
                    PaintPandemicLayer(p.base, pStyle, pThickness, pH, pV, PANDEMIC_DIM)
                    PaintPandemicLayer(p.pulse, pStyle, pThickness, pH, pV, PANDEMIC_BRIGHT)
                else
                    if addon.Borders and addon.Borders.HideAll then
                        addon.Borders.HideAll(p.base)
                        addon.Borders.HideAll(p.pulse)
                    end
                    p.base:Hide()
                    p.pulse:Hide()
                end
            end
        end
    end
end

-- The fill's texture path and color for one bar: fgPath (nil when the key
-- resolves to no file, an atlas key among them: painters go through
-- addon.Media.ApplyBarFill), then r, g, b, a. `powerColor` is the { r, g, b } the
-- power mode takes (the Class Resource kind passes its resource's color);
-- without one the mode reads the display power.
local function ResolveBarFill(tracker, db, powerColor)
    local fgPath = addon.Media.ResolveBarTexturePath(db.barForegroundTexture or "bevelled")

    -- Kept off addon.ResolveColorRGBA: two-mode dialect, class default; the class lookup is already GetClassColorRGB.
    -- The Class Power kind's power mode does go through the resolver.
    local fgColorMode = db.barForegroundColorMode or "class"
    if tracker.kind == "classpower" and fgColorMode ~= "custom" then
        -- Power Color or Custom, nothing else on this kind; a Class
        -- Color left by a kind flip reads as Power Color.
        fgColorMode = "power"
    elseif tracker.kind == "classresource" and fgColorMode ~= "custom" and fgColorMode ~= "class" then
        -- Power Color, Class Color or Custom on this kind.
        fgColorMode = "power"
    elseif SAU.KindTracksStacks(tracker.kind) and fgColorMode ~= "custom" then
        -- Class Color or Custom on the stacks kinds; a duration bar's
        -- Texture Original left by a kind flip reads as Class Color.
        fgColorMode = "class"
    end
    local fgR, fgG, fgB, fgA = 1, 1, 1, 1
    if fgColorMode == "power" then
        local r, g, b
        if powerColor then
            r, g, b = powerColor[1], powerColor[2], powerColor[3]
        else
            r, g, b = addon.ResolveColorRGBA("power", nil, POWER_FILL_COLOR_OPTS)
        end
        fgR, fgG, fgB, fgA = r or 1, g or 1, b or 1, 1
    elseif fgColorMode == "class" then
        local r, g, b = addon.GetClassColorRGB("player")
        if r ~= nil then
            fgR, fgG, fgB, fgA = r, g, b, 1
        end
    elseif fgColorMode == "custom" then
        local c = db.barForegroundTint or { 1, 1, 1, 1 }
        fgR, fgG, fgB, fgA = c[1] or 1, c[2] or 1, c[3] or 1, c[4] or 1
    end
    return fgPath, fgR, fgG, fgB, fgA
end

-- The background's color and opacity, on whichever texture draws it (the bar's
-- own, or a vertical bar's turned copy).
local function ColorBarBackground(tex, db)
    -- Kept off addon.ResolveColorRGBA: two-mode dialect, custom default with an original option the resolver lacks.
    if (db.barBackgroundColorMode or "custom") == "original" then
        tex:SetVertexColor(1, 1, 1, 1)
    else
        local c = db.barBackgroundTint or { 0, 0, 0, 1 }
        tex:SetVertexColor(c[1] or 0, c[2] or 0, c[3] or 0, c[4] or 1)
    end
    tex:SetAlpha((db.barBackgroundOpacity or 50) / 100)
end

local function ApplyBarStyling(trackerId, tracker, state)
    local db = SAU.GetDB(trackerId)
    if not db then return end

    for _, elem in ipairs(state.elements or {}) do
        if elem.type == "bar" then
            local w = tonumber(db.barWidth) or 120
            local h = tonumber(db.barHeight) or 12
            elem.widget:SetSize(w, h)
            local vertical = tracker and tracker.shape == "vbar"
            local fgKey = db.barForegroundTexture or "bevelled"
            -- A vertical bar fills from the bottom by the StatusBar's own
            -- orientation, so the engine's value writes need no translation.
            -- An atlas fill (horizontal art) paints its turned file there.
            elem.barFill:SetOrientation(vertical and "VERTICAL" or "HORIZONTAL")

            local _, fgR, fgG, fgB, fgA = ResolveBarFill(tracker, db, nil)
            addon.Media.ApplyBarFill(elem.barFill, fgKey, nil, vertical)
            local fillTex = elem.barFill:GetStatusBarTexture()
            if fillTex then
                fillTex:SetVertexColor(fgR, fgG, fgB, fgA)
            end
            -- Fill-mode cadence overlay: same art as the fill (BindForMode
            -- shows/hides it).
            if elem.lockOverlay then
                addon.Media.ApplyBarFillTexture(elem.lockOverlay, fgKey, nil, vertical)
                elem.lockOverlay:SetVertexColor(fgR, fgG, fgB, fgA)
            end

            -- An atlas background draws past the inner rect by its own outset
            -- (addon.Media.ApplyBarBackground), the frame it carries. On a
            -- vertical bar it is painted on the turned background frame
            -- further down, once the inner rect is known.
            local bgKey = db.barBackgroundTexture or "bevelled"
            if not addon.Media.ApplyBarBackground(elem.barBg, bgKey, elem.inner) then
                elem.barBg:SetColorTexture(0.1, 0.1, 0.1, 1)
            end
            ColorBarBackground(elem.barBg, db)

            local borderStyle = db.barBorderStyle or "none"
            local borderThickness = math.max(1, tonumber(db.barBorderThickness) or 1)
            local borderInsetH = tonumber(db.barBorderInsetH) or 0
            local borderInsetV = tonumber(db.barBorderInsetV) or 0
            local hiddenEdges = db.barBorderHiddenEdges
            if type(hiddenEdges) ~= "table" then hiddenEdges = nil end
            local borderColor = { 0, 0, 0, 1 }
            if db.barBorderTintEnable and db.barBorderTintColor then
                borderColor = db.barBorderTintColor
            end
            if borderStyle == "square" then
                if addon.BarBorders then
                    addon.BarBorders.ClearBarFrame(elem.barFill)
                end
                -- Edges live in a container parented to the widget, above it:
                -- the cadence clip frame must not own them, or the lock would
                -- clip the border too.
                addon.Borders.ApplySquare(elem.widget, {
                    size = borderThickness,
                    color = borderColor,
                    layer = "OVERLAY",
                    layerSublevel = 1,
                    levelOffset = 2,
                    containerParent = elem.widget,
                    expandX = borderInsetH,
                    expandY = borderInsetV,
                    hiddenEdges = hiddenEdges,
                    skipDimensionCheck = true,
                })

            elseif borderStyle ~= "none" and addon.BarBorders and addon.BarBorders.ApplyToBarFrame then
                addon.Borders.HideAll(elem.widget)
                addon.BarBorders.ApplyToBarFrame(elem.barFill, borderStyle, {
                    thickness = borderThickness,
                    insetH = borderInsetH,
                    insetV = borderInsetV,
                    color = borderColor,
                    hiddenEdges = hiddenEdges,
                    -- barFill lives inside the cadence clip frame; the border
                    -- holder must not, or the lock would clip the border too.
                    containerParent = elem.widget,
                    sizeProxyParent = elem.widget,
                })
            else
                addon.Borders.HideAll(elem.widget)
                if addon.BarBorders then
                    addon.BarBorders.ClearBarFrame(elem.barFill)
                end
            end

            -- The inner rect (CreateBarElement): the art stops at the Square
            -- border's inward reach, so a border pixel never has fill or
            -- background under it and reads the same on every bar at reduced
            -- opacity. The inset sliders move the edges outward, so the reach
            -- is thickness minus the slider, floored at zero; a hidden edge
            -- reaches nothing; a textured style keeps its art over the fill.
            local l, r, t, b = 0, 0, 0, 0
            if borderStyle == "square" then
                local reachH = math.max(0, borderThickness - borderInsetH)
                local reachV = math.max(0, borderThickness - borderInsetV)
                l = (hiddenEdges and hiddenEdges.left) and 0 or reachH
                r = (hiddenEdges and hiddenEdges.right) and 0 or reachH
                t = (hiddenEdges and hiddenEdges.top) and 0 or reachV
                b = (hiddenEdges and hiddenEdges.bottom) and 0 or reachV
                -- A border thicker than the bar leaves nothing to inset.
                if l + r >= w then l, r = 0, 0 end
                if t + b >= h then t, b = 0, 0 end
            end
            if elem.inner then
                elem.inner:ClearAllPoints()
                elem.inner:SetPoint("TOPLEFT", elem.widget, "TOPLEFT", l, -t)
                elem.inner:SetPoint("BOTTOMRIGHT", elem.widget, "BOTTOMRIGHT", -r, b)
            end

            -- A vertical bar carries an atlas background on its own turned
            -- frame, since the atlas is a horizontal nine-slice. Every other
            -- bar and key paints barBg.
            if elem.bgTurn then
                local bgTurned = vertical and addon.Media.ApplyBarBackgroundTurned(
                    elem.barBgTurned, elem.bgTurn, bgKey, elem.inner, w - l - r, h - t - b)
                if bgTurned then
                    ColorBarBackground(elem.barBgTurned, db)
                    elem.barBg:Hide()
                else
                    addon.Media.ApplyBarBackgroundTurned(elem.barBgTurned, elem.bgTurn, nil, elem.inner)
                    elem.barBg:Show()
                end
            end
            -- Read by LayoutElements (the lock bar) and LayoutBarPips.
            elem.fillInset = { left = l, right = r, top = t, bottom = b }
        end
    end
end

--------------------------------------------------------------------------------
-- The combat gate
--------------------------------------------------------------------------------

-- Kinds whose "Only in Combat" verdict is applied by hiding the whole frame.
-- A missing-buff reminder is not one of them: its own gate drives a clip window
-- over the engine-sized container (missing.lua, Missing.UpdateGate), and that
-- mechanism stays its sole owner. A Weapon Buff reminder rides the same gate
-- and the same clip, with no container behind it. A Class Power, Class Resource, Spell
-- Cooldown or Reactive Ability tracker has no container at all, so the frame
-- is the only thing there is to hide.
local SHELL_GATED_KINDS = {
    buff = true, debuff = true, buffstacks = true, debuffstacks = true,
    classpower = true, classresource = true, cooldown = true, reactive = true,
    itemstacks = true,
}

-- Grouped visuals live under the group frame; the shell stays hidden and
-- scale/opacity/shown apply to the visual itself. The flag is physical (set by
-- the parenting reconcile), so a membership change still waiting on the
-- structural gate keeps styling the current home.
local function StyleTarget(state)
    local entry = state.entry
    local grouped = entry and entry.grouped
    return (grouped and state.container or state.shell), grouped
end

-- The state opacity on the styling target. A Deep Shadow copy tapers with
-- the alpha it inherits, and nothing tells it the frame moved
-- (core/fontpair.lua). With `gate`, a Spell Cooldown tracker's dim follows:
-- it divides this alpha out of its own (cooldown.lua).
local function WriteOpacity(trackerId, state, value, gate)
    local target = StyleTarget(state)
    target:SetAlpha(value)
    if addon.FontPair then addon.FontPair.RefreshInheritedAlpha() end
    if gate and SAU.Cooldown then
        local tracker = SAU.GetTracker(trackerId)
        if tracker and SAU.KindUsesCooldownArt(tracker.kind) then
            SAU.Cooldown.UpdateGate(trackerId)
        end
    end
end

-- Resolve, then the state fade (core/opacity.lua): the value to write now,
-- and the ticks of a fade through the same writer. The tracker's state record
-- is the fade's key, so the value stays with the tracker when its visual
-- moves between the shell and a group. Where no transition engine is loaded
-- the fade answers the resolved alpha and this is the plain write it was.
local function ApplyOpacity(trackerId, state, gate)
    local alpha, playerState = addon.Opacity.Resolve(SAU.GetDB(trackerId), addon.Opacity.Keys.InCombat)
    if not state.opacityTick then
        state.opacityTick = function(value)
            if SAU._activeStates[trackerId] ~= state or not state.shell then return end
            WriteOpacity(trackerId, state, value, true)
        end
    end
    WriteOpacity(trackerId, state, addon.Opacity.Fade(state, alpha, playerState, state.opacityTick), gate)
end

-- Whether this tracker's frame may be shown right now. Both frames are plain
-- Scoot frames, so hiding one is legal in combat and takes the container, the
-- button and every element with it.
local function ShellShown(tracker)
    if not SHELL_GATED_KINDS[tracker.kind] then return true end
    return SAU.CombatGateOpen(tracker)
end

--------------------------------------------------------------------------------
-- Tier 1 entry
--------------------------------------------------------------------------------

-- Shell/visual state only: enabled, scale, opacity, shown. Element work runs
-- through Engine.ApplyAll, which gates and queues itself.
local function ApplyStyling(trackerId, tracker)
    local state = SAU._activeStates[trackerId]
    if not state or not state.shell then return end

    local db = SAU.GetDB(trackerId)

    local target, grouped = StyleTarget(state)

    local isEnabled = SAU.IsTrackerActive(trackerId, tracker) and SAU.IsModuleActive()
    if not isEnabled then
        SAU.Engine.SetEnabledState(trackerId, false)
        target:Hide()
        -- The next enable writes its opacity at once, whatever state passed
        -- while the tracker was off.
        addon.Opacity.FadeForget(state)
        -- A tracker switched off, or gated out by its spec (or its group's),
        -- keeps no Edit Mode preview and no ticking animation record.
        SAU.Engine.HideEditModePreview(state)
        if SAU.KindIsReminder(tracker.kind) and SAU.Missing then
            SAU.Missing.UpdateGate(trackerId)
        end
        -- Also stops a running blink; the Hide above already conceals it.
        if SAU.Underlay then SAU.Underlay.UpdateGate(trackerId) end
        -- Leaves the power event fan-out; the Hide above conceals the art.
        if SAU.ClassPower then SAU.ClassPower.Release(trackerId, state.entry) end
        if SAU.ClassResource then SAU.ClassResource.Release(trackerId, state.entry) end
        if SAU.Cooldown then SAU.Cooldown.Release(trackerId, state.entry) end
        if SAU.ItemStacks then SAU.ItemStacks.Release(trackerId, state.entry) end
        if grouped and SAU.Groups then SAU.Groups.RequestReflow() end
        return
    end

    local scale = ((db and db.scale) or 100) / 100
    target:SetScale(math.max(scale, 0.25))

    -- The cooldown kind's Sync below runs its own gate.
    ApplyOpacity(trackerId, state, false)

    -- A tracker set to "Only in Combat" is hidden outright out of combat. Edit
    -- Mode forces it back: the preview and the draggable frame live under this
    -- one, and the group layout skips a member the gate hid.
    target:SetShown(ShellShown(tracker))
    if grouped then
        state.shell:Hide()
        if SAU.Groups then SAU.Groups.RequestReflow() end
    end
    -- A kind with no container must not enable one: the entry may hold a
    -- container parked by an earlier occupant, and reviving it would draw
    -- that occupant's aura under this tracker.
    if SAU.KindOwnsContainer(tracker.kind) then
        SAU.Engine.SetEnabledState(trackerId, true)
    end
    -- Reminder (missing-buff, Weapon Buff): the visible set is Scoot-owned, so
    -- its styling, layout, combat gate and blink apply here, outside the
    -- structural gate; ApplyAll only carries the missing-buff kind's gate
    -- container build. Any other kind on an entry that once hosted a reminder
    -- hides it (UpdateGate is a no-op when the entry never built one).
    if SAU.Missing then
        if SAU.KindIsReminder(tracker.kind) then
            SAU.Missing.Restyle(trackerId, tracker, state)
        else
            SAU.Missing.UpdateGate(trackerId)
        end
    end
    -- Class Power (classpower.lua): the whole tracker is Scoot-owned, so its
    -- styling, layout and values apply here and ApplyAll carries nothing for
    -- it. Runs for every kind so a stale set hides on a kind flip.
    if SAU.ClassPower then
        SAU.ClassPower.Sync(trackerId, tracker, state)
    end
    -- Class Resource (classresource.lua): the same shape, one pip per point.
    if SAU.ClassResource then
        SAU.ClassResource.Sync(trackerId, tracker, state)
    end
    -- Spell Cooldown (cooldown.lua): the same shape, fed by duration objects.
    if SAU.Cooldown then
        SAU.Cooldown.Sync(trackerId, tracker, state)
    end
    -- Item Stacks (itemstacks.lua): the same shape, fed by the bag count.
    if SAU.ItemStacks then
        SAU.ItemStacks.Sync(trackerId, tracker, state)
    end
    -- Missing-state underlay (underlay.lua): Scoot-owned art on the visual,
    -- so it repaints here even while ApplyAll queues behind the structural
    -- gate. Runs for every kind so a stale underlay hides on a kind flip.
    if SAU.Underlay then
        SAU.Underlay.Sync(trackerId, tracker, state)
    end
    SAU.Engine.ApplyAll(trackerId)
    -- Restyles while Edit Mode is open (late claims from reconcile, enable
    -- flips, group flushes) repaint the preview. The exit callback clears the
    -- flag before its restyle loop, so this cannot re-show on the way out.
    if SAU._isEditModeActive and SAU._isEditModeActive() then
        SAU.Engine.ShowEditModePreview(trackerId, tracker, state)
    end
end

-- Combat and target edges from RefreshOpacityState: alpha on the styling
-- target only. A full restyle here would run the element chain per tracker
-- per edge; an inactive tracker is hidden and needs no alpha.
local function RefreshOpacity(trackerId, tracker)
    local state = SAU._activeStates[trackerId]
    if not state or not state.shell then return end
    if not (SAU.IsTrackerActive(trackerId, tracker) and SAU.IsModuleActive()) then return end
    -- A Spell Cooldown tracker's dim divides this alpha out of its own, so
    -- it recomputes on the edge that moved it and on each tick of the fade.
    ApplyOpacity(trackerId, state, true)
end

--- Both regen edges, Edit Mode enter, and the events.lua poll: re-apply the
-- combat gate for every live tracker carrying it. Deliberately narrower than a
-- restyle. Nothing else moved at a combat edge, and a restyle would run the
-- whole element chain per tracker on every pull. The poll exists because a
-- 2026-08-29 in-combat dump caught an Only-in-Combat shell still hidden with
-- every gate input reading true: the regen edge alone does not land reliably.
-- A converged pass changes nothing, so the poll cost is a few plain reads.
function SAU.RefreshCombatGates()
    local reflow = false
    for trackerId, state in pairs(SAU._activeStates) do
        local tracker = SAU.GetTracker(trackerId)
        if tracker and SHELL_GATED_KINDS[tracker.kind] and SAU.OnlyInCombat(tracker)
            and state.shell
            and SAU.IsTrackerActive(trackerId, tracker)
            and SAU.IsModuleActive() then
            local target, grouped = StyleTarget(state)
            local shown = SAU.CombatGateOpen(tracker)
            if target and target:IsShown() ~= shown then
                target:SetShown(shown)
                if grouped then reflow = true end
                -- A hidden container runs no OnUpdate, so one re-shown at
                -- the pull has processed nothing since it was gated off.
                if shown then SAU.Engine.KickTracker(trackerId, "combat-gate") end
            end
        end
    end
    -- Reflowed now, not queued: the deferred reflow lands a frame later, which
    -- would show a returning member at the anchor it held before its group
    -- closed the gap. Group layout is plain frame math and legal in combat.
    if reflow and SAU.Groups then SAU.Groups.ReflowAll() end
end

--------------------------------------------------------------------------------
-- Namespace Promotions
--------------------------------------------------------------------------------

SAU._ApplyStyling = ApplyStyling
SAU._RefreshOpacity = RefreshOpacity
SAU._ApplyIconMode = ApplyIconMode
SAU._ApplyShapeStyling = ApplyShapeStyling
SAU._ApplyTextStyling = ApplyTextStyling
SAU._ApplyBorders = ApplyBorders
SAU._ApplyBarStyling = ApplyBarStyling
SAU._ResolveBarFill = ResolveBarFill
