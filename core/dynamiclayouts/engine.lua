--------------------------------------------------------------------------------
-- core/dynamiclayouts/engine.lua
-- The Dynamic Layouts engine: the adapter registry, the state each adapter is
-- in, and the one apply routine that carries a frame between its base state
-- and its dynamic state through the tween (tween.lua) or a snap.
--
-- A component participates by registering an adapter: the frame, its tier
-- (plain or protected), the channels it supports, and a base
-- getter per channel. The base state is never captured: every restore
-- re-derives it from the getters. The dynamic state comes only from the
-- store seam, addon.DynamicLayoutsStore, which the host file sets and this
-- file reads at the moment of use. The `applied` values kept per adapter are
-- the tween's starting points and the window's readout, never a restore
-- source.
--
-- Zero-touch: a base value is written only on a channel the engine holds, so
-- a frame that never participated never receives a write. Legality follows
-- the channel matrix: opacity is always legal, a plain frame takes every
-- channel in combat, and a protected frame's position and scale skip
-- lockdown and pay at regen through a keyed RunOutOfCombat closure (or the
-- adapter's own regen slot when it names one). Inside PLAYER_REGEN_DISABLED
-- protected writes are still legal, so the combat-entry edge snaps those two
-- channels and tweens alpha.
--------------------------------------------------------------------------------

local addonName, addon = ...

addon.DynamicLayouts = addon.DynamicLayouts or {}
local DL = addon.DynamicLayouts
local Resolver = DL.Resolver
local Tween = DL.Tween

local OWNER = "dynamicLayoutsEngine"

local CHANNELS = { "opacity", "scale", "position" }
local CHANNEL_SET = { opacity = true, scale = true, position = true }
local TIERS = { plain = true, protected = true }

-- The player's two sliders, one per direction, run this range in
-- quarter-second steps; the read clamps a stored value into it.
local SPEED_MIN, SPEED_MAX, SPEED_DEFAULT = 0.25, 2.0, 0.5
DL.SPEED_MIN, DL.SPEED_MAX, DL.SPEED_DEFAULT = SPEED_MIN, SPEED_MAX, SPEED_DEFAULT

-- The delay before a return to the dynamic layout, in whole seconds: the
-- resolver (resolver.lua) keeps its answer at base for this long after the
-- last requirement is met. 0 switches at once.
local DELAY_MIN, DELAY_MAX, DELAY_DEFAULT = 0, 30, 0
DL.DELAY_MIN, DL.DELAY_MAX, DL.DELAY_DEFAULT = DELAY_MIN, DELAY_MAX, DELAY_DEFAULT

-- The target rule: on, the target trigger counts only a neutral or enemy
-- unit, NPC or player, the panel's "Only Neutral/Enemy Targets", the owner's
-- default. The key keeps its first name, from when it counted NPCs alone.
local TARGET_ATTACKABLE_NPCS_DEFAULT = true
DL.TARGET_ATTACKABLE_NPCS_DEFAULT = TARGET_ATTACKABLE_NPCS_DEFAULT

local ANCHORS = {
    TOPLEFT = true, TOP = true, TOPRIGHT = true,
    LEFT = true, CENTER = true, RIGHT = true,
    BOTTOMLEFT = true, BOTTOM = true, BOTTOMRIGHT = true,
}

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

local adapters = {}   -- id -> state record
local registered = {} -- ids in registration order
local groups = {}     -- participation key -> { label, order }
local forced = nil    -- "base" | "dynamic" | nil, session only
local view = nil      -- true while the dynamic view of Edit Mode holds
local viewEnd = nil   -- the view's callback when the engine ends it at combat entry

-- The host seam, read at call time so the host file can load after this one.
local function Store()
    local store = addon.DynamicLayoutsStore
    if type(store) == "table" and type(store.GetRecord) == "function" then
        return store
    end
    return nil
end

local function record(id)
    local store = Store()
    return store and store.GetRecord(id) or nil
end

--- The key a frame takes part under: its group's, or its own id. One
--- checkbox in the view stands for every frame that shares a key.
local function participationKey(id)
    local st = adapters[id]
    return (st and st.def.group) or id
end

local function participating(id)
    local store = Store()
    if not (store and store.GetParticipating) then return false end
    return store.GetParticipating(participationKey(id)) == true
end

--- The duration of a tween in `direction`: "in", toward the dynamic state,
--- or "out", toward the base. Each is its own per-profile setting.
local function speed(direction)
    local store = Store()
    local value = store and store.GetSpeed and store.GetSpeed(direction)
    value = tonumber(value) or SPEED_DEFAULT
    if value < SPEED_MIN then value = SPEED_MIN end
    if value > SPEED_MAX then value = SPEED_MAX end
    return value
end

local function directionTo(state)
    return state == "dynamic" and "in" or "out"
end

--- The delay in seconds the resolver waits before it answers dynamic, a
--- per-profile setting.
local function delay()
    local store = Store()
    local value = store and store.GetDelay and store.GetDelay()
    value = tonumber(value) or DELAY_DEFAULT
    if value < DELAY_MIN then value = DELAY_MIN end
    if value > DELAY_MAX then value = DELAY_MAX end
    return value
end

--- The target rule, a per-profile setting; the default before the store.
local function targetAttackableNPCs()
    local store = Store()
    if not (store and store.GetTargetAttackableNPCs) then
        return TARGET_ATTACKABLE_NPCS_DEFAULT
    end
    return store.GetTargetAttackableNPCs() == true
end

local function frameOf(st)
    local frame = st.def.frame
    if type(frame) == "function" then
        local ok, result = pcall(frame)
        return ok and result or nil
    end
    return frame
end

local DEFAULT_APPLY = {
    opacity = function(frame, a) frame:SetAlpha(a) end,
    scale = function(frame, s) frame:SetScale(s) end,
    position = function(frame, point, x, y)
        frame:ClearAllPoints()
        frame:SetPoint(point, x, y)
    end,
}

--------------------------------------------------------------------------------
-- Decisions and values
--------------------------------------------------------------------------------

--- Whether a frame offering the friendly unit rule has it on: its record's
--- friendlyUnits, on until the player unchecks it.
local function friendlyUnits(id)
    local st = adapters[id]
    if not (st and st.def.friendlyUnits) then return false end
    local rec = record(id)
    return not (rec and rec.friendlyUnits == false)
end

--- The resolver lane a frame follows: "wide", which also counts a friendly
--- NPC target, under its rule, else "main".
local function laneOf(id)
    return friendlyUnits(id) and "wide" or "main"
end

--- What this adapter should be in: the answer is dynamic under the dynamic
--- view (the resolver's own answer is base under Edit Mode), else the forced
--- state, else the resolver's in the frame's lane; and dynamic lands only on
--- a participating frame, whatever the answer's source, so a forced dynamic
--- never marks a frame outside the layout as the engine's. nil before the
--- first resolution.
local function decide(id)
    local answer
    if view then
        answer = "dynamic"
    else
        answer = forced or Resolver.Answer(laneOf(id))
    end
    if answer ~= "dynamic" then return answer end
    return participating(id) and "dynamic" or "base"
end

local function plainNumber(v)
    if type(v) ~= "number" then return nil end
    if issecretvalue and issecretvalue(v) then return nil end
    return v
end

local attachedBase

--- The base value for a channel, from the adapter's getter. nil on a throw or
--- a value of the wrong shape. A frame hanging off another has its spot
--- computed from its anchor's instead (attachedBase).
local function baseValue(st, channel, depth)
    if channel == "position" then
        local rec = attachedBase(st, depth)
        if rec then return rec end
    end
    local getter = st.def.base and st.def.base[channel]
    if type(getter) ~= "function" then return nil end
    local ok, a, b, c = pcall(getter)
    if not ok then
        st.lastError = "base." .. channel .. ": " .. tostring(a)
        return nil
    end
    if channel == "position" then
        if type(a) == "table" then a, b, c = a.point, a.x, a.y end
        if ANCHORS[a] and plainNumber(b) and plainNumber(c) then
            return { point = a, x = b, y = c }
        end
        return nil
    end
    return plainNumber(a)
end

--- The dynamic value for a channel from the store record, or nil when the
--- record leaves the channel at base.
local function dynamicValue(id, channel)
    local rec = record(id)
    if not rec then return nil end
    if channel == "position" then
        if ANCHORS[rec.point] and plainNumber(rec.x) and plainNumber(rec.y) then
            return { point = rec.point, x = rec.x, y = rec.y }
        end
        return nil
    end
    return plainNumber(rec[channel])
end

local EDGES = { TOP = true, BOTTOM = true, LEFT = true, RIGHT = true }
-- Units past the edge, so a glow or a shadow hanging off the frame goes too.
local OFFSCREEN_PAD = 24

--- The edge a frame's record sends it off by, or nil.
local function offscreenEdge(id)
    local rec = record(id)
    local edge = rec and rec.offscreen
    return EDGES[edge] and edge or nil
end

--- The frame's center in its regular layout, relative to the screen center in
--- UI units, and the base scale it was computed at.
local function baseCenter(st, depth)
    local EM = addon.EditMode
    local frame = frameOf(st)
    local b = baseValue(st, "position", depth)
    if not (EM and EM.CenterFromRecord and frame and b) then return nil end
    local bs = st.channelSet and st.channelSet.scale and baseValue(st, "scale") or nil
    if not (bs and bs > 0) then
        local ok, s = pcall(frame.GetScale, frame)
        bs = (ok and plainNumber(s) and s > 0) and s or 1
    end
    local cx, cy = EM.CenterFromRecord(frame, b.point, b.x, b.y, bs)
    if not cx then return nil end
    return cx, cy, bs
end

--- The adapter's attach answer, when the frame hangs off another right now:
--- the anchor frame, the frame's point, the anchor's point, and the offsets
--- in UI units. nil while the frame is placed by its own position.
local function attachOf(st)
    local attach = st.def.attach
    if type(attach) ~= "function" then return nil end
    local ok, anchor, point, relPoint, dx, dy = pcall(attach)
    if not (ok and type(anchor) == "table") then return nil end
    return anchor, point, relPoint, dx, dy
end

-- A chain of attaches deeper than this is a loop.
local ATTACH_DEPTH = 4

--- The anchor's center relative to the screen center and its size, in UI
--- units, in its regular layout: from its own adapter when the engine drives
--- it, else live, since nothing here moves it.
local function anchorRect(anchor, depth)
    local hostId = DL.IdForFrame(anchor)
    local host = hostId and adapters[hostId]
    local ok, w, h = pcall(anchor.GetSize, anchor)
    w, h = ok and plainNumber(w), ok and plainNumber(h)
    if not (w and h) then return nil end
    if host and not host.inert then
        local cx, cy, s = baseCenter(host, depth)
        if not cx then return nil end
        return cx, cy, w * s, h * s
    end
    local okC, cx, cy = pcall(anchor.GetCenter, anchor)
    cx, cy = okC and plainNumber(cx), okC and plainNumber(cy)
    local okS, es = pcall(anchor.GetEffectiveScale, anchor)
    es = okS and plainNumber(es)
    if not (cx and cy and es) then return nil end
    local r = es / UIParent:GetEffectiveScale()
    local ux, uy = UIParent:GetCenter()
    return cx * r - ux, cy * r - uy, w * r, h * r
end

--- Where a frame hanging off another sits in the regular layout, as a CENTER
--- record in its own scale, computed from the anchor's regular spot so it
--- holds while the anchor is somewhere else. nil when the frame is not
--- attached or a rect cannot be read.
attachedBase = function(st, depth)
    depth = (depth or 0) + 1
    if depth > ATTACH_DEPTH then return nil end
    local anchor, point, relPoint, dx, dy = attachOf(st)
    if not anchor then return nil end
    local EM = addon.EditMode
    local frame = frameOf(st)
    local pf = EM and EM.AnchorFraction and EM.AnchorFraction(point)
    local rf = EM and EM.AnchorFraction and EM.AnchorFraction(relPoint)
    dx, dy = plainNumber(dx), plainNumber(dy)
    if not (frame and pf and rf and dx and dy) then return nil end
    local hcx, hcy, hw, hh = anchorRect(anchor, depth)
    if not hcx then return nil end
    local fs = st.channelSet and st.channelSet.scale and baseValue(st, "scale") or nil
    if not (fs and fs > 0) then
        local okS, s = pcall(frame.GetScale, frame)
        fs = (okS and plainNumber(s) and s > 0) and s or 1
    end
    local ok, fw, fh = pcall(frame.GetSize, frame)
    fw, fh = ok and plainNumber(fw), ok and plainNumber(fh)
    if not (fw and fh) then return nil end
    local cx = hcx + (rf[1] - 0.5) * hw + dx - (pf[1] - 0.5) * fw * fs
    local cy = hcy + (rf[2] - 0.5) * hh + dy - (pf[2] - 0.5) * fh * fs
    return { point = "CENTER", x = cx / fs, y = cy / fs }
end

--- The off-screen position, as a CENTER record in the frame's own scale. The
--- frame keeps its regular layout's coordinate along the edge and goes fully
--- past the edge at its dynamic scale, computed at apply time so it holds at
--- any resolution or UI scale.
local function offscreenValue(st, edge)
    local frame = frameOf(st)
    local cx, cy, bs = baseCenter(st)
    if not cx then return nil end
    local ds = st.channelSet.scale and dynamicValue(st.def.id, "scale") or nil
    if not (ds and ds > 0) then ds = bs end
    local ok, w, h = pcall(frame.GetSize, frame)
    w, h = ok and plainNumber(w), ok and plainNumber(h)
    if not (w and h) then return nil end
    local W, H = UIParent:GetSize()
    if edge == "LEFT" then
        cx = -W / 2 - w * ds / 2 - OFFSCREEN_PAD
    elseif edge == "RIGHT" then
        cx = W / 2 + w * ds / 2 + OFFSCREEN_PAD
    elseif edge == "TOP" then
        cy = H / 2 + h * ds / 2 + OFFSCREEN_PAD
    else
        cy = -H / 2 - h * ds / 2 - OFFSCREEN_PAD
    end
    return { point = "CENTER", x = cx / ds, y = cy / ds }
end

--- Target value and whether it is the base. A dynamic state whose record is
--- silent on a channel targets the base for that channel, with one
--- re-expression: a silent position under a dynamic scale keeps the anchor
--- point on its screen spot, so the frame scales in place. Offsets are in the
--- frame's own scale, so the base pair is multiplied by base over dynamic.
--- An off-screen edge outranks the record's own position. A frame hanging
--- off another is pinned to its regular spot when its record is silent, so
--- its anchor's move in the dynamic layout never carries it along.
local function valueFor(st, channel, state)
    if state == "dynamic" then
        if channel == "position" then
            local edge = offscreenEdge(st.def.id)
            local value = edge and offscreenValue(st, edge)
            if value then return value, false end
        end
        local value = dynamicValue(st.def.id, channel)
        if value ~= nil then return value, false end
        if channel == "position" and st.channelSet.scale then
            local b = baseValue(st, "position")
            local bs, ds = baseValue(st, "scale"), dynamicValue(st.def.id, "scale")
            if b and bs and ds and bs ~= ds and bs > 0 and ds > 0 then
                return { point = b.point, x = b.x * bs / ds, y = b.y * bs / ds }, false
            end
        end
        if channel == "position" and attachOf(st) then
            local b = baseValue(st, "position")
            if b then return b, false end
        end
    end
    return baseValue(st, channel), true
end

local function channelLegal(st, channel)
    if channel == "opacity" then return true end
    if st.def.tier ~= "protected" then return true end
    return not InCombatLockdown()
end

--- A channel the engine has a hand on: written to a non-base value, or in
--- flight. A deferred channel alone does not count; its closure re-derives.
local function isHeld(st, channel)
    return st.holds[channel] or Tween.IsActive(st.def.id, channel)
end

--------------------------------------------------------------------------------
-- Writes
--------------------------------------------------------------------------------

local function applier(st, channel)
    local apply = st.def.apply and st.def.apply[channel]
    if type(apply) == "function" then return apply end
    return DEFAULT_APPLY[channel]
end

--- A frame clamped to the screen cannot go off it, so the clamp comes off
--- while a slide heads off-screen, and goes back on once a position lands
--- anywhere else. A protected frame takes the write out of lockdown only,
--- where its position channel is legal anyway.
local function releaseClamp(st, frame)
    if st.clampKept or not frame.IsClampedToScreen then return end
    local ok, clamped = pcall(frame.IsClampedToScreen, frame)
    if ok and clamped == true and pcall(frame.SetClampedToScreen, frame, false) then
        st.clampKept = true
    end
end

local function restoreClamp(st, frame)
    if not st.clampKept then return end
    if pcall(frame.SetClampedToScreen, frame, true) then st.clampKept = nil end
end

--- The final write for a channel, through the adapter's applier.
local function writeFinal(st, channel, value, isBase)
    local frame = frameOf(st)
    if not frame then return false end
    local ok, err
    if channel == "position" then
        -- Home for a frame hanging off another is its anchor, not the spot
        -- computed from it, so it follows its anchor again at base.
        local reattach = st.def.reattach
        if isBase and type(reattach) == "function" and attachOf(st) then
            ok, err = pcall(reattach, frame)
        else
            ok, err = pcall(applier(st, channel), frame, value.point, value.x, value.y)
        end
    else
        ok, err = pcall(applier(st, channel), frame, value)
    end
    if channel == "position" then
        st.centered = nil
        if ok and not st.offscreenTarget then restoreClamp(st, frame) end
    end
    if not ok then
        st.lastError = channel .. ": " .. tostring(err)
        return false
    end
    st.applied[channel] = value
    st.holds[channel] = not isBase
    st.deferred[channel] = nil
    return true
end

local function frameScaleOf(frame)
    local ok, s = pcall(frame.GetScale, frame)
    s = ok and plainNumber(s) or nil
    return (s and s > 0) and s or 1
end

--- The per-tick write. Position ticks hold one CENTER anchor against the
--- screen center, in the frame's own scale; the finish sets the real point.
local function writeTick(st, channel, a, b)
    local frame = frameOf(st)
    if not frame then return end
    if channel == "position" then
        if not st.centered then
            frame:ClearAllPoints()
            st.centered = true
        end
        frame:SetPoint("CENTER", UIParent, "CENTER", a, b)
        -- The slide's last center in UI units, so a yield to lockdown mid-slide
        -- resumes from here at regen rather than from the base record.
        local s = frameScaleOf(frame)
        st.applied.position = { center = { a * s, b * s } }
    elseif channel == "opacity" then
        -- Through the definition's writer when it has one, as the final write
        -- is, so a writer that folds a rule of its own into the alpha holds
        -- through a tween.
        applier(st, "opacity")(frame, a)
        st.applied.opacity = a
    else
        frame:SetScale(a)
        st.applied.scale = a
    end
end

local applyState

--- Pay a channel that missed its window: at regen, through the adapter's own
--- slot when it names one, else the keyed RunOutOfCombat queue. The closure
--- re-derives everything at drain time rather than replaying a value.
local function defer(st, channel)
    st.deferred[channel] = true
    local id = st.def.id
    local function reapply()
        DL.Reapply(id, channel)
    end
    if type(st.def.queue) == "function" then
        local ok, err = pcall(st.def.queue, channel, reapply)
        if ok then return end
        st.lastError = "queue: " .. tostring(err)
    end
    addon.Events.RunOutOfCombat(reapply, "DL:" .. tostring(id) .. ":" .. channel)
end

--- Where a channel is now, as the tween's starting point: in flight, then the
--- last write, then the base. Never a live read off the frame.
local function currentValue(st, channel)
    local id = st.def.id
    if Tween.IsActive(id, channel) then
        if channel == "position" then
            local cx, cy = Tween.Current(id, channel)
            return { center = { cx, cy } }
        end
        return Tween.Current(id, channel)
    end
    local applied = st.applied[channel]
    if st.holds[channel] and applied ~= nil then
        return applied
    end
    return baseValue(st, channel)
end

--- Build the position endpoints as center pairs. `fromScale` and `toScale`
--- are the scale channel's endpoints when it travels too, else the frame's.
local function positionEndpoints(st, frame, fromValue, toRecord, fromScale, toScale)
    local EM = addon.EditMode
    if not (EM and EM.CenterFromRecord) then return nil end
    local from
    if type(fromValue) == "table" and fromValue.center then
        from = fromValue.center
    elseif type(fromValue) == "table" and fromValue.point then
        local cx, cy = EM.CenterFromRecord(frame, fromValue.point, fromValue.x, fromValue.y, fromScale)
        if cx then from = { cx, cy } end
    end
    local tx, ty = EM.CenterFromRecord(frame, toRecord.point, toRecord.x, toRecord.y, toScale)
    if not (from and tx) then return nil end
    return from, { tx, ty }
end

--- The one apply routine. mode is "snap" (no tween), "tween", or "sync" (the
--- regen-disabled window: protected position and scale snap while they are
--- still legal, opacity tweens). `only` limits the pass to a channel set.
applyState = function(st, state, mode, only)
    if state == nil then return end
    st.target = state
    local id = st.def.id
    local frame = frameOf(st)
    if not frame then return end

    local plan = {}
    for _, ch in ipairs(st.def.channels) do
        if not only or only[ch] then
            local value, isBase = valueFor(st, ch, state)
            if value ~= nil and not (isBase and not isHeld(st, ch)) then
                plan[ch] = { to = value, base = isBase }
            end
        end
    end
    if plan.position then
        st.offscreenTarget = state == "dynamic" and offscreenEdge(id) ~= nil or nil
        if st.offscreenTarget and channelLegal(st, "position") then releaseClamp(st, frame) end
    end

    local tweenChannels = nil
    for _, ch in ipairs(CHANNELS) do
        local p = plan[ch]
        if p then
            local snapThis = mode == "snap"
                or (mode == "sync" and ch ~= "opacity" and st.def.tier == "protected")
            if snapThis then
                Tween.Drop(id, ch)
                if channelLegal(st, ch) then
                    writeFinal(st, ch, p.to, p.base)
                else
                    defer(st, ch)
                end
            else
                tweenChannels = tweenChannels or {}
                tweenChannels[ch] = p
            end
        end
    end
    if not tweenChannels then return end

    local frameScale = frameScaleOf(frame)
    local spec = { channels = {} }
    local scaleP = tweenChannels.scale
    local fromScale, toScale = frameScale, frameScale
    if scaleP then
        local from = currentValue(st, "scale") or frameScale
        spec.channels.scale = { from = from, to = scaleP.to, base = scaleP.base }
        fromScale, toScale = from, scaleP.to
    end
    local opacityP = tweenChannels.opacity
    if opacityP then
        spec.channels.opacity = {
            from = currentValue(st, "opacity") or 1,
            to = opacityP.to,
            base = opacityP.base,
        }
    end
    local positionP = tweenChannels.position
    if positionP then
        local from, to = positionEndpoints(st, frame, currentValue(st, "position"),
            positionP.to, fromScale, toScale)
        if from then
            spec.channels.position = { from = from, to = to, base = positionP.base, record = positionP.to }
            -- A fresh slide clears the anchors on its first tick, whatever
            -- wrote them since the last one.
            st.centered = nil
        else
            -- No readable rect: land it without the slide.
            Tween.Drop(id, "position")
            if channelLegal(st, "position") then
                writeFinal(st, "position", positionP.to, positionP.base)
            else
                defer(st, "position")
            end
        end
    end
    if next(spec.channels) == nil then return end

    spec.frame = frame
    spec.duration = speed(directionTo(state))
    spec.scale = frameScale
    spec.legal = function(ch) return channelLegal(st, ch) end
    spec.write = function(ch, a, b) writeTick(st, ch, a, b) end
    spec.finish = function(ch, to, isBase, ok)
        if ok then
            writeFinal(st, ch, to, isBase)
        else
            -- Yielded mid-flight: the frame sits off base, so the channel is
            -- held and the regen reapply starts from the last tick.
            if st.applied[ch] ~= nil then st.holds[ch] = true end
            defer(st, ch)
        end
    end
    Tween.Start(id, spec)
end

--------------------------------------------------------------------------------
-- API
--------------------------------------------------------------------------------

--- def = {
---   id       = string, the layout key the record sits beside,
---   label    = string, window text,
---   frame    = Frame | function() -> Frame,
---   tier     = "plain" | "protected",
---   channels = ordered subset of { "opacity", "scale", "position" },
---   base     = { [channel] = function() -> value }; position returns point, x, y,
---   apply    = { [channel] = function(frame, ...) }, optional final writers,
---   queue    = function(channel, reapply), optional, the protected tier's slot,
---   group    = string, optional, a key from DL.RegisterGroup: the frame takes
---              part when the group does, under one checkbox,
---   dropTarget = boolean, optional: the frame takes a drop from the cursor,
---              so a held action brings the layout back while the frame takes
---              part (resolver.lua, holdingAction),
---   attach   = function() -> anchor, point, relPoint, dx, dy, optional: the
---              frame another one hangs off right now, the two points and the
---              offsets in UI units; nil while it is placed by its own
---              position. The dynamic layout ignores the attach: the frame
---              keeps its own place there, its regular spot until its record
---              says otherwise, and its anchor's move never carries it,
---   reattach = function(frame), required with attach: the write that hangs
---              the frame back off its anchor when it lands at base,
---   friendlyUnits = boolean, optional: the frame offers the rule that a
---              friendly unit as target brings it back too, over the target
---              rule's neutral or enemy units only; on until its record's
---              friendlyUnits is false (resolver.lua, the wide lane),
--- }
--- Re-registering an id replaces the def and keeps the state. A bad def
--- leaves the adapter inert with its reason in lastError.
function DL.Register(def)
    if type(def) ~= "table" or type(def.id) ~= "string" then return nil end
    local id = def.id
    local st = adapters[id]
    if not st then
        st = {
            def = def,
            order = #registered + 1,
            holds = {},
            applied = {},
            deferred = {},
        }
        adapters[id] = st
        registered[#registered + 1] = id
    else
        -- A channel the new definition drops is released: its tween dropped
        -- and its hold cleared, since the component re-landed that channel's
        -- base itself before re-registering (the cast bar switching to a
        -- snap mode). The snap below then lands every channel still in
        -- flight, which is right for the same reason; a keyed regen closure
        -- filed for the cleared channel fires later and finds nothing owed.
        local keep = {}
        if type(def.channels) == "table" then
            for _, ch in ipairs(def.channels) do keep[ch] = true end
        end
        for ch in pairs(st.channelSet or {}) do
            if not keep[ch] then
                Tween.Drop(id, ch)
                st.holds[ch], st.applied[ch], st.deferred[ch] = nil, nil, nil
                if ch == "position" then st.centered = nil end
            end
        end
        st.def = def
    end
    st.lastError = nil
    st.inert = nil

    if not TIERS[def.tier] then
        st.inert = "tier " .. tostring(def.tier)
    elseif type(def.channels) ~= "table" or #def.channels == 0 then
        st.inert = "no channels"
    else
        for _, ch in ipairs(def.channels) do
            if not CHANNEL_SET[ch] then
                st.inert = "channel " .. tostring(ch)
                break
            end
            if type(def.base) ~= "table" or type(def.base[ch]) ~= "function" then
                st.inert = "no base getter for " .. ch
                break
            end
        end
    end
    if st.inert then
        st.lastError = st.inert
        return st
    end
    st.channelSet = {}
    for _, ch in ipairs(def.channels) do st.channelSet[ch] = true end

    -- A frame registered after the first resolution lands in its state at
    -- once, as a snap; before it, the initial edge does the same.
    if Resolver.Answer() ~= nil then
        applyState(st, decide(id), "snap")
    end
    return st
end

function DL.Get(id)
    return adapters[id]
end

function DL.Ids()
    return registered
end

--- The adapter registered on a frame, for the Edit Mode seams that know the
--- frame and not the id (core/editmode/positionables.lua).
function DL.IdForFrame(frame)
    if not frame then return nil end
    for _, id in ipairs(registered) do
        local st = adapters[id]
        if not st.inert and frameOf(st) == frame then return id end
    end
    return nil
end

--- The live adapters as { id, label, tier } in registration order, for a
--- surface that lists them (the dynamic view's frame checkboxes).
function DL.Definitions()
    local out = {}
    for _, id in ipairs(registered) do
        local st = adapters[id]
        if not st.inert then
            out[#out + 1] = { id = id, label = st.def.label or id, tier = st.def.tier }
        end
    end
    return out
end

--- Drop an adapter whose frame is gone for good (a deleted action bar
--- cluster). Its tweens stop where they are; a regen closure filed for it
--- finds no adapter and returns.
function DL.Unregister(id)
    local st = adapters[id]
    if not st then return end
    Tween.Cancel(id)
    adapters[id] = nil
    for i = #registered, 1, -1 do
        if registered[i] == id then table.remove(registered, i) end
    end
    for i, known in ipairs(registered) do
        adapters[known].order = i
    end
end

--- A participation key several adapters share through `group` in their
--- definitions, with the label its checkbox reads and its place in the list.
function DL.RegisterGroup(key, label, order)
    if type(key) ~= "string" then return end
    groups[key] = { label = label or key, order = tonumber(order) or 100 }
end

DL.ParticipationKey = participationKey
DL.IsParticipating = participating

--- The view's checkbox list: one entry per participation key with at least
--- one live adapter, as { key, label, ids }, registered groups first in their
--- order, then single frames in registration order.
function DL.Groups()
    local byKey, out = {}, {}
    for _, id in ipairs(registered) do
        local st = adapters[id]
        if not st.inert then
            local key = participationKey(id)
            local entry = byKey[key]
            if not entry then
                local g = groups[key]
                entry = {
                    key = key,
                    label = g and g.label or st.def.label or id,
                    sort = g and g.order or (1000 + st.order),
                    ids = {},
                }
                byKey[key] = entry
                out[#out + 1] = entry
            end
            entry.ids[#entry.ids + 1] = id
        end
    end
    table.sort(out, function(a, b) return a.sort < b.sort end)
    return out
end

--- Join or leave every frame under a key; each tweens to its new state.
function DL.SetParticipating(key, on)
    local store = Store()
    if not (store and store.SetParticipating) then return end
    store.SetParticipating(key, on and true or false)
    for _, id in ipairs(registered) do
        if participationKey(id) == key then DL.Refresh(id, "tween") end
    end
end

--- The edge a frame's dynamic record sends it off by, or nil.
function DL.OffscreenEdge(id)
    if not adapters[id] then return nil end
    return offscreenEdge(id)
end

--- The frame's center in its regular layout, relative to the screen center
--- in UI units: where its off-screen tab stands along the edge.
function DL.BaseCenter(id)
    local st = adapters[id]
    if not st or st.inert then return nil end
    local cx, cy = baseCenter(st)
    return cx, cy
end

--- One channel's base value from the adapter's getter (position as a
--- record), or nil; and the record's own value for it, or nil.
function DL.BaseValue(id, channel)
    local st = adapters[id]
    if not st or st.inert then return nil end
    return baseValue(st, channel)
end

--- Whether the adapter can hang off another frame, which the dynamic view's
--- drop and Position row ignore.
function DL.Detaches(id)
    local st = adapters[id]
    return (st and not st.inert and type(st.def.attach) == "function") or false
end

function DL.DynamicValue(id, channel)
    if not adapters[id] then return nil end
    return dynamicValue(id, channel)
end

--- The transition duration the next tween in `direction` takes, clamped:
--- "in" toward the dynamic state, "out" toward the base.
function DL.Speed(direction)
    return speed(direction)
end

--- The delay before a return to the dynamic layout, clamped; the resolver
--- reads it at the moment a requirement is met.
function DL.Delay()
    return delay()
end

--- What a state opacity fade takes from the panel (core/opacity.lua, "The
--- state fade"): the "when leaving" duration, for both directions, and the
--- wait before a change that leaves combat or a target. The wait holds only
--- while the feature is on. The duration answers either way, since the
--- store's speed is not behind the Features row.
function DL.FadeTiming()
    local store = Store()
    local on = store and store.IsEnabled and store.IsEnabled()
    return speed("in"), on and delay() or 0
end

--- Whether the target trigger counts only a neutral or enemy unit; the
--- resolver reads it on every target change.
function DL.TargetAttackableNPCs()
    return targetAttackableNPCs()
end

--- Whether the frame offers the friendly unit rule, and whether it is on.
function DL.OffersFriendlyUnits(id)
    local st = adapters[id]
    return (st and not st.inert and st.def.friendlyUnits) and true or false
end

function DL.FriendlyUnits(id)
    return friendlyUnits(id)
end

--- Turn the frame's friendly unit rule on or off; it moves to its new lane's
--- answer.
function DL.SetFriendlyUnits(id, on)
    local store = Store()
    if not (store and store.SetRecord and DL.OffersFriendlyUnits(id)) then return end
    store.SetRecord(id, { friendlyUnits = on and true or false })
    DL.Refresh(id, "tween")
end

--- Whether any frame that takes a drop from the cursor takes part, which is
--- when a held action brings the layout back (resolver.lua, holdingAction).
function DL.DropTargetParticipating()
    for _, id in ipairs(registered) do
        local st = adapters[id]
        if st and not st.inert and st.def.dropTarget and participating(id) then
            return true
        end
    end
    return false
end

--- Re-run the decision for one adapter. mode: "snap" or "tween".
function DL.Refresh(id, mode)
    local st = adapters[id]
    if not st or st.inert then return end
    applyState(st, decide(id), mode or "tween")
end

function DL.RefreshAll(mode)
    for _, id in ipairs(registered) do
        DL.Refresh(id, mode)
    end
end

--- The deferred closure's entry. One call pays every channel still owed, in
--- one pass, so a position that missed its window slides to endpoints
--- computed at the scale it travels with; the other channel's closure then
--- finds nothing owed and returns.
function DL.Reapply(id, channel)
    local st = adapters[id]
    if not st or st.inert then return end
    if channel and not st.deferred[channel] then return end
    local only = {}
    for ch in pairs(st.deferred) do only[ch] = true end
    if next(only) == nil then return end
    for ch in pairs(only) do st.deferred[ch] = nil end
    applyState(st, decide(id), "tween", only)
end

--- For a component that has just re-applied its own base geometry (a
--- positionable restore on a layout switch). The restore replaced every
--- anchor, so a slide in flight clears them again on its next tick. Then the
--- two geometry channels snap to the current target: both when it is dynamic,
--- and whichever is in flight when it is base, so a base-ward slide does not
--- finish on the position it was started from. A no-op on an adapter without
--- those channels.
function DL.Reassert(id)
    local st = adapters[id]
    if not st or st.inert or st.target == nil then return end
    st.centered = nil
    local only = {}
    for _, ch in ipairs({ "scale", "position" }) do
        if st.target == "dynamic" or Tween.IsActive(id, ch) then only[ch] = true end
    end
    if next(only) then applyState(st, st.target, "snap", only) end
end

function DL.IsDynamic(id)
    local st = adapters[id]
    return st and st.target == "dynamic" or false
end

--- Whether the engine has a hand on one channel of a frame: written off
--- base, in flight, or owed at regen. A component writes its own base value
--- for a channel (its Opacity setting, say) only while this is false. The
--- target alone is the wrong gate: a dynamic state whose record is silent on
--- the channel targets the base, which the engine never writes unheld, so a
--- component that waits on IsDynamic leaves the setting unapplied for as
--- long as the dynamic layout holds.
function DL.HoldsChannel(id, channel)
    local st = adapters[id]
    if not st or st.inert then return false end
    return (isHeld(st, channel) or st.deferred[channel]) and true or false
end

--- The forced state, session only: "base", "dynamic" or nil.
function DL.SetForced(state)
    if state ~= "base" and state ~= "dynamic" then state = nil end
    forced = state
    DL.RefreshAll("tween")
end

--- The dynamic view of Edit Mode. On, every enabled record
--- holds its dynamic state whatever the resolver says, and the pass plays
--- the transition. Off, mode says how the base comes back: "tween" plays it
--- (the view's Done button); "defer" arms one refresh for the next frame,
--- after the resolver's own exit resolution, so a view ended by Edit Mode
--- closing makes one motion to whatever the triggers say. The engine ends
--- the view itself at combat entry, inside the regen-disabled window, and
--- calls onEnd("combat") so the surface tears down there.
function DL.SetView(on, mode, onEnd)
    if on then
        view = true
        viewEnd = onEnd
        forced = nil
        DL.RefreshAll("tween")
        return
    end
    view = nil
    viewEnd = nil
    if mode == "defer" then
        C_Timer.After(0, function() DL.RefreshAll("tween") end)
    else
        DL.RefreshAll(mode or "tween")
    end
end

function DL.IsView()
    return view == true
end

--- Set by the resolver's trigger verb; the host's store persists it.
function DL.PersistTrigger(name, on)
    local store = Store()
    if store and store.SetTrigger then
        store.SetTrigger(name, on)
    end
end

--------------------------------------------------------------------------------
-- Edges
--------------------------------------------------------------------------------

--- Snap every adapter to its decided state, then cancel whatever the snap did
--- not take. Snap first: a channel tweening away from base is unheld, and
--- once cancelled it is no longer in flight either, so the snap would skip it
--- and leave the frame partway.
local function landAll(edge)
    for _, id in ipairs(registered) do
        local st = adapters[id]
        if not st.inert and not (edge and edge.lane and edge.lane ~= laneOf(id)) then
            if edge then st.lastEdge = edge end
            applyState(st, decide(id), "snap")
            Tween.Cancel(id)
        end
    end
end

Resolver.Subscribe(OWNER, function(_, info)
    local mode
    if info.initial or info.origin == "editmode" then
        mode = "snap"
    elseif info.origin == "sync" then
        mode = "sync"
    else
        mode = "tween"
    end
    if info.origin == "editmode" then
        forced = nil
    end
    -- Each lane publishes its own edges; a frame hears only its lane's.
    local lane = info.lane or "main"
    local edge = { wall = info.wall, origin = info.origin, answer = info.answer, mode = mode, lane = lane }
    if mode == "snap" then
        landAll(edge)
        return
    end
    for _, id in ipairs(registered) do
        local st = adapters[id]
        if not st.inert and laneOf(id) == lane then
            st.lastEdge = edge
            applyState(st, decide(id), mode)
        end
    end
end)

-- Edit Mode outranks everything, the forced state included. The resolver's
-- own enter hook publishes the base edge only when its answer changes, so a
-- forced dynamic held against a base answer would survive entry without this
-- hook, which runs second (first-registration order) and clears it. After a
-- published edge the pass finds nothing held or moving and writes nothing.
addon.EditMode.OnEditMode(OWNER, {
    enter = function()
        forced = nil
        view = nil
        landAll()
    end,
})

-- Registered after the resolver's own handler, so it runs second inside the
-- pre-lockdown window. First the dynamic view, if one holds: no dynamic
-- value stands in combat from a player-facing surface (the owner's rule),
-- so the view ends here and every frame lands at base on the
-- sync edge while the protected writes are still legal. Then a protected
-- frame's position and scale still in flight land, for the case no edge
-- covers: a base tween still running when combat starts, or the inCombat
-- trigger switched off.
addon.Events.On(OWNER, "PLAYER_REGEN_DISABLED", function()
    if view then
        view = nil
        local onEnd = viewEnd
        viewEnd = nil
        DL.RefreshAll("sync")
        if onEnd then
            local ok, err = pcall(onEnd, "combat")
            if not ok then geterrorhandler()(err) end
        end
    end
    for _, id in ipairs(registered) do
        local st = adapters[id]
        if st.def.tier == "protected" then
            Tween.Finish(id, { position = true, scale = true })
        end
    end
end)

--------------------------------------------------------------------------------
-- Debug: verbs on the resolver's command, a section in its window
--------------------------------------------------------------------------------

local function describeValue(channel, value)
    if value == nil then return "-" end
    if channel == "position" then
        if value.center then
            return string.format("sliding %.0f,%.0f", value.center[1], value.center[2])
        end
        return string.format("%s %.0f,%.0f", tostring(value.point), value.x or 0, value.y or 0)
    end
    return string.format("%.2f", value)
end

local function section(push)
    local store = Store()
    push("adapters (%d registered, speed in %.2fs out %.2fs, delay %.1fs, force %s, view %s, store %s)",
        #registered, speed("in"), speed("out"), delay(), forced or "off", view and "on" or "off",
        store and "set" or "MISSING")
    if #registered == 0 then
        push("  (none)")
        return
    end
    for _, id in ipairs(registered) do
        local st = adapters[id]
        local def = st.def
        if st.inert then
            push("  [%s] %s  INERT: %s", id, tostring(def.label), st.inert)
        else
            local edge = st.lastEdge
            push("  [%s] %s  %s  joined %s (%s)  lane %s  offscreen %s  channels %s  target %s  edge %s",
                id, tostring(def.label), def.tier,
                participating(id) and "on" or "off", participationKey(id), laneOf(id),
                offscreenEdge(id) or "-",
                table.concat(def.channels, ","),
                st.target or "(none)",
                edge and string.format("%s %s/%s", edge.wall, edge.origin, edge.mode) or "-")
            local flight = Tween.Get(id)
            for _, ch in ipairs(def.channels) do
                push("      %-9s applied %-14s %-6s dynamic %-14s base %s",
                    ch,
                    describeValue(ch, st.applied[ch]),
                    st.holds[ch] and "holds" or "",
                    describeValue(ch, dynamicValue(id, ch)),
                    describeValue(ch, baseValue(st, ch)))
            end
            if flight then
                local parts = {}
                for ch, c in pairs(flight.channels) do
                    if ch == "position" then
                        parts[#parts + 1] = string.format("position -> %s", describeValue(ch, c.record))
                    else
                        parts[#parts + 1] = string.format("%s %.2f -> %.2f", ch, c.current or c.from, c.to)
                    end
                end
                push("      tween     %3.0f%%  %s", (flight.progress or 0) * 100, table.concat(parts, "  "))
            end
            local owed = {}
            for _, ch in ipairs(CHANNELS) do
                if st.deferred[ch] then owed[#owed + 1] = ch end
            end
            if #owed > 0 then
                push("      queued    %s (%s)", table.concat(owed, ", "),
                    type(def.queue) == "function" and "adapter slot" or "RunOutOfCombat")
            end
            if st.lastError then
                push("      error     %s", st.lastError)
            end
        end
    end
end

local function resolveId(id)
    if type(id) ~= "string" then return nil end
    if adapters[id] then return id end
    local lowered = string.lower(id)
    for _, known in ipairs(registered) do
        if string.lower(known) == lowered then return known end
    end
    return nil
end

local function onOff(word)
    local lowered = string.lower(tostring(word or ""))
    if lowered == "on" then return true end
    if lowered == "off" then return false end
    return nil
end

local function enableVerb(id, state)
    id = resolveId(id)
    local on = onOff(state)
    local store = Store()
    if not (id and on ~= nil and store) then return addon.Commands.USAGE end
    DL.SetParticipating(participationKey(id), on)
end

local OFFSCREEN_WORDS = { up = "TOP", down = "BOTTOM", left = "LEFT", right = "RIGHT" }

local function valueVerb(id, field, raw)
    id = resolveId(id)
    local store = Store()
    if not (id and store) then return addon.Commands.USAGE end
    field = string.lower(tostring(field or ""))
    local fields
    if string.lower(tostring(raw or "")) == "off" then
        -- The store merges, so false is how a field clears; the readers
        -- type-check and read it as absent.
        if not (field == "opacity" or field == "scale" or field == "x" or field == "y"
                or field == "point" or field == "offscreen") then
            return addon.Commands.USAGE
        end
        fields = { [field] = false }
    elseif field == "opacity" then
        local v = tonumber(raw)
        if not v or v < 0 or v > 1 then return addon.Commands.USAGE end
        fields = { opacity = v }
    elseif field == "scale" then
        local v = tonumber(raw)
        if not v or v < 0.25 or v > 4 then return addon.Commands.USAGE end
        fields = { scale = v }
    elseif field == "x" or field == "y" then
        local v = tonumber(raw)
        if not v then return addon.Commands.USAGE end
        fields = { [field] = v }
    elseif field == "point" then
        local point = string.upper(tostring(raw or ""))
        if not ANCHORS[point] then return addon.Commands.USAGE end
        fields = { point = point }
    elseif field == "offscreen" then
        local edge = OFFSCREEN_WORDS[string.lower(tostring(raw or ""))]
        if not edge then return addon.Commands.USAGE end
        fields = { offscreen = edge }
    else
        return addon.Commands.USAGE
    end
    store.SetRecord(id, fields)
    DL.Refresh(id, "tween")
end

local DIRECTIONS = { ["in"] = true, out = true }

-- `speed <seconds>` sets both directions; `speed <in|out> <seconds>` one.
local function speedVerb(a, b)
    local store = Store()
    if not (store and store.SetSpeed) then return addon.Commands.USAGE end
    local word = string.lower(tostring(a or ""))
    local direction = DIRECTIONS[word] and word or nil
    local v = tonumber(direction and b or a)
    if not v or (not direction and b ~= nil) then return addon.Commands.USAGE end
    if v < SPEED_MIN then v = SPEED_MIN end
    if v > SPEED_MAX then v = SPEED_MAX end
    if direction then
        store.SetSpeed(direction, v)
    else
        store.SetSpeed("in", v)
        store.SetSpeed("out", v)
    end
end

local function delayVerb(raw)
    local store = Store()
    local v = tonumber(raw)
    if not (store and store.SetDelay and v) then return addon.Commands.USAGE end
    if v < DELAY_MIN then v = DELAY_MIN end
    if v > DELAY_MAX then v = DELAY_MAX end
    store.SetDelay(v)
end

local function forceVerb(state)
    local lowered = string.lower(tostring(state or ""))
    if lowered == "base" or lowered == "dynamic" then
        DL.SetForced(lowered)
    elseif lowered == "off" then
        DL.SetForced(nil)
    else
        return addon.Commands.USAGE
    end
end

local verbs = DL.DebugVerbs
verbs[#verbs + 1] = { word = "enable", usage = "enable <id> <on|off>",
    help = "let a frame's group take its dynamic state; ids are the window's adapter rows", fn = enableVerb }
verbs[#verbs + 1] = { word = "value", usage = "value <id> <opacity|scale|x|y|point|offscreen> <value|off>",
    help = "set one field of a frame's dynamic record (opacity 0..1, scale 0.25..4, offscreen up|down|left|right); off clears it", fn = valueVerb }
verbs[#verbs + 1] = { word = "speed", usage = "speed [in|out] <0.25..2>",
    help = "the transition duration in seconds, per profile: into the dynamic layout, out of it, or both", fn = speedVerb }
verbs[#verbs + 1] = { word = "delay", usage = "delay <0..30>",
    help = "seconds the return to the dynamic layout waits after the last requirement is met, per profile", fn = delayVerb }
verbs[#verbs + 1] = { word = "force", usage = "force <base|dynamic|off>",
    help = "hold a state in place of the triggers' answer, this session; a frame still needs its checkbox; Edit Mode clears it", fn = forceVerb }

DL.DebugSections[#DL.DebugSections + 1] = section
