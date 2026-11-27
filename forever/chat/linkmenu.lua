--------------------------------------------------------------------------------
-- forever/chat/linkmenu.lua
-- The menu a right-click on a link in a chat line opens: a player's name, a
-- Battle.net name or a channel's name. The framework's popup list draws it
-- at the cursor in the contextMenu chrome role, as the tab's menu is drawn.
--
-- The player and Battle.net menus hold Blizzard's rows as its FRIEND and
-- BN_FRIEND unit menus show them from a chat line, where the context carries
-- no unit and no GUID (Blizzard_UnitPopupShared/UnitPopupSharedMenus.lua,
-- Blizzard_UnitPopup/Standard/UnitPopupMenus.lua): Invite, Whisper, Ignore,
-- Report Chat, Copy Character Name. Each row makes the call Blizzard's row
-- makes. The channel menu is Camelot's own, Leave Channel and Settings:
-- Blizzard's one row there, Move to New Window, needs pop-out windows.
--
-- Blizzard's own menus are not opened from here. Its channel and combat log
-- menus take the chat frame as their owner and close when the owner is not
-- visible (Blizzard_Menu/Menu.lua), which a parked window never is, and a
-- menu opened from addon Lua is forbidden under Forever's gamepad UI.
--
-- No row is a secure action, so the list is a plain frame and opens in
-- combat. Move to Whisper Window, Delete Message on a community line and
-- Report AFK stay off.
--------------------------------------------------------------------------------

local addonName, addon = ...

local CR = addon.ChatReplica

local LinkMenu = {}
CR.LinkMenu = LinkMenu

local label = CR.Menu.Label

local list          -- the popup list, built on the first open
local current       -- the record the open menu is for
local opens = 0

local WIDTH = 190

-- The rows that are headings.
local TITLES = { name = true, interact = true, other = true }

-- GetDisplayedInviteType's answers and the label each row carries.
local INVITE_LABELS = {
    INVITE = { "PARTY_INVITE", "Invite" },
    SUGGEST_INVITE = { "SUGGEST_INVITE", "Suggest Invite" },
    REQUEST_INVITE = { "REQUEST_INVITE", "Request Invite" },
}

--- A Blizzard function under pcall: nil when the client lacks it or it throws.
local function call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b = pcall(fn, ...)
    if ok then return a, b end
    return nil
end

local function inviteLabel(inviteType)
    local pair = INVITE_LABELS[inviteType] or INVITE_LABELS.INVITE
    return label(pair[1], pair[2])
end

--------------------------------------------------------------------------------
-- A player's name
--------------------------------------------------------------------------------
-- player:Name-Realm:lineID:chatGroup:chatTarget, or
-- playerCommunity:name:clubId:streamId:epoch:position.

--- The line the name stands on, as Blizzard's TryCreatePlayerLocation makes
--- it: the community message first, then the chat line.
local function locationOf(rec)
    local locations = _G.PlayerLocation
    if type(locations) ~= "table" then return nil end
    if rec.club and rec.stream and rec.epoch and rec.position then
        return call(locations.CreateFromCommunityChatData, locations, rec.club, rec.stream, rec.epoch, rec.position)
    end
    local chatInfo = _G.C_ChatInfo
    if rec.lineID and chatInfo and call(chatInfo.IsValidChatLine, rec.lineID) then
        return call(locations.CreateFromChatLineID, locations, rec.lineID)
    end
    return nil
end

--- UnitPopupReportChatButtonMixin:CanShow.
local function canReport(rec)
    local location = rec.location
    if not (location and _G.ReportFrame and _G.ReportInfo) then return false end
    if not call(location.IsValid, location) then return false end
    local reports = _G.C_ReportSystem
    if not (reports and call(reports.CanReportPlayer, location)) then return false end
    return (call(location.IsChatLineID, location) or call(location.IsCommunityData, location)) and true or false
end

local function isIgnored(rec)
    local friends = _G.C_FriendList
    if not friends then return false end
    return (call(friends.IsOnIgnoredList, rec.fullName) or call(friends.IsOnIgnoredList, rec.shortName)) and true or false
end

local function playerRecord(kind, options, entry)
    local name, a, b, c, d = strsplit(":", options)
    if type(name) ~= "string" or name == "" then return nil end
    local rec = { menu = "player", entry = entry, name = name }
    -- The realm stays on a name from another realm, Blizzard's GetFullPlayerName
    rec.fullName = call(_G.Ambiguate, name, "none") or name
    rec.shortName = call(_G.Ambiguate, name, "short") or name
    if kind == "playerCommunity" then
        rec.club, rec.stream, rec.epoch, rec.position = a, b, c, d
    else
        rec.lineID = tonumber(a)
    end
    rec.isSelf = rec.fullName == call(_G.UnitName, "player")
    rec.location = locationOf(rec)

    local keys, labels, inert = { "name" }, { name = rec.fullName }, {}
    local interact, other = {}, {}
    if not rec.isSelf then
        rec.inviteType = call(_G.GetDisplayedInviteType, nil) or "INVITE"
        interact[#interact + 1] = "invite"
        labels.invite = inviteLabel(rec.inviteType)
        inert.invite = (call(_G.UnitInParty, rec.fullName) or call(_G.UnitInRaid, rec.fullName)) and true or false
        interact[#interact + 1] = "whisper"
        labels.whisper = label("WHISPER", "Whisper")
        local restrictions = _G.C_SocialRestrictions
        inert.whisper = (restrictions and call(restrictions.IsAgeVerificationRestricted)) and true or false
        other[#other + 1] = "ignore"
        labels.ignore = isIgnored(rec) and label("IGNORE_REMOVE", "Unignore") or label("IGNORE", "Ignore")
    end
    if canReport(rec) then
        other[#other + 1] = "report"
        labels.report = label("REPORT_CHAT", "Report Chat")
    end
    other[#other + 1] = "copy"
    labels.copy = label("COPY_CHARACTER_NAME", "Copy Character Name")

    if #interact > 0 then
        keys[#keys + 1] = "interact"
        labels.interact = label("UNIT_FRAME_DROPDOWN_SUBSECTION_TITLE_INTERACT", "Interact")
        for _, key in ipairs(interact) do keys[#keys + 1] = key end
    end
    keys[#keys + 1] = "other"
    labels.other = label("UNIT_FRAME_DROPDOWN_SUBSECTION_TITLE_OTHER", "Other")
    for _, key in ipairs(other) do keys[#keys + 1] = key end
    rec.keys, rec.labels, rec.inert = keys, labels, inert
    return rec
end

local function selectPlayer(rec, key)
    if key == "invite" then
        -- UnitPopupSharedUtil.TryInvite, past its Battle.net branch
        local party = _G.C_PartyInfo
        if not party then return end
        if rec.inviteType == "REQUEST_INVITE" then
            call(party.RequestInviteFromUnit, rec.fullName)
        else
            call(party.InviteUnit, rec.fullName)
        end
    elseif key == "whisper" then
        -- The parked source as the frame, as the left-click passes it
        local util = _G.ChatFrameUtil
        if util then call(util.SendTell, rec.fullName, rec.entry and rec.entry.source or nil) end
    elseif key == "ignore" then
        local friends = _G.C_FriendList
        if friends then call(friends.AddOrDelIgnore, rec.fullName) end
    elseif key == "report" then
        -- UnitPopupReportButtonMixin:OnClick
        local infos, frame, kinds = _G.ReportInfo, _G.ReportFrame, _G.Enum and _G.Enum.ReportType
        if not (infos and frame and kinds and rec.location) then return end
        local info = call(infos.CreateReportInfoFromType, infos, kinds.Chat)
        if info then call(frame.InitiateReport, frame, info, rec.fullName, rec.location, false) end
    elseif key == "copy" then
        -- The copy box: CopyToClipboard is restricted from addon code
        CR.Menu.CopyText(label("COPY_CHARACTER_NAME", "Copy Character Name"), rec.fullName)
    end
end

--------------------------------------------------------------------------------
-- A Battle.net name
--------------------------------------------------------------------------------
-- BNplayer:name:bnetIDAccount:lineID:chatType:chatTarget, or
-- BNplayerCommunity:name:bnetIDAccount:clubId:streamId:epoch:position.
-- Blizzard's handler hands the menu no line id, so Report Chat never shows.

local function bnetRecord(options, entry)
    local name, id = strsplit(":", options)
    id = tonumber(id)
    if type(name) ~= "string" or name == "" or not id then return nil end
    if call(_G.BNIsSelf, id) then return nil end
    local rec = { menu = "bnet", entry = entry, name = name, bnetID = id }
    local battleNet = _G.C_BattleNet
    local account = battleNet and call(battleNet.GetAccountInfoByID, id) or nil
    local game = type(account) == "table" and account.gameAccountInfo or nil
    if type(game) ~= "table" then game = nil end

    local keys, labels, inert = { "name" }, { name = name }, {}
    local interact = {}
    -- UnitPopupBnetInviteButtonMixin:CanShow and IsEnabled
    if game and game.playerGuid and game.gameAccountID and call(_G.BNFeaturesEnabledAndConnected) then
        rec.gameAccountID = game.gameAccountID
        rec.inviteType = call(_G.GetDisplayedInviteType, game.playerGuid) or "INVITE"
        interact[#interact + 1] = "invite"
        labels.invite = inviteLabel(rec.inviteType)
        local character = game.characterName
        local grouped = type(character) == "string" and (call(_G.UnitInParty, character) or call(_G.UnitInRaid, character))
        inert.invite = (grouped or not call(_G.CanGroupWithAccount, id)) and true or false
    end
    -- UnitPopupWhisperButtonMixin:CanShow, its Battle.net branch
    if type(account) == "table" and account.isFriend then
        local levels = _G.Enum and _G.Enum.BattleNetFriendLevel
        local titleOnly = levels and account.friendLevel == levels.Title
        if not (titleOnly and not (game and game.isOnline)) then
            interact[#interact + 1] = "whisper"
            labels.whisper = label("WHISPER", "Whisper")
            local restrictions = _G.C_SocialRestrictions
            inert.whisper = (restrictions and call(restrictions.IsAgeVerificationRestricted)) and true or false
        end
    end
    if #interact == 0 then return nil end
    keys[#keys + 1] = "interact"
    labels.interact = label("UNIT_FRAME_DROPDOWN_SUBSECTION_TITLE_INTERACT", "Interact")
    for _, key in ipairs(interact) do keys[#keys + 1] = key end
    rec.keys, rec.labels, rec.inert = keys, labels, inert
    return rec
end

local function selectBnet(rec, key)
    if key == "invite" then
        -- FriendsFrame_InviteOrRequestToJoin's two calls
        if rec.inviteType == "REQUEST_INVITE" then
            call(_G.BNRequestInviteFriend, rec.gameAccountID)
        else
            local battleNet = _G.C_BattleNet
            if battleNet then call(battleNet.InviteFriend, rec.gameAccountID) end
        end
    elseif key == "whisper" then
        local util = _G.ChatFrameUtil
        if util then call(util.SendBNetTell, rec.name) end
    end
end

--------------------------------------------------------------------------------
-- A channel's name
--------------------------------------------------------------------------------
-- channel:channel:<N> for a numbered channel, channel:<TYPE> for Guild,
-- Party and the like.

local function channelRecord(options, entry)
    local chatType, target = strsplit(":", options)
    if type(chatType) ~= "string" or chatType == "" then return nil end
    chatType = chatType:upper()
    local rec = { menu = "channel", entry = entry }
    local keys, labels, inert = { "name" }, {}, {}
    if chatType == "CHANNEL" then
        local number = tonumber(target)
        if not number then return nil end
        local id, name = call(_G.GetChannelName, number)
        local joined = type(id) == "number" and id > 0
        if joined and type(name) == "string" and name ~= "" then
            labels.name = tostring(number) .. ". " .. name
        else
            labels.name = "Channel " .. tostring(number)
        end
        if joined and CR.Config and CR.Config.LeaveChannel then
            rec.channel = number
            keys[#keys + 1] = "leave"
            labels.leave = "Leave Channel"
        end
    else
        labels.name = label("CHAT_MSG_" .. chatType, chatType)
    end
    keys[#keys + 1] = "settings"
    labels.settings = label("CHAT_CONFIGURATION", "Settings")
    -- The panel opens out of combat alone
    inert.settings = (InCombatLockdown() or not (CR.Config and CR.Config.Open)) and true or false
    rec.keys, rec.labels, rec.inert = keys, labels, inert
    return rec
end

local function selectChannel(rec, key)
    if key == "leave" then
        CR.Config.LeaveChannel(rec.channel)
    elseif key == "settings" then
        CR.Config.Open(rec.entry, "channels")
    end
end

--------------------------------------------------------------------------------
-- The list
--------------------------------------------------------------------------------

local function build()
    local Controls = addon.UI and addon.UI.Controls
    if not (Controls and Controls.CreatePopupList) then return nil end
    return Controls.CreatePopupList({
        role = "contextMenu",
        width = WIDTH,
        getKeys = function() return current and current.keys or {} end,
        getValues = function() return current and current.labels or {} end,
        getKind = function(key) return TITLES[key] and "title" or nil end,
        isInert = function(key) return current ~= nil and current.inert[key] == true end,
        openSound = SOUNDKIT and SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON or nil,
        onSelect = function(key) LinkMenu.Select(key) end,
    })
end

--- The right-click on a link of one of the menu's kinds. True when a menu
--- opened; false when the link has no row to offer.
function LinkMenu.Open(entry, link)
    if type(link) ~= "string" then return false end
    local kind, options = link:match("^([^:]+):(.*)$")
    if not kind then return false end
    local rec
    if kind == "player" or kind == "playerCommunity" then
        rec = playerRecord(kind, options, entry)
    elseif kind == "BNplayer" or kind == "BNplayerCommunity" then
        rec = bnetRecord(options, entry)
    elseif kind == "channel" then
        rec = channelRecord(options, entry)
    end
    if not rec or #rec.keys < 2 then return false end
    if not list then list = build() end
    if not list then return false end
    current = rec
    opens = opens + 1
    list:OpenAtCursor()
    return true
end

function LinkMenu.Select(key)
    local rec = current
    if not rec then return end
    if rec.menu == "player" then
        selectPlayer(rec, key)
    elseif rec.menu == "bnet" then
        selectBnet(rec, key)
    elseif rec.menu == "channel" then
        selectChannel(rec, key)
    end
end

--- A line for /camelot chat.
function LinkMenu.Describe(push)
    push("  link menu: %s, opened %d, last for %s", list and "built" or "unbuilt", opens,
        current and (current.menu .. " " .. tostring(current.labels.name)) or "none")
end
