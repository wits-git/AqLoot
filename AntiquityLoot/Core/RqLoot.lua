local CallbackHandler = LibStub("CallbackHandler-1.0")
local LibSerialize = LibStub("LibSerialize")
local LibDeflate = LibStub("LibDeflate")

-- Lua APIs
local pairs, print, select, table, type, unpack = pairs, print, select, table, type, unpack

-- WoW APIs
local C_Timer, FlashClientIcon, IsInGroup, IsInRaid = C_Timer, FlashClientIcon, IsInGroup, IsInRaid
local IsPartyLFG = IsPartyLFG
local InCombatLockdown, UnitName = InCombatLockdown, UnitName
local UnitIsGroupLeader, UnitIsGroupAssistant, UnitIsUnit = UnitIsGroupLeader, UnitIsGroupAssistant, UnitIsUnit
-- Forever: the GetLootMethod global is gone. C_PartyInfo.GetLootMethod returns
-- (Enum.LootMethod, masterLootPartyID, masterLooterRaidID).
local function IsMasterLooterPlayer()
  local method, partyId, raidId = C_PartyInfo.GetLootMethod()
  if method ~= Enum.LootMethod.Masterlooter then return false end
  local unit
  if raidId then
    unit = "raid"..raidId
  elseif partyId then
    unit = partyId == 0 and "player" or ("party"..partyId)
  end
  return unit ~= nil and UnitIsUnit(unit, "player")
end

-- Forever talents: each class has one trait tree holding all three talent
-- trees as bands of node columns, left to right in the fixed order below.
-- The API carries no tree names, so they live here. The tree with the most
-- points is the main spec.
local ICON = "Interface\\Icons\\"
local TALENT_TREES = {
  WARRIOR = { { "Arms", "Ability_Rogue_Eviscerate" }, { "Fury", "Ability_Warrior_InnerRage" }, { "Protection", "INV_Shield_06" } },
  PALADIN = { { "Holy", "Spell_Holy_HolyBolt" }, { "Protection", "Spell_Holy_DevotionAura" }, { "Retribution", "Spell_Holy_AuraOfLight" } },
  HUNTER = { { "Beast Mastery", "Ability_Hunter_BeastTaming" }, { "Marksmanship", "Ability_Marksmanship" }, { "Survival", "Ability_Hunter_SwiftStrike" } },
  ROGUE = { { "Assassination", "Ability_Rogue_Eviscerate" }, { "Combat", "Ability_BackStab" }, { "Subtlety", "Ability_Stealth" } },
  PRIEST = { { "Discipline", "Spell_Holy_WordFortitude" }, { "Holy", "Spell_Holy_HolyBolt" }, { "Shadow", "Spell_Shadow_ShadowWordPain" } },
  SHAMAN = { { "Elemental", "Spell_Nature_Lightning" }, { "Enhancement", "Spell_Nature_LightningShield" }, { "Restoration", "Spell_Nature_MagicImmunity" } },
  MAGE = { { "Arcane", "Spell_Holy_MagicalSentry" }, { "Fire", "Spell_Fire_FireBolt02" }, { "Frost", "Spell_Frost_FrostBolt02" } },
  WARLOCK = { { "Affliction", "Spell_Shadow_DeathCoil" }, { "Demonology", "Spell_Shadow_Metamorphosis" }, { "Destruction", "Spell_Shadow_RainOfFire" } },
  DRUID = { { "Balance", "Spell_Nature_StarFall" }, { "Feral Combat", "Ability_Racial_BearForm" }, { "Restoration", "Spell_Nature_HealingTouch" } },
}

-- Forever dual spec: a character has two talent builds ("spec groups" 1 and
-- 2), each with its own trait config. Returns the config of a build, or nil
-- if that build does not exist yet.
local function GetTalentBuildConfigID(specGroup)
  return C_SpecializationInfo.GetCombatConfigIDForSpecGroup(specGroup)
end

local function GetActiveTalentBuild()
  return C_SpecializationInfo.GetActiveSpecGroup()
end

-- Points spent in each of the three trees of one talent build. Columns
-- inside one tree sit one step apart; a wider gap starts the next tree. A
-- build that does not exist yet has zero points everywhere.
local function GetTalentTreePoints(specGroup)
  local points = { 0, 0, 0 }
  local configID = GetTalentBuildConfigID(specGroup)
  if not configID then return points end

  -- During login the build exists before its data has loaded.
  local configInfo = C_Traits.GetConfigInfo(configID)
  if not configInfo then return nil end
  local treeID = configInfo.treeIDs[1]
  local spentByColumn, columns = {}, {}
  for _, nodeID in ipairs(C_Traits.GetTreeNodes(treeID)) do
    local node = C_Traits.GetNodeInfo(configID, nodeID)
    if not spentByColumn[node.posX] then
      spentByColumn[node.posX] = 0
      columns[#columns + 1] = node.posX
    end
    spentByColumn[node.posX] = spentByColumn[node.posX] + node.ranksPurchased
  end
  table.sort(columns)

  local step
  for i = 2, #columns do
    local gap = columns[i] - columns[i - 1]
    if not step or gap < step then step = gap end
  end

  local tree = 1
  for i, column in ipairs(columns) do
    if i > 1 and column - columns[i - 1] > step * 2 then tree = tree + 1 end
    points[tree] = points[tree] + spentByColumn[column]
  end
  return points
end

local function GetNumTalentTabs()
  return 3
end

-- Same return order as the old GetTalentTabInfo: id, name, description,
-- icon, pointsSpent.
local function GetTalentTabInfo(index)
  local _, classToken = UnitClass("player")
  local tree = TALENT_TREES[classToken][index]
  if not tree then return nil end
  local points = GetTalentTreePoints(GetActiveTalentBuild())
  return index, tree[1], "", ICON..tree[2], points and points[index] or 0
end
local GetNumGuildMembers, GetGuildRosterInfo = GetNumGuildMembers, GetGuildRosterInfo
local IsInGuild, C_GuildInfo = IsInGuild, C_GuildInfo
local RaidNotice_AddMessage, RaidWarningFrame = RaidNotice_AddMessage, RaidWarningFrame

local GetAddOnMetadata = C_AddOns.GetAddOnMetadata

-- Addon setup

-- AddonName is the AceAddon/options name every Core file looks up; the
-- Forever fork lives in its own AddOns folder, which is what the client's
-- metadata and asset paths are keyed by.
local AddonName = "RqLoot"
local AddonFolder = "AntiquityLoot"
local Version = GetAddOnMetadata(AddonFolder, "Version") or "0.0.0"
-- Legacy versioned prefix is retained only to detect incompatible clients.
local LegacyCommPrefix = AddonName..Version:sub(Version:find("[^.]*"))

local RqLoot = LibStub("AceAddon-3.0"):NewAddon(AddonName, "AceComm-3.0", "AceEvent-3.0")
RqLoot.version = Version
RqLoot.addonFolder = AddonFolder
RqLoot.GetNumTalentTabs, RqLoot.GetTalentTabInfo = GetNumTalentTabs, GetTalentTabInfo
-- Forever: character names are two-part ("First Last"). UnitName returns the
-- second part where other clients return a realm; senders and rosters use the
-- space-joined form. Identity.lua owns the same rule for every other unit.
do
  local first, second = UnitName("player")
  RqLoot.player = (first and second and second ~= "") and (first.." "..second) or first
end
RqLoot.playerClass = select(3, UnitClass("player"))
RqLoot.legacyCommPrefix = LegacyCommPrefix
-- RqLoot.debugPrint = true

-- Constants

RqLoot.BID = {
  MAIN_BIS = 1,
  MAIN_UPGRADE = 2,
  ALT_BIS = 3,
  ALT_UPGRADE = 4,
  PVP = 5,
  OFFSPEC = 6,
  PASS = 7,
}

RqLoot.BID_TEXT = {
  "Main BiS",
  "Main Upgrade",
  "Alt/Clone BiS",
  "Alt/Clone Upgrade",
  "PvP",
  "Offspec",
  "Pass",
}

RqLoot.MESSAGE = {
  ADD_ITEM = "Add",
  ASSIGN_ITEM = "Assign",
  REOPEN_ITEM = "Reopen",
  BID_ITEM = "Bid",
  BID_GEAR = "Gear",
  DELETE_ITEM = "Delete",
  DELETE_ALL_ITEMS = "DeleteAll",
  INIT = "Init",
  ON_CHANGE = "OnChange",
  OPEN_CLIENT = "OpenClient",
  SYNC_REQUEST = "SyncReq",
  SYNC_RESPONSE = "Sync",
  VIEW_REQUEST = "ViewReq",
  VIEW_RESPONSE = "View",
}

RqLoot.SEPARATOR = {
  ARG = ";",
  ELEMENT = "+",
  MESSAGE = "&",
}

RqLoot.STATUS = {
  NONE = 0,
  BIDDING = 1,
  ASSIGNED = 2,
}

-- Lifecycle

function RqLoot:OnInitialize()
  -- During initialization commands are queued
  self.initializing = true
  self.commandQueue = {}
  self.legacyClients = {}

  SLASH_ANTIQUITYLOOT1 = "/aql"
  SlashCmdList["ANTIQUITYLOOT"] = function(...) self:ProcessCommand("rql", ...) end
  SLASH_ANTIQUITYLOOTMASTER1 = "/aqlm"
  SlashCmdList["ANTIQUITYLOOTMASTER"] = function(...) self:ProcessCommand("rqlm", ...) end
  SLASH_ANTIQUITYLOOTPANEL1 = "/aqpanel"
  SLASH_ANTIQUITYLOOTPANEL2 = "/aqlp"
  SlashCmdList["ANTIQUITYLOOTPANEL"] = function(...) self:ProcessCommand("aqpanel", ...) end
  SLASH_ANTIQUITYLOOTHIST1 = "/aqlh"
  SlashCmdList["ANTIQUITYLOOTHIST"] = function(...) self:ProcessCommand("rqlh", ...) end

  self:MigratePrefs()

  -- Protocol v2 is the only mutation channel. Legacy prefix is detect-only.
  self:RegisterComm(RqLoot.Protocol.PREFIX_MAIN, "OnProtocolCommReceived")
  self:RegisterComm(RqLoot.Protocol.PREFIX_VERSION, "OnProtocolVersionReceived")
  self:RegisterComm(LegacyCommPrefix, "OnLegacyCommReceived")

  self:RegisterOptionsTable()
  self:AddMessageSystem(self)

  self:RegisterEvent("PLAYER_ENTERING_WORLD")
  self:RegisterEvent("GROUP_JOINED")
  self:RegisterEvent("GROUP_LEFT")
  self:RegisterEvent("GROUP_ROSTER_UPDATE")
  self:RegisterEvent("GUILD_ROSTER_UPDATE")
  self:RegisterEvent("SKILL_LINES_CHANGED")
  self:RegisterEvent("ACTIVE_TALENT_GROUP_CHANGED")
  self:RegisterEvent("PLAYER_TALENT_UPDATE")
  self:RegisterEvent("TRAIT_CONFIG_UPDATED")
  self:RegisterEvent("ACTIVE_COMBAT_CONFIG_CHANGED")
  self:RegisterEvent("PARTY_LOOT_METHOD_CHANGED")

  RqLoot.Identity:RefreshRoster()
  RqLoot.Identity:RefreshGuildOfficers()
  RqLoot.playerGuid = RqLoot.Identity:GetLocalGuid()
  RqLoot.playerFullName = RqLoot.Identity:GetLocalFullName()

  self.client = RqLoot.Client:Create()
  self.master = RqLoot.Master:Create()
  self.client:BindOwnedSession(self.master.ownSession)
  -- Trade timers floating window disabled.
  self.tradeTimers = nil
  self.tradeQueue = RqLoot.TradeQueue:Create()
  self.lootRoll = RqLoot.LootRoll:Create()
  self.rollPanel = RqLoot.RollPanel:Create()
  -- Eager, not lazy -- Autobid:Create() only loads persisted state and
  -- syncs the account-wide character snapshot (no window/frame gets built
  -- here, that's still lazy on first Show()), so this is cheap. Needs to
  -- exist from login onward, not just after the player opens /rqla, so a
  -- previously-enabled character actually auto-bids on items that show up
  -- before they ever touch the window this session.
  -- Autobid module removed

  -- Unlike Autobid above, this isn't gated behind "only if the feature is
  -- used" -- a missed award can never be recorded after the fact, so
  -- persistent history has to try to come online from the very first login,
  -- not the first time a window is opened. See Core/History.lua.
  RqLoot.History:EnsureLoaded()
end

function RqLoot:OnEnable()
  -- Drain coalesced NORMAL/BULK traffic. CTL still enforces byte fairness;
  -- this ticker only batches app-level coalesce (BID_APPLIED, HELLO, etc.).
  -- Idle: no ticker. Wake on enqueue, sleep when the queue empties.
  --
  -- messageInterval/maxPerTick (SendCommImmediate) give an app-level cap of
  -- 3 sends per 0.15s = 20 msg/sec. Investigated raising this to relieve
  -- raid-scale congestion and concluded it's not the actual lever: CTL's own
  -- ChatThrottleLib.MAX_CPS is 800 bytes/sec (4000-byte burst), shared
  -- across every addon on the client, not just RqLoot -- at typical bid
  -- payload sizes (~200-230 bytes) that's a real ceiling of roughly 3-4
  -- msg/sec, well below this dial already. Raising maxPerTick would just
  -- hand CTL's own Ring queues more sends than they can drain, burning
  -- through BURST headroom that ALERT-priority lifecycle traffic
  -- (SESSION_START/END) may need, for no real throughput gain. The actual
  -- lever for total bytes-on-the-wire is fewer/smaller messages -- see the
  -- BID_REQUEST_BATCH path (Client:FlushBidBatch) -- not a faster dispatch
  -- rate here.
  local messageInterval = 0.15

  -- On Titan Reforged realms, addon messages are further rate limited
  if string.sub(GetBuildInfo(), 1, 3) == "3.8" then
    messageInterval = 2
  end

  self.messageInterval = messageInterval
  self.messageTimer = nil

  self.tombstoneTimer = C_Timer.NewTicker(60, function()
    RqLoot.SessionRegistry:PurgeExpiredTombstones()
  end)
end

function RqLoot:OnDisable()
  if self.messageTimer then
    self.messageTimer:Cancel()
    self.messageTimer = nil
  end
  if self.tombstoneTimer then
    self.tombstoneTimer:Cancel()
    self.tombstoneTimer = nil
  end
  if self.rosterUpdateHandle and self.rosterUpdateHandle.Cancel then
    self.rosterUpdateHandle:Cancel()
    self.rosterUpdateHandle = nil
  end
end

-- Start (or keep) the drain ticker only while the coalesce queue has work.
function RqLoot:EnsureMessageDrain()
  if self.messageTimer then return end
  local interval = self.messageInterval or 0.15
  self.messageTimer = C_Timer.NewTicker(interval, function()
    self:SendCommImmediate()
    if self.messageQueue and self.messageQueue:IsEmpty() and self.messageTimer then
      self.messageTimer:Cancel()
      self.messageTimer = nil
    end
  end)
end

function RqLoot:PLAYER_ENTERING_WORLD(_, login, reload)
  if login or reload then
    self:UnregisterEvent("PLAYER_ENTERING_WORLD")
    self:RecomputeTalentRanking()

    -- There is some period of time after logging in or reloading where addon messages aren't sent
    -- This delay is an attempt to wait a "safe" amount of time before attempting init messages
    C_Timer.After(8, function()
      self.initializing = false
      if IsInGroup() then
        local restored = RqLoot.Recovery:TryRestore(self.master)
        -- Restored owners already broadcast a snapshot; skip RAID sync storm.
        self:GROUP_JOINED(restored and "reload_restored" or "group_joined")
      end
      -- Already master looter going into this login/reload (event won't
      -- re-fire since the loot method didn't change).
      self:PARTY_LOOT_METHOD_CHANGED()
      self:ProcessQueuedCommands()
    end);
  end
end

function RqLoot:GetGroupChannel()
  local isInGroup, isInRaid, isPartyLfg = _G.IsInGroup, _G.IsInRaid, _G.IsPartyLFG

  -- INSTANCE_CHAT only for real LFG/instance groups. Never call
  -- IsInGroup("INSTANCE"): on Classic the string arg is ignored, so that
  -- returns true for any party/raid and every send goes to a dead channel
  -- (Spamalyzer shows zero RQL2 traffic; peers never see sessions/versions).
  local inInstanceGroup = false
  if isInGroup and LE_PARTY_CATEGORY_INSTANCE then
    inInstanceGroup = isInGroup(LE_PARTY_CATEGORY_INSTANCE) and true or false
  elseif isPartyLfg then
    inInstanceGroup = isPartyLfg() and true or false
  end

  if inInstanceGroup then
    return "INSTANCE_CHAT"
  end
  if isInRaid and isInRaid() then
    return "RAID"
  end
  if isInGroup and isInGroup() then
    return "PARTY"
  end
  -- Solo: self-whisper instead of a silent RAID no-op.
  return "WHISPER", self.player
end

function RqLoot:GROUP_JOINED(syncReason)
  if self.initializing then return end
  RqLoot.Identity:RefreshRoster()

  -- One-time, one-way capability announcement on join -- no ask-and-wait
  -- for replies (that round trip was removed: nothing left depends on
  -- complete/instant roster knowledge, only informational features like
  -- version-nag/Raid Versions/the DE enchanter list, none of which justify
  -- an O(N) whisper-reply cost every time someone joins). This player just
  -- broadcasts its own HELLO; a fresh joiner learns about existing members
  -- only once THEY next announce (their own later join/reload), not
  -- retroactively. MarkProbeWindow opens a short grace period for
  -- SKILL_LINES_CHANGED to correct a late-loading Enchanting skill scan.
  RqLoot.Capabilities:MarkProbeWindow(6)
  RqLoot.Capabilities:AnnounceSelf()

  -- Session catch-up: owners push snapshots; raiders also wake-pull once if empty.
  local master = self.master
  if master then
    if master.ownSession and master.ownSession.published then
      if syncReason ~= "reload_restored" and master.SchedulePublicSnapshot then
        master:SchedulePublicSnapshot()
      end
    elseif master.ownSession and not master.ownSession.published
      and (master.ownSession:GetItemCount() or 0) > 0
    then
      -- Draft with loot: start/resume warm after join (GROUP_LEFT clears preloadActive).
      if master.EnsureDraftWarm then
        master:EnsureDraftWarm()
      elseif master.preloadActive and master.ScheduleDraftCatchup then
        master:ScheduleDraftCatchup()
      end
    elseif master.preloadActive and master.ScheduleDraftCatchup then
      master:ScheduleDraftCatchup()
    end
  end

  if self.client and self.client.ScheduleWakeSync then
    self.client:ScheduleWakeSync(syncReason == "reload_restored" and "client_wake" or "client_wake")
  end
end

function RqLoot:GROUP_LEFT()
  if self.master and self.master.ownSession and self.master.ownSession.published then
    -- SESSION_END is sent immediately inside PublishOwnedSessionEnd before queue clear.
    self.master:PublishOwnedSessionEnd("group_left")
  elseif self.master and self.master.preloadActive then
    -- Drop the silent warm shell if we leave group mid-draft.
    local session = self.master.ownSession
    if session and session.sessionId then
      RqLoot.messageQueue:PurgeSession(session.sessionId)
      RqLoot:BroadcastProtocolImmediate(
        RqLoot.Protocol.COMMAND.SESSION_END,
        session.sessionId,
        session.itemRevision or 0,
        nil,
        { reason = "group_left_draft" }
      )
    end
    self.master:ResetPreloadState()
  end
  RqLoot.Recovery:Clear()
  RqLoot.Sync:Reset()
  if self.lootRoll then self.lootRoll:ClearPolicy() end
  self.messageQueue:Clear()
  RqLoot.SessionRegistry:ResetRuntime()
  RqLoot.Capabilities:Reset()
  self.client:Reset()
  self.master:DisconnectViewers()
  self.master:StopViewingRemoteSession()
  self.legacyClients = {}
end

function RqLoot:BuildRosterMembershipKey()
  local parts = {}
  if RqLoot.Identity and RqLoot.Identity.ForEachRoster then
    RqLoot.Identity:ForEachRoster(function(guid)
      if guid then parts[#parts + 1] = guid end
    end)
  end
  table.sort(parts)
  return table.concat(parts, ",")
end

-- Classic fires GROUP_ROSTER_UPDATE in bursts; coalesce work + only push
-- catch-up snapshots when membership actually changed.
function RqLoot:GROUP_ROSTER_UPDATE()
  if self.rosterUpdateHandle then return end
  self.rosterUpdateHandle = C_Timer.NewTimer(0.25, function()
    self.rosterUpdateHandle = nil
    self:ProcessRosterUpdate()
  end)
end

function RqLoot:ProcessRosterUpdate()
  local before = self._rosterMembershipKey
  RqLoot.Identity:RefreshRoster()
  RqLoot.Capabilities:PruneMissing()
  local after = self:BuildRosterMembershipKey()
  self._rosterMembershipKey = after
  local membershipChanged = before ~= after

  if not self.master then return end

  -- Keep ML candidate rows filled as the Classic roster settles / people join.
  if self.master.ReconcilePresenceRoster then
    self.master:ReconcilePresenceRoster()
  end
  -- Late joiners: owner pushes catch-up instead of everyone SYNC_REQUESTing.
  if membershipChanged then
    if self.master.ownSession and self.master.ownSession.published and self.master.SchedulePublicSnapshot then
      self.master:SchedulePublicSnapshot()
    elseif self.master.ownSession and not self.master.ownSession.published
      and (self.master.ownSession:GetItemCount() or 0) > 0
      and self.master.EnsureDraftWarm
    then
      self.master:EnsureDraftWarm()
    elseif self.master.preloadActive and self.master.ScheduleDraftCatchup then
      self.master:ScheduleDraftCatchup()
    end
  end
end

function RqLoot:GUILD_ROSTER_UPDATE()
  RqLoot.Identity:RefreshGuildOfficers()
end

function RqLoot:SKILL_LINES_CHANGED()
  if self.professionRefreshHandle and self.professionRefreshHandle.Cancel then
    self.professionRefreshHandle:Cancel()
  end
  self.professionRefreshHandle = C_Timer.NewTimer(0.5, function()
    self.professionRefreshHandle = nil
    -- Enchanting level HELLO only while an explicit Versions/DE probe is open.
    if not IsInGroup() then return end
    if RqLoot.Capabilities and RqLoot.Capabilities:IsProbeActive() then
      RqLoot.Capabilities:AnnounceSelf()
    end
  end)
end

-- Commands

function RqLoot:ProcessCommand(cmd, ...)
  local arg = select(1, ...)

  if type(arg) == "string" and (arg == "add" or arg:lower():match("^add%s+")) then
    if not self:CanAccessLootMaster() then
      self:Info("Only the Loot Master, Raid Leader, or Assistants can add items.")
      return
    end
    local rest = arg:match("^%a+%s+(.+)$")
    local link = rest and rest:match("(|c%x+|Hitem:[^|]+|h%[[^%]]+%]|h|r)")
    if not link and rest then
      link = rest:match("(|Hitem:[^|]+|h%[[^%]]+%]|h)")
    end
    local item
    if link then
      item = RqLoot.Item:CreateForLink(link)
    elseif rest then
      local numId = tonumber(rest:match("(%d+)"))
      if numId and numId > 0 then
        item = RqLoot.Item:CreateForId(numId)
      end
    end
    if not item then
      self:Info("Usage: /aql add [Item Link]  or  /aql add <itemID>")
      return
    end
    item.isManual = true
    local session = self.master and self.master.ownSession
    if not session then
      self:Info("No active session available to add items to.")
      return
    end
    if session:AddItem(item, nil, true) then
      self:Info("Added", item.link or item.name or ("item:" .. tostring(item.id)), "to the loot session.")
      if self.rollPanel then
        self.rollPanel:ScheduleRefresh()
      end
    else
      self:Info("Could not add item to the loot session.")
    end
    return
  elseif arg == "opt" then
    local categoryID = self.optionsCategoryID or AddonName
    Settings.OpenToCategory(categoryID)
  elseif arg == "dlog" then
    RqLoot.GUI:ShowLogWindow(self.debugLog)
  elseif arg == "history clear" then
    RqLoot.History:Clear()
    self:Info("Loot history cleared.")
  elseif arg == "history" then
    RqLoot.GUI:ToggleHistoryWindow()
  elseif arg == "versions" or arg == "version" or arg == "ver" or arg == "caps" then
    RqLoot.Capabilities:ShowRoster()
  elseif arg == "timers reset" or arg == "timer reset" or arg == "tt reset" then
    -- Escape hatch for the per-item hide feature -- without this, a
    -- mis-click (or an over-eager shift-click) permanently loses an item
    -- from the timers window with no other way back.
    if self.tradeTimers then
      self.tradeTimers:ResetHidden()
    end
  elseif arg == "timers" or arg == "timer" or arg == "tt" then
    if self.tradeTimers then
      self.tradeTimers:Toggle()
    end
  elseif arg == "trade" or arg == "trades" then
    if self.tradeQueue then
      self.tradeQueue:Toggle()
    end
  elseif cmd == "rqlm" and arg == "panel" then
    if self.rollPanel then self.rollPanel:Toggle() end
  elseif cmd == "aqpanel" or cmd == "aqlp" then
    if self.rollPanel then self.rollPanel:Toggle() end
  elseif cmd == "rqlm" and arg == "export" then
    RqLoot.GUI:ShowLogWindow(self.master.ownSession.log)
  elseif cmd == "rql" then
    -- UI toggles are safe during the post-login addon-message delay
    self.client:Toggle()
  elseif cmd == "rqlm" then
    self:Info("The Master Console has been replaced by /aqpanel.")
  elseif cmd == "rqlh" then
    RqLoot.GUI:ToggleHistoryWindow()
  elseif self.initializing then
    self:Info("Initializing... one moment please!")
    self.commandQueue[cmd] = true
  end
end

function RqLoot:ProcessQueuedCommands()
  for cmd in pairs(self.commandQueue) do
    self:ProcessCommand(cmd)
  end
  self.commandQueue = {}
end

-- Communication

-- Forever blocks addon messages during chat messaging lockdown (a boss
-- encounter, until a few seconds after it ends): SendAddonMessage returns
-- AddOnMessageLockdown and ChatThrottleLib drops the message, so anything
-- sent then is lost. Every outgoing message goes through SendCommSafe, which
-- holds messages while the client reports lockdown and sends them, in order,
-- once ADDON_RESTRICTION_STATE_CHANGED fires with the lockdown over.
local heldMessages = {}
local lockdownWatcher

local function InMessagingLockdown()
  local check = C_ChatInfo and C_ChatInfo.InChatMessagingLockdown
  if not check then return false end
  local value = check()
  -- A hidden (secret) answer counts as locked down; never compare one.
  if issecretvalue and issecretvalue(value) then return true end
  return value == true
end

function RqLoot:FlushHeldMessages()
  if #heldMessages == 0 or InMessagingLockdown() then return end
  local held = heldMessages
  heldMessages = {}
  if lockdownWatcher then
    lockdownWatcher:UnregisterEvent("ADDON_RESTRICTION_STATE_CHANGED")
  end
  self:Debug("Sending", #held, "message(s) held during chat lockdown")
  for i = 1, #held do
    local m = held[i]
    self:SendCommMessage(m[1], m[2], m[3], m[4], m[5], m[6], m[7])
  end
end

function RqLoot:SendCommSafe(prefix, text, channel, target, prio, callbackFn, callbackArg)
  if InMessagingLockdown() then
    heldMessages[#heldMessages + 1] = { prefix, text, channel, target, prio, callbackFn, callbackArg }
    if not lockdownWatcher then
      lockdownWatcher = CreateFrame("Frame")
      lockdownWatcher:SetScript("OnEvent", function() RqLoot:FlushHeldMessages() end)
    end
    lockdownWatcher:RegisterEvent("ADDON_RESTRICTION_STATE_CHANGED")
    return
  end
  -- Anything still held goes out first, so the order is kept.
  self:FlushHeldMessages()
  self:SendCommMessage(prefix, text, channel, target, prio, callbackFn, callbackArg)
end

function RqLoot:BroadcastProtocol(command, sessionId, revision, itemId, payload)
  local channel, target = self:GetGroupChannel()
  self:SendProtocol(command, sessionId, revision, itemId, payload, channel, target)
end

function RqLoot:WhisperProtocol(command, sessionId, revision, itemId, payload, target)
  if not target then
    self:Debug("Attempted to whisper invalid target", target)
    return
  end
  self:SendProtocol(command, sessionId, revision, itemId, payload, "WHISPER", target)
end

-- callbackFn/callbackArg (optional): same per-chunk-completion contract as
-- BroadcastProtocolImmediate -- thread straight through to SendCommMessage
-- via SendProtocolImmediate, firing once per chunk actually sent rather
-- than once at enqueue time. See Master:OnSessionStartChunkSent for the
-- original use of this pattern and why "the enqueue call returned" isn't
-- the same as "it actually went out."
function RqLoot:WhisperProtocolImmediate(command, sessionId, revision, itemId, payload, target, priorityOverride, callbackFn, callbackArg)
  if not target then
    self:Debug("Attempted to whisper invalid target", target)
    return
  end
  return self:SendProtocolImmediate(command, sessionId, revision, itemId, payload, "WHISPER", target, callbackFn, callbackArg, priorityOverride)
end

function RqLoot:SendProtocol(command, sessionId, revision, itemId, payload, channel, target)
  local prio = RqLoot.Protocol:GetPriority(command)
  -- ALERT lifecycle traffic bypasses the app queue. NORMAL/BULK go through
  -- MessageQueue so BID_APPLIED / HELLO / SYNC can coalesce under load; CTL
  -- still applies byte-level fairness when the queue drains.
  if prio == RqLoot.Protocol.PRIORITY.ALERT then
    return self:SendProtocolImmediate(command, sessionId, revision, itemId, payload, channel, target)
  end

  local envelope = RqLoot.Protocol:CreateEnvelope(command, sessionId, revision, itemId, payload)
  self.messageQueue:Enqueue(envelope, channel, target, RqLoot.Protocol.PREFIX_MAIN, prio)
end

-- Explicit immediate send (still uses the command's CTL priority).
-- callbackFn/callbackArg are optional and thread straight through to
-- AceComm's SendCommMessage, which invokes them once PER CHUNK actually
-- sent (not once for the whole logical message) -- see PublishOwnedSessionStart
-- for why that per-chunk granularity matters. Returns true if the send was
-- actually handed to SendCommMessage, false if encoding failed outright
-- (callers relying on the callback firing should treat false as "it never
-- will" and fall back accordingly).
function RqLoot:BroadcastProtocolImmediate(command, sessionId, revision, itemId, payload, callbackFn, callbackArg)
  local channel, target = self:GetGroupChannel()
  return self:SendProtocolImmediate(command, sessionId, revision, itemId, payload, channel, target, callbackFn, callbackArg)
end

function RqLoot:SendProtocolImmediate(command, sessionId, revision, itemId, payload, channel, target, callbackFn, callbackArg, priorityOverride)
  local envelope = RqLoot.Protocol:CreateEnvelope(command, sessionId, revision, itemId, payload)
  local encodedPayload, err = RqLoot.Protocol:Encode(envelope)
  if not encodedPayload then
    self:Debug("Failed to encode immediate protocol envelope", err)
    return false
  end

  local prio = priorityOverride or RqLoot.Protocol:GetPriority(command)
  self:Debug("SendProtocolImmediate", command, sessionId, channel, target, encodedPayload and #encodedPayload)
  RqLoot.Diagnostics:Mark("PERF", "SendCommMessage call", "command="..tostring(command), "bytes="..tostring(#encodedPayload), "prio="..tostring(prio))
  self:SendCommSafe(RqLoot.Protocol.PREFIX_MAIN, encodedPayload, channel, target, prio, callbackFn, callbackArg)
  RqLoot.Diagnostics:Mark("PERF", "SendCommMessage returned")
  return true
end

function RqLoot:OnProtocolCommReceived(prefix, encodedPayload, channel, sender)
  if sender == RqLoot.player and channel ~= "WHISPER" then return end

  RqLoot.Diagnostics:Mark("PERF", "OnProtocolCommReceived entry", "bytes="..tostring(#encodedPayload), "sender="..tostring(sender))
  local envelope, err = RqLoot.Protocol:Decode(encodedPayload)
  if not envelope then
    self:Debug("Failed to decode protocol envelope", err, sender)
    return
  end

  self:Debug("OnProtocolCommReceived", envelope.command, envelope.sessionId, envelope.revision, sender)
  self:DispatchCommand(envelope.command, sender, envelope)
end

function RqLoot:OnProtocolVersionReceived(prefix, encodedPayload, channel, sender)
  if sender == RqLoot.player and channel ~= "WHISPER" then return end

  local envelope = select(1, RqLoot.Protocol:Decode(encodedPayload))
  if not envelope then return end
  self:DispatchCommand(envelope.command, sender, envelope)
end

function RqLoot:OnLegacyCommReceived(prefix, encodedPayload, channel, sender)
  if sender == RqLoot.player and channel ~= "WHISPER" then return end

  -- Detect-only: mark incompatible clients. Do not apply legacy mutations.
  self.legacyClients[sender] = true
  RqLoot.Capabilities:RecordLegacy(sender)
  self:Debug("Legacy client traffic from", sender, "- mutations ignored")

  local decodedPayload = LibDeflate:DecodeForWoWAddonChannel(encodedPayload)
  if not decodedPayload then return end
  local decompressedPayload = LibDeflate:DecompressDeflate(decodedPayload)
  if not decompressedPayload then return end
  local success, payload = LibSerialize:Deserialize(decompressedPayload)
  if not success then return end

  local messages = self:Split(payload, RqLoot.SEPARATOR.MESSAGE)
  for i = 1, #messages do
    local data = self:Split(messages[i], RqLoot.SEPARATOR.ARG)
    local msg = table.remove(data, 1)
    if msg == RqLoot.MESSAGE.INIT then
      local remoteVersion = data[1]
      if remoteVersion then self:OnVersionReceived(remoteVersion) end
      self:Info(sender, "is running an incompatible AntiquityLoot build. Protocol v2 required.")
    end
  end
end

-- Do not invoke this function directly.
-- Drains the coalescing queue; Peek prefers ALERT, then NORMAL, then BULK.
function RqLoot:SendCommImmediate()
  local sent = 0
  local maxPerTick = 3
  while sent < maxPerTick do
    local payload, channel, target, prefix, prio = self.messageQueue:Dequeue()
    if not payload then
      if self.messageTimer then
        self.messageTimer:Cancel()
        self.messageTimer = nil
      end
      return
    end

    prefix = prefix or RqLoot.Protocol.PREFIX_MAIN
    prio = prio or "NORMAL"

    if type(payload) == "table" then
      local encodedPayload, err = RqLoot.Protocol:Encode(payload)
      if not encodedPayload then
        self:Debug("Failed to encode protocol envelope", err)
      else
        self:Debug("SendCommImmediate", payload.command, payload.sessionId, channel, target)
        self:SendCommSafe(prefix, encodedPayload, channel, target, prio)
      end
      sent = sent + 1
    else
      -- Legacy string payloads may still batch by destination.
      while not self.messageQueue:IsEmpty() do
        local nextPayload, nextChannel, nextTarget, nextPrefix = self.messageQueue:Peek()
        if type(nextPayload) ~= "string" then break end
        if not nextPayload or nextChannel ~= channel or nextTarget ~= target or nextPrefix ~= prefix then break end
        payload = payload..RqLoot.SEPARATOR.MESSAGE..nextPayload
        self.messageQueue:Dequeue()
      end

      self:Debug("SendCommImmediate", payload, channel, target)

      local serializedPayload = LibSerialize:Serialize(payload)
      local compressedPayload = LibDeflate:CompressDeflate(serializedPayload)
      local encodedPayload = LibDeflate:EncodeForWoWAddonChannel(compressedPayload)
      self:SendCommSafe(prefix, encodedPayload, channel, target, prio)
      sent = sent + 1
    end
  end

  if self.messageQueue:IsEmpty() and self.messageTimer then
    self.messageTimer:Cancel()
    self.messageTimer = nil
  end
end

function RqLoot:OnVersionReceived(remoteVersion)
  if not self.versionUpdateAvailable and self:CompareVersion(remoteVersion) > 0 then
    self.versionUpdateAvailable = true
    self:Info("A newer version", remoteVersion, "is available. Please consider updating.")
  end
end

function RqLoot:NotifyLocal(msg, r, g, b, playSound)
  if msg and self:GetPref("NotifyRaidNotice", true) and not InCombatLockdown() then
    local color = { r = r or 1, g = g or 0.96, b = b or 0.41 }
    RaidNotice_AddMessage(RaidWarningFrame, "[AntiquityLoot] "..msg, color, 5);
  end
  if self:GetPref("NotifyFlash", true) then
    FlashClientIcon()
  end
  -- Opt-out per call (pass false explicitly, e.g. the session-started
  -- notice below) rather than opt-in -- defaults on so future NotifyLocal
  -- call sites don't silently miss the sound by forgetting to pass true.
  if playSound ~= false and self:GetPref("NotifyWinSound", false) then
    PlaySound(SOUNDKIT and SOUNDKIT.RAID_WARNING or 8959, "Master")
  end
end

-- Persistence

RqLoot.PREFS_SCHEMA_VERSION = 2

function RqLoot:MigratePrefs()
  if not self.prefs then self.prefs = AntiquityLootPrefs or {} end

  local schema = self.prefs.schemaVersion or 1

  -- Carry forward window geometry saved under the old NotaLoot frame names.
  local renames = {
    NotaLootClientX = "RqLootClientX",
    NotaLootClientY = "RqLootClientY",
    NotaLootClientWidth = "RqLootClientWidth",
    NotaLootClientHeight = "RqLootClientHeight",
    NotaLootMasterX = "RqLootMasterX",
    NotaLootMasterY = "RqLootMasterY",
    NotaLootMasterWidth = "RqLootMasterWidth",
    NotaLootMasterHeight = "RqLootMasterHeight",
  }

  for oldKey, newKey in pairs(renames) do
    if self.prefs[newKey] == nil and self.prefs[oldKey] ~= nil then
      self.prefs[newKey] = self.prefs[oldKey]
    end
    self.prefs[oldKey] = nil
  end

  if schema < 2 then
    -- Recovery state moved to per-character AntiquityLootCharDB.
    self.prefs.recovery = nil
    self.prefs.activeSession = nil
  end

  self.prefs.schemaVersion = self.PREFS_SCHEMA_VERSION
  AntiquityLootPrefs = self.prefs

  if type(AntiquityLootCharDB) ~= "table" then
    AntiquityLootCharDB = { schemaVersion = 1 }
  end
end

function RqLoot:SetPref(key, value)
  if not self.prefs then self:MigratePrefs() end
  self.prefs[key] = value
  AntiquityLootPrefs = self.prefs
end

function RqLoot:GetPref(key, default)
  if not self.prefs then self:MigratePrefs() end

  if self.prefs[key] == nil then
    return default
  end

  return self.prefs[key]
end

-- Per-character (not account-wide) "Main" vs "Alt/Clone" designation. Lives on
-- AntiquityLootCharDB, same as TradeQueue's per-character state, since a player's
-- alts should default independently rather than sharing one account-wide flag.
-- Defaults to ALT: a character that has never explicitly set this is more
-- likely someone's off-character than their main, so err toward the lower-
-- priority bid tree until they say otherwise.
function RqLoot:GetCharacterRole()
  return "MAIN"
end

function RqLoot:SetCharacterRole(role)
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  AntiquityLootCharDB.characterRole = (role == "ALT") and "ALT" or "MAIN"
end

-- "Hide Selected" is a per-bidding preference like Role: Alt/Clone -- not
-- something you'd want shared account-wide across alts.
function RqLoot:GetHideSelectedPref()
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  return AntiquityLootCharDB.hideSelected == true
end

function RqLoot:SetHideSelectedPref(hidden)
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  AntiquityLootCharDB.hideSelected = hidden and true or false
end

function RqLoot:GetHideListItemsPref()
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  return AntiquityLootCharDB.hideListItems == true
end

function RqLoot:SetHideListItemsPref(hidden)
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  AntiquityLootCharDB.hideListItems = hidden and true or false
end

function RqLoot:GetClientScalePref()
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  local v = tonumber(AntiquityLootCharDB.clientScale)
  if not v then return 1.0 end
  return math.max(0.7, math.min(1.5, v))
end

function RqLoot:SetClientScalePref(scale)
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  local v = tonumber(scale) or 1.0
  AntiquityLootCharDB.clientScale = math.max(0.7, math.min(1.5, v))
end

function RqLoot:GetClientTextSizePref()
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  local v = tonumber(AntiquityLootCharDB.clientTextSize)
  if not v then return 12 end
  return math.max(9, math.min(18, math.floor(v + 0.5)))
end

function RqLoot:SetClientTextSizePref(size)
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  local v = math.floor((tonumber(size) or 12) + 0.5)
  AntiquityLootCharDB.clientTextSize = math.max(9, math.min(18, v))
end

-- Talent-tree ranking by points spent in the active talent build, used to
-- derive the dynamic Offspec A/B tier buttons (Client.lua) -- the 2nd/3rd-
-- ranked trees are the player's off-spec candidates. The trait tree read is synchronous/in-memory, so this
-- is recomputed fresh at login/reload (self-healing) rather than only when
-- the cached copy is missing, and again live on ACTIVE_TALENT_GROUP_CHANGED/
-- PLAYER_TALENT_UPDATE/TRAIT_CONFIG_UPDATED. Cached in AntiquityLootCharDB purely so other code can read
-- it without recomputing mid-session.
function RqLoot:RecomputeTalentRanking()
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end

  local _, classToken = UnitClass("player")

  local activePoints = GetTalentTreePoints(GetActiveTalentBuild())
  -- Talent data not loaded yet: keep the saved ranking; a later talent event
  -- recounts.
  if not activePoints then return AntiquityLootCharDB.talentRanking end

  local tabs = {}
  for i, tree in ipairs(TALENT_TREES[classToken]) do
    tabs[#tabs + 1] = { name = tree[1], icon = ICON..tree[2], pointsSpent = activePoints[i], class = classToken, tabIndex = i }
  end

  -- As on TBC: sorted by points spent in the active talent build. The top
  -- tree is the main spec, the other two are the offspec candidates.
  table.sort(tabs, function(a, b) return a.pointsSpent > b.pointsSpent end)

  AntiquityLootCharDB.talentBuilds = nil
  AntiquityLootCharDB.secondarySpec = nil
  AntiquityLootCharDB.talentRanking = tabs
  return tabs
end

function RqLoot:GetTalentRanking()
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  -- Empty only for a character with no saved ranking whose talent data has
  -- not loaded yet.
  return AntiquityLootCharDB.talentRanking or self:RecomputeTalentRanking() or {}
end

function RqLoot:ACTIVE_TALENT_GROUP_CHANGED()
  self:RecomputeTalentRanking()
end

function RqLoot:PLAYER_TALENT_UPDATE()
  self:RecomputeTalentRanking()
end

function RqLoot:TRAIT_CONFIG_UPDATED()
  self:RecomputeTalentRanking()
end

-- Forever's dual-spec swap between the two talent builds. Routed through the
-- ACTIVE_TALENT_GROUP_CHANGED handler so everything hooked on a spec swap
-- (Autobid's selection reset) runs for it.
function RqLoot:ACTIVE_COMBAT_CONFIG_CHANGED()
  self:ACTIVE_TALENT_GROUP_CHANGED()
end

-- Utility

function RqLoot:Debug(...)
  if self.debugPrint then
    self:Info(...)
  end
  self:Log("[Debug]", ...)
end

function RqLoot:Info(...)
  print("|cFFFF6900[AntiquityLoot]|cFFFFFFFF", ...)
  self:Log("[Info]", ...)
end

function RqLoot:Error(...)
  print("|cFFFF6900[AntiquityLoot]|cFFFF0000 Error:|cFFFFFFFF", ...)
  self:Log("[Error]", ...)
end

function RqLoot:Log(...)
  if self:GetPref("DebugLog") then
    if not self.debugLog then self.debugLog = RqLoot.DebugLog:Create() end
    self.debugLog:Write(...)
  end
end

function RqLoot:Split(str, sep)
  local t = {}
  for s in str:gmatch("([^"..sep.."]+)") do
    table.insert(t, s)
  end
  return t
end

function RqLoot:IsGuildOfficer(playerName)
  return RqLoot.Identity:IsGuildOfficer(playerName)
end

-- Guards raid-wide session broadcasts (Master:PublishOwnedSessionStart, the
-- draft-preload announce in Master:EnsurePreloadStarted) against anyone in
-- the raid being able to fire one off -- see the incident this was added
-- for: a regular raider opening /rqlm and publishing a stray session while
-- someone else was already running the real one. Solo/no-group play always
-- passes through (nothing broadcasts there anyway), and the check itself is
-- an opt-out preference in case a raid's leadership setup doesn't map onto
-- Blizzard's leader/assist/master-looter model cleanly.
function RqLoot:CanAccessLootMaster()
  if not IsInGroup() then return true end
  if UnitIsGroupLeader("player") then return true end
  if UnitIsGroupAssistant("player") then return true end
  if IsMasterLooterPlayer() then return true end
  return false
end

function RqLoot:CanPublishSession()
  if not self:GetPref("RequireLootAuthority", true) then return true end
  if not IsInGroup() then return true end

  if UnitIsGroupLeader("player") then return true end
  if UnitIsGroupAssistant("player") then return true end

  if IsMasterLooterPlayer() then return true end

  return false
end

-- Trade timers default to hidden; being granted Blizzard master looter is
-- the one automatic trigger that turns them on, since that's exactly when
-- tracking trade-time windows on looted items becomes useful. Edge-triggered
-- on the loot-method change itself, so it won't fight a player who turns
-- the timers back off while they remain master looter.
function RqLoot:PARTY_LOOT_METHOD_CHANGED()
  -- Trade timers auto-open disabled.
end

function RqLoot:AddMessageSystem(target)
  if target.messageSystem then return end

  local messageSystem = {}
  messageSystem.callbacks = CallbackHandler:New(messageSystem)
  target.messageSystem = messageSystem

  target.RegisterCallback = messageSystem.RegisterCallback
  target.UnregisterCallback = messageSystem.UnregisterCallback
  target.UnregisterAllCallbacks = messageSystem.UnregisterAllCallbacks
  target.FireMessage = function(self, msg, ...) messageSystem.callbacks:Fire(msg, self, ...) end
end

function RqLoot:HookMessageSystem(target, callback)
  if not target.messageSystem or target.messageSystem.hooked then return end
  target.messageSystem.hooked = true

  local fireMessage = target.FireMessage
  target.FireMessage = function(self, msg, ...)
    callback(msg, self, ...)
    fireMessage(self, msg, ...)
  end
end

-- Network-command dispatch (envelope.command -> handlers), deliberately NOT
-- built on RegisterCallback/CallbackHandler-1.0 -- that library keys every
-- registration by whatever `self` it's called with (events[eventname][self]
-- = regfunc), so two independent modules registering for the same command
-- with the same self (e.g. `RqLoot:RegisterCallback(...)`, always self=
-- RqLoot) silently overwrite each other with no error. That's exactly what
-- happened with BID_REQUEST/BID_REQUEST_BATCH/VIEW_ACL: Master's handler
-- always won over Client's, dropping mirrored bid/ACL traffic for every
-- non-owner client. CallbackHandler-1.0 is a fine fit for genuinely dynamic
-- pub/sub (subscribers come and go at runtime); command dispatch here has no
-- such dynamism -- Master and Client each register a fixed, known handler
-- set once, at Create() time, forever -- so a plain multi-handler list with
-- no identity-keying at all removes the whole bug class instead of relying
-- on every future call site remembering to pass a unique self.
RqLoot.commandHandlers = {}

function RqLoot:AddCommandHandler(command, handler)
  local handlers = self.commandHandlers[command]
  if not handlers then
    handlers = {}
    self.commandHandlers[command] = handlers
  end
  handlers[#handlers + 1] = handler
end

function RqLoot:DispatchCommand(command, sender, envelope)
  local handlers = self.commandHandlers[command]
  if not handlers then return end
  for i = 1, #handlers do
    handlers[i](sender, envelope)
  end
end

function RqLoot:CompareVersion(remoteVersion)
  local versionRegex = "([^.]*).([^.]*).([^.]*)"
  local l1, l2, l3 = self.version:match(versionRegex)
  local r1, r2, r3 = remoteVersion:match(versionRegex)

  if r1 > l1 then return 1 end -- Remote major is higher
  if r1 < l1 then return -1 end -- Remote major is lower

  -- Remote major is the same
  if r2 > l2 then return 1 end -- Remote minor is higher
  if r2 < l2 then return -1 end -- Remote minor is lower

  -- Remote minor is the same
  if r3 > l3 then return 1 end -- Remote patch is higher
  if r3 < l3 then return -1 end -- Remote patch is lower

  -- Versions are identical
  return 0
end
