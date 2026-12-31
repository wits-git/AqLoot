local AceGUI = LibStub("AceGUI-3.0")
local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")

local Master = {}
Master.__index = Master
AQLoot.Master = Master

LibStub("AceHook-3.0"):Embed(Master)

-- Lua APIs
local _G, pairs, ipairs, math, pcall, setmetatable, wipe = _G, pairs, ipairs, math, pcall, setmetatable, wipe
local string, table, tonumber = string, table, tonumber
if not wipe then
  wipe = function(t)
    for k in pairs(t) do t[k] = nil end
    return t
  end
end

-- WoW APIs
local C_Item, RAID_CLASS_COLORS = C_Item, RAID_CLASS_COLORS
local CloseDropDownMenus, CreateFrame, InCombatLockdown = CloseDropDownMenus, CreateFrame, InCombatLockdown
local GameTooltip = GameTooltip
local GetItemInfo = C_Item.GetItemInfo
local IsInGroup, GetNumGroupMembers = IsInGroup, GetNumGroupMembers
local IsInRaid, SendChatMessage = IsInRaid, SendChatMessage
local LOOT_ITEM_SELF, MAX_TRADABLE_ITEMS, TradeFrame = LOOT_ITEM_SELF, MAX_TRADABLE_ITEMS, TradeFrame
local NUM_BAG_SLOTS = NUM_BAG_SLOTS
local GetContainerNumSlots = C_Container.GetContainerNumSlots
local UseContainerItem = C_Container.UseContainerItem
local UIDropDownMenu_AddButton = UIDropDownMenu_AddButton
local UIDropDownMenu_CreateInfo = UIDropDownMenu_CreateInfo

local CLASS_FILE_BY_ID = {
  [1] = "WARRIOR",
  [2] = "PALADIN",
  [3] = "HUNTER",
  [4] = "ROGUE",
  [5] = "PRIEST",
  [6] = "DEATHKNIGHT",
  [7] = "SHAMAN",
  [8] = "MAGE",
  [9] = "WARLOCK",
  [10] = "MONK",
  [11] = "DRUID",
  [12] = "DEMONHUNTER",
  [13] = "EVOKER",
}

local BID_COLORS = {
  [AQLoot.Protocol.BID.MAIN_BIS] = { 0.25, 0.92, 0.68 },
  [AQLoot.Protocol.BID.MAIN_UPGRADE] = { 0.45, 0.88, 0.4 },
  [AQLoot.Protocol.BID.ALT_BIS] = { 0.36, 0.72, 1 },
  [AQLoot.Protocol.BID.ALT_UPGRADE] = { 0.58, 0.72, 0.95 },
  [AQLoot.Protocol.BID.MAIN_PVP] = { 0.78, 0.5, 1 },
  [AQLoot.Protocol.BID.ALT_PVP] = { 0.68, 0.55, 0.85 },
  [AQLoot.Protocol.BID.PASS] = { 0.48, 0.52, 0.58 },
  [AQLoot.Protocol.BID.AUTOPASS] = { 0.48, 0.52, 0.58 },
}
-- Every offspec tree shares the same Main/Alt color pair -- only the role
-- matters visually, not which specific tree.
for _, tree in ipairs(AQLoot.Protocol.OFFSPEC_TREES) do
  BID_COLORS["MAIN_OFFSPEC_"..tree.key] = { 0.92, 0.72, 0.32 }
  BID_COLORS["ALT_OFFSPEC_"..tree.key] = { 0.82, 0.68, 0.45 }
end

-- Candidate row "committed" backdrop highlights -- award stays green,
-- an officer's own vote gets a faded blue instead, so the two are visually
-- distinct at a glance (a voted row is advisory, an awarded one is final).
-- Plain locals, not a table+unpack -- unpack's global availability isn't
-- guaranteed across every client version this addon supports.
local function SetAwardRowColor(row) row:SetBackdropColor(0.05, 0.28, 0.12, 0.55) end
local function SetVoteRowColor(row) row:SetBackdropColor(0.10, 0.20, 0.35, 0.55) end

-- RCLC voting-frame layout constants (session strip + candidate table)
local SESSION_ICON_SIZE = 40
local SESSION_ICON_GAP = 2
-- Fallback only, used before sessionToggleFrame has a real height (its
-- first layout pass) -- RefreshItemSidebar otherwise computes how many
-- icons actually fit the window's current height, so the column depth
-- grows/shrinks as the player resizes the window instead of being fixed.
local SESSION_ICONS_PER_COLUMN_FALLBACK = 10
local HEADER_ICON_SIZE = 50
local CANDIDATE_ROW_HEIGHT = 22
local GEAR_ICON_SIZE = 20
local CANDIDATE_NAME_WIDTH = 130
local CANDIDATE_AWARD_WIDTH = 70
local CANDIDATE_NOTE_WIDTH = 40
local CANDIDATE_SLOT_LABEL_WIDTH = 40
local CANDIDATE_REOPEN_LABEL_WIDTH = 50
local CANDIDATE_VOTES_WIDTH = 40
local CANDIDATE_ILVL_WIDTH = 40
local CANDIDATE_DIFF_WIDTH = 40
local CANDIDATE_RIGHT_PAD = 4

-- Presence timeout: longer than RCLC's (11 + 0.5N), plus one mid-window snapshot resend.
local ACK_TIMEOUT_BASE = 15
local ACK_TIMEOUT_PER_ITEM = 0.5
local ACK_TIMEOUT_MIN = 15
local ACK_TIMEOUT_MAX = 25
local OFFLINE_RESEND_COOLDOWN = 5
local OFFLINE_RESEND_STAGGER = 0.2
-- Above this many stragglers in one Retry Offline batch, space the resend
-- out further -- see the comment at its use site in ResendSessionToOfflinePlayers.
local OFFLINE_RESEND_WIDE_STAGGER_THRESHOLD = 5
local OFFLINE_RESEND_WIDE_STAGGER = 0.5
-- Debounce window for pre-announce ITEM_ADDED warming (gradual/individual
-- adds -- alt-clicking loot from bags one at a time, not the Add All bulk
-- button, which suppresses this path entirely). Was 0.12s -- short enough
-- that realistic human click cadence rarely landed two adds in the same
-- window, so a raid boss's worth of alt-clicked loot went out as one small
-- ITEM_ADDED broadcast per item instead of coalescing into batches, same
-- redundant-broadcast cost the published-session ITEM_ADDED_FLUSH_INTERVAL
-- debounce (1.0s) already exists to avoid. Matched to that value so gradual
-- adds get the same coalescing benefit.
local PRELOAD_FLUSH_INTERVAL = 1.0
-- Late joiners get one whisper; no forever probe loop (RCLC-scale wire).
local LATE_JOIN_INVITE_DELAY = 0.35
local INVITE_MISS_COOLDOWN = 20
local SYNC_REPLY_COOLDOWN = 8
local SYNC_REPLY_STAGGER = 0.12
-- Same order of magnitude as ACK_TIMEOUT_MIN/MAX above -- long enough that a
-- genuinely busy channel isn't mistaken for a failure, short enough that an
-- officer isn't left silently waiting forever with no way to retry (a
-- pending view request blocks RequestToViewRemoteSession from re-firing
-- until this clears, see the guard there).
local VIEW_REQUEST_TIMEOUT = 18
-- If more than this many distinct holdouts converge on us within the window,
-- stop answering each with its own individually-targeted ~1.7KB fat
-- snapshot whisper -- at raid scale those pile up in the same throttled
-- coalescing queue as everyone's bid confirmations and make the backlog
-- worse for everybody, not just the holdouts. Downgrade to the one shared
-- coalesced broadcast the untargeted "group wake" path already uses.
-- Lowered from 3/2s: a live-raid log showed individually-whispered
-- snapshots still going out to 2-3 near-simultaneous stragglers who never
-- quite crossed the old threshold -- widening the window and lowering the
-- bar converts more of that traffic to the cheap single-broadcast path.
local SYNC_FANOUT_WINDOW = 3
local SYNC_FANOUT_THRESHOLD = 1
-- Once a fanout downgrade actually broadcasts, don't let a sustained flood
-- (e.g. a mass reconnect/reload) re-trigger another full broadcast more
-- often than this -- a live-raid log showed 5 near-duplicate ~2.1KB
-- broadcasts fire within 4 seconds because each new wave of stragglers
-- re-crossed the fanout threshold in its own fresh window. Anyone syncing
-- within this cooldown of the last broadcast already got (or is about to
-- get) caught up by it.
local SYNC_BROADCAST_COOLDOWN = 1.5
-- Individual per-sender whisper replies (below the fanout threshold) are
-- queued and flushed in small groups instead of firing the instant each
-- SYNC_REQUEST arrives -- smooths a burst of stragglers into a controlled
-- drip rather than N whispers landing on the wire at once.
local SYNC_REPLY_BATCH_SIZE = 5
local SYNC_REPLY_BATCH_STAGGER = 0.2
-- Vote/viewer-targeted batch cadence (ScheduleVoteBatchFlush and the
-- per-viewer gear/vote batch). Was 0.15s, inherited from an unrelated bid
-- batch constant this used to share -- votes/gear aren't latency-critical
-- the way bids are (no "did my bid land" anxiety), so this widens to 1s to
-- cut the master's own outbound message frequency on this channel; the
-- OFFICER-channel broadcast in FlushVoteBatch already reaches every trusted
-- viewer in one send regardless of count, so widening the interval doesn't
-- multiply cost, just spaces it out.
local VOTE_BATCH_FLUSH_INTERVAL = 1.0

local PRESENCE_SORT = {
  [AQLoot.Protocol.PRESENCE.READY] = 900,
  [AQLoot.Protocol.PRESENCE.AWAITING] = 910,
  [AQLoot.Protocol.PRESENCE.OFFLINE] = 920,
}

local CLASS_ID_BY_FILE = {
  WARRIOR = 1,
  PALADIN = 2,
  HUNTER = 3,
  ROGUE = 4,
  PRIEST = 5,
  DEATHKNIGHT = 6,
  SHAMAN = 7,
  MAGE = 8,
  WARLOCK = 9,
  MONK = 10,
  DRUID = 11,
  DEMONHUNTER = 12,
  EVOKER = 13,
}

local function GetClassColoredName(player, classId)
  local identityEntry = AQLoot.Identity and AQLoot.Identity:Resolve(player)
  local classFile = CLASS_FILE_BY_ID[classId] or (identityEntry and identityEntry.classFile)
  local classColor = RAID_CLASS_COLORS[classFile]
  if not classColor then return player end

  local colorString = classColor.colorStr
  if colorString and colorString:len() == 6 then
    colorString = "ff"..colorString
  elseif not colorString then
    colorString = string.format(
      "ff%02x%02x%02x",
      math.floor(classColor.r * 255 + 0.5),
      math.floor(classColor.g * 255 + 0.5),
      math.floor(classColor.b * 255 + 0.5)
    )
  end

  return "|c"..colorString..player.."|r"
end

-- gear1/gear2 travel the wire as a compact "itemId" or "itemId:suffixId"
-- string now (Client:CleanItemString), not a full item string. Always
-- reconstructs a proper "item:ID:0:0:0:0:suffix" string rather than
-- returning a bare itemId number -- GetItemInfo/GetItemInfoInstant would
-- happily accept the bare number, but GameTooltip:SetHyperlink (see
-- GetEquippedTooltipLinks below) requires a real item string, and every
-- consumer here already works fine given one either way. Falls back to
-- treating the input as an already-full item string/link untouched, so
-- this stays safe if anything upstream still passes one directly.
local function ResolveGearLookupKey(itemString)
  if not itemString then return nil end
  local itemIdStr, suffixStr = itemString:match("^(%-?%d+):?(%-?%d*)$")
  if not itemIdStr then return itemString end
  local suffixId = tonumber(suffixStr) or 0
  return string.format("item:%s:0:0:0:0:%d", itemIdStr, suffixId)
end

local function GetItemLevel(itemString)
  if not itemString then return nil end
  local lookupKey = ResolveGearLookupKey(itemString)

  local itemLevel
  local detailedItemLevel = C_Item.GetDetailedItemLevelInfo(lookupKey)
  if detailedItemLevel and detailedItemLevel > 0 then
    itemLevel = detailedItemLevel
  end

  local baseItemLevel = select(4, GetItemInfo(lookupKey))
  return itemLevel or (baseItemLevel and baseItemLevel > 0 and baseItemLevel or nil)
end

local function GetGearPiece(itemString)
  if not itemString then return nil end
  local lookupKey = ResolveGearLookupKey(itemString)

  local itemId, _, _, _, instantTexture = C_Item.GetItemInfoInstant(lookupKey)
  local _, _, _, _, _, _, _, _, _, texture = GetItemInfo(lookupKey)

  return {
    id = itemId,
    level = GetItemLevel(itemString),
    texture = texture or instantTexture,
  }
end

local function GetComparisonLevel(lootLink, gear1, gear2)
  local lootId = lootLink and C_Item.GetItemInfoInstant(lootLink)

  if gear1 and gear2 then
    if lootId and lootId == gear1.id then return gear1.level end
    if lootId and lootId == gear2.id then return gear2.level end
    if gear1.level and gear2.level then return math.min(gear1.level, gear2.level) end
  end

  return gear1 and gear1.level or gear2 and gear2.level or nil
end

local function FormatDifference(difference)
  if not difference then return nil end
  difference = math.floor(difference + 0.5)

  if difference > 0 then
    return string.format("|cff40ff40+%d|r", difference)
  elseif difference < 0 then
    return string.format("|cffff6060%d|r", difference)
  end

  return "|cffaaaaaa+0|r"
end

local function FormatGearPiece(piece)
  if not piece then return nil end

  local icon = piece.texture and string.format("|T%s:16:16:0:0|t", piece.texture) or "|cff888888?|r"
  local level = piece.level and tostring(math.floor(piece.level + 0.5)) or "?"
  return string.format("%s %s", icon, level)
end

local function GetEquippedTooltipLinks(session, item, player)
  local gearData = session:GetBidderGear(item, player)
  if not gearData then return nil, nil end

  local gear1, gear2 = gearData[1], gearData[2]
  if not gear1 and not gear2 then return nil, nil end

  -- For dual slots, put the weaker (likely replaced) piece first.
  if gear1 and gear2 then
    local level1, level2 = GetItemLevel(gear1), GetItemLevel(gear2)
    if level1 and level2 and level2 < level1 then
      gear1, gear2 = gear2, gear1
    end
  end

  -- SetHyperlink (see SetLatestDropDownItemTooltip below) needs a real
  -- item string, not the compact "itemId"/"itemId:suffixId" wire form.
  gear1, gear2 = ResolveGearLookupKey(gear1), ResolveGearLookupKey(gear2)
  return gear1 or gear2, gear1 and gear2 or nil
end

local function SetLatestDropDownItemTooltip(level, equippedLink, equippedLink2)
  local listFrame = _G["DropDownList"..level]
  if not listFrame or not listFrame.numButtons then return end

  local listName = listFrame:GetName() or ("DropDownList"..level)
  local button = _G[listName.."Button"..listFrame.numButtons]
  if not button then return end

  button.AQLootItemTooltipLink = equippedLink
  button.AQLootItemTooltipLink2 = equippedLink2

  if button.AQLootItemTooltipHooked then return end
  button.AQLootItemTooltipHooked = true

  button:HookScript("OnEnter", function(menuButton)
    local itemLink = menuButton.AQLootItemTooltipLink
    if not itemLink then return end

    GameTooltip:SetOwner(menuButton, "ANCHOR_CURSOR")
    GameTooltip:SetHyperlink(itemLink)
    GameTooltip:Show()

    local secondLink = menuButton.AQLootItemTooltipLink2
    if secondLink then
      ShoppingTooltip1:SetOwner(GameTooltip, "ANCHOR_NONE")
      ShoppingTooltip1:SetPoint("TOPLEFT", GameTooltip, "TOPRIGHT", 0, 0)
      ShoppingTooltip1:SetHyperlink(secondLink)
      ShoppingTooltip1:Show()
    end
  end)
  button:HookScript("OnLeave", function(menuButton)
    if GameTooltip:GetOwner() == menuButton then
      GameTooltip:Hide()
    end
    ShoppingTooltip1:Hide()
  end)
  button:HookScript("OnHide", function(menuButton)
    if GameTooltip:GetOwner() == menuButton then
      GameTooltip:Hide()
    end
    ShoppingTooltip1:Hide()
    menuButton.AQLootItemTooltipLink = nil
    menuButton.AQLootItemTooltipLink2 = nil
  end)
end

-- Lifecycle

function Master:Create()
  local master = {
    -- Active viewing state ("is this officer looking right now") -- who's
    -- ALLOWED to view is never stored at all anymore: IsTrustedOfficer is a
    -- fresh, local, guild-rank-based check every time, not cached/synced
    -- state (see the removed viewerAcl machinery this replaced).
    viewers = {},
    pendingAutoAddedItems = {},
    presence = {}, -- guid -> { name, state, classId }
    -- Pre-announce raid warm: shell + paced ITEM_ADDED before Open Client.
    preloadActive = false,
    preloadQueue = {}, -- FIFO of { itemId, revision, index }
    preloadSent = {}, -- itemId -> true
    preloadFlushHandle = nil,
    preloadResyncPending = false,
    -- itemId -> true for items added via Add All that should never be
    -- preload-broadcast (see Master:AddAllTradeableItems) -- distinct from
    -- preloadSent (which means "already broadcast"), so the warm progress
    -- readout doesn't falsely claim these were sent when they weren't.
    noWarmItemIds = {},
  }
  setmetatable(master, Master)

  master.ownSession = master:CreateSession()
  master.session = master.ownSession

  -- Remote messages
  AQLoot:RegisterCallback(AQLoot.MESSAGE.INIT, function(_, _, sender, version)
    master:OnRemoteInit(sender, version)
  end)
  -- Client.lua registers its own handler on this exact same command --
  -- AddCommandHandler appends to a plain per-command list (see its own
  -- comment in AQLoot.lua for why command dispatch moved off
  -- RegisterCallback/CallbackHandler-1.0 entirely: that library keys a
  -- registration by whatever `self` it's called with, so two independent
  -- modules registering the same command with the same self silently
  -- overwrote each other -- exactly what used to happen here).
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.BID_REQUEST, function(sender, envelope)
    master:OnProtocolBidRequest(sender, envelope)
  end)
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.BID_REQUEST_BATCH, function(sender, envelope)
    master:OnProtocolBidRequestBatch(sender, envelope)
  end)
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.VOTE_REQUEST, function(sender, envelope)
    master:OnProtocolVoteRequest(sender, envelope)
  end)
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.VOTE_APPLIED, function(sender, envelope)
    master:OnProtocolVoteApplied(sender, envelope)
  end)
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.VOTE_APPLIED_BATCH, function(sender, envelope)
    master:OnProtocolVoteAppliedBatch(sender, envelope)
  end)
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.VOTE_RELAY_REQUEST, function(sender, envelope)
    master:OnProtocolVoteRelayRequest(sender, envelope)
  end)
  AQLoot:RegisterCallback(AQLoot.MESSAGE.SYNC_REQUEST, function(_, _, sender)
    master:OnSyncRequest(sender)
  end)
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.SYNC_REQUEST, function(sender, envelope)
    master:OnProtocolSyncRequest(sender, envelope)
  end)
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.LOOT_ACK, function(sender, envelope)
    master:OnProtocolLootAck(sender, envelope)
  end)
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.HELLO, function(sender, envelope)
    AQLoot.Capabilities:RecordHello(sender, envelope.payload)
    if envelope.payload and envelope.payload.version then
      AQLoot:OnVersionReceived(envelope.payload.version)
    end
  end)
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.VACK, function(sender, envelope)
    AQLoot.Capabilities:RecordPresenceAck(sender)
  end)
  -- Always reply now (was silent-on-match): a peer on a DIFFERENT version
  -- replies with the full HELLO, worth the extra bytes since it's the rare,
  -- actionable case; a peer on the SAME version replies with the bare VACK
  -- instead of staying silent -- confirmed via ChatThrottleLib's own source
  -- that CTL only paces outbound sends (nothing throttles receiving), and
  -- each replier is spending a sliver of their OWN independent send budget,
  -- not a shared one, so a whole raid replying costs nothing meaningful.
  -- This closes the old silent-success ambiguity: silence now means "no
  -- addon", not "maybe fine, maybe absent" -- see Protocol.COMMAND.VERSION_CHECK.
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.VERSION_CHECK, function(sender, envelope)
    local remoteVersion = envelope.payload and envelope.payload.version
    if not remoteVersion then return end
    if remoteVersion == AQLoot.version then
      AQLoot:WhisperProtocolImmediate(AQLoot.Protocol.COMMAND.VACK, nil, 0, nil, nil, sender)
      return
    end
    AQLoot:WhisperProtocolImmediate(
      AQLoot.Protocol.COMMAND.HELLO,
      nil,
      0,
      nil,
      AQLoot.Capabilities:BuildHelloPayload(),
      sender
    )
  end)
  -- One broadcast at publish (Master:PublishOwnedSessionStart). Purely
  -- local check -- no payload to read. A non-enchanter (or one below the
  -- skill threshold) does nothing at all; a qualifying enchanter whispers
  -- back a normal HELLO, handled by the existing HELLO registration above
  -- (RecordHello already stores enchanter/enchantingLevel from it).
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.ENCHANTER_REQUEST, function(sender, envelope)
    local isEnchanter, level = AQLoot.Capabilities:GetLocalEnchantingInfo()
    if not isEnchanter or (level or 0) < AQLoot.Capabilities.ENCHANTER_SKILL_THRESHOLD then return end
    AQLoot:WhisperProtocolImmediate(
      AQLoot.Protocol.COMMAND.HELLO,
      nil,
      0,
      nil,
      AQLoot.Capabilities:BuildHelloPayload(),
      sender
    )
  end)
  -- Standalone SESSION_START handler, independent of Client:OnProtocolSessionStart
  -- (registered separately, both fire -- see AQLoot:AddCommandHandler/
  -- DispatchCommand's multi-handler dispatch). Rides the SAME broadcast
  -- Master:PublishOwnedSessionStart already sends, via a needsRelay flag
  -- on the payload, instead of a dedicated RELAY_VOLUNTEER_REQUEST message
  -- -- one fewer broadcast for the same one-shot ask. Deliberately NOT
  -- folded into the Client handler itself: that function's revision/scope/
  -- duplicate-vs-stale branching has nothing to do with this, and several
  -- of its branches return early for reasons irrelevant to "should I
  -- volunteer" (a stale/rejected snapshot's flag is just as valid a signal
  -- as an accepted one). Purely local qualifying check, same one
  -- CanUseOfficerChat itself makes -- a non-officer, or a normal
  -- SESSION_START without the flag, does nothing: silent, no reply.
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.SESSION_START, function(sender, envelope)
    if not envelope.payload or not envelope.payload.needsRelay then return end
    if not master:IsTrustedOfficer(AQLoot.player) then return end
    AQLoot:WhisperProtocolImmediate(AQLoot.Protocol.COMMAND.RELAY_VOLUNTEER_ACK, nil, 0, nil, nil, sender)
  end)
  -- First reply wins -- see Master:FindVoteRelayOfficer. Subsequent acks
  -- for a session that already has a confirmed relay are just ignored, not
  -- an error; multiple officers answering is expected and fine.
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.RELAY_VOLUNTEER_ACK, function(sender, envelope)
    master:OnProtocolRelayVolunteerAck(sender, envelope)
  end)
  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.VIEW_REQUEST, function(sender, envelope)
    master:OnProtocolViewRequest(sender, envelope)
  end)

  -- Local events
  -- Forever: bag buttons take their modified-click handler from
  -- ContainerFrameItemButtonMixin.
  hooksecurefunc(ContainerFrameItemButtonMixin, "OnModifiedClick", function(button, mouseButton)
    master:ContainerFrameItemButton_OnModifiedClick(button, mouseButton)
  end)
  master:SecureHook("SetItemRef")
  AQLoot:RegisterEvent("TRADE_SHOW", function()
    master:OnTradeOpened()
  end)
  -- This event is no longer fired in 3.4.1 - workaround below
  -- AQLoot:RegisterEvent("BAG_UPDATE_DELAYED", function()
  --   master:OnInventoryUpdate()
  -- end)
  AQLoot:RegisterEvent("BAG_UPDATE", function()
    master:ScheduleInventoryUpdate()
  end)
  AQLoot:RegisterEvent("CHAT_MSG_LOOT", function(_, ...)
    master:OnLootMessage(...)
  end)

  return master
end

function Master:CreateWindow()
  local window = AQLoot.GUI:CreateWindow(
    "AQLootMaster",
    "AntiquityLoot Master Console",
    {
      withTable = false,
      -- +40 over the old 720 to fit the wider "Slot1"/"Slot2" candidate
      -- column headers (see LayoutCandidateColumns) without crowding.
      -- +46 more for the "Votes" column (officer voting).
      -- +90 more for the "Resend" button next to the session dropdown.
      minWidth = 896,
      minHeight = 380,
      defaultWidth = 996,
      defaultHeight = 480,
      escapeCloses = false,
      rclcSkin = true,
    }
  )

  local clearButton = AQLoot.GUI:CreateSkinnableButton(window.content, "Clear All")
  clearButton:SetPoint("TOPRIGHT", window.content, "TOPRIGHT", -10, -48)
  clearButton:SetSize(100, 25)
  clearButton:SetScript("OnClick", function() self:OnClearButtonClicked() end)
  window.clearButton = clearButton

  local tradeButton = AQLoot.GUI:CreateSkinnableButton(window.content, "Trade")
  tradeButton:SetPoint("RIGHT", clearButton, "LEFT", -10, 0)
  tradeButton:SetSize(100, 25)
  tradeButton:SetScript("OnClick", function()
    if AQLoot.tradeQueue then AQLoot.tradeQueue:Toggle() end
  end)
  window.tradeButton = tradeButton

  local disenchantButton = AQLoot.GUI:CreateSkinnableButton(window.content, ROLL_DISENCHANT or "Disenchant")
  disenchantButton:SetPoint("RIGHT", tradeButton, "LEFT", -10, 0)
  disenchantButton:SetSize(100, 25)
  disenchantButton:RegisterForClicks("AnyUp")
  disenchantButton:SetScript("OnClick", function(button, mouseButton)
    if mouseButton == "RightButton" then
      self:ShowDisenchantMenu(button)
    else
      self:DisenchantSelectedItem(button)
    end
  end)
  disenchantButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText(ROLL_DISENCHANT or "Disenchant")
    GameTooltip:AddLine("Click to assign to the last-selected enchanter.", 1, 1, 1, true)
    GameTooltip:AddLine("Right-click to choose a different enchanter.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  disenchantButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
  window.disenchantButton = disenchantButton

  local randomButton = AQLoot.GUI:CreateSkinnableButton(window.content, "Random")
  randomButton:SetPoint("RIGHT", disenchantButton, "LEFT", -10, 0)
  randomButton:SetSize(100, 25)
  randomButton:SetScript("OnClick", function() self:AssignRandomForSelectedItem() end)
  window.randomButton = randomButton

  local deleteButton = AQLoot.GUI:CreateSkinnableButton(window.content, "Remove")
  deleteButton:SetPoint("RIGHT", randomButton, "LEFT", -10, 0)
  deleteButton:SetSize(90, 25)
  deleteButton:SetScript("OnClick", function() self:RemoveSelectedItem() end)
  window.deleteSelectedButton = deleteButton

  local rollPanelButton = AQLoot.GUI:CreateSkinnableButton(window.content, "Roll Panel")
  rollPanelButton:SetPoint("RIGHT", deleteButton, "LEFT", -10, 0)
  rollPanelButton:SetSize(100, 25)
  rollPanelButton:SetScript("OnClick", function()
    if AQLoot.rollPanel then AQLoot.rollPanel:Toggle() end
  end)
  rollPanelButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Parallel Roll Panel", 1, 0.82, 0)
    GameTooltip:AddLine("Opens the full TMB/Ranked List + Tied /roll + Unlisted Auto-Roll panel (/aqpanel).", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  rollPanelButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
  window.rollPanelButton = rollPanelButton

  local addAllButton = AQLoot.GUI:CreateSkinnableButton(window.content, "Add All")
  addAllButton:SetPoint("BOTTOMLEFT", window.content, "BOTTOMLEFT", 10, 8)
  addAllButton:SetSize(80, 22)
  addAllButton:SetScript("OnClick", function() self:AddAllTradeableItems() end)
  window.addAllButton = addAllButton

  local openClientButton = AQLoot.GUI:CreateSkinnableButton(window.content, "Open Session Client")
  openClientButton:SetPoint("LEFT", addAllButton, "RIGHT", 6, 0)
  -- Widened from 100 (was "Open Client") to fit the longer label.
  openClientButton:SetSize(150, 22)
  openClientButton:SetScript("OnClick", function() self:ToggleClientForCurrentSession() end)
  window.openClientButton = openClientButton

  local retryOfflineButton = AQLoot.GUI:CreateSkinnableButton(window.content, "Retry Offline")
  retryOfflineButton:SetPoint("LEFT", openClientButton, "RIGHT", 6, 0)
  retryOfflineButton:SetSize(118, 22)
  retryOfflineButton:SetScript("OnClick", function() self:ResendSessionToOfflinePlayers() end)
  retryOfflineButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Retry Offline", 1, 0.82, 0)
    GameTooltip:AddLine("Resend this session only to players marked Offline (no ACK).", 1, 1, 1, true)
    GameTooltip:AddLine("Players who already checked in stay undisturbed — even if they have not picked a response yet.", 0.8, 0.8, 0.8, true)
    GameTooltip:Show()
  end)
  retryOfflineButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
  window.retryOfflineButton = retryOfflineButton

  local counterspellButton = AQLoot.GUI:CreateSkinnableButton(window.content, "Counterspell")
  counterspellButton:SetPoint("LEFT", retryOfflineButton, "RIGHT", 6, 0)
  counterspellButton:SetSize(110, 22)
  counterspellButton:SetScript("OnClick", function() self:ToggleCounterspell() end)
  counterspellButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Counterspell", 1, 0.82, 0)
    GameTooltip:AddLine("Silences Details' own outbound traffic (DTLS + PITB) on YOUR client for 300s, so it stops competing with AntiquityLoot's loot broadcasts for bandwidth.", 1, 1, 1, true)
    GameTooltip:AddLine("Only affects your own client -- no effect on other raid members. Your own Details display (and what others see of your gear/spec) won't update while active.", 0.8, 0.8, 0.8, true)
    GameTooltip:AddLine("Click again to restore early.", 0.8, 0.8, 0.8, true)
    GameTooltip:Show()
  end)
  counterspellButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
  window.counterspellButton = counterspellButton

  local counterspellTimerText = window.content:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  counterspellTimerText:SetPoint("BOTTOM", counterspellButton, "TOP", 0, 2)
  counterspellTimerText:SetTextColor(1, 0.82, 0)
  counterspellTimerText:SetText("")
  window.counterspellTimerText = counterspellTimerText

  local sessionDropdown = AceGUI:Create("Dropdown")
  sessionDropdown.frame:SetParent(window.content)
  sessionDropdown:SetPoint("LEFT", counterspellButton, "RIGHT", 8, 0)
  sessionDropdown:SetWidth(200)
  sessionDropdown:SetPulloutWidth(280)
  sessionDropdown:SetCallback("OnValueChanged", function(_, _, sessionId)
    self:SelectSessionById(sessionId)
  end)
  window.sessionDropdown = sessionDropdown

  local resendButton = AQLoot.GUI:CreateSkinnableButton(window.content, "Resend")
  resendButton:SetPoint("LEFT", sessionDropdown.frame, "RIGHT", 8, 0)
  resendButton:SetSize(80, 22)
  resendButton:SetScript("OnClick", function() self:ForceReopenClientForCurrentSession() end)
  resendButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Resend", 1, 0.82, 0)
    GameTooltip:AddLine("Force-reopens the loot client for EVERYONE in this session, including players who closed their window on purpose.", 1, 1, 1, true)
    GameTooltip:AddLine("Unlike Open Session Client's nudge, this one is not ignored by a dismissed window.", 0.8, 0.8, 0.8, true)
    GameTooltip:Show()
  end)
  resendButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
  window.resendButton = resendButton

  -- Remote-viewer count ("N remote viewers") -- was rendered in the shared
  -- window.tipText status-bar label (bottom-right corner); moved here, next
  -- to "your session" dropdown, so it reads as "who's watching MY session"
  -- rather than generic window status. A small Frame (not a plain
  -- FontString) so it can host its own hover tooltip listing viewer names,
  -- same pattern as the candidate row's Votes column.
  local remoteViewers = CreateFrame("Frame", nil, window.content)
  remoteViewers:SetPoint("LEFT", resendButton, "RIGHT", 8, 0)
  remoteViewers:SetSize(120, 20)
  remoteViewers:EnableMouse(true)
  remoteViewers.text = remoteViewers:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  remoteViewers.text:SetPoint("LEFT")
  remoteViewers.text:SetJustifyH("LEFT")
  remoteViewers.text:SetTextColor(0.5, 0.5, 0.5, 1)
  remoteViewers:SetScript("OnEnter", function(frame)
    if not window.remoteViewerTooltip then return end
    GameTooltip:SetOwner(frame, "ANCHOR_RIGHT")
    GameTooltip:SetText(window.remoteViewerTooltip)
    GameTooltip:Show()
  end)
  remoteViewers:SetScript("OnLeave", function() GameTooltip:Hide() end)
  window.remoteViewers = remoteViewers

  -- Bright banner above the footer buttons (content-space, not AceGUI status chrome).
  self:EnsurePreloadBar(window)

  -- Session item strip hangs LEFT of the window (RCLC sessionToggleFrame).
  local sessionToggle = CreateFrame("Frame", nil, window.frame)
  sessionToggle:SetWidth(SESSION_ICON_SIZE)
  sessionToggle:SetPoint("TOPRIGHT", window.frame, "TOPLEFT", -2, 0)
  sessionToggle:SetPoint("BOTTOMRIGHT", window.frame, "BOTTOMLEFT", -2, 0)
  window.sessionToggleFrame = sessionToggle
  window.itemButtons = {}

  -- Dragging the window taller/shorter changes how many icons fit a column
  -- (RefreshItemSidebar) -- OnSizeChanged fires continuously during a drag,
  -- so debounce it rather than re-laying-out every pixel.
  window.frame:HookScript("OnSizeChanged", function()
    if self.sidebarResizeHandle then return end
    self.sidebarResizeHandle = C_Timer.NewTimer(0.1, function()
      self.sidebarResizeHandle = nil
      self:RefreshItemSidebar()
    end)
  end)

  local detail = CreateFrame("Frame", nil, window.content)
  detail:SetPoint("TOPLEFT", 10, -15)
  detail:SetPoint("BOTTOMRIGHT", -10, 52)
  window.detail = detail
  window.workspace = detail

  local itemIcon = AQLoot.GUI:CreateIconBordered(
    detail,
    "AQLootMasterItemIcon",
    "Interface\\InventoryItems\\WoWUnknownItem01",
    HEADER_ICON_SIZE
  )
  itemIcon:SetPoint("TOPLEFT", detail, "TOPLEFT", 0, 0)
  itemIcon:SetScript("OnEnter", function(button)
    local item = self:GetSelectedItem()
    if not item or not item.link then return end
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink(item.link)
    GameTooltip:Show()
  end)
  itemIcon:SetScript("OnLeave", function() GameTooltip:Hide() end)
  itemIcon:SetScript("OnClick", function(_, mouseButton)
    local item = self:GetSelectedItem()
    if item and item.link and IsModifiedClick() then
      HandleModifiedItemClick(item.link)
    end
  end)
  window.itemIcon = itemIcon
  window.itemHotspot = itemIcon

  -- Single LEFT anchor so the FontString sizes to the full item link.
  -- A RIGHT anchor (especially to a different parent) was collapsing width and
  -- ellipsizing names despite empty space before the action buttons. Pushed
  -- down 14px from the icon's own top edge (icon is 50px tall, plenty of
  -- headroom) to make room for itemState sitting directly above it.
  local itemLink = window.content:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  itemLink:SetPoint("TOPLEFT", itemIcon, "TOPRIGHT", 8, -14)
  itemLink:SetJustifyH("LEFT")
  itemLink:SetWordWrap(false)
  if itemLink.SetNonSpaceWrap then itemLink:SetNonSpaceWrap(true) end
  window.itemLink = itemLink

  local itemLvl = detail:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  itemLvl:SetPoint("TOPLEFT", itemLink, "BOTTOMLEFT", 0, -5)
  itemLvl:SetTextColor(1, 1, 1)
  window.itemLvl = itemLvl

  -- Sits directly above the item name now (was to the right of ilvl).
  local itemState = detail:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  itemState:SetPoint("BOTTOMLEFT", itemLink, "TOPLEFT", 0, 2)
  itemState:SetJustifyH("LEFT")
  itemState:SetTextColor(0, 1, 0, 1)
  window.itemState = itemState

  local itemType = detail:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  itemType:SetPoint("TOPLEFT", itemLvl, "BOTTOMLEFT", 0, -5)
  itemType:SetTextColor(0.5, 1, 1)
  window.itemType = itemType
  window.itemMeta = itemType

  -- Sit above the Remove…Clear All row (never in the same band as those buttons).
  local awardBanner = CreateFrame("Frame", nil, window.content)
  awardBanner:SetHeight(16)
  awardBanner:SetPoint("BOTTOMLEFT", deleteButton, "TOPLEFT", 0, 5)
  awardBanner:SetPoint("BOTTOMRIGHT", clearButton, "TOPRIGHT", 0, 5)
  awardBanner:Hide()
  window.awardBanner = awardBanner

  local awardString = awardBanner:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  awardString:SetPoint("RIGHT", awardBanner, "CENTER", -3, 0)
  awardString:SetTextColor(1, 1, 0, 1)
  window.awardString = awardString

  local awardPlayer = awardBanner:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  awardPlayer:SetPoint("LEFT", awardBanner, "CENTER", 3, 0)
  awardPlayer:SetTextColor(1, 1, 1, 1)
  window.awardStringPlayer = awardPlayer


  local candidateHeader = CreateFrame("Frame", nil, detail)
  candidateHeader:SetPoint("TOPLEFT", 0, -78)
  candidateHeader:SetPoint("TOPRIGHT", 0, -78)
  candidateHeader:SetHeight(18)
  window.candidateHeader = candidateHeader

  local function HeaderLabel(text, justify)
    local label = candidateHeader:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    label:SetJustifyH(justify or "LEFT")
    label:SetText(text)
    label:SetTextColor(1, 0.82, 0)
    if label.SetWordWrap then label:SetWordWrap(false) end
    return label
  end
  -- Same field names as candidate rows so LayoutCandidateColumns can share logic.
  candidateHeader.name = HeaderLabel("Name")
  candidateHeader.response = HeaderLabel("Response")
  candidateHeader.ilvl = HeaderLabel("ilvl", "CENTER")
  candidateHeader.diff = HeaderLabel("Diff", "CENTER")
  candidateHeader.gear1 = HeaderLabel("Slot1", "CENTER")
  candidateHeader.gear2 = HeaderLabel("Slot2", "CENTER")
  candidateHeader.noteBtn = HeaderLabel("Note", "CENTER")
  candidateHeader.assign = HeaderLabel("Award", "CENTER")
  candidateHeader.reopen = HeaderLabel("Reopen", "CENTER")
  candidateHeader.votes = HeaderLabel("Votes", "CENTER")

  local divider = candidateHeader:CreateTexture(nil, "ARTWORK")
  divider:SetColorTexture(0.62, 0.86, 0.87, 0.35)
  divider:SetPoint("BOTTOMLEFT", 0, 0)
  divider:SetPoint("BOTTOMRIGHT", 0, 0)
  divider:SetHeight(1)
  window.divider = divider

  local candidateScroll = CreateFrame("ScrollFrame", nil, detail, "UIPanelScrollFrameTemplate")
  candidateScroll:SetPoint("TOPLEFT", 0, -98)
  candidateScroll:SetPoint("BOTTOMRIGHT", -26, 4)
  local candidateChild = CreateFrame("Frame", nil, candidateScroll)
  candidateChild:SetSize(906, 1)
  candidateScroll:SetScrollChild(candidateChild)
  candidateScroll:SetScript("OnSizeChanged", function(_, width)
    -- Match child to the visible scroll width so right-packed Award stays on-screen.
    local w = math.max(200, (width or 200) - 2)
    candidateChild:SetWidth(w)
    self:LayoutCandidateColumns(candidateHeader, w)
    for _, row in ipairs(window.candidateRows or {}) do
      if row:IsShown() then self:LayoutCandidateColumns(row, w) end
    end
  end)
  window.candidateScroll = candidateScroll
  window.candidateChild = candidateChild
  window.candidateRows = {}
  self:LayoutCandidateColumns(candidateHeader, candidateChild:GetWidth() or 600)

  local noCandidates = detail:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  noCandidates:SetPoint("TOP", candidateScroll, "TOP", 0, -28)
  noCandidates:SetText("Waiting for responses…")
  noCandidates:SetTextColor(0.75, 0.8, 0.85)
  window.noCandidates = noCandidates

  local emptyState = detail:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  emptyState:SetPoint("CENTER", detail, "CENTER", 0, -10)
  emptyState:SetText("Alt + Left-Click bag items to draft them.\nRaid stays quiet until you press Open Session Client.\n\nSession icons sit on the left of this window.")
  emptyState:SetJustifyH("CENTER")
  emptyState:SetTextColor(0.75, 0.8, 0.85)
  window.emptyState = emptyState

  window:DoLayout()
  return window
end

function Master:IsViewingRemote()
  return self.session ~= self.ownSession or self.pendingViewRequestSessionId ~= nil
end

function Master:Show()
  AQLoot:Info("The Master Console has been replaced by /aqpanel.")
  if AQLoot.rollPanel and AQLoot.rollPanel.Show then
    AQLoot.rollPanel:Show()
  end
  return
end

function Master:_LegacyShowDisabled()
  if not AQLoot:CanAccessLootMaster() then
    return
  end
  -- Keep remote view sticky; user switches sessions via the dropdown.
  if not self.window then
    self.window = self:CreateWindow()
  else
    -- Hot-patch windows created before the preload bar existed.
    self:EnsurePreloadBar(self.window)
  end

  self.window:Show()
  -- Opening the ML window never sends anything on its own -- HELLO only
  -- goes out once per group join now (AQLoot:GROUP_JOINED).

  self:EnsureDraftWarm()
  self:UpdateSessionDropdown()
  self:UpdateStatusText()
  self:ReloadTable()
end

function Master:Toggle()
  AQLoot:Info("The Master Console has been replaced by /aqpanel.")
  if AQLoot.rollPanel and AQLoot.rollPanel.Toggle then
    AQLoot.rollPanel:Toggle()
  end
end

function Master:Hide()
  if self.window then self.window:Hide() end
end

-- GUI

function Master:UpdateStatusText()
  local window = self.window
  if not window or not window:IsShown() then return end

  local session = self.session
  local viewingRemote = self:IsViewingRemote()
  if window.tradeButton and AQLoot.tradeQueue then
    local tradeCount = AQLoot.tradeQueue:GetCount()
    window.tradeButton:SetText(tradeCount > 0 and ("Trade ("..tradeCount..")") or "Trade")
  end

  if viewingRemote then
    window.clearButton:SetText("Stop Viewing")
    window.addAllButton:Hide()
    if window.openClientButton then window.openClientButton:Disable() end
    if window.retryOfflineButton then
      window.retryOfflineButton:Disable()
      window.retryOfflineButton:SetText("Retry Offline")
    end
    window.remoteViewerTooltip = nil
    window.tipText:SetText(nil)

    local ownerName = session and (session.ownerName or session.owner)
    if window.remoteViewers then
      if ownerName and self.session ~= self.ownSession then
        local shortName = AQLoot.Identity:GetShortName(ownerName) or ownerName
        window.remoteViewers.text:SetText(string.format("Viewing %s's Session", shortName))
      else
        window.remoteViewers.text:SetText(nil)
      end
    end
  else
    window.clearButton:SetText("Clear All")
    window.addAllButton:Show()
    self:UpdateRetryOfflineButton()
    if window.openClientButton then window.openClientButton:Enable() end
    window.tipText:SetText(nil)

    -- self.viewers is ACTIVE viewing state (shrinks on the want=false
    -- handling in OnProtocolViewRequest) -- there's no separate permanent
    -- authorization list to conflate this with anymore.
    local viewers = {}
    for name in pairs(self.viewers or {}) do
      table.insert(viewers, AQLoot.Identity:GetFullName(name) or name)
    end
    table.sort(viewers)

    if window.remoteViewers then
      if #viewers > 0 then
        window.remoteViewerTooltip = table.concat(viewers, "\n")
        window.remoteViewers.text:SetText(string.format("%d remote %s", #viewers, #viewers == 1 and "viewer" or "viewers"))
      else
        window.remoteViewerTooltip = nil
        window.remoteViewers.text:SetText(nil)
      end
    end
  end

  if self.pendingViewRequestSessionId then
    local pending = AQLoot.client:GetSessionById(self.pendingViewRequestSessionId)
    local ownerName = pending and (pending.ownerName or pending.owner) or "remote"
    window:SetStatusText(string.format("Requesting to view %s's Session...", ownerName))
  else
    local preloadLine = self:GetPreloadStatusLine()
    if preloadLine then
      window:SetStatusText(preloadLine)
    else
      window:SetStatusText("Total Items: "..session:GetItemCount())
    end
  end

  self:UpdatePreloadProgress()
end

function Master:UpdateInstructions()
  if not self.window or not self.window:IsShown() then return end

  -- Counts can be non-zero while selectedItemId is stale; re-resolve before
  -- toggling the empty state so ML never shows "Total Items: N" with no item.
  if self.session and self.session:GetItemCount() > 0 and not self:GetSelectedItem() then
    self:EnsureSelectedItem()
  end

  local hasItem = self:GetSelectedItem() ~= nil
  local window = self.window
  window.emptyState:SetShown(not hasItem)
  window.itemIcon:SetShown(hasItem)
  window.itemLink:SetShown(hasItem)
  window.itemLvl:SetShown(hasItem)
  window.itemState:SetShown(hasItem)
  window.itemType:SetShown(hasItem)
  window.candidateHeader:SetShown(hasItem)
  window.candidateScroll:SetShown(hasItem)
  if not hasItem then
    window.noCandidates:Hide()
    if window.awardBanner then window.awardBanner:Hide() end
  end

  local canMutate = hasItem and self.session == self.ownSession
  window.deleteSelectedButton:SetShown(canMutate)
  window.disenchantButton:SetShown(canMutate)
  window.randomButton:SetShown(canMutate)
end

function Master:ReloadTable()
  if not self.window or not self.window:IsShown() then return end

  -- Presence/ACK roster is announce-only. Draft/preload must not look "live".
  if self.ownSession and self.ownSession.published then
    self:EnsurePresenceSeeded()
  end
  self:EnsureSelectedItem()
  self:RefreshItemSidebar()
  self:RefreshSelectedItem()
  self:UpdateInstructions()
  self:UpdateRetryOfflineButton()
  self:UpdatePreloadProgress()
end

-- Collapse ADD_ITEM + ON_CHANGE (and other bursty redraws) into one frame.
function Master:ScheduleReloadTable()
  if not self.window or not self.window:IsShown() then return end
  if self.reloadTableHandle then return end
  self.reloadTableHandle = C_Timer.NewTimer(0.03, function()
    self.reloadTableHandle = nil
    self:ReloadTable()
  end)
end

function Master:GetSelectedItem()
  if not self.session or not self.selectedItemId then return nil end
  return self.session:GetItemById(self.selectedItemId)
end

function Master:EnsureSelectedItem()
  local sessionId = self.session and self.session.sessionId
  if self.selectedSessionId ~= sessionId then
    self.selectedSessionId = sessionId
    self.selectedItemId = nil
  end
  if self:GetSelectedItem() then return end
  self.selectedItemId = nil
  if not self.session then return end

  local function IsUnawarded(item)
    if not item then return false end
    if type(item.GetWinner) ~= "function" then return true end
    local ok, winner = pcall(item.GetWinner, item)
    return ok and not winner
  end

  for _, itemId in ipairs(self.session.itemOrder) do
    local item = self.session:GetItemById(itemId)
    if IsUnawarded(item) then
      self.selectedItemId = itemId
      return
    end
  end
  -- Prefer any real item entry over a dangling itemOrder id.
  for _, itemId in ipairs(self.session.itemOrder) do
    if self.session:GetItemById(itemId) then
      self.selectedItemId = itemId
      return
    end
  end
  self.selectedItemId = self.session.itemOrder[1]
end

function Master:SelectItem(itemId)
  if not self.session or not self.session:GetItemById(itemId) then return end
  self.selectedItemId = itemId
  self:RefreshItemSidebar()
  self:RefreshSelectedItem()
  self:UpdateInstructions()
end

function Master:SelectNextUnassigned(afterItemId)
  if not self.session then return end
  local order = self.session.itemOrder
  local start = self.session:GetIndexOfItemId(afterItemId) or 0
  for offset = 1, #order do
    local index = ((start + offset - 1) % #order) + 1
    local item = self.session:GetItemById(order[index])
    if item and not item:GetWinner() then
      self.selectedItemId = item.itemId
      return
    end
  end
  self.selectedItemId = afterItemId
end

function Master:CreateItemSidebarButton(index)
  local parent = self.window.sessionToggleFrame
  local button = AQLoot.GUI:CreateIconBordered(
    parent,
    "AQLootSessionButton"..index,
    "Interface\\InventoryItems\\WoWUnknownItem01",
    SESSION_ICON_SIZE
  )

  button.check = button:CreateTexture(nil, "OVERLAY")
  button.check:SetTexture("Interface\\RaidFrame\\ReadyCheck-Ready")
  button.check:SetDesaturated(true)
  button.check:SetAllPoints()
  button.check:Hide()

  -- Same red-check-family "not ready" X as the Reopen button (Master.lua's
  -- candidate-row Reopen icon) -- same texture family as the awarded
  -- checkmark above (Interface\RaidFrame\ReadyCheck-*), overlaid the same way.
  button.reopenIcon = button:CreateTexture(nil, "OVERLAY")
  button.reopenIcon:SetTexture("Interface\\RaidFrame\\ReadyCheck-NotReady")
  button.reopenIcon:SetVertexColor(1, 0, 0)
  button.reopenIcon:SetAllPoints()
  button.reopenIcon:Hide()

  button:SetScript("OnClick", function()
    if button.itemId then self:SelectItem(button.itemId) end
  end)
  button:SetScript("OnEnter", function()
    local item = button.itemId and self.session:GetItemById(button.itemId)
    if not item or not item.link then return end
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink(item.link)
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Click to switch to this item", 1, 1, 1)
    if item:GetWinner() then
      GameTooltip:AddLine("This item has been awarded", 0.2, 1, 0.2)
    elseif type(item.WasReopened) == "function" and item:WasReopened() then
      GameTooltip:AddLine("This item was re-opened for bidding", 1, 0.2, 0.2)
    end
    GameTooltip:Show()
  end)
  button:SetScript("OnLeave", function() GameTooltip:Hide() end)
  return button
end

function Master:RefreshItemSidebar()
  local window, session = self.window, self.session
  AQLoot.Diagnostics:Log("SIDEBAR", "sidebar refresh", "hasWindow="..tostring(window ~= nil),
    "hasSession="..tostring(session ~= nil),
    "sessionIsOwn="..tostring(session == self.ownSession),
    "itemCount="..tostring(session and #session.itemOrder))
  if not window or not session or not window.sessionToggleFrame then return end

  -- sessionToggleFrame is anchored TOPRIGHT+BOTTOMRIGHT to window.frame, so
  -- its height already tracks the window live -- figure out how many icons
  -- actually fit that height instead of wrapping at a fixed count.
  local availableHeight = window.sessionToggleFrame:GetHeight() or 0
  local iconsPerColumn = SESSION_ICONS_PER_COLUMN_FALLBACK
  if availableHeight > 0 then
    iconsPerColumn = math.max(1, math.floor((availableHeight + SESSION_ICON_GAP) / (SESSION_ICON_SIZE + SESSION_ICON_GAP)))
  end

  local count = #session.itemOrder
  local columns = math.max(1, math.ceil(count / iconsPerColumn))
  window.sessionToggleFrame:SetWidth(columns * SESSION_ICON_SIZE + (columns - 1) * SESSION_ICON_GAP)

  for index, itemId in ipairs(session.itemOrder) do
    local item = session:GetItemById(itemId)
    local button = window.itemButtons[index] or self:CreateItemSidebarButton(index)
    window.itemButtons[index] = button
    button.itemId = itemId
    button:ClearAllPoints()
    if index == 1 then
      button:SetPoint("TOPRIGHT", window.sessionToggleFrame, "TOPRIGHT", 0, 0)
    elseif (index - 1) % iconsPerColumn == 0 then
      button:SetPoint("TOPRIGHT", window.itemButtons[index - iconsPerColumn], "TOPLEFT", -SESSION_ICON_GAP, 0)
    else
      button:SetPoint("TOP", window.itemButtons[index - 1], "BOTTOM", 0, -SESSION_ICON_GAP)
    end

    button:SetIconTexture(item and item.texture or "Interface\\InventoryItems\\WoWUnknownItem01")
    local awarded = false
    if item and type(item.GetWinner) == "function" then
      local ok, winner = pcall(item.GetWinner, item)
      awarded = ok and winner ~= nil
    end
    local reopened = false
    if item and not awarded and type(item.WasReopened) == "function" then
      local ok, was = pcall(item.WasReopened, item)
      reopened = ok and was
    end
    button.check:Hide()
    button.reopenIcon:Hide()
    if itemId == self.selectedItemId then
      button:SetBorderColor("yellow")
      if awarded then
        button.check:SetVertexColor(1, 1, 0, 1)
        button.check:Show()
      elseif reopened then
        button.reopenIcon:Show()
      end
    elseif awarded then
      button:SetBorderColor("green")
      button.check:SetVertexColor(0, 1, 0, 1)
      button.check:Show()
    elseif reopened then
      button:SetBorderColor("red")
      button.reopenIcon:Show()
    else
      button:SetBorderColor("white")
    end
    button:Show()
  end
  for index = count + 1, #window.itemButtons do
    window.itemButtons[index]:Hide()
    window.itemButtons[index].itemId = nil
  end
end

function Master:CreateCandidateGearButton(parent)
  local button = CreateFrame("Button", nil, parent)
  button:SetSize(GEAR_ICON_SIZE, GEAR_ICON_SIZE)

  button.icon = button:CreateTexture(nil, "ARTWORK")
  button.icon:SetAllPoints()
  button.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)

  button:SetScript("OnEnter", function()
    if not button.link then return end
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink(button.link)
    GameTooltip:Show()
  end)
  button:SetScript("OnLeave", function() GameTooltip:Hide() end)
  button:SetScript("OnClick", function()
    if button.link and IsModifiedClick() then
      HandleModifiedItemClick(button.link)
    end
  end)
  return button
end

function Master:LayoutCandidateColumns(frame, width)
  if not frame then return end
  -- Pack from LEFT using an explicit usable width so header (full detail) and
  -- rows (scroll child) share the same column edges even when frame widths differ.
  width = math.max(200, width or frame:GetWidth() or 600)

  local name, response, ilvl, diff = frame.name, frame.response, frame.ilvl, frame.diff
  local gear1, gear2, note, award = frame.gear1, frame.gear2, frame.noteBtn, frame.assign
  local votes = frame.votes
  if not (name and response and award and note and gear1 and gear2 and ilvl and diff and votes) then return end

  local isButtonRow = gear1.icon ~= nil
  local function PlaceRight(widget, sizeW, sizeH, xRight)
    widget:ClearAllPoints()
    widget:SetPoint("RIGHT", frame, "LEFT", xRight, 0)
    if sizeH then
      widget:SetSize(sizeW, sizeH)
    else
      widget:SetWidth(sizeW)
    end
  end

  local x = width - CANDIDATE_RIGHT_PAD
  -- Votes is the rightmost column, right of Reopen -- always a plain
  -- FontString (header and row alike), so no isButtonRow branch needed.
  PlaceRight(votes, CANDIDATE_VOTES_WIDTH, nil, x)
  x = x - CANDIDATE_VOTES_WIDTH - 6

  -- Re-open is next, right of Award/Awarded -- same field
  -- name on the header (a label, not a button) so it shares this layout.
  if frame.reopen then
    if isButtonRow then
      PlaceRight(frame.reopen, CANDIDATE_ROW_HEIGHT, CANDIDATE_ROW_HEIGHT, x)
    else
      -- Header gets its own wider label width (like Note's 22->40 pattern)
      -- so "Reopen" doesn't truncate -- but anchored by CENTER at the icon's
      -- own center (not RIGHT at its edge), or the extra width only grows
      -- leftward and reads as biased toward Award instead of centered.
      frame.reopen:ClearAllPoints()
      frame.reopen:SetPoint("CENTER", frame, "LEFT", x - CANDIDATE_ROW_HEIGHT / 2, 0)
      frame.reopen:SetWidth(CANDIDATE_REOPEN_LABEL_WIDTH)
    end
    x = x - CANDIDATE_ROW_HEIGHT - 6
  end

  if isButtonRow then
    PlaceRight(award, CANDIDATE_AWARD_WIDTH, 18, x)
  else
    PlaceRight(award, CANDIDATE_AWARD_WIDTH, nil, x)
  end
  x = x - CANDIDATE_AWARD_WIDTH - 6

  if isButtonRow then
    PlaceRight(note, CANDIDATE_ROW_HEIGHT, CANDIDATE_ROW_HEIGHT, x)
  else
    -- Same "wider label, CENTER-anchored at the icon's own center" fix as
    -- Reopen below -- RIGHT-anchoring a wider box only grows it leftward,
    -- which is why "Note" previously read as offset from its icon.
    note:ClearAllPoints()
    note:SetPoint("CENTER", frame, "LEFT", x - CANDIDATE_ROW_HEIGHT / 2, 0)
    note:SetWidth(CANDIDATE_NOTE_WIDTH)
  end
  x = x - CANDIDATE_NOTE_WIDTH - 4

  if isButtonRow then
    PlaceRight(gear2, GEAR_ICON_SIZE, GEAR_ICON_SIZE, x)
  else
    gear2:ClearAllPoints()
    gear2:SetPoint("CENTER", frame, "LEFT", x - GEAR_ICON_SIZE / 2, 0)
    gear2:SetWidth(CANDIDATE_SLOT_LABEL_WIDTH)
  end
  -- Extra gutter (was +4) so the wider "Slot1"/"Slot2" headers -- text, not
  -- a 20px icon -- have room without colliding with their neighbors.
  x = x - GEAR_ICON_SIZE - 24

  if isButtonRow then
    PlaceRight(gear1, GEAR_ICON_SIZE, GEAR_ICON_SIZE, x)
  else
    gear1:ClearAllPoints()
    gear1:SetPoint("CENTER", frame, "LEFT", x - GEAR_ICON_SIZE / 2, 0)
    gear1:SetWidth(CANDIDATE_SLOT_LABEL_WIDTH)
  end
  x = x - GEAR_ICON_SIZE - 28

  PlaceRight(diff, CANDIDATE_DIFF_WIDTH, nil, x)
  x = x - CANDIDATE_DIFF_WIDTH - 6

  PlaceRight(ilvl, CANDIDATE_ILVL_WIDTH, nil, x)
  local responseRight = x - CANDIDATE_ILVL_WIDTH - 10

  name:ClearAllPoints()
  name:SetPoint("LEFT", frame, "LEFT", 4, 0)
  name:SetWidth(CANDIDATE_NAME_WIDTH)

  response:ClearAllPoints()
  response:SetPoint("LEFT", name, "RIGHT", 8, 0)
  response:SetPoint("RIGHT", frame, "LEFT", responseRight, 0)
  if response.SetWordWrap then response:SetWordWrap(false) end
  if response.SetNonSpaceWrap then response:SetNonSpaceWrap(false) end
end

function Master:CreateCandidateRow(index)
  local parent = self.window.candidateChild
  local row = CreateFrame("Button", nil, parent, "BackdropTemplate")
  row:SetHeight(CANDIDATE_ROW_HEIGHT)
  row:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8" })
  row:EnableMouse(true)

  row.name = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.name:SetJustifyH("LEFT")
  if row.name.SetWordWrap then row.name:SetWordWrap(false) end

  row.response = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.response:SetJustifyH("LEFT")
  if row.response.SetWordWrap then row.response:SetWordWrap(false) end

  row.ilvl = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.ilvl:SetJustifyH("CENTER")

  row.diff = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.diff:SetJustifyH("CENTER")

  row.gear1 = self:CreateCandidateGearButton(row)
  row.gear2 = self:CreateCandidateGearButton(row)

  row.noteBtn = CreateFrame("Button", nil, row)
  row.noteBtn:SetSize(CANDIDATE_ROW_HEIGHT, CANDIDATE_ROW_HEIGHT)
  row.noteBtn:SetNormalTexture("Interface\\Buttons\\UI-GuildButton-PublicNote-Disabled")
  row.noteBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)

  -- Votes: a Frame (not a plain FontString like ilvl/diff) so it can be
  -- mouse-interactive for the voter-name tooltip -- label is a child that
  -- fills it. Purely advisory display -- see Session:GetVotesForCandidate.
  row.votes = CreateFrame("Frame", nil, row)
  row.votes:SetHeight(CANDIDATE_ROW_HEIGHT)
  row.votes:EnableMouse(true)
  row.votes.label = row.votes:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.votes.label:SetJustifyH("CENTER")
  row.votes.label:SetAllPoints()
  row.votes:SetScript("OnEnter", function(frame)
    if not row.votesTooltip or #row.votesTooltip == 0 then return end
    GameTooltip:SetOwner(frame, "ANCHOR_RIGHT")
    GameTooltip:SetText("Votes", 1, 0.82, 0)
    for _, voterName in ipairs(row.votesTooltip) do
      GameTooltip:AddLine(voterName, 1, 1, 1)
    end
    GameTooltip:Show()
  end)
  row.votes:SetScript("OnLeave", function() GameTooltip:Hide() end)

  row.assign = AQLoot.GUI:CreateSkinnableButton(row, "Award")
  row.assign:SetSize(CANDIDATE_AWARD_WIDTH, 18)
  row.assign:SetScript("OnClick", function()
    if not row.item or not row.player then return end
    if self.session == self.ownSession then
      self:AssignItem(row.item, row.player)
    else
      self:CastVote(row.item, row.player)
    end
  end)

  -- Re-open: mirrors Award's own methodology (RegisterCallback/FireMessage,
  -- broadcast + direct client call + reload) via its own Master:ReopenItem/
  -- REOPEN_ITEM path, rather than overloading AssignItem with a nil winner
  -- (that silently breaks anything reading GetWinner()/the assignment log
  -- assuming a real player -- the session log write being the concrete case
  -- found and reverted). Icon button (like noteBtn/passButton), not a text
  -- button -- only shown on the winner's row, next to their disabled
  -- "Awarded" button.
  row.reopen = CreateFrame("Button", nil, row)
  row.reopen:SetSize(CANDIDATE_ROW_HEIGHT, CANDIDATE_ROW_HEIGHT)
  row.reopen:SetNormalTexture("Interface\\RaidFrame\\ReadyCheck-NotReady")
  do
    local reopenTex = row.reopen:GetNormalTexture()
    if reopenTex then reopenTex:SetVertexColor(1, 0, 0) end
  end
  row.reopen:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square")
  row.reopen:SetScript("OnClick", function()
    if row.item then self:ReopenItem(row.item) end
  end)
  row.reopen:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    GameTooltip:SetText("Re-open for bidding")
    GameTooltip:Show()
  end)
  row.reopen:SetScript("OnLeave", function() GameTooltip:Hide() end)

  self:LayoutCandidateColumns(row, parent:GetWidth() or 600)

  row:SetScript("OnEnter", function()
    if row.isGreen then return end
    row:SetBackdropColor(1, 0.9, 0, 0.35)
  end)
  row:SetScript("OnLeave", function()
    local shade = row.rowIndex and (row.rowIndex % 2 == 0) and 0.12 or 0.06
    if row.isWinner then
      SetAwardRowColor(row)
    elseif row.hasVotedHere then
      SetVoteRowColor(row)
    else
      row:SetBackdropColor(shade, shade, shade, 0.55)
    end
  end)

  return row
end

function Master:SetCandidateGear(button, itemLink)
  -- button.link feeds SetHyperlink/HandleModifiedItemClick (OnEnter/OnClick
  -- above), both of which need a real item string -- resolve the compact
  -- wire form ("itemId"/"itemId:suffixId") the same way GetGearPiece does,
  -- not the raw wire value.
  button.link = ResolveGearLookupKey(itemLink)
  if not itemLink then
    button.icon:SetTexture(nil)
    button:SetAlpha(0.25)
    return
  end
  local piece = GetGearPiece(itemLink)
  button.icon:SetTexture(piece and piece.texture or "Interface\\Icons\\INV_Misc_QuestionMark")
  button.icon:SetDesaturated(false)
  button:SetAlpha(1)
end

function Master:GetSortedCandidates(item)
  local candidates = self._candidateScratch
  if candidates then
    wipe(candidates)
  else
    candidates = {}
    self._candidateScratch = candidates
  end

  local bidSort = self._bidSortScratch
  if not bidSort then
    bidSort = {}
    for index, bidId in ipairs(AQLoot.Protocol.BID_ORDER) do
      bidSort[bidId] = index
    end
    self._bidSortScratch = bidSort
  end

  local seen = self._candidateSeenScratch
  if seen then
    wipe(seen)
  else
    seen = {}
    self._candidateSeenScratch = seen
  end

  local entryPool = self._candidateEntryPool
  if not entryPool then
    entryPool = {}
    self._candidateEntryPool = entryPool
  end
  local entryUsed = 0
  local function AcquireEntry()
    entryUsed = entryUsed + 1
    local entry = entryPool[entryUsed]
    if not entry then
      entry = {}
      entryPool[entryUsed] = entry
    else
      entry.player = nil
      entry.bid = nil
      entry.presence = nil
      entry.classId = nil
      entry.sort = nil
    end
    return entry
  end

  local isOwnSession = self.session == self.ownSession

  -- Presence is never synced from a remote owner anymore (PRESENCE_SYNC is
  -- gone) -- for a remote session it's derived purely locally from the live
  -- raid roster, same trust model as everywhere else in this file (READY
  -- the instant they're seen, no ack/push needed). Built once per call,
  -- keyed by guid, reused below for both bid rows and the roster-fill pass
  -- instead of a second per-row scan.
  local remoteRosterByGuid = nil
  if not isOwnSession then
    remoteRosterByGuid = {}
    AQLoot.Identity:ForEachRoster(function(guid, entry)
      remoteRosterByGuid[guid] = entry
    end)
  end

  for player, bid in pairs(self.session.bids[item.itemId] or {}) do
    local semanticBid = AQLoot.Protocol:NormalizeBid(bid) or bid
    local guid = AQLoot.Identity:GetGuid(player) or player
    seen[guid] = true
    local row = AcquireEntry()
    row.player = player
    row.bid = semanticBid
    row.roll = self.session.GetBidderRoll and self.session:GetBidderRoll(item, player) or nil
    row.sort = bidSort[semanticBid] or 999
    if isOwnSession then
      local presence = self:GetPresenceForPlayer(player)
      row.presence = presence and presence.state or nil
      row.classId = presence and presence.classId
    else
      local rosterEntry = remoteRosterByGuid[guid]
      row.presence = AQLoot.Protocol.PRESENCE.READY
      row.classId = rosterEntry and CLASS_ID_BY_FILE[rosterEntry.classFile]
    end
    candidates[#candidates + 1] = row
  end

  -- Seed full raid as ready even before they bid (RCLC ANNOUNCED). Own
  -- session uses the real local presence map only after Open Client
  -- publishes (draft/preload must not fill the candidate list -- that
  -- looked like an accidental announce); remote session always fills from
  -- the same roster snapshot built above.
  if isOwnSession then
    if self.ownSession.published and next(self.presence or {}) then
      for guid, presence in pairs(self.presence) do
        if not seen[guid] then
          seen[guid] = true
          local row = AcquireEntry()
          row.player = presence.name
          row.bid = nil
          row.presence = presence.state
          row.classId = presence.classId
          row.sort = PRESENCE_SORT[presence.state] or 915
          candidates[#candidates + 1] = row
        end
      end
    end
  else
    for guid, entry in pairs(remoteRosterByGuid) do
      if not seen[guid] then
        seen[guid] = true
        local row = AcquireEntry()
        row.player = entry.fullName or entry.shortName or guid
        row.bid = nil
        row.presence = AQLoot.Protocol.PRESENCE.READY
        row.classId = CLASS_ID_BY_FILE[entry.classFile]
        row.sort = PRESENCE_SORT[AQLoot.Protocol.PRESENCE.READY] or 915
        candidates[#candidates + 1] = row
      end
    end
  end

  table.sort(candidates, function(left, right)
    if left.sort ~= right.sort then return left.sort < right.sort end
    local lr, rr = left.roll or -1, right.roll or -1
    if lr ~= rr then return lr > rr end
    return (left.player or "") < (right.player or "")
  end)
  return candidates
end

function Master:RefreshSelectedItem()
  local window, item = self.window, self:GetSelectedItem()
  if not window or not item then return end

  window.itemIcon:SetIconTexture(item.texture)
  window.itemIcon:SetBorderColor(item:GetWinner() and "green" or "yellow")
  window.itemLink:SetText(item.link or item.name or "Unknown item")

  local responseCount = self.session:GetBidCountForItem(item, true)
  window.itemLvl:SetText("ilvl: "..(item.ilvl or "?"))
  local reason = self.session:GetAssignmentReason(item)
  if item:GetWinner() then
    local label = reason == AQLoot.Protocol.ASSIGNMENT.DISENCHANT and "Disenchanted" or "Awarded"
    window.itemState:SetText(label)
    window.itemState:SetTextColor(0, 1, 0, 1)
    window.awardString:SetText("Item was awarded to")
    window.awardStringPlayer:SetText(item:GetWinner())
    if window.awardBanner then window.awardBanner:Show() end
  else
    window.itemState:SetText(string.format("%d response%s", responseCount, responseCount == 1 and "" or "s"))
    window.itemState:SetTextColor(1, 1, 0, 1)
    if window.awardBanner then window.awardBanner:Hide() end
  end

  local _, _, _, _, _, itemTypeName, itemSubType, _, equipLocToken = GetItemInfo(item.link or item.id)
  local equipLoc = (equipLocToken and _G[equipLocToken])
    or (item.equipLoc and _G[item.equipLoc])
    or item.equipLoc
    or ""
  local typeBits = {}
  -- Jewelry: show slot only (GetItemInfo armor subtype is often misleading).
  if equipLocToken == "INVTYPE_FINGER"
    or equipLocToken == "INVTYPE_NECK"
    or equipLocToken == "INVTYPE_TRINKET"
    or item.equipLoc == "INVTYPE_FINGER"
    or item.equipLoc == "INVTYPE_NECK"
    or item.equipLoc == "INVTYPE_TRINKET"
  then
    if equipLoc and equipLoc ~= "" then typeBits[#typeBits + 1] = equipLoc end
  else
    if itemSubType and itemSubType ~= "" then typeBits[#typeBits + 1] = itemSubType
    elseif itemTypeName and itemTypeName ~= "" then typeBits[#typeBits + 1] = itemTypeName end
    if equipLoc and equipLoc ~= "" then typeBits[#typeBits + 1] = equipLoc end
  end
  window.itemType:SetText(#typeBits > 0 and table.concat(typeBits, " - ") or " ")

  local canMutate = self.session == self.ownSession
  window.deleteSelectedButton:SetShown(canMutate)
  window.disenchantButton:SetShown(canMutate)
  window.randomButton:SetShown(canMutate)

  local candidates = self:GetSortedCandidates(item)
  window.noCandidates:SetShown(#candidates == 0)
  if #candidates == 0 then
    if self.session == self.ownSession and not self.ownSession.published then
      window.noCandidates:SetText("Draft session — press Open Session Client to announce to the raid")
    else
      window.noCandidates:SetText("Waiting for responses…")
    end
  end
  window.candidateChild:SetHeight(math.max(1, #candidates * CANDIDATE_ROW_HEIGHT))

  local lootLevel = GetItemLevel(item.link) or item.ilvl
  for index, candidate in ipairs(candidates) do
    local row = window.candidateRows[index] or self:CreateCandidateRow(index)
    window.candidateRows[index] = row
    row:ClearAllPoints()
    row:SetPoint("TOPLEFT", 0, -(index - 1) * CANDIDATE_ROW_HEIGHT)
    row:SetPoint("RIGHT")
    row.item = item
    row.player = candidate.player
    row.rowIndex = index
    self:LayoutCandidateColumns(row, window.candidateChild:GetWidth() or 600)

    local gearData = self.session:GetBidderGear(item, candidate.player)
    local classId = (gearData and gearData.classId) or candidate.classId
    row.name:SetText(GetClassColoredName(candidate.player, classId))

    local hasBid = candidate.bid ~= nil
    if hasBid then
      local bidText = AQLoot.Protocol:GetBidText(candidate.bid)
      -- Display-only hint that this bid was auto-placed (Client:AutobidBisItems)
      -- rather than clicked -- never affects the bid value/ranking itself.
      -- autobidLabel is false, or a string like "Resto/T5" (Autobid:
      -- GetActiveBisLabel) naming the spec+phase config that produced it.
      local autobidLabel = self.session:GetBidderAutobid(item, candidate.player)
      if autobidLabel then
        bidText = bidText..(type(autobidLabel) == "string"
          and string.format(" [Autobid: %s]", autobidLabel)
          or " [Autobid]")
      end
      row.response:SetText(bidText)
      local bidColor = BID_COLORS[candidate.bid] or BID_COLORS[AQLoot.Protocol.BID.PASS]
      row.response:SetTextColor(bidColor[1], bidColor[2], bidColor[3])
    else
      local presence = candidate.presence or AQLoot.Protocol.PRESENCE.AWAITING
      row.response:SetText(AQLoot.Protocol.PRESENCE_TEXT[presence] or presence)
      local color = AQLoot.Protocol.PRESENCE_COLOR[presence] or AQLoot.Protocol.PRESENCE_COLOR.AWAITING
      row.response:SetTextColor(color[1], color[2], color[3])
    end

    self:SetCandidateGear(row.gear1, gearData and gearData[1])
    self:SetCandidateGear(row.gear2, gearData and gearData[2])

    local gear1 = GetGearPiece(gearData and gearData[1])
    local gear2 = GetGearPiece(gearData and gearData[2])
    local comparisonLevel = GetComparisonLevel(item.link, gear1, gear2)
    local playerIlvl = comparisonLevel or (gear1 and gear1.level) or (gear2 and gear2.level)
    row.ilvl:SetText(playerIlvl and math.floor(playerIlvl + 0.5) or "—")
    local diffText = FormatDifference(lootLevel and comparisonLevel and (lootLevel - comparisonLevel) or nil)
    row.diff:SetText(diffText or "—")
    if diffText and lootLevel and comparisonLevel then
      local delta = lootLevel - comparisonLevel
      if delta > 0 then
        row.diff:SetTextColor(0.2, 1, 0.2)
      elseif delta < 0 then
        row.diff:SetTextColor(1, 0.2, 0.2)
      else
        row.diff:SetTextColor(0.7, 0.7, 0.7)
      end
    else
      row.diff:SetTextColor(0.7, 0.7, 0.7)
    end

    local note = self.session:GetBidderNote(item, candidate.player)
    if note then
      row.noteBtn:SetNormalTexture("Interface\\Buttons\\UI-GuildButton-PublicNote-Up")
      row.noteBtn:SetScript("OnEnter", function(button)
        GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
        GameTooltip:SetText(LABEL_NOTE or "Note", 1, 0.82, 0)
        GameTooltip:AddLine(note, 1, 1, 1, true)
        GameTooltip:Show()
      end)
    else
      row.noteBtn:SetNormalTexture("Interface\\Buttons\\UI-GuildButton-PublicNote-Disabled")
      row.noteBtn:SetScript("OnEnter", nil)
    end

    local isPass = AQLoot.Protocol:IsPassLike(candidate.bid)
    local isOffline = not hasBid and candidate.presence == AQLoot.Protocol.PRESENCE.OFFLINE
    local isWinner = item:GetWinner()
      and AQLoot.Identity:IsSamePlayer(item:GetWinner(), candidate.player)
    row.isWinner = isWinner

    -- Votes column -- always populated (the owner needs to see officers'
    -- tallies too, not just the officers themselves), purely advisory, never
    -- read by AssignItem/award authority. See Session:GetVotesForCandidate.
    local voteCount, voteNames = self.session:GetVotesForCandidate(item, candidate.player)
    row.votes.label:SetText(voteCount > 0 and tostring(voteCount) or "-")
    row.votesTooltip = voteNames

    -- ML can award anyone on the roster, including Pass / offline / no-addon.
    -- Officer viewers of a REMOTE session (canMutate false) get "Vote" in
    -- this same slot instead -- see Master:CastVote and row.assign's OnClick.
    row.assign:Show()
    local hasVotedHere = false
    if canMutate then
      row.assign:SetText(isWinner and "Awarded" or "Award")
      if isWinner then row.assign:Disable() else row.assign:Enable() end
    else
      local myVote = self.session:GetVoterChoice(item, AQLoot.Identity:GetLocalGuid())
      hasVotedHere = myVote and AQLoot.Identity:IsSamePlayer(myVote, candidate.player)
      row.assign:SetText(hasVotedHere and "Voted" or "Vote")
      -- Same greyed-out-once-committed treatment as Award/Awarded -- clicking
      -- Voted again would otherwise silently retract via Session:SetVote's
      -- toggle, which isn't discoverable from the button alone.
      if isWinner or hasVotedHere then row.assign:Disable() else row.assign:Enable() end
    end
    row.reopen:SetShown(canMutate and isWinner)
    -- "Committed" backdrop highlight -- award gets green, a voter's own
    -- pick gets a faded blue instead, so the two read as visually distinct
    -- (advisory vs. final). row.isGreen (kept as the flag name OnEnter/
    -- OnLeave checks) just means "don't let hover override this row's
    -- highlight" -- row.hasVotedHere picks which color applies.
    row.isGreen = isWinner or hasVotedHere
    row.hasVotedHere = hasVotedHere
    if isWinner then
      SetAwardRowColor(row)
    elseif hasVotedHere then
      SetVoteRowColor(row)
    elseif isOffline or isPass then
      row:SetBackdropColor(0.08, 0.08, 0.08, 0.55)
    else
      local shade = index % 2 == 0 and 0.12 or 0.06
      row:SetBackdropColor(shade, shade, shade, 0.55)
    end
    row:Show()
  end
  for index = #candidates + 1, #window.candidateRows do
    window.candidateRows[index]:Hide()
    window.candidateRows[index].item = nil
    window.candidateRows[index].player = nil
  end
end

function Master:ConfigureItemRow(row, item)
  local session = self.session
  row.image:SetTexture(item.texture)
  row.ilvlText:SetText(item.ilvl)
  row.linkText:SetText(item.link)

  -- Rows are pooled across both Master's own table and Client's bidding
  -- table (same AceGUI widget type) -- assert our selector every time
  -- rather than trusting whatever a prior reuse left it as. Master keeps the
  -- legacy dropdown for assignment (variable candidate list, not a fixed
  -- tier set) rather than the new tier buttons.
  row:SetTierButtonsVisible(false)
  row:SetDropdownVisible(true)

  local bidCount = session:GetBidCountForItem(item)

  row:SetBidTextVisible(true)
  row.bidText:SetText(string.format("%d %s", bidCount, bidCount == 1 and "Bid" or "Bids"))

  row:SetDropdownText(item:GetWinner(), "Assignment")
  row:SetDropDownEnabled(bidCount > 0)
  row.dropdownConfig = function(_, level, menuList) self:ConfigureItemDropdown(item, level, menuList) end

  row:SetDeleteButtonVisible(session == self.ownSession)
  row:RegisterCallback(AQLoot.MESSAGE.DELETE_ITEM, function()
    if session == self.ownSession then session:RemoveItem(item) end
  end)
end

function Master:GetCandidateGearPresentation(item, player, bid)
  local gearData = self.session:GetBidderGear(item, player)
  local coloredName = GetClassColoredName(player, gearData and gearData.classId)
  local bidText = AQLoot.Protocol:GetBidText(bid)
  local prefix = coloredName.."  -  "..bidText.."  -  "

  if not gearData then
    return prefix.."|cff888888?|r"
  end

  local gear1 = GetGearPiece(gearData[1])
  local gear2 = GetGearPiece(gearData[2])
  local lootLevel = GetItemLevel(item.link) or item.ilvl
  local comparisonLevel = GetComparisonLevel(item.link, gear1, gear2)
  local difference = lootLevel and comparisonLevel and (lootLevel - comparisonLevel) or nil
  local formattedDifference = FormatDifference(difference)

  local gearSummary = {}
  local firstGearText = FormatGearPiece(gear1)
  local secondGearText = FormatGearPiece(gear2)

  if firstGearText then table.insert(gearSummary, firstGearText) end
  if secondGearText then table.insert(gearSummary, secondGearText) end
  if not firstGearText and not secondGearText then
    table.insert(gearSummary, "|cff888888?|r")
  end
  if formattedDifference then table.insert(gearSummary, formattedDifference) end

  return prefix..table.concat(gearSummary, "  ")
end

function Master:ConfigureItemDropdown(item, level, menuList)
  local itemBids = self.session.bids[item.itemId]
  if not itemBids or level ~= 1 then return end

  local candidates = {}
  local playersByBid = {}
  local bidSort = {}
  for sortIndex, bidId in ipairs(AQLoot.Protocol.BID_ORDER) do
    bidSort[bidId] = sortIndex
  end

  for player, bid in pairs(itemBids) do
    local semanticBid = AQLoot.Protocol:NormalizeBid(bid) or bid
    if not AQLoot.Protocol:IsPassLike(semanticBid) then
      table.insert(candidates, {
        player = player,
        bid = semanticBid,
        sort = bidSort[semanticBid] or 999,
      })
      playersByBid[semanticBid] = playersByBid[semanticBid] or {}
      table.insert(playersByBid[semanticBid], player)
    end
  end

  table.sort(candidates, function(left, right)
    if left.sort ~= right.sort then return left.sort < right.sort end
    return left.player < right.player
  end)

  for _, candidate in ipairs(candidates) do
    local candidatePlayer, candidateBid = candidate.player, candidate.bid
    local menuInfo = UIDropDownMenu_CreateInfo()

    menuInfo.notCheckable = true
    menuInfo.minWidth = 330
    menuInfo.text = self:GetCandidateGearPresentation(item, candidatePlayer, candidateBid)
    menuInfo.func = function()
      GameTooltip:Hide()
      ShoppingTooltip1:Hide()
      CloseDropDownMenus()
      self:AssignItem(item, candidatePlayer)
    end
    UIDropDownMenu_AddButton(menuInfo, level)
    SetLatestDropDownItemTooltip(level, GetEquippedTooltipLinks(self.session, item, candidatePlayer))
  end

  -- Preserve the old per-tier randomize behavior without adding submenus.
  for _, bidId in ipairs(AQLoot.Protocol.BID_ORDER) do
    local biddingPlayers = playersByBid[bidId]
    if not AQLoot.Protocol:IsPassLike(bidId) and biddingPlayers and #biddingPlayers > 1 then
      table.sort(biddingPlayers)
      local randomPlayers = biddingPlayers
      local randomBidText = AQLoot.Protocol.BID_TEXT[bidId]

      local menuInfo = UIDropDownMenu_CreateInfo()
      menuInfo.notCheckable = true
      menuInfo.icon = "interface/buttons/ui-grouploot-dice-up"
      menuInfo.text = string.format("Randomize %s (%d)", randomBidText, #randomPlayers)
      menuInfo.func = function()
        GameTooltip:Hide()
        ShoppingTooltip1:Hide()
        CloseDropDownMenus()

        local randomWinner = randomPlayers[math.random(1, #randomPlayers)]
        self:AssignItem(item, randomWinner, true)
      end
      UIDropDownMenu_AddButton(menuInfo, level)
      SetLatestDropDownItemTooltip(level, nil, nil)
    end
  end
end

function Master:GetSelectedSessionId()
  if self.pendingViewRequestSessionId then
    return self.pendingViewRequestSessionId
  end
  return self.session and self.session.sessionId or self.ownSession.sessionId
end

function Master:UpdateSessionDropdown()
  local dropdown = self.window and self.window.sessionDropdown
  if not dropdown then return end

  local sessionList = {}
  local sessionOrder = {}
  local ownItemCount = self.ownSession:GetItemCount()
  sessionList[self.ownSession.sessionId] = ownItemCount > 0
    and string.format("Your Session (%d)", ownItemCount)
    or "Your Session"
  table.insert(sessionOrder, self.ownSession.sessionId)

  if self:IsTrustedOfficer(AQLoot.player) then
    local remotes = {}
    for sessionId, session in pairs(AQLoot.client.sessionsById) do
      if sessionId ~= self.ownSession.sessionId and not session:IsLocallyOwned() and session:GetItemCount() > 0 then
        table.insert(remotes, session)
      end
    end
    table.sort(remotes, function(a, b)
      return (a.ownerName or "") < (b.ownerName or "")
    end)

    for _, session in ipairs(remotes) do
      local count = session:GetItemCount()
      local ownerLabel = AQLoot.Identity:GetShortName(session.ownerName) or "Unknown"
      if session.preloading then
        sessionList[session.sessionId] = string.format("%s's Session (%d, warming)", ownerLabel, count)
      else
        sessionList[session.sessionId] = string.format("%s's Session (%d)", ownerLabel, count)
      end
      table.insert(sessionOrder, session.sessionId)
    end
  end

  dropdown:SetList(sessionList, sessionOrder)
  dropdown:SetValue(self:GetSelectedSessionId())
end

function Master:SelectSessionById(sessionId)
  if not sessionId or sessionId == self.ownSession.sessionId then
    self:StopViewingRemoteSession()
    return
  end

  if not self:IsTrustedOfficer(AQLoot.player) then
    AQLoot:Info("Only guild officers can view another loot master's session.")
    self:UpdateSessionDropdown()
    return
  end

  local session = AQLoot.client:GetSessionById(sessionId)
  if not session or session:GetItemCount() == 0 then
    AQLoot:Info("That loot session is not active.")
    self:UpdateSessionDropdown()
    return
  end

  if self.pendingViewRequestSessionId == sessionId or (self.session == session and not self.pendingViewRequestSessionId) then
    self:UpdateSessionDropdown()
    return
  end

  if self:IsViewingRemote() then
    self:StopViewingRemoteSession()
  end
  self:RequestToViewRemoteSession(session)
end

function Master:OnClientSessionsChanged()
  self:UpdateSessionDropdown()
end

function Master:OnClientSessionRemoved(sessionId, session)
  local wasPending = self.pendingViewRequestSessionId == sessionId
  local wasSelected = self.session == session

  if wasPending or wasSelected then
    local target = session and (session.ownerName or session.owner)
    if target then
      AQLoot:WhisperProtocol(
        AQLoot.Protocol.COMMAND.VIEW_REQUEST,
        sessionId,
        0,
        nil,
        { want = false },
        target
      )
    end
  end
  if wasPending then
    self.pendingViewRequestSessionId = nil
  end
  if wasSelected then
    self.session = self.ownSession
  end

  if wasPending or wasSelected then
    self:OnSessionChanged(self.session)
  else
    self:UpdateSessionDropdown()
  end
end

-- Actions

function Master:RemoveSelectedItem()
  local item = self:GetSelectedItem()
  if item and self.session == self.ownSession then
    self.ownSession:RemoveItem(item)
  end
end

function Master:AssignRandomForSelectedItem()
  local item = self:GetSelectedItem()
  if not item or self.session ~= self.ownSession then return end

  local candidates = self:GetSortedCandidates(item)
  local pool, bestSort = {}, nil
  for _, candidate in ipairs(candidates) do
    if candidate.bid and not AQLoot.Protocol:IsPassLike(candidate.bid) then
      if not bestSort then bestSort = candidate.sort end
      if candidate.sort == bestSort then
        pool[#pool + 1] = candidate.player
      end
    end
  end
  if #pool == 0 then
    AQLoot:Info("No eligible responses for this item.")
    return
  end
  self:AssignItem(item, pool[math.random(1, #pool)], true)
end

-- Left-click on the Disenchant button: assign straight to whoever was
-- picked last time (LastDisenchanter pref) without reopening the menu, as
-- long as they're still an eligible enchanter in this raid. Falls back to
-- the picker menu the first time, or once the remembered person is gone.
function Master:DisenchantSelectedItem(anchor)
  local item = self:GetSelectedItem()
  if not item or self.session ~= self.ownSession then return end

  local lastName = AQLoot:GetPref("LastDisenchanter")
  if lastName then
    for _, enchanter in ipairs(AQLoot.Capabilities:ListEnchanters()) do
      if enchanter.name == lastName then
        self:AssignItem(item, lastName, false, AQLoot.Protocol.ASSIGNMENT.DISENCHANT)
        return
      end
    end
  end

  self:ShowDisenchantMenu(anchor)
end

function Master:ShowDisenchantMenu(anchor)
  local item = self:GetSelectedItem()
  if not item or self.session ~= self.ownSession then return end

  if not self.window then return end

  -- Capabilities.roster is populated once per join (AQLoot:GROUP_JOINED),
  -- not queried on demand here -- no network round trip needed just to open
  -- this menu.
  local enchanters = AQLoot.Capabilities:ListEnchanters()
  if #enchanters == 0 then
    AQLoot:Info("No enchanters detected in the raid.")
    return
  end

  local menu = {
    {
      text = "Assign for Disenchanting",
      isTitle = true,
      notCheckable = true,
    },
  }
  local lastName = AQLoot:GetPref("LastDisenchanter")
  for _, enchanter in ipairs(enchanters) do
    local candidate = enchanter
    local prefix = (candidate.name == lastName) and "|cff00ff00\226\156\147|r " or ""
    menu[#menu + 1] = {
      text = string.format("%s%s  |cff8b95a5Enchanting %d|r", prefix, AQLoot.Identity:GetShortName(candidate.name) or "Unknown", candidate.level or 0),
      notCheckable = true,
      func = function()
        CloseDropDownMenus()
        AQLoot:SetPref("LastDisenchanter", candidate.name)
        self:AssignItem(item, candidate.name, false, AQLoot.Protocol.ASSIGNMENT.DISENCHANT)
      end,
    }
  end

  AQLoot.GUI:ShowContextMenu(anchor, menu)
end

-- Counterspell: temporarily silences Details' own outbound traffic on the
-- LOCAL client only, so it stops competing with AQLoot's own broadcasts for
-- the shared ChatThrottleLib bandwidth budget during loot distribution.
-- Live-measured (Spamalyzer, outbound-only, loot master's own client, one
-- 27-minute session): Details core (DTLS) + its bundled PlayerInfo library
-- (PITB) together pushed ~2 MiB of outbound traffic -- confirmed via
-- Details' own source (github.com/Tercioo/Details-Damage-Meter) to be real,
-- addon-generated sends, not received/aggregate traffic.
--
-- DTLS: Details.SendCommMessage is a per-table field COPIED onto Details by
-- AceComm:Embed(Details) (Libs/AceComm-3.0/AceComm-3.0.lua's `for k,v in
-- pairs(mixins) do target[v]=self[v] end`) -- not a shared library
-- reference. Reassigning it only redirects calls made as
-- Details:SendCommMessage(...); it's structurally incapable of affecting
-- any other addon's own embedded copy of the same function, or any
-- Blizzard API (no taint risk -- this never touches a protected function,
-- only an ordinary field on another addon's own table).
--
-- PITB: PlayerInfo's own comm handle (commHandler.aceComm) is a LOCAL,
-- unreachable table (Libs/PlayerInfo/PlayerInfo.lua) -- there is no global
-- exposing it, so it can't be intercepted the same way. The only reachable
-- lever is the event-listening frame itself, PlayerInfoTerciobEventFrame,
-- confirmed global (CreateFrame("frame", "PlayerInfoTerciobEventFrame", ...)).
-- Unregistering every event it listens for (not just GROUP_ROSTER_UPDATE,
-- the dominant trigger) gives a full blackout; the list is known exactly
-- from source, so restore re-registers the identical list rather than
-- guessing at whatever UnregisterAllEvents would have removed.
local COUNTERSPELL_DURATION = 300
-- GROUP_ROSTER_UPDATE first, deliberately -- it's the confirmed dominant
-- PITB trigger, so it must never be starved by some OTHER entry throwing.
-- PLAYER_PVP_TALENT_UPDATE (retail-only) is confirmed live to throw
-- "Attempt to unregister/register unknown event" on this TBC client --
-- each iteration below is pcall-wrapped (no IsEventValid pre-check --
-- confirmed live that function isn't even a real global on this client)
-- so one bad event can never again abort the rest of the loop.
local COUNTERSPELL_PITB_EVENTS = {
  "GROUP_ROSTER_UPDATE", "PLAYER_LOGIN", "UPDATE_INVENTORY_DURABILITY", "PLAYER_EQUIPMENT_CHANGED",
  "PLAYER_SPECIALIZATION_CHANGED", "ACTIVE_PLAYER_SPECIALIZATION_CHANGED",
  "PLAYER_TALENT_UPDATE", "TALENTS_INVOLUNTARILY_RESET", "TRAIT_CONFIG_UPDATED",
  "TRAIT_TREE_CURRENCY_INFO_UPDATED", "PLAYER_PVP_TALENT_UPDATE",
}

function Master:IsCounterspellActive()
  return self.counterspellActive == true
end

function Master:UpdateCounterspellButton()
  local timerText = self.window and self.window.counterspellTimerText
  if not timerText then return end
  if self.counterspellActive then
    local remaining = math.max(0, math.floor((self.counterspellRestoreAt or 0) - GetTime()))
    timerText:SetText(string.format("%d:%02d", math.floor(remaining / 60), remaining % 60))
  else
    timerText:SetText("")
  end
end

function Master:ActivateCounterspell()
  return
end

function Master:_LegacyActivateCounterspellDisabled()
  if self.counterspellActive then return end
  self.counterspellActive = true

  local details = _G.Details
  if details and type(details.SendCommMessage) == "function" then
    self.counterspellOriginalDetailsSend = details.SendCommMessage
    details.SendCommMessage = function() end
  end

  local pitbFrame = _G["PlayerInfoTerciobEventFrame"]
  if pitbFrame then
    -- No IsEventValid here on purpose -- confirmed live via debug trace
    -- that it doesn't exist as a global on this client at all ("attempt to
    -- call a nil value"), despite PlayerInfo's own source calling it by
    -- that exact name (Details/PlayerInfo must have its own local
    -- fallback/polyfill for it that isn't visible from outside the file --
    -- a function existing in someone else's source isn't proof it's a real
    -- global). pcall alone is sufficient: an actually-invalid event name
    -- throws from inside UnregisterEvent itself, caught the same way.
    for _, event in ipairs(COUNTERSPELL_PITB_EVENTS) do
      pcall(pitbFrame.UnregisterEvent, pitbFrame, event)
    end
  end

  self.counterspellRestoreAt = GetTime() + COUNTERSPELL_DURATION
  self.counterspellTimer = C_Timer.NewTimer(COUNTERSPELL_DURATION, function()
    self:RestoreCounterspell()
  end)
  self.counterspellDisplayTicker = C_Timer.NewTicker(1, function()
    self:UpdateCounterspellButton()
  end)

  AQLoot:Info("Counterspell active -- Details silenced on your client for "..COUNTERSPELL_DURATION.."s.")
  self:UpdateCounterspellButton()
end

function Master:RestoreCounterspell()
  if not self.counterspellActive then return end
  self.counterspellActive = false

  if self.counterspellTimer then
    self.counterspellTimer:Cancel()
    self.counterspellTimer = nil
  end
  if self.counterspellDisplayTicker then
    self.counterspellDisplayTicker:Cancel()
    self.counterspellDisplayTicker = nil
  end

  local details = _G.Details
  if details and self.counterspellOriginalDetailsSend then
    details.SendCommMessage = self.counterspellOriginalDetailsSend
  end
  self.counterspellOriginalDetailsSend = nil

  local pitbFrame = _G["PlayerInfoTerciobEventFrame"]
  if pitbFrame then
    -- No IsEventValid here either -- see the unregister loop's comment.
    for _, event in ipairs(COUNTERSPELL_PITB_EVENTS) do
      pcall(pitbFrame.RegisterEvent, pitbFrame, event)
    end
  end

  self.counterspellRestoreAt = nil
  AQLoot:Info("Counterspell ended -- Details traffic restored.")
  self:UpdateCounterspellButton()
end

function Master:ToggleCounterspell()
  -- Counterspell removed.
end

function Master:ToggleClientForCurrentSession()
  AQLoot.Diagnostics:Mark("PERF", "ToggleClientForCurrentSession pressed")
  local client = AQLoot.client
  local session = self.session
  if not session or not session.sessionId then return end

  -- Only the authoritative owner may broadcast OPEN_CLIENT for a session.
  if session ~= self.ownSession or not session:IsLocallyOwned() then
    AQLoot:Info("Only the session owner can open the client for that session.")
    return
  end

  local activeId = client:GetSelectedSessionId()
  if client.window and client.window:IsShown() and activeId == session.sessionId then
    client:Hide()
    return
  end

  -- First press publishes (one RAID SESSION_START). Later presses only nudge OPEN_CLIENT.
  if not session.published then
    self:PublishOwnedSessionStart()
  else
    AQLoot:BroadcastProtocolImmediate(
      AQLoot.Protocol.COMMAND.OPEN_CLIENT,
      session.sessionId,
      session.itemRevision,
      nil,
      {}
    )
  end
  client:ShowSessionById(session.sessionId)
end

-- "Resend" button next to the session dropdown -- unlike
-- ToggleClientForCurrentSession's OPEN_CLIENT nudge (which Client:
-- OnProtocolOpenClient silently ignores for anyone who manually closed
-- their window, by design), this is a deliberate, explicit re-push that
-- must reach even those players. Sets payload.force=true, which Client:
-- OnProtocolOpenClient reads to bypass (and clear) that dismissal.
function Master:ForceReopenClientForCurrentSession()
  local session = self.session
  if not session or not session.sessionId then return end

  if session ~= self.ownSession or not session:IsLocallyOwned() then
    AQLoot:Info("Only the session owner can resend the client for that session.")
    return
  end

  if not session.published then
    AQLoot:Info("Publish the session (Send Loot for Bids) before resending it.")
    return
  end

  AQLoot:BroadcastProtocolImmediate(
    AQLoot.Protocol.COMMAND.OPEN_CLIENT,
    session.sessionId,
    session.itemRevision,
    nil,
    { force = true }
  )
  AQLoot:Info("Resent this session -- force-reopening it for everyone, even players who closed it.")
end

function Master:AttachSessionCallbacks(session)
  if not session or session.masterCallbacksAttached then return session end
  session.masterCallbacksAttached = true

  -- Was `session:RegisterCallback(...)` (colon call), which always keys the
  -- registration by `self = session` (real CallbackHandler-1.0 semantics:
  -- events[eventname][self] = regfunc). Client:BindOwnedSession registers
  -- ADD_ITEM/BID_ITEM on this exact same owned-session object -- with both
  -- sides keying by the session, whichever side registers LAST silently
  -- overwrites the other's handler for that eventname (confirmed against
  -- Lib/CallbackHandler-1.0/CallbackHandler-1.0.lua:126). BindOwnedSession
  -- runs via OnAddItem's own OnProtocolItemAdded call on the FIRST item add,
  -- which is why this callback was observed firing once and then never
  -- again -- not a mystery, a key collision. Registering with an explicit,
  -- per-registrant self (the Master instance, unique across the whole
  -- addon) instead of the session gives every subscriber its own slot in
  -- events[eventname] so Master's and Client's handlers coexist.
  session.RegisterCallback(self, AQLoot.MESSAGE.ADD_ITEM, function(_, source, index, item, itemId, revision)
    self:OnAddItem(source, index, item, itemId, revision)
  end)
  session.RegisterCallback(self, AQLoot.MESSAGE.BID_ITEM, function(_, source, item)
    self:ReloadItem(source, item)
  end)
  session.RegisterCallback(self, AQLoot.MESSAGE.BID_GEAR, function(_, source, item)
    self:ReloadItem(source, item)
  end)
  session.RegisterCallback(self, AQLoot.MESSAGE.ASSIGN_ITEM, function(_, source, item, winner, isByRandom, revision, reason, _holder, previousWinner, previousReason)
    self:OnAssignItem(source, item, winner, isByRandom, revision, reason, previousWinner, previousReason)
  end)
  session.RegisterCallback(self, AQLoot.MESSAGE.REOPEN_ITEM, function(_, source, item, revision, previousWinner)
    self:OnReopenItem(source, item, revision, previousWinner)
  end)
  session.RegisterCallback(self, AQLoot.MESSAGE.DELETE_ITEM, function(_, source, index, item, itemId, revision)
    self:OnDeleteItem(source, index, item, itemId, revision)
  end)
  session.RegisterCallback(self, AQLoot.MESSAGE.ON_CHANGE, function(_, source, ...)
    self:OnSessionChanged(source, ...)
  end)

  return session
end

function Master:CreateSession()
  local session = AQLoot.Session:CreateOwned()
  session:EnableLog()
  session.published = false
  self:AttachSessionCallbacks(session)
  -- LastDisenchanter is a same-session convenience (left-click Disenchant
  -- reuses whoever was picked last without reopening the menu) -- it must
  -- not carry into a brand new session, or the loot master's first
  -- left-click Disenchant of the night silently reassigns to whoever got
  -- picked last time they ran a session, possibly days ago.
  AQLoot:SetPref("LastDisenchanter", nil)
  return session
end

function Master:PersistRecoverySoon()
  if self.recoveryPersistHandle and self.recoveryPersistHandle.Cancel then
    self.recoveryPersistHandle:Cancel()
  end
  self.recoveryPersistHandle = C_Timer.NewTimer(1, function()
    self.recoveryPersistHandle = nil
    AQLoot.Recovery:PersistOwnedSession(self.ownSession)
  end)
end

function Master:CancelPresenceTimers()
  if self.presenceResendHandle and self.presenceResendHandle.Cancel then
    self.presenceResendHandle:Cancel()
  end
  if self.presenceTimeoutHandle and self.presenceTimeoutHandle.Cancel then
    self.presenceTimeoutHandle:Cancel()
  end
  if self.coverageHandle and self.coverageHandle.Cancel then
    self.coverageHandle:Cancel()
  end
  if self.lateJoinHandle and self.lateJoinHandle.Cancel then
    self.lateJoinHandle:Cancel()
  end
  if self.publicSnapshotHandle and self.publicSnapshotHandle.Cancel then
    self.publicSnapshotHandle:Cancel()
  end
  if self.draftCatchupHandle and self.draftCatchupHandle.Cancel then
    self.draftCatchupHandle:Cancel()
  end
  self.presenceResendHandle = nil
  self.presenceTimeoutHandle = nil
  self.coverageHandle = nil
  self.lateJoinHandle = nil
  self.publicSnapshotHandle = nil
  self.draftCatchupHandle = nil
  self.publicSnapshotPending = false
  self.draftCatchupPending = false
  if AQLoot.Sync and AQLoot.Sync.Reset then
    AQLoot.Sync:Reset()
  end
  if self._inviteMissAt then wipe(self._inviteMissAt) end
  if self._syncReplyAt then wipe(self._syncReplyAt) end
end

function Master:InvalidatePublicSnapshotCache()
  self._publicSnapshotCache = nil
  self._publicSnapshotCacheRev = nil
end

-- Reuse one lean public snapshot table per revision across whisper storms.
-- Composite key (not just one axis) -- a public snapshot spans both items
-- and bids/awards, so the cache must invalidate when EITHER changes.
function Master:GetCachedPublicSnapshot()
  local session = self.ownSession
  if not session then return nil end
  local rev = (session.itemRevision or 0) .. ":" .. (session.bidRevision or 0)
  if self._publicSnapshotCache and self._publicSnapshotCacheRev == rev then
    return self._publicSnapshotCache
  end
  local snapshot = session:BuildPublicSnapshot()
  self._publicSnapshotCache = snapshot
  self._publicSnapshotCacheRev = rev
  return snapshot
end

-- Shallow copy so autoOpen / preload flags never mutate the shared cache.
function Master:ClonePublicSnapshot(options)
  options = options or {}
  local base = self:GetCachedPublicSnapshot()
  if not base and self.ownSession then
    base = self.ownSession:BuildPublicSnapshot()
  end
  if not base then return nil end
  local snapshot = {}
  for key, value in pairs(base) do
    snapshot[key] = value
  end
  if options.autoOpen then
    snapshot.autoOpen = true
  else
    snapshot.autoOpen = nil
  end
  if options.preload then
    snapshot.preload = true
  end
  if options.needsRelay then
    snapshot.needsRelay = true
  end
  return snapshot
end

function Master:SeedSessionPresence()
  AQLoot.Identity:RefreshRoster()
  self.presence = self.presence or {}
  wipe(self.presence)

  self._pendingNewRoster = self._pendingNewRoster or {}
  wipe(self._pendingNewRoster)

  local localGuid = AQLoot.Identity:GetLocalGuid()
  -- Assume present -- everyone in the roster defaults to READY the moment
  -- they're seen, no waiting on an ack/timeout to "prove" it. The only real
  -- negative signal is a genuine roster departure, which removes the
  -- presence entry outright (see the reconcile loop below).
  AQLoot.Identity:ForEachRoster(function(guid, entry)
    self.presence[guid] = {
      name = entry.fullName or entry.shortName or guid,
      state = AQLoot.Protocol.PRESENCE.READY,
      classId = CLASS_ID_BY_FILE[entry.classFile],
      classFile = entry.classFile,
    }
  end)

  -- Roster APIs can omit the local player; always keep the session owner visible.
  if localGuid and not self.presence[localGuid] then
    self.presence[localGuid] = {
      name = AQLoot.Identity:GetLocalFullName() or AQLoot.player,
      state = AQLoot.Protocol.PRESENCE.READY,
      classId = AQLoot.playerClass,
    }
  end
end

-- Trust is never something the addon negotiates over its own protocol --
-- IsTrustedOfficer reads a purely local cache of Blizzard's own
-- guild-rank-flag data, refreshed independent of raid/session state, so
-- every client can already compute this list for itself. This is
-- deliberately NOT cached across calls -- it's cheap (local table lookups
-- only, same cost IsTrustedOfficer itself already is), and computing it
-- fresh means it's never stale the way a synced/seeded copy could be.
-- Excludes the local player: the owner doesn't need "viewer" access to
-- their own session.
function Master:GetTrustedOfficerGuids()
  local guids = {}
  local localGuid = AQLoot.Identity:GetLocalGuid()
  AQLoot.Identity:ForEachRoster(function(guid, entry)
    if guid and guid ~= localGuid and self:IsTrustedOfficer(entry.fullName) then
      guids[#guids + 1] = guid
    end
  end)
  return guids
end

-- Only worth recruiting a relay at all when we ourselves can't use OFFICER
-- chat AND there are at least 2 OTHER trusted officers in the raid -- NOT
-- just 1. GetTrustedOfficerGuids() already excludes us, so with exactly one
-- other trusted officer, recruiting THEM as the relay would broadcast to
-- OFFICER for an audience of zero (a WoW addon broadcast never loops back
-- to its own sender) -- the relay only exists to reach officers other than
-- itself. With 0 or 1 trusted officers, FlushVoteBatch's own last-resort
-- per-officer-whisper fallback already reaches them directly without
-- needing OFFICER access at all -- see its own comment. Real, previously-
-- shipped bug: this used to check `> 0`, so a solo officer got recruited as
-- relay and their own OFFICER broadcast went to nobody, including
-- themselves (fixed alongside OnProtocolVoteRelayRequest's own local-apply
-- fix, but that only patches the symptom for the 2+-officer case -- this is
-- the actual root cause for the 1-officer case).
function Master:NeedsVoteRelay()
  return not self:CanUseOfficerChat() and #self:GetTrustedOfficerGuids() > 1
end

-- Returns the trusted officer confirmed (via a real RELAY_VOLUNTEER_ACK
-- reply, not a passive/guessed capability lookup) to relay OFFICER-channel
-- traffic on our behalf this session -- see PublishOwnedSessionStart's
-- RELAY_VOLUNTEER_REQUEST broadcast and OnProtocolRelayVolunteerAck. Still
-- re-verified live (trusted rank AND currently in the raid) on every call,
-- not just cached blindly -- self-heals if they leave or lose rank
-- mid-session, no re-probe needed since the fallback (per-officer whisper)
-- already covers the gap.
function Master:FindVoteRelayOfficer()
  if not self.voteRelayOfficer then return nil end
  for _, guid in ipairs(self:GetTrustedOfficerGuids()) do
    if AQLoot.Identity:IsSamePlayer(self.voteRelayOfficer, guid) then
      return self.voteRelayOfficer
    end
  end
  self.voteRelayOfficer = nil
  return nil
end

-- Fill / refresh ML candidate rows from the live raid roster. Safe to call
-- before publish and after Classic GROUP_ROSTER_UPDATE races.
function Master:ReconcilePresenceRoster()
  if not self.ownSession then return end
  -- Remote view draws candidates from the live roster in GetSortedCandidates;
  -- still redraw when the Classic roster settles mid-view.
  if self.session and self.session ~= self.ownSession then
    if self.window and self.window:IsShown() then
      self:ScheduleReloadTable()
    end
    return
  end

  -- Draft/preload: do not build an announce roster until Open Client.
  if not self.ownSession.published then
    return
  end

  -- Caller (GROUP_ROSTER / ProcessRosterUpdate) already refreshed Identity.
  self.presence = self.presence or {}
  self._pendingNewRoster = self._pendingNewRoster or {}

  -- No viewer-authorization seeding needed here (or anywhere) -- there is
  -- no stored ACL to keep in sync. IsTrustedOfficer is a fresh, local
  -- guild-rank check evaluated at the moment of an actual VIEW_REQUEST/
  -- VOTE_REQUEST, so a late-joining officer just works the first time they
  -- try, with nothing to seed, catch up, or go stale.

  local changed = false
  local lateJoiners = {}
  if not next(self.presence) then
    self:SeedSessionPresence()
    changed = next(self.presence) ~= nil
  else
    local live = {}
    local seenThisPass = {}
    AQLoot.Identity:ForEachRoster(function(guid, entry)
      live[guid] = true
      local name = entry.fullName or entry.shortName or guid
      if not self.presence[guid] then
        seenThisPass[guid] = true
        if self._pendingNewRoster[guid] then
          -- Seen as "new" on a prior reconcile too -- a real join, not just
          -- a single-pass Classic GROUP_ROSTER_UPDATE settling blip (the
          -- roster API can take a couple of events to return everyone who
          -- was actually already in the raid when SeedSessionPresence ran).
          -- Only now do we treat them as a genuine late joiner.
          self.presence[guid] = {
            name = name,
            state = AQLoot.Protocol.PRESENCE.READY,
            classId = CLASS_ID_BY_FILE[entry.classFile],
            classFile = entry.classFile,
          }
          changed = true
          lateJoiners[#lateJoiners + 1] = { guid = guid, name = name, entry = self.presence[guid] }
          self._pendingNewRoster[guid] = nil
        else
          -- First sighting -- hold off queuing a late-join invite until a
          -- second reconcile confirms this guid genuinely wasn't part of
          -- the roster the seed saw, not an artifact of it still settling.
          self._pendingNewRoster[guid] = true
        end
      else
        local presence = self.presence[guid]
        local classId = CLASS_ID_BY_FILE[entry.classFile]
        if presence.name ~= name or presence.classId ~= classId then
          presence.name = name
          presence.classId = classId
          presence.classFile = entry.classFile
          changed = true
        end
      end
    end)
    -- A pending guid that didn't show up again this pass wasn't a real
    -- roster addition after all -- drop it rather than let it linger.
    for guid in pairs(self._pendingNewRoster) do
      if not seenThisPass[guid] then
        self._pendingNewRoster[guid] = nil
      end
    end
    -- Drop anyone who is not in the current raid/party (e.g. old guild pollution).
    for guid in pairs(self.presence) do
      if not live[guid] then
        self.presence[guid] = nil
        changed = true
      end
    end
  end

  if #lateJoiners > 0 and self.ownSession.published and self.QueueLateJoinerInvites then
    self:QueueLateJoinerInvites(lateJoiners)
  end

  if changed and self.window and self.window:IsShown() then
    self:ScheduleReloadTable()
  end
end

function Master:EnsurePresenceSeeded()
  if not self.ownSession or self.session ~= self.ownSession then return end
  if not self.ownSession.published then return end
  if not next(self.presence or {}) then
    self:SeedSessionPresence()
  else
    -- Merge late joiners from the cached Identity roster. Avoid RefreshRoster
    -- here — ReloadTable can run often and roster is refreshed on GROUP_ROSTER.
    local lateJoiners = {}
    local live = {}
    AQLoot.Identity:ForEachRoster(function(guid, entry)
      live[guid] = true
      if not self.presence[guid] then
        local name = entry.fullName or entry.shortName or guid
        self.presence[guid] = {
          name = name,
          state = AQLoot.Protocol.PRESENCE.READY,
          classId = CLASS_ID_BY_FILE[entry.classFile],
          classFile = entry.classFile,
        }
        lateJoiners[#lateJoiners + 1] = { guid = guid, name = name, entry = self.presence[guid] }
      end
    end)
    for guid in pairs(self.presence) do
      if not live[guid] then
        self.presence[guid] = nil
      end
    end
    if #lateJoiners > 0 and self.QueueLateJoinerInvites then
      self:QueueLateJoinerInvites(lateJoiners)
    end
  end
end

-- Fires once PER CHUNK actually sent by CTL for the initial SESSION_START
-- broadcast (AceComm's SendCommMessage callback granularity -- see
-- AQLoot:SendProtocolImmediate).
-- AceComm's own single-vs-multipart decision (SendCommMessage) is
-- "textlen <= 255 -> one message", using the FULL 255-byte budget -- only
-- once it actually splits does each physical chunk (first and continuation
-- alike) drop to 254 bytes (1 byte reserved for the multipart indicator).
-- Naively applying ceil(textlen/254) uniformly gets every case right
-- except textlen == 255 exactly, where it predicts 2 chunks but AceComm
-- sends only 1 -- shared by OnSessionStartChunkSent/OnViewSnapshotChunkSent
-- below, whose sentCount would otherwise never reach this wrong total.
local function EstimateChunkCount(textlen)
  local SINGLE_MESSAGE_MAX = 255
  local CHUNK_SIZE = 254
  local len = textlen or 0
  if len <= SINGLE_MESSAGE_MAX then
    return 1
  end
  return math.ceil(len / CHUNK_SIZE)
end

-- didSend is AceComm's per-chunk success flag. AceComm calls a send
-- callback with (callbackArg, bytesSentSoFar, totalBytes, didSend); the
-- callers below forward the 3rd and 4th.
function Master:OnSessionStartChunkSent(didSend, textlen)
  local progress = self.sessionStartProgress
  if not progress then return end

  progress.sentCount = (progress.sentCount or 0) + 1
  -- textlen is the TOTAL logical message length (fixed across every
  -- chunk's callback, not per-chunk).
  progress.totalChunks = progress.totalChunks or EstimateChunkCount(textlen)
  if didSend == false then
    progress.failed = true
  end

  self:UpdatePreloadProgress()

  if progress.sentCount >= progress.totalChunks then
    self.sessionStartProgress = nil
  end
end

-- Same non-blocking-enqueue problem as OnSessionStartChunkSent, but for a
-- targeted view-grant whisper instead of a RAID broadcast: AllowViewRequest
-- used to flip self.viewers[sender]/UpdateStatusText/the "is now authorized"
-- message immediately after WhisperProtocolImmediate's enqueue call
-- returned, not after the SESSION_SNAPSHOT actually finished sending --
-- live-log evidence (officers repeatedly toggling their remote view on/off
-- during a saturated session-start burst) traced to this exact gap. Keyed
-- per-sender (self.viewGrantProgress[sender]) since multiple officers can
-- be mid-grant concurrently, unlike the single session-wide SESSION_START.
function Master:OnViewSnapshotChunkSent(sender, didSend, textlen)
  local progress = self.viewGrantProgress and self.viewGrantProgress[sender]
  if not progress then return end

  progress.sentCount = (progress.sentCount or 0) + 1
  progress.totalChunks = progress.totalChunks or EstimateChunkCount(textlen)
  if didSend == false then
    progress.failed = true
  end

  if progress.sentCount >= progress.totalChunks then
    self.viewGrantProgress[sender] = nil
    self:FinishViewGrant(sender)
  end
end

-- The actual "this officer now has your session" bookkeeping/UI update --
-- split out of AllowViewRequest so it can fire either once the snapshot's
-- last chunk is confirmed sent (OnViewSnapshotChunkSent) or immediately as
-- a fallback if the send never started at all (encode failure).
function Master:FinishViewGrant(sender)
  self.viewers[sender] = true
  self:UpdateStatusText()
  AQLoot:Info(sender, "is now authorized to view your session.")
end

-- Invite newly joined raiders with a targeted whisper (never RAID autoOpen).
function Master:QueueLateJoinerInvites(targets)
  if not targets or #targets == 0 then return end
  self._lateJoinInvites = self._lateJoinInvites or {}
  for _, target in ipairs(targets) do
    if target.guid and target.name then
      self._lateJoinInvites[target.guid] = target
    end
  end
  if self.lateJoinHandle then return end
  self.lateJoinHandle = C_Timer.NewTimer(LATE_JOIN_INVITE_DELAY, function()
    self.lateJoinHandle = nil
    local pending = self._lateJoinInvites
    self._lateJoinInvites = {}
    if not pending then return end

    local list = {}
    for guid, target in pairs(pending) do
      local entry = self.presence and self.presence[guid]
      if entry and entry.state ~= AQLoot.Protocol.PRESENCE.READY then
        list[#list + 1] = {
          guid = guid,
          name = target.name or entry.name,
          entry = entry,
        }
      end
    end
    if #list == 0 then return end

    AQLoot:Debug("SnapshotSendTrace", "QueueLateJoinerInvites whispering SESSION_START to", #list, "target(s)")
    -- First contact: full lean start so they open immediately.
    self:WhisperSessionStartToTargets(list, {
      autoOpen = true,
      stagger = SYNC_REPLY_STAGGER,
    })
  end)
end

function Master:ScheduleCoverageLoop(delay)
  -- Intentionally disabled: forever SESSION_INVITE loops caused 100x RCLC wire.
  -- Holdouts are handled by mid-window resend + manual Retry Offline only.
  return
end

function Master:RunCoveragePass()
  -- No automatic probes. Kept for tests / manual hooks only.
  return
end

function Master:WhisperSessionInviteToTargets(targets, options)
  local session = self.ownSession
  if not session or not session.published or not targets or #targets == 0 then
    return 0
  end

  options = options or {}
  local payload = {
    revision = session.itemRevision or 0,
    autoOpen = options.autoOpen ~= false,
    itemCount = session:GetItemCount(),
  }

  local sent = 0
  for index, target in ipairs(targets) do
    local function send()
      local live = self.ownSession
      if not live or not live.published or live.sessionId ~= session.sessionId then return end
      local entry = target.guid and self.presence and self.presence[target.guid]
      -- Skip if they ACK'd between schedule and send.
      if entry and entry.state == AQLoot.Protocol.PRESENCE.READY then return end
      AQLoot:WhisperProtocolImmediate(
        AQLoot.Protocol.COMMAND.SESSION_INVITE,
        live.sessionId,
        live.itemRevision,
        nil,
        payload,
        target.name
      )
    end

    local delay = (index - 1) * (options.stagger or 0)
    if delay <= 0 then
      send()
    else
      C_Timer.After(delay, send)
    end
    sent = sent + 1
  end
  return sent
end

function Master:CountPresenceState(state)
  local count = 0
  for _, entry in pairs(self.presence or {}) do
    if entry.state == state then
      count = count + 1
    end
  end
  return count
end

function Master:CountOfflinePresence()
  return self:CountPresenceState(AQLoot.Protocol.PRESENCE.OFFLINE)
end

function Master:PlayerHasAnySessionBid(player)
  local session = self.ownSession
  if not session or not player then return false end
  for _, itemId in ipairs(session.itemOrder or {}) do
    local item = session.items[itemId]
    if item and session:GetBidForPlayer(item, player) ~= nil then
      return true
    end
  end
  return false
end

-- Targets for presence retries. READY (acked) clients are never included —
-- even when they have not selected a loot response yet.
function Master:CollectPresenceTargets(state, options)
  options = options or {}
  local targets = {}
  local localGuid = AQLoot.Identity:GetLocalGuid()
  for guid, entry in pairs(self.presence or {}) do
    if entry.state == state then
      local name = entry.name
      local skip = false
      if options.skipLocal ~= false and (guid == localGuid or AQLoot.Identity:IsSamePlayer(name, AQLoot.player)) then
        skip = true
      elseif options.skipIfHasBid and self:PlayerHasAnySessionBid(name) then
        skip = true
      end
      if not skip and name then
        targets[#targets + 1] = { guid = guid, name = name, entry = entry }
      end
    end
  end
  table.sort(targets, function(a, b) return (a.name or "") < (b.name or "") end)
  return targets
end

function Master:WhisperSessionStartToTargets(targets, options)
  local session = self.ownSession
  if not session or not session.published or not targets or #targets == 0 then
    return 0
  end

  options = options or {}
  local snapshot = self:ClonePublicSnapshot({
    autoOpen = options.autoOpen ~= false,
  })
  if not snapshot then return 0 end

  local sent = 0
  for index, target in ipairs(targets) do
    if options.resetToAwaiting and target.entry then
      target.entry.state = AQLoot.Protocol.PRESENCE.AWAITING
    end

    local function send()
      local live = self.ownSession
      if not live or not live.published or live.sessionId ~= session.sessionId then return end
      local entry = target.guid and self.presence and self.presence[target.guid]
      if entry and entry.state == AQLoot.Protocol.PRESENCE.READY and not options.resetToAwaiting then
        return
      end
      -- SESSION_START + autoOpen mimics a fresh announce for that player only.
      AQLoot:Debug("SnapshotSendTrace", "WhisperSessionStartToTargets whispering SESSION_START", target.name,
        "index="..tostring(index))
      AQLoot:WhisperProtocolImmediate(
        AQLoot.Protocol.COMMAND.SESSION_START,
        live.sessionId,
        live.itemRevision,
        nil,
        snapshot,
        target.name
      )
    end

    local delay = (index - 1) * (options.stagger or 0)
    if delay <= 0 then
      send()
    else
      C_Timer.After(delay, send)
    end
    sent = sent + 1
  end

  return sent
end

-- OnPresenceResend/OnPresenceTimeout/ComputeAckTimeoutSeconds/Schedule-
-- PresenceTimers are gone -- that whole mid-window-nudge-then-mark-OFFLINE
-- escalation was guessing "no response within N seconds" as a proxy for
-- offline, binding every published session to an arbitrary 15-25s timer
-- lifecycle to make that guess. Presence now defaults to READY the moment
-- someone is seen in the roster (SeedSessionPresence/ReconcilePresence-
-- Roster) -- assume present. The only real "offline" signal is a genuine
-- roster departure, which already just removes their presence entry
-- outright rather than guessing at a timed-out state (see the "Drop anyone
-- who is not in the current raid/party" block in ReconcilePresenceRoster).
-- Retry Offline/CountOfflinePresence below are left in place as a manual
-- fallback, but since nothing sets PRESENCE.OFFLINE anymore, they're
-- effectively dormant until a real offline signal replaces this comment.

function Master:UpdateRetryOfflineButton()
  local window = self.window
  if not window or not window.retryOfflineButton then return end

  local button = window.retryOfflineButton
  local session = self.ownSession
  local canRetry = session
    and session.published
    and self.session == session
    and not self:IsViewingRemote()

  local count = canRetry and self:CountOfflinePresence() or 0
  if count > 0 then
    button:SetText(string.format("Retry Offline (%d)", count))
  else
    button:SetText("Retry Offline")
  end

  if canRetry and count > 0 then
    button:Enable()
  else
    button:Disable()
  end
end

function Master:ResendSessionToOfflinePlayers()
  return
end

function Master:_LegacyResendSessionToOfflinePlayersDisabled()
  local session = self.ownSession
  if not session or not session.published then
    AQLoot:Info("No published session to resend.")
    return
  end
  if self.session ~= session or self:IsViewingRemote() then
    AQLoot:Info("Retry Offline only works on your own session.")
    return
  end

  local now = GetTime()
  if self.lastOfflineResendAt and (now - self.lastOfflineResendAt) < OFFLINE_RESEND_COOLDOWN then
    local wait = math.ceil(OFFLINE_RESEND_COOLDOWN - (now - self.lastOfflineResendAt))
    AQLoot:Info(string.format("Retry Offline cooling down (%ds).", wait))
    return
  end

  self:ReconcilePresenceRoster()
  local targets = self:CollectPresenceTargets(AQLoot.Protocol.PRESENCE.OFFLINE, {
    skipIfHasBid = true,
  })
  if #targets == 0 then
    AQLoot:Info("No offline players to retry.")
    self:UpdateRetryOfflineButton()
    return
  end

  self.lastOfflineResendAt = now
  -- Each of these is a full ~1.7KB+ SESSION_START whisper at ALERT priority
  -- (bypasses our app-level queue entirely -- see SendProtocolImmediate), so
  -- a big batch of stragglers landing at the flat 0.2s stagger can still
  -- burst enough near-simultaneous large sends to crowd out CTL bandwidth
  -- that everyone else's queued bid confirmations need. Widen the spacing
  -- once the batch is large instead of firing it all in under a second.
  local stagger = OFFLINE_RESEND_STAGGER
  if #targets > OFFLINE_RESEND_WIDE_STAGGER_THRESHOLD then
    stagger = OFFLINE_RESEND_WIDE_STAGGER
  end
  local sent = self:WhisperSessionStartToTargets(targets, {
    autoOpen = true,
    resetToAwaiting = true,
    stagger = stagger,
  })

  self:ReloadTable()
  self:UpdateRetryOfflineButton()
  AQLoot:Info(string.format(
    "Resent session to %d offline player%s (ACK'd clients untouched).",
    sent,
    sent == 1 and "" or "s"
  ))
end

function Master:GetPresenceForPlayer(player)
  if not player or not self.presence then return nil end
  local guid = AQLoot.Identity:GetGuid(player)
  if guid and self.presence[guid] then return self.presence[guid] end

  for _, entry in pairs(self.presence) do
    if AQLoot.Identity:IsSamePlayer(entry.name, player) then
      return entry
    end
  end
  return nil
end

function Master:EnsurePreloadBar(window)
  if not window then return end

  -- Prefer the AceGUI status strip (between Total Items and Close).
  local statusbg = window.statustext and window.statustext.GetParent and window.statustext:GetParent()
  if not statusbg then
    statusbg = window.content
  end

  -- Drop obsolete content-area banner from older builds.
  if window.preloadBanner and window.preloadBanner ~= statusbg and window.preloadBanner.Hide then
    window.preloadBanner:Hide()
    window.preloadBanner = nil
  end

  if window.footerProgressBar and window.footerProgressBar.GetObjectType then
    local existing = window.footerProgressBar
    if existing:GetParent() ~= statusbg then
      existing:SetParent(statusbg)
      existing:ClearAllPoints()
      existing:SetPoint("BOTTOMLEFT", statusbg, "BOTTOMLEFT", 6, 2)
      existing:SetPoint("BOTTOMRIGHT", statusbg, "BOTTOMRIGHT", -6, 2)
    end
    existing:SetHeight(8)
    if window.statustext then
      window.statustext:ClearAllPoints()
      window.statustext:SetPoint("TOPLEFT", statusbg, "TOPLEFT", 7, -2)
      window.statustext:SetPoint("TOPRIGHT", statusbg, "TOPRIGHT", -7, -2)
      window.statustext:SetHeight(12)
      if window.statustext.SetJustifyV then
        window.statustext:SetJustifyV("MIDDLE")
      end
    end
    return existing
  end

  -- Anonymous frame: named globals get stuck across AceGUI window reuse.
  local bar = CreateFrame("StatusBar", nil, statusbg)
  bar:SetHeight(8)
  bar:SetPoint("BOTTOMLEFT", statusbg, "BOTTOMLEFT", 6, 2)
  bar:SetPoint("BOTTOMRIGHT", statusbg, "BOTTOMRIGHT", -6, 2)
  bar:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
  bar:SetStatusBarColor(0.25, 0.85, 1, 1)
  bar:SetMinMaxValues(0, 1)
  bar:SetValue(0)
  bar:SetFrameLevel((statusbg:GetFrameLevel() or 1) + 5)

  local bg = bar:CreateTexture(nil, "BACKGROUND")
  bg:SetAllPoints()
  if bg.SetColorTexture then
    bg:SetColorTexture(0.05, 0.05, 0.08, 0.95)
  else
    bg:SetTexture(0.05, 0.05, 0.08, 0.95)
  end
  bar.bg = bg

  -- Text stays in the top band; bar owns the bottom — no shared vertical span.
  if window.statustext then
    window.statustext:ClearAllPoints()
    window.statustext:SetPoint("TOPLEFT", statusbg, "TOPLEFT", 7, -2)
    window.statustext:SetPoint("TOPRIGHT", statusbg, "TOPRIGHT", -7, -2)
    window.statustext:SetHeight(12)
    if window.statustext.SetJustifyV then
      window.statustext:SetJustifyV("MIDDLE")
    end
  end

  bar:Hide()
  window.footerProgressBar = bar
  window.preloadBar = bar
  return bar
end

-- done, total, label — preload warm or presence ACK coverage.
function Master:GetFooterProgress()
  -- SESSION_START publish is chunk-tracked (see PublishOwnedSessionStart /
  -- OnSessionStartChunkSent) and takes priority over the warm-progress bar
  -- below -- there's never a case where preload/warming and an active
  -- SESSION_START publish overlap (ResetPreloadState always runs as part
  -- of publish), so this can't fight the warming display for the same slot.
  local publishProgress = self.sessionStartProgress
  if publishProgress and publishProgress.totalChunks then
    local label
    if publishProgress.failed then
      label = string.format("Publishing session... %d/%d (send issue detected)",
        publishProgress.sentCount, publishProgress.totalChunks)
    else
      label = string.format("Publishing session... %d/%d",
        publishProgress.sentCount, publishProgress.totalChunks)
    end
    return publishProgress.sentCount, publishProgress.totalChunks, label
  end

  local done, total, inFlight = self:GetPreloadProgress()
  if done then
    if inFlight then
      return done, total, string.format("Warming raid %d/%d", done, total)
    end
    return done, total, string.format("Raid warm %d/%d — Open Session Client", done, total)
  end

  local session = self.session
  if not session or session:GetItemCount() == 0 then return nil end

  -- Remote sessions have no presence coverage to report anymore -- presence
  -- there is always purely roster-derived (READY the instant they're seen,
  -- see GetSortedCandidates), never a "still catching up" count worth a
  -- progress readout.
  if session ~= self.ownSession or not session.published then return nil end

  local presenceMap = self.presence
  if type(presenceMap) ~= "table" or not next(presenceMap) then return nil end

  local ready, count = 0, 0
  for _, entry in pairs(presenceMap) do
    count = count + 1
    if entry.state == AQLoot.Protocol.PRESENCE.READY then
      ready = ready + 1
    end
  end
  if count <= 0 then return nil end
  return ready, count, string.format("Ready %d/%d", ready, count)
end

function Master:GetPreloadProgress()
  local session = self.ownSession
  if not session or session.published or not self.preloadActive then return nil end
  if self:IsViewingRemote() then return nil end
  -- Exclude Add All's no-warm items from the tracked total -- they were
  -- never enqueued, so counting them here would make the readout claim
  -- "warm" for items that were never actually broadcast.
  local total = (session:GetItemCount() or 0) - self:CountNoWarmItems()
  if total <= 0 then return nil end

  local sent = self:CountPreloadSent()
  local pending = #(self.preloadQueue or {})
  if self.preloadResyncPending then
    pending = math.max(pending, 1)
  end
  local done = math.min(total, sent)
  if pending == 0 and not self.preloadResyncPending then
    done = total
  end
  return done, total, pending > 0 or self.preloadResyncPending
end

function Master:GetPreloadStatusLine()
  local done, total, label = self:GetFooterProgress()
  if not done then return nil end
  return string.format("%s  •  Total Items: %d", label or "", self.session and self.session:GetItemCount() or total)
end

function Master:ResetPreloadState()
  if self.preloadFlushHandle and self.preloadFlushHandle.Cancel then
    self.preloadFlushHandle:Cancel()
  end
  self.preloadFlushHandle = nil
  self.preloadActive = false
  self.preloadResyncPending = false
  wipe(self.preloadQueue)
  wipe(self.preloadSent)
  wipe(self.noWarmItemIds)
  self:UpdatePreloadProgress()
end

function Master:CountPreloadSent()
  local sent = 0
  for _ in pairs(self.preloadSent or {}) do
    sent = sent + 1
  end
  return sent
end

function Master:CountNoWarmItems()
  local count = 0
  for _ in pairs(self.noWarmItemIds or {}) do
    count = count + 1
  end
  return count
end

function Master:UpdatePreloadProgress()
  local window = self.window
  if not window then return end
  self:EnsurePreloadBar(window)

  -- Keep draft warm armed whenever the ML window refreshes with loot.
  if self.ownSession and not self.ownSession.published and not self:IsViewingRemote()
    and (self.ownSession:GetItemCount() or 0) > 0
  then
    self:EnsureDraftWarm()
  end

  local done, total, inFlight = self:GetPreloadProgress()
  local showPreload = done ~= nil

  if window.openClientButton and not self:IsViewingRemote() then
    if showPreload and inFlight then
      window.openClientButton:SetText(string.format("Open (%d/%d)", done, total))
    elseif showPreload then
      window.openClientButton:SetText("Send Loot for Bids *")
    else
      window.openClientButton:SetText("Open Session Client")
    end
  end

  local footerDone, footerTotal, footerLabel = self:GetFooterProgress()
  local bar = window.footerProgressBar or window.preloadBar
  if not bar then return end

  if not footerDone then
    bar:Hide()
    return
  end

  bar:SetMinMaxValues(0, math.max(1, footerTotal))
  bar:SetValue(footerDone)
  if footerDone >= footerTotal and footerTotal > 0 then
    bar:SetStatusBarColor(0.2, 0.9, 0.45, 1)
  else
    bar:SetStatusBarColor(0.25, 0.85, 1, 1)
  end
  bar:Show()

  if window:IsShown() and not self.pendingViewRequestSessionId then
    local line = self:GetPreloadStatusLine()
    if line then
      window:SetStatusText(line)
    elseif footerLabel then
      window:SetStatusText(string.format(
        "%s  •  Total Items: %d",
        footerLabel,
        self.session and self.session:GetItemCount() or 0
      ))
    end
  end
end

-- Establish a silent raid shell so paced ITEM_ADDED can land before Open Client.
function Master:EnsurePreloadStarted()
  local session = self.ownSession
  if not session or session.published or self.preloadActive then
    return self.preloadActive
  end

  -- Always warm the draft -- preload is never gated on peer compatibility.
  self.preloadActive = true
  wipe(self.preloadQueue)
  wipe(self.preloadSent)
  self.preloadResyncPending = false
  -- Clear any leftover announce roster from a prior session.
  self.presence = self.presence or {}
  wipe(self.presence)
  self._pendingNewRoster = self._pendingNewRoster or {}
  wipe(self._pendingNewRoster)
  self:CancelPresenceTimers()

  -- Solo, or lacking loot authority: keep the draft local only. Unlike the
  -- explicit Open Client action (PublishOwnedSessionStart), there's no
  -- reason to hard-block drafting here -- just suppress the raid-wide
  -- announce, same as solo play already does, so someone without loot
  -- authority can still prep a draft without it leaking to the raid.
  if not IsInGroup() or not AQLoot:CanPublishSession() then
    self:UpdatePreloadProgress()
    return true
  end

  AQLoot:BroadcastProtocolImmediate(
    AQLoot.Protocol.COMMAND.SESSION_PRELOAD_BEGIN,
    session.sessionId,
    0,
    nil,
    {
      preload = true,
      autoOpen = false,
      sessionId = session.sessionId,
      ownerGuid = session.ownerGuid,
      ownerName = session.ownerName,
      revision = 0,
      nextItemId = session.nextItemId,
      items = {},
    }
  )
  AQLoot:Info("Warming loot to the raid in the background. Clients stay closed until you press Open Session Client.")
  self:UpdatePreloadProgress()
  return true
end

-- Resume/start draft warm for an existing unpublished session (join group, Show, etc.).
function Master:EnsureDraftWarm()
  local session = self.ownSession
  if not session or session.published then return false end
  if self:IsViewingRemote() then return false end
  if (session:GetItemCount() or 0) <= 0 then return false end
  if self._ensuringDraftWarm then return self.preloadActive end
  -- Preload already running: ongoing adds already flow through
  -- Session:AddItem -> Master:OnAddItem -> EnqueuePreloadItem with each
  -- item's own genuine incrementing revision. Re-walking here on every
  -- single add (this fires from UpdatePreloadProgress after each one)
  -- re-enqueued every not-yet-sent item stamped with the CURRENT live
  -- session.revision, clobbering every previously-queued item's real
  -- revision down to one shared final value -- confirmed via live dlogs to
  -- silently drop nearly an entire preload burst for every viewer.
  if self.preloadActive then return true end

  -- Nothing eligible to warm (e.g. every item so far came in via Add All,
  -- see noWarmItemIds) -- don't even start the preload subsystem for an
  -- empty run, so preloadActive doesn't flip on for a session that will
  -- never actually broadcast anything through it.
  local hasEligibleItem = false
  for _, itemId in ipairs(session.itemOrder or {}) do
    if itemId and not self.preloadSent[itemId] and not self.noWarmItemIds[itemId] then
      hasEligibleItem = true
      break
    end
  end
  if not hasEligibleItem then return false end

  self._ensuringDraftWarm = true
  local ok = self:EnsurePreloadStarted()
  if ok then
    for index, itemId in ipairs(session.itemOrder or {}) do
      if itemId and not self.preloadSent[itemId] and not self.noWarmItemIds[itemId] then
        local item = session.items and session.items[itemId]
        if item then
          self:EnqueuePreloadItem(item, index, itemId, session.itemRevision)
        end
      end
    end
  end
  self._ensuringDraftWarm = nil
  return ok and true or false
end

function Master:EnqueuePreloadItem(item, index, itemId, revision)
  if not item or not itemId then return end
  if self.preloadSent[itemId] or self.noWarmItemIds[itemId] then return end
  -- Local-only draft while solo / before group channel exists.
  if not IsInGroup() then
    self.preloadSent[itemId] = true
    self:UpdatePreloadProgress()
    return
  end

  for _, entry in ipairs(self.preloadQueue) do
    if entry.itemId == itemId then
      entry.revision = revision or entry.revision
      entry.index = index or entry.index
      return
    end
  end

  self.preloadQueue[#self.preloadQueue + 1] = {
    itemId = itemId,
    revision = revision,
    index = index,
  }
  self:SchedulePreloadFlush()
  self:UpdatePreloadProgress()
end

function Master:DropPreloadItem(itemId)
  if not itemId then return end
  local kept = {}
  for _, entry in ipairs(self.preloadQueue) do
    if entry.itemId ~= itemId then
      kept[#kept + 1] = entry
    end
  end
  self.preloadQueue = kept
  self.preloadSent[itemId] = nil
end

function Master:SchedulePreloadFlush()
  if self.preloadFlushHandle then return end
  self.preloadFlushHandle = C_Timer.NewTimer(PRELOAD_FLUSH_INTERVAL, function()
    self.preloadFlushHandle = nil
    self:FlushPreloadStep()
  end)
end

-- Shared shape for one ITEM_ADDED_BATCH list entry -- used by both
-- FlushPreloadStep and FlushItemAddedBatch below.
local function ItemAddedEntryPayload(itemId, index, revision, item)
  return { itemId = itemId, index = index, revision = revision, item = AQLoot.Protocol:EncodeItem(item) }
end

function Master:FlushPreloadStep()
  local session = self.ownSession
  if not session or session.published or not self.preloadActive then
    self:UpdatePreloadProgress()
    return
  end

  if self.preloadResyncPending then
    self.preloadResyncPending = false
    wipe(self.preloadQueue)
    local snapshot = session:BuildPublicSnapshot()
    snapshot.preload = true
    snapshot.autoOpen = false
    AQLoot:Debug("SnapshotSendTrace", "FlushPreloadStep broadcasting preload-resync SESSION_SNAPSHOT")
    AQLoot:BroadcastProtocol(
      AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT,
      session.sessionId,
      session.itemRevision,
      nil,
      snapshot
    )
    wipe(self.preloadSent)
    for _, itemId in ipairs(session.itemOrder or {}) do
      self.preloadSent[itemId] = true
    end
    self:UpdatePreloadProgress()
    return
  end

  -- Drain the entire queue in one shot instead of popping one entry --
  -- mirrors FlushItemAddedBatch's already-proven shape for the published
  -- path, and sends Immediate (bypassing the shared queue) instead of
  -- BroadcastProtocol so a preload burst no longer competes with unrelated
  -- NORMAL-priority traffic on top of its own pacing.
  local drained = self.preloadQueue
  self.preloadQueue = {}
  if #drained == 0 then
    self:UpdatePreloadProgress()
    return
  end

  if #drained == 1 then
    local entry = drained[1]
    local item = session.items[entry.itemId]
    if item then
      local index = entry.index or session:GetIndexOfItemId(entry.itemId)
      AQLoot:BroadcastProtocolImmediate(
        AQLoot.Protocol.COMMAND.ITEM_ADDED,
        session.sessionId,
        entry.revision or session.itemRevision,
        entry.itemId,
        { item = AQLoot.Protocol:EncodeItem(item), index = index }
      )
      self.preloadSent[entry.itemId] = true
    end
  else
    local items = {}
    for _, entry in ipairs(drained) do
      local item = session.items[entry.itemId]
      if item then
        local index = entry.index or session:GetIndexOfItemId(entry.itemId)
        items[#items + 1] = ItemAddedEntryPayload(entry.itemId, index, entry.revision, item)
        self.preloadSent[entry.itemId] = true
      end
    end
    if #items > 0 then
      AQLoot:BroadcastProtocolImmediate(
        AQLoot.Protocol.COMMAND.ITEM_ADDED_BATCH,
        session.sessionId,
        session.itemRevision,
        nil,
        { items = items }
      )
    end
  end

  self:UpdatePreloadProgress()
  if #self.preloadQueue > 0 or self.preloadResyncPending then
    self:SchedulePreloadFlush()
  end
end

function Master:SchedulePreloadResync()
  if not self.preloadActive or not self.ownSession or self.ownSession.published then return end
  self.preloadResyncPending = true
  wipe(self.preloadQueue)
  self:SchedulePreloadFlush()
  self:UpdatePreloadProgress()
end

function Master:FlushPreloadNow()
  local session = self.ownSession
  if not session or not self.preloadActive then return end

  if self.preloadFlushHandle and self.preloadFlushHandle.Cancel then
    self.preloadFlushHandle:Cancel()
  end
  self.preloadFlushHandle = nil

  -- One coalesced public snapshot catches any in-flight gaps before announce.
  local snapshot = session:BuildPublicSnapshot()
  snapshot.preload = true
  snapshot.autoOpen = false
  AQLoot:Debug("SnapshotSendTrace", "FlushPreloadNow broadcasting immediate preload catch-up SESSION_SNAPSHOT")
  AQLoot:BroadcastProtocolImmediate(
    AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT,
    session.sessionId,
    session.itemRevision,
    nil,
    snapshot
  )
  wipe(self.preloadQueue)
  self.preloadResyncPending = false
  wipe(self.preloadSent)
  for _, itemId in ipairs(session.itemOrder or {}) do
    self.preloadSent[itemId] = true
  end
  self:UpdatePreloadProgress()
end

function Master:PublishOwnedSessionStart()
  AQLoot.Diagnostics:Mark("PERF", "PublishOwnedSessionStart entry", "preloadActive="..tostring(self.preloadActive))
  local session = self.ownSession
  if not session or session.published then return end

  if not AQLoot:CanPublishSession() then
    AQLoot:Info("Only the raid leader, an assistant, or the assigned Master Looter can start a loot session. (Options > Loot Master to change this.)")
    return
  end

  -- No incompatible-client check here: protocol/bid-schema compatibility is
  -- now enforced out-of-band (a hard minimum addon version required raid-wide),
  -- not runtime-negotiated -- see Capabilities:Evaluate's STATUS classification,
  -- still used for the informational Raid Versions display, just no longer a
  -- session-start gate.

  -- FlushPreloadNow used to run here to catch any warm ITEM_ADDED broadcasts
  -- a client might have missed -- but the SESSION_START snapshot built just
  -- below is already a full, independently-built, authoritative snapshot of
  -- the live session (not a delta), so it already covers every item
  -- regardless of what warming did or didn't deliver. Sending both back to
  -- back meant two ~1450-byte full snapshots racing for the same throttled
  -- bandwidth in the exact moment latency matters most -- traced live via
  -- PERF marks to a 6s gap between them on the wire. ResetPreloadState()
  -- below still does all of FlushPreloadNow's cleanup (cancel pending flush
  -- timer, wipe preloadQueue/preloadSent), so nothing is left dangling.
  session.published = true
  self.autoResendedOffline = nil
  self:InvalidatePublicSnapshotCache()
  self:SeedSessionPresence()
  -- One-shot: ask who qualifies as an enchanter. Only a qualifying client
  -- ever replies (a HELLO whisper) -- see the ENCHANTER_REQUEST handler.
  AQLoot:BroadcastProtocol(AQLoot.Protocol.COMMAND.ENCHANTER_REQUEST, nil, 0, nil, nil)
  -- Fresh probe per session -- a previously-confirmed relay from an earlier
  -- session isn't assumed still valid (raid composition/officers can change
  -- between sessions). See Master:NeedsVoteRelay/FindVoteRelayOfficer.
  self.voteRelayOfficer = nil
  local needsRelay = self:NeedsVoteRelay()
  -- Immediate lean RAID start: no gear links (officer-only). needsRelay
  -- rides this SAME broadcast (via ClonePublicSnapshot's per-call options,
  -- which shallow-copies so it never leaks into the cached base snapshot
  -- other call sites -- resends, sync replies -- also read) instead of a
  -- separate RELAY_VOLUNTEER_REQUEST message -- one fewer broadcast for the
  -- exact same one-shot, session-open-scoped ask. See the standalone
  -- SESSION_START handler below for the qualifying-officer reply.
  local snapshot = self:ClonePublicSnapshot({ autoOpen = true, needsRelay = needsRelay })
  -- Temporary sizing trace -- real breakdown via the actual Protocol:Encode
  -- pipeline (same LibSerialize/LibDeflate this message really goes
  -- through), not a guess. Remove once the SESSION_START byte-size
  -- question is settled.
  do
    local linkChars = 0
    for _, it in ipairs(snapshot.items or {}) do
      linkChars = linkChars + (it.link and #it.link or 0)
    end
    local itemsOnly = AQLoot.Protocol:Encode({
      protocol = AQLoot.Protocol.VERSION,
      command = AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT,
      sessionId = session.sessionId, revision = session.itemRevision,
      payload = { items = snapshot.items },
    })
    local policyOnly = snapshot.policy and AQLoot.Protocol:Encode({
      protocol = AQLoot.Protocol.VERSION,
      command = AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT,
      sessionId = session.sessionId, revision = session.itemRevision,
      payload = { policy = snapshot.policy },
    })
    local fullEncoded = AQLoot.Protocol:Encode({
      protocol = AQLoot.Protocol.VERSION,
      command = AQLoot.Protocol.COMMAND.SESSION_START,
      sessionId = session.sessionId, revision = session.itemRevision,
      payload = snapshot,
    })
    AQLoot:Debug("SessionStartSizeTrace",
      "itemCount="..#snapshot.items,
      "sumLinkChars="..linkChars,
      "itemsOnlyBytes="..(itemsOnly and #itemsOnly or -1),
      "policyBytes="..(policyOnly and #policyOnly or 0),
      "fullEncodedBytes="..(fullEncoded and #fullEncoded or -1))
  end
  AQLoot.Diagnostics:Mark("PERF", "about to BroadcastProtocolImmediate SESSION_START")
  -- Chunk-tracked instead of a flat "started" flag -- see
  -- OnSessionStartChunkSent for why presence timers now start from here
  -- (per chunk actually sent) rather than immediately after this enqueue
  -- call returns. Reset before sending so GetFooterProgress shows nothing
  -- stale from a prior publish.
  self.sessionStartProgress = { sentCount = 0, totalChunks = nil, failed = false }
  local sendStarted = AQLoot:BroadcastProtocolImmediate(
    AQLoot.Protocol.COMMAND.SESSION_START,
    session.sessionId,
    session.itemRevision,
    nil,
    snapshot,
    function(_, _, textlen, didSend) self:OnSessionStartChunkSent(didSend, textlen) end
  )
  AQLoot.Diagnostics:Mark("PERF", "BroadcastProtocolImmediate SESSION_START returned")
  if not sendStarted then
    -- Encoding failed outright (should never happen in practice).
    self.sessionStartProgress = nil
  end
  self:PersistRecoverySoon()
  self:ResetPreloadState()
  -- AceComm does not echo to self; report local ML comparison gear immediately.
  if AQLoot.client and AQLoot.client.ScheduleLootAck then
    AQLoot.client:ScheduleLootAck(session)
  end

  -- Autobid can fire while the session is still background-warming (its
  -- own ADD_ITEM-triggered timer doesn't know or care whether the ML has
  -- pressed "Open Session Client" yet) -- ApplyBidRequest silently rejects
  -- any bid attempted before session.published flips true just above, with
  -- no retry of its own. Re-run the same BIS check now that publishing is
  -- actually done, so an item whose autobid got dropped in that window gets
  -- one more chance. ClearPendingBid on the rejected attempt (BidOnItem)
  -- means this won't double-bid anything that already went through --
  -- AutobidBisItems' own existing/pending guard already skips those.
  if AQLoot.client and AQLoot.client.ScheduleAutobid then
    AQLoot.client:ScheduleAutobid(session)
  end

  -- Deliberately NO proactive per-officer grant here. Every trusted
  -- officer is an ordinary raid member -- they get items/bids from this
  -- SESSION_START broadcast exactly like anyone else. Votes live-push
  -- straight to Master:GetTrustedOfficerGuids() the moment they happen
  -- (Master:FlushVoteBatch), independent of any grant. Bid-relevant gear
  -- needs no separate channel at all: it rides the ordinary BID_REQUEST(_BATCH)
  -- broadcast every raid member already gets (Client:ApplyBidRequestEntry
  -- applies payload.gear1/gear2 straight into session.bidderGear), same as
  -- everyone else -- there's no separate officer copy anymore since bids
  -- carry no confidentiality requirement. A dedicated proactive fetch here
  -- would only ever re-send data that path already delivers -- pure
  -- duplication. The only real gap is a LATE join/reload that missed live
  -- vote updates already sent before they arrived -- see the lean-delta
  -- catch-up in
  -- Master:OnProtocolSessionAck.
  self:ReloadTable()
end

-- One RAID snapshot serves every late joiner; avoid N fat per-player whispers.
-- Coalesce stampedes in ~50ms so the first reply is nearly immediate.
function Master:SchedulePublicSnapshot(autoOpen)
  self.publicSnapshotPending = true
  -- OR across whatever calls coalesce into this one flush -- a fanout
  -- downgrade (see OnProtocolSyncRequest) can fold several individually-
  -- targeted requests (some wanting autoOpen, some not) into one shared
  -- broadcast; the flush must still honor autoOpen if ANY of them did.
  if autoOpen then
    self.publicSnapshotAutoOpen = true
  end
  if self.publicSnapshotHandle then return end
  self.publicSnapshotHandle = C_Timer.NewTimer(0.05, function()
    self.publicSnapshotHandle = nil
    if not self.publicSnapshotPending then return end
    self.publicSnapshotPending = false
    local wantAutoOpen = self.publicSnapshotAutoOpen
    self.publicSnapshotAutoOpen = nil
    self:PublishPublicSnapshot({ autoOpen = wantAutoOpen })
  end)
end

-- Debounced preload catch-up for late joiners during draft warm (no HELLO).
function Master:ScheduleDraftCatchup()
  if not self.preloadActive or not self.ownSession or self.ownSession.published then return end
  if not IsInGroup() then return end
  self.draftCatchupPending = true
  if self.draftCatchupHandle then return end
  self.draftCatchupHandle = C_Timer.NewTimer(0.2, function()
    self.draftCatchupHandle = nil
    if not self.draftCatchupPending then return end
    self.draftCatchupPending = false
    if not self.preloadActive or not self.ownSession or self.ownSession.published then return end
    if self.ownSession:GetItemCount() == 0 then return end
    local snapshot = self.ownSession:BuildPublicSnapshot()
    snapshot.preload = true
    snapshot.autoOpen = false
    AQLoot:Debug("SnapshotSendTrace", "ScheduleDraftCatchup broadcasting draft-warm SESSION_SNAPSHOT")
    AQLoot:BroadcastProtocol(
      AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT,
      self.ownSession.sessionId,
      self.ownSession.itemRevision,
      nil,
      snapshot
    )
  end)
end

function Master:PublishPublicSnapshot(options)
  local session = self.ownSession
  if not session or not session.published or session:GetItemCount() == 0 then return end

  options = options or {}
  local snapshot = self:ClonePublicSnapshot({
    autoOpen = options.autoOpen and true or false,
  })
  if not snapshot then return end

  -- Drop any queued per-target snapshots for this session; RAID immediate replaces them.
  AQLoot.messageQueue:PurgeCommand(session.sessionId, AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT)
  AQLoot:BroadcastProtocolImmediate(
    AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT,
    session.sessionId,
    session.itemRevision,
    nil,
    snapshot
  )
end

function Master:PublishOwnedSessionEnd(reason)
  local session = self.ownSession
  if not session then return nil end

  local sessionId = session.sessionId
  local previous = session

  -- Remembered so a straggler whose SESSION_END whisper/broadcast got lost
  -- (a comms gap, a dropped packet) can still be recognized as "this used to
  -- be my session" later and redirected to whatever replaced it, instead of
  -- OnProtocolSyncRequest/OnProtocolViewRequest silently ignoring them
  -- forever -- see the sessionId-mismatch handling in both.
  self.priorOwnSessionIds = self.priorOwnSessionIds or {}
  self.priorOwnSessionIds[sessionId] = true

  if not session.published then
    -- Drop any silent preload shell on the raid, then replace the local draft.
    if self.preloadActive then
      AQLoot.messageQueue:PurgeSession(sessionId)
      self:CancelVoteBatch(sessionId)
      self:CancelItemAddedBatch(sessionId)
      -- Flush (not just cancel): any award still sitting in the debounce
      -- buffer is a real, already-applied assignment that must still reach
      -- the raid even though the session is ending right after it -- a bare
      -- cancel here would silently drop the last award if it landed within
      -- the flush window.
      self:FlushAssignBatch(sessionId)
      self:CancelAssignBatch(sessionId)
      AQLoot:BroadcastProtocolImmediate(
        AQLoot.Protocol.COMMAND.SESSION_END,
        sessionId,
        session.itemRevision or 0,
        nil,
        { reason = reason or "cleared_preload" }
      )
    end
    self:ResetPreloadState()
    -- Unpublished clear: replace the local session. Do not return sessionId for
    -- client SESSION_END — that path used to mark the still-referenced ownSession
    -- read-only and break Add/Clear.
    AQLoot.SessionRegistry:EndSession(sessionId, session.itemRevision or 0, reason or "cleared_local",
      session.bidRevision or 0)
    AQLoot.Recovery:Clear()
    self.viewers = {}
    self.presence = {}
    self:CancelPresenceTimers()
    self.ownSession = self:CreateSession()
    if self.session == previous or not self.session then
      self.session = self.ownSession
    end
    self.pendingViewRequestSessionId = nil
    return nil
  end

  -- Drop obsolete deltas first, then emit a lifecycle end that cannot be purged.
  AQLoot.messageQueue:PurgeSession(sessionId)
  self:CancelVoteBatch(sessionId)
  self:CancelItemAddedBatch(sessionId)
  -- Flush (not cancel): see the comment on the equivalent call above --
  -- a still-buffered award must still reach the raid before session end.
  self:FlushAssignBatch(sessionId)
  self:CancelAssignBatch(sessionId)
  local revision = session:BumpItemRevision()
  AQLoot:BroadcastProtocolImmediate(
    AQLoot.Protocol.COMMAND.SESSION_END,
    sessionId,
    revision,
    nil,
    { reason = reason or "cleared" }
  )
  AQLoot.SessionRegistry:EndSession(sessionId, revision, reason or "cleared",
    session.bidRevision or 0)
  AQLoot.Recovery:Clear()
  self.viewers = {}
  self.presence = {}
  self:CancelPresenceTimers()
  self:ResetPreloadState()

  -- Recreate a fresh owned session generation for subsequent loot.
  self.ownSession = self:CreateSession()
  if self.session == previous then
    self.session = self.ownSession
  end
  self.pendingViewRequestSessionId = nil

  return sessionId
end

-- OnProtocolSessionAck is gone -- see Client.lua's "Protocol v2 events"
-- comment for where each of its former responsibilities now lives
-- (presence is computed lazily, late-officer view-grant runs off ongoing
-- roster reconciliation, enchanter capability via ENCHANTER_REQUEST).

-- RCLC lootAck: equipped comparison gear arrives before any bid response.
-- LOOT_ACK is a RAID broadcast now (Client:SendLootAck), so this applies to
-- whatever session the envelope names -- own, currently viewed, or just
-- passively tracked -- not only self.ownSession. Self-reported, low-stakes
-- comparison data (never touches bids/gear-that-matters/award authority),
-- same trust reasoning as the vote-relay work: no forgery risk worth
-- gating beyond "is this session actually published."
function Master:ApplyLootAck(sender, session, payload)
  session = session or self.ownSession
  if not session or not payload then return false end

  local guid = payload.guid or AQLoot.Identity:GetGuid(sender)
  local player = (payload.name and tostring(payload.name)) or sender
  -- Store under the same key the candidate row uses (presence.name).
  if guid and self.presence and self.presence[guid] and self.presence[guid].name then
    player = self.presence[guid].name
  else
    player = AQLoot.Identity:GetFullName(player) or player
  end

  local changed = session:ApplyLootAckGear(player, payload.entries, payload.classId)
  if changed then
    if guid and self.presence and self.presence[guid] and payload.classId then
      self.presence[guid].classId = payload.classId
    end
    if self.session == session and self.window and self.window:IsShown() then
      self:ScheduleReloadTable()
    end
  end
  return changed
end

function Master:OnProtocolLootAck(sender, envelope)
  if not envelope or not envelope.sessionId then return end
  -- client.sessionsById already covers own AND remote-tracked sessions
  -- (Client:BindOwnedSession indexes the owned session into the same map)
  -- -- one lookup handles every case.
  local session = AQLoot.client and AQLoot.client:GetSessionById(envelope.sessionId)
  if not session or not session.published then return end
  self:ApplyLootAck(sender, session, envelope.payload)
end

-- Trust check for the view-request flow. Deliberately does NOT accept a
-- self-reported "I have officer chat" claim as a substitute for the
-- guild-rank-flag check: that self-report is a local client preference
-- anyone can flip on their own, so trusting it here would let any raid
-- member grant themselves auto-approved remote view access to another
-- master's private session (gear, votes, bids) with no verification and no
-- confirmation popup. Yes, GuildControlGetRankFlags (what IsGuildOfficer
-- reads) is a known-fragile proxy -- confirmed live to read false for whole
-- officer ranks except the top one or two -- but a false negative there
-- just means a real officer has to be manually approved via the
-- confirmation popup, not that anyone can bypass the check outright.
function Master:IsTrustedOfficer(playerName)
  return AQLoot:IsGuildOfficer(playerName) and true or false
end

function Master:RequestToViewRemoteSession(session)
  if not session or session:IsLocallyOwned() then return end

  if not self:IsTrustedOfficer(AQLoot.player) then
    AQLoot:Info("Only guild officers can view another loot master's session.")
    return
  end

  if self.pendingViewRequestSessionId then
    AQLoot:Debug("Attempted to view", session.sessionId, "while already requesting", self.pendingViewRequestSessionId)
    return
  end

  local target = session.ownerName or session.owner
  if not target then return end

  -- Fast path: trust is already established (IsTrustedOfficer above, the
  -- only gate that ever mattered -- see Master:OnProtocolViewRequest, which
  -- re-checks this same thing fresh, locally, on the owner's side too). If
  -- items/bids already reached us via the ordinary SESSION_START broadcast
  -- every raid member gets, there's nothing left to ask permission for, so
  -- entering view mode is a pure local UI action -- no waiting, no
  -- pendingViewRequestSessionId, no timeout. We still send VIEW_REQUEST
  -- below as a one-way "I am viewing your session" notice so the owner's
  -- viewers-list/status-text stays accurate, but this is NOT a
  -- request-and-reply exchange: see Master:AllowViewRequest's knownItem-
  -- Revision branch, which receives this same message and deliberately
  -- does NOT reply to it (no SESSION_SNAPSHOT) -- replying would cost the
  -- owner real outbound bytes for data we've already established we don't
  -- need. The synchronous request/reply machinery below only ever runs for
  -- the genuine zero-awareness case.
  local instantEntry = session:GetItemCount() > 0
  -- Temporary trace -- confirms directly which path actually fired.
  AQLoot:Debug("RequestViewTrace", "instantEntry="..tostring(instantEntry),
    "sessionItemRevision="..tostring(session.itemRevision),
    "sessionBidRevision="..tostring(session.bidRevision))
  if instantEntry then
    self:EnterRemoteView(session)
  else
    self.pendingViewRequestSessionId = session.sessionId
  end

  -- knownItemRevision/knownBidRevision: this `session` object IS the
  -- client's own already-tracked mirror (whatever it last learned from
  -- ordinary RAID broadcasts) -- lets the owner's AllowViewRequest skip
  -- replying entirely when we're already caught up on both axes, rather
  -- than always re-sending everything we likely already have. See
  -- Master:AllowViewRequest.
  AQLoot:WhisperProtocol(
    AQLoot.Protocol.COMMAND.VIEW_REQUEST,
    session.sessionId,
    0,
    nil,
    { want = true, knownItemRevision = session.itemRevision, knownBidRevision = session.bidRevision },
    target
  )

  if instantEntry then
    return
  end

  -- Grant is normally silent-and-fast, but nothing previously bounded how
  -- long a request could sit pending -- a delayed/lost SESSION_SNAPSHOT
  -- (e.g. during a saturated session-start burst) left
  -- pendingViewRequestSessionId set forever, silently blocking any retry
  -- (see the guard above) with zero feedback. Check-before-act rather than
  -- an explicitly-cancelled handle: every place that clears
  -- pendingViewRequestSessionId on success/stop already just sets it to nil,
  -- so if this fires after that's already happened it's a harmless no-op.
  local watchedSessionId = session.sessionId
  C_Timer.NewTimer(VIEW_REQUEST_TIMEOUT, function()
    if self.pendingViewRequestSessionId == watchedSessionId then
      self.pendingViewRequestSessionId = nil
      AQLoot:Info("Still waiting on a response to view that session -- request timed out, you can try again.")
      self:OnSessionChanged(self.session)
    end
  end)

  self:OnSessionChanged(self.session)
end

-- Officer counterpart to Client:MaybeAutoOpenSession (Core/Client.lua) --
-- called from Client:OnProtocolSessionStart the moment a brand-new remote
-- session is created, so a trusted officer doesn't have to manually open
-- RQLM and pick the session from the dropdown (Master:SelectSessionById)
-- every single time another loot master starts one. Opt-in via
-- AutoOpenOfficerView (Options.lua), on by default.
--
-- Deliberately does NOT check the session owner's own AutoAllowOfficers
-- pref before firing RequestToViewRemoteSession -- if the owner hasn't
-- opted into auto-allow, this can still surface a manual view-request
-- approval prompt on THEIR screen, triggered by the officer's pref alone
-- rather than a deliberate click. That tradeoff was chosen deliberately
-- (see conversation) over silently no-op'ing for un-auto-allowed owners.
function Master:MaybeAutoViewSession(session)
  if not session or session:IsLocallyOwned() then return end
  if not AQLoot:GetPref("AutoOpenOfficerView", true) then return end
  if not self:IsTrustedOfficer(AQLoot.player) then return end
  -- Already viewing/requesting something (this session or another) --
  -- don't yank the officer's screen away from whatever they're doing.
  if self.pendingViewRequestSessionId or self:IsViewingRemote() then return end

  self:RequestToViewRemoteSession(session)
  self:Show()
end

function Master:StopViewingRemoteSession()
  local viewedSession = self.session ~= self.ownSession and self.session or nil
  local pendingId = self.pendingViewRequestSessionId

  local function sendLeave(sessionId, target)
    if not sessionId or not target then return end
    AQLoot:WhisperProtocol(
      AQLoot.Protocol.COMMAND.VIEW_REQUEST,
      sessionId,
      0,
      nil,
      { want = false },
      target
    )
  end

  if pendingId then
    local pending = AQLoot.client:GetSessionById(pendingId)
    sendLeave(pendingId, pending and (pending.ownerName or pending.owner))
    self.pendingViewRequestSessionId = nil
  end

  if viewedSession then
    sendLeave(viewedSession.sessionId, viewedSession.ownerName or viewedSession.owner)
  end

  self.session = self.ownSession
  self:OnSessionChanged(self.session)
end

function Master:DisconnectViewers()
  if not self.ownSession then return end
  self.viewers = {}
  self:UpdateStatusText()
end

function Master:ConfirmViewRequest(sender, knownItemRevision, knownBidRevision)
  if AQLoot:GetPref("AutoAllowOfficers", true) and self:IsTrustedOfficer(sender) then
    self:AllowViewRequest(sender, knownItemRevision, knownBidRevision)
    return
  end

  AQLoot.GUI:ShowViewConfirmation(sender, function()
    self:AllowViewRequest(sender, knownItemRevision, knownBidRevision)
  end, function()
    self:DeclineViewRequest(sender)
  end)
end

-- knownBidRevision is accepted for signature symmetry with the two-axis
-- model (Master:OnProtocolSyncRequest is the path that actually scopes a
-- reply per-axis) but not separately gated on here -- this function's job
-- is coarser: "does this officer need a full bootstrap or not," and
-- knownItemRevision alone already answers that (items always precede bids
-- in any real session, so item awareness implies the requester has been
-- receiving ordinary session traffic already).
function Master:AllowViewRequest(sender, knownItemRevision, knownBidRevision)
  -- No officer re-check here: the two callers already established trust --
  -- ConfirmViewRequest's auto-allow branch already validated IsTrustedOfficer,
  -- and the manual popup's Accept click is the host's own explicit decision,
  -- which shouldn't be silently second-guessed by the same fragile guild-flag
  -- read that made the popup necessary in the first place.
  local session = self.ownSession
  if not session or not session.published then
    self:DeclineViewRequest(sender)
    return
  end

  if not AQLoot.Identity:GetGuid(sender) then
    self:DeclineViewRequest(sender)
    return
  end

  -- Gate on session awareness: knownItemRevision > 0 means the sender
  -- already has this session (items/bids via ordinary broadcast). A
  -- SESSION_SNAPSHOT reply is reserved ONLY for a sender with zero session
  -- awareness at all -- everyone else gets nothing, no matter if this is
  -- their first grant or not.
  if knownItemRevision ~= nil and knownItemRevision > 0 then
    self:FinishViewGrant(sender)
    return
  end

  -- We only ever reach this point when knownItemRevision is nil/0 --
  -- genuinely zero session awareness (fresh join, reload, was offline the
  -- whole time). Anyone with ANY prior awareness already returned above via
  -- FinishViewGrant, no reply at all. So this is always the full snapshot
  -- -- there's no lean-delta case left to reach here.
  local snapshotPayload = session:BuildSnapshot()

  -- Sent via WhisperProtocolImmediate (not the regular queued
  -- WhisperProtocol) so this interactive grant doesn't sit queued behind
  -- other traffic -- the explicit ALERT here is now redundant with
  -- SESSION_SNAPSHOT's own registered priority (also ALERT, see
  -- Protocol.lua), kept for clarity at the call site.
  --
  -- Chunk-tracked (OnViewSnapshotChunkSent/FinishViewGrant) instead of
  -- flipping self.viewers/UI state immediately after this enqueue call
  -- returns -- WhisperProtocolImmediate only hands off to CTL, it doesn't
  -- mean the snapshot has actually left the wire, and under a saturated
  -- session-start burst it can sit queued for many seconds. Same fix shape
  -- as Master:OnSessionStartChunkSent, just per-sender instead of session-wide.
  AQLoot:Debug("SnapshotSendTrace", "AllowViewRequest whispering full SESSION_SNAPSHOT to zero-awareness viewer", sender)
  -- Temporary sizing trace. removedItemIds is a hash map (itemId -> true),
  -- not an array -- # silently returns 0 on it regardless of how many keys
  -- it has, which is exactly how it went unnoticed as a size contributor
  -- before; counted properly here via an explicit loop.
  local removedCount = 0
  if snapshotPayload.removedItemIds then
    for _ in pairs(snapshotPayload.removedItemIds) do removedCount = removedCount + 1 end
  end
  AQLoot:Debug("SnapshotSizeTrace",
    "items="..#snapshotPayload.items,
    "bids="..#snapshotPayload.bids,
    "removedItemIds="..removedCount)
  self.viewGrantProgress = self.viewGrantProgress or {}
  self.viewGrantProgress[sender] = { sentCount = 0, totalChunks = nil, failed = false }
  local sendStarted = AQLoot:WhisperProtocolImmediate(
    AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT,
    session.sessionId,
    session.itemRevision,
    nil,
    snapshotPayload,
    sender,
    AQLoot.Protocol.PRIORITY.ALERT,
    function(_, _, textlen, didSend) self:OnViewSnapshotChunkSent(sender, didSend, textlen) end
  )

  if not sendStarted then
    -- Encoding failed outright (should never happen in practice) -- the
    -- chunk callback will never fire, so fall back to granting immediately
    -- rather than leaving self.viewers/UI state stuck forever. Mirrors
    -- PublishOwnedSessionStart's own encode-failure fallback.
    self.viewGrantProgress[sender] = nil
    self:FinishViewGrant(sender)
  end
end

-- No reply sent -- there's no "you're declined" message anymore (trust is
-- never cached/revocable state, so there's nothing left to correct on the
-- requester's end). Their own request simply times out
-- (RequestToViewRemoteSession's VIEW_REQUEST_TIMEOUT) and they can retry;
-- consistent with everything else silent/fire-and-forget in this file.
function Master:DeclineViewRequest(sender)
  AQLoot.GUI:HideViewConfirmation(sender)
  self.viewers[sender] = nil
  self:UpdateStatusText()
end

function Master:AssignItem(item, player, isByRandom, reason)
  if self.session ~= self.ownSession then
    AQLoot:Info("Items can only be assigned by", self.session.owner)
    return
  end
  self.ownSession:AssignItem(item, player, isByRandom, reason)
end

function Master:ReopenItem(item)
  if self.session ~= self.ownSession then
    AQLoot:Info("Items can only be reopened by", self.session.owner)
    return
  end
  local prevWinner = item and item.GetWinner and item:GetWinner() or nil
  self.ownSession:ReopenItem(item)
  if AQLoot.rollPanel and AQLoot.rollPanel.OnItemReopened then
    AQLoot.rollPanel:OnItemReopened(item, prevWinner)
  end
end

-- Officer voting -- purely advisory (see the "Votes" column/tooltip in
-- ReloadCandidateRows). Only reachable when viewing a REMOTE session (a
-- local player never votes on their own owned session -- they just Award).
-- Clicking the candidate you already voted for retracts it; clicking a
-- different candidate moves your one vote to them (Session:SetVote).
function Master:CastVote(item, candidatePlayer)
  local session = self.session
  if not session or session == self.ownSession then return end
  if not item or not item.itemId then return end

  local target = session.ownerName or session.owner
  if not target then return end

  -- Retraction (re-clicking the candidate you already voted for) isn't a
  -- new vote -- only advance on an actual pick/move, same as Award only
  -- advances on assigning a real winner, not on Reopen.
  local priorChoice = session:GetVoterChoice(item, AQLoot.Identity:GetLocalGuid())
  local isNewVote = candidatePlayer and candidatePlayer ~= priorChoice

  AQLoot:WhisperProtocol(
    AQLoot.Protocol.COMMAND.VOTE_REQUEST,
    session.sessionId,
    0,
    item.itemId,
    { candidate = candidatePlayer },
    target
  )

  -- Optimistic, local-only navigation nicety -- doesn't wait for the owner's
  -- VOTE_APPLIED confirmation (this never touches vote data itself, just
  -- where the viewer's own window is looking). Never applies the winner
  -- checkmark/border -- that stays tied solely to item:GetWinner(), which
  -- voting never sets.
  if isNewVote and item.itemId == self.selectedItemId then
    self:SelectNextUnassigned(item.itemId)
    self:ScheduleReloadTable()
  end
end

function Master:ReloadItem(session, item)
  if session ~= self.session then return end
  if not self.window or not self.window:IsShown() then return end

  if self.viewRefreshHandle then return end
  self.viewRefreshHandle = C_Timer.NewTimer(0.03, function()
    self.viewRefreshHandle = nil
    if not self.window or not self.window:IsShown() or session ~= self.session then return end
    self:RefreshItemSidebar()
    self:RefreshSelectedItem()
    self:UpdateInstructions()
  end)
end

function Master:ProcessAutoAddedItems()
  local it, count = 1, #self.pendingAutoAddedItems

  for i = 1, count do
    local pendingItem = self.pendingAutoAddedItems[i]
    local processed = false

    if pendingItem then
      -- Find where the item ended up in our inventory
      -- Stop searching once successfully added to the session
      AQLoot.Item:LocationInInventory(function(loc)
        local invItem = AQLoot.Item:CreateFromLocation(loc)
        if invItem.id == pendingItem.id and self.ownSession:AddItem(invItem, nil, true) then
          AQLoot:Info("Added", invItem.link, "to the loot session")
          processed = true
          return true
        end
        return false
      end)
    else
      processed = true
    end

    if processed then
      self.pendingAutoAddedItems[i] = nil
    else
      if i ~= it then
        self.pendingAutoAddedItems[it] = pendingItem
        self.pendingAutoAddedItems[i] = nil
      end
      it = it + 1
    end
  end
end

-- Events

function Master:OnAddItem(session, index, item, itemId, revision)
  -- ContainerFrameItemButton_OnModifiedClick now also calls this directly
  -- (FireMessage(ADD_ITEM)'s callback has been observed to silently never
  -- fire for sessions restored via Recovery) -- guard against double
  -- processing in case the message-based dispatch *also* fires for this
  -- exact add (e.g. on a freshly-created, non-restored session).
  local dedupeKey = session and itemId and (tostring(session.sessionId).."#"..tostring(itemId).."#"..tostring(revision))
  if dedupeKey and self._lastOnAddItemKey == dedupeKey then
    return
  end
  self._lastOnAddItemKey = dedupeKey
  if session == self.ownSession then
    if not session.published then
      local resolvedItemId = itemId or (item and item.itemId)
      if self.suppressWarmForAddAll then
        -- Add All is a one-shot end-of-raid bulk add, not the gradual
        -- alt-click drip-feed warming exists for -- broadcasting each item
        -- now would be immediately redundant with the full SESSION_START
        -- snapshot sent moments later at publish (measured: roughly doubles
        -- the item-data wire cost for zero benefit, since there's no
        -- meaningful time gap for "warm the cache ahead of time" to help).
        -- Tracked separately from preloadSent (which means "already
        -- broadcast") so the warm-progress readout doesn't lie about these
        -- having been sent -- see GetPreloadProgress.
        -- Deliberately skips UpdatePreloadProgress here (unlike the other
        -- branches below) -- it unconditionally calls EnsureDraftWarm,
        -- which would start the preload subsystem for this add anyway.
        -- AddAllTradeableItems refreshes the UI once after its whole loop
        -- finishes instead.
        if resolvedItemId then
          self.noWarmItemIds[resolvedItemId] = true
        end
      -- Draft/preload: keep clients closed; warm the raid in the background.
      elseif not self:EnsurePreloadStarted() then
        -- Incompatible clients: still allow local drafting, no wire traffic.
        self:UpdatePreloadProgress()
      else
        self:EnqueuePreloadItem(item, index, resolvedItemId, revision)
      end
    else
      -- Coalesced over a short debounce (QueueItemAdded/FlushItemAddedBatch)
      -- rather than one immediate broadcast per item -- AddAllTradeableItems
      -- bag-scanning several lootable items from one boss used to send that
      -- many separate ITEM_ADDED broadcasts back-to-back. A lone add still
      -- goes out as a plain ITEM_ADDED, byte-identical to before.
      self:QueueItemAdded(session, itemId or item.itemId, index, revision, item)
      if AQLoot.client and AQLoot.client.ScheduleLootAck then
        AQLoot.client:ScheduleLootAck(session, itemId or (item and item.itemId))
      end
    end
    if session.published then
      self:PersistRecoverySoon()
    end
    AQLoot.client:OnProtocolItemAdded(session, item, index)
  end

  AQLoot.Diagnostics:Log("SIDEBAR", "OnAddItem branch",
    "sessionEqualsSelf.session="..tostring(session == self.session),
    "sessionEqualsOwn="..tostring(session == self.ownSession),
    "windowShown="..tostring(self.window and self.window:IsShown()))

  -- Adding to own session must not yank the ML away from a remote view.
  if session == self.session then
    if item and item.itemId then
      self.selectedItemId = item.itemId
      self.selectedSessionId = session.sessionId
    end
    if self.window and self.window:IsShown() then
      self:ScheduleReloadTable()
    end
  elseif session == self.ownSession and self.window and self.window:IsShown() then
    self:UpdateSessionDropdown()
    self:UpdateStatusText()
    -- Item was added to the owned session while the ML is viewing a
    -- different (remote) session -- the sidebar icon strip is otherwise
    -- only refreshed via ReloadTable (the session == self.session branch
    -- above), so it silently went stale until some unrelated click forced a
    -- redraw. Only safe to touch here, not the candidate table itself,
    -- since that would yank the ML's view away from whatever they're
    -- currently looking at.
    self:RefreshItemSidebar()
  end
end

-- Shared debounce-bucket shape backing the per-session batch queues below
-- (item-added, assign-broadcast, vote-confirmation) -- each one dedupes
-- same-window entries by a key, waits out a debounce timer, then flushes
-- via its own Flush* method (chosen wire command, single-vs-batch payload
-- shape, and broadcast/whisper channel all genuinely differ per caller, so
-- only the enqueue/dedupe/schedule/cancel plumbing is shared here, not the
-- send itself). The per-viewer vote-applied fallback batch further below
-- stays hand-written -- it's keyed two levels deep (session, then viewer)
-- so it can cancel every viewer's pending batch for a session in one shot,
-- a shape this flat single-level state doesn't fit.
local function NewBatchState()
  return { buckets = {}, handles = {} }
end

local function QueueBatchEntry(state, groupKey, entryKey, entry)
  local bucket = state.buckets[groupKey]
  if not bucket then
    bucket = { entries = {}, entryIndexByKey = {} }
    state.buckets[groupKey] = bucket
  end
  local existingIndex = bucket.entryIndexByKey[entryKey]
  if existingIndex then
    bucket.entries[existingIndex] = entry
  else
    bucket.entries[#bucket.entries + 1] = entry
    bucket.entryIndexByKey[entryKey] = #bucket.entries
  end
end

local function ScheduleBatchFlush(state, groupKey, interval, flushFn)
  if state.handles[groupKey] then return end
  state.handles[groupKey] = C_Timer.NewTimer(interval, function()
    state.handles[groupKey] = nil
    flushFn(groupKey)
  end)
end

local function DrainBatchBucket(state, groupKey)
  local bucket = state.buckets[groupKey]
  state.buckets[groupKey] = nil
  return bucket and bucket.entries
end

local function CancelBatchGroup(state, groupKey)
  if not groupKey then return end
  state.buckets[groupKey] = nil
  local handle = state.handles[groupKey]
  if handle then
    if handle.Cancel then handle:Cancel() end
    state.handles[groupKey] = nil
  end
end

local ITEM_ADDED_FLUSH_INTERVAL = 1.0

-- Buffers a same-session ITEM_ADDED for a short debounce window instead of
-- broadcasting immediately -- a bulk add (Master:AddAllTradeableItems
-- bag-scanning several lootable items from one boss) lands all its items
-- within the same window, collapsing what used to be N immediate broadcasts
-- into one. Unlike the bid/vote batches (fixed-cadence, never resetting,
-- built for sustained concurrent load), this is a one-shot debounce: item
-- adds are a short one-time burst, not an ongoing stream, so there's no
-- worst-case-latency concern that would call for the fixed-cadence style.
function Master:QueueItemAdded(session, itemId, index, revision, item)
  if not session or not session.sessionId or not itemId then return end

  self._itemAddedBatch = self._itemAddedBatch or NewBatchState()
  QueueBatchEntry(self._itemAddedBatch, session.sessionId, itemId,
    { itemId = itemId, index = index, revision = revision, item = item })

  self:ScheduleItemAddedFlush(session.sessionId)
end

function Master:ScheduleItemAddedFlush(sessionId)
  self._itemAddedBatch = self._itemAddedBatch or NewBatchState()
  ScheduleBatchFlush(self._itemAddedBatch, sessionId, ITEM_ADDED_FLUSH_INTERVAL, function(id)
    self:FlushItemAddedBatch(id)
  end)
end

function Master:FlushItemAddedBatch(sessionId)
  local entries = self._itemAddedBatch and DrainBatchBucket(self._itemAddedBatch, sessionId)
  if not entries or #entries == 0 then return end

  local session = self.ownSession
  if not session or session.sessionId ~= sessionId then return end

  if #entries == 1 then
    -- Identical wire shape to before this change existed for the common
    -- light-load case (a single item added on its own).
    local e = entries[1]
    AQLoot:BroadcastProtocolImmediate(
      AQLoot.Protocol.COMMAND.ITEM_ADDED,
      sessionId,
      e.revision or session.itemRevision,
      e.itemId,
      { item = AQLoot.Protocol:EncodeItem(e.item), index = e.index }
    )
    return
  end

  local items = {}
  for i, e in ipairs(entries) do
    items[i] = ItemAddedEntryPayload(e.itemId, e.index, e.revision, e.item)
  end
  AQLoot:BroadcastProtocolImmediate(
    AQLoot.Protocol.COMMAND.ITEM_ADDED_BATCH,
    sessionId,
    session.itemRevision,
    nil,
    { items = items }
  )
end

-- Session teardown must not leave a stale item-added flush timer firing
-- after the session it was queued for is gone -- mirrors CancelVoteBatch.
function Master:CancelItemAddedBatch(sessionId)
  if self._itemAddedBatch then
    CancelBatchGroup(self._itemAddedBatch, sessionId)
  end
end

local ASSIGN_ITEM_FLUSH_INTERVAL = 0.2

-- Raid chat is capped at 255 characters per message.
local MAX_CHAT_MESSAGE_LENGTH = 255

-- Short names throughout (same-realm Ambiguate strips the realm; a genuine
-- cross-realm name keeps it) -- saves real characters against the chat cap.
local function ShortAnnounceName(name)
  return AQLoot.Identity:GetShortName(name) or name
end

local function AssignAnnounceSuffix(isByRandom, reason)
  if reason == AQLoot.Protocol.ASSIGNMENT.DISENCHANT then
    return " for Disenchanting"
  elseif isByRandom == true then
    return " by Randomize"
  end
  return ""
end

-- One award's chat text, or nil when nothing visible changed. previousWinner/
-- previousReason are what the raid last saw announced for this item (see
-- Master:QueueAssignBroadcast) -- nil for a first award.
local function FormatAssignAnnounce(itemLink, winner, isByRandom, reason, previousWinner, previousReason)
  local ASSIGNMENT = AQLoot.Protocol.ASSIGNMENT
  reason = reason or ASSIGNMENT.STANDARD
  local suffix = AssignAnnounceSuffix(isByRandom, reason)

  if not previousWinner then
    return string.format("Assigned %s to %s%s", itemLink, ShortAnnounceName(winner), suffix)
  end

  if AQLoot.Identity:IsSamePlayer(previousWinner, winner) then
    -- Same player -- only the reason can have changed (e.g. flipped to
    -- disenchant). A spam-click that ended back where it started (A -> B
    -- -> A inside one batch) changed nothing the raid would see.
    if (previousReason or ASSIGNMENT.STANDARD) == reason then return nil end
    local to = reason == ASSIGNMENT.DISENCHANT and "Disenchanting" or "a normal award"
    return string.format("Changed %s for %s to %s", itemLink, ShortAnnounceName(winner), to)
  end

  return string.format("Changed %s from %s to %s%s", itemLink,
    ShortAnnounceName(previousWinner), ShortAnnounceName(winner), suffix)
end

-- Joins announcement parts with "; " into as few chat messages as possible,
-- each within MAX_CHAT_MESSAGE_LENGTH -- one combined line per flush (see
-- FlushAssignBatch) used to silently overrun the cap once a burst held
-- more than two or three item links.
local function PackAnnounceMessages(parts)
  local messages, current = {}, nil
  for _, part in ipairs(parts) do
    if current and #current + 2 + #part <= MAX_CHAT_MESSAGE_LENGTH then
      current = current .. "; " .. part
    else
      if current then messages[#messages + 1] = current end
      current = part
    end
  end
  if current then messages[#messages + 1] = current end
  return messages
end

-- Real chat traffic, not a local-only echo -- lets non-addon raid members
-- see the award too. RAID when in a raid, PARTY when only grouped;
-- SendChatMessage errors on RAID outside a raid instance and on PARTY
-- outside a group, so skip entirely when solo.
function Master:SendAssignAnnounceChat(msg)
  if not msg or msg == "" then return end
  if IsInRaid() then
    SendChatMessage(msg, "RAID")
  elseif IsInGroup() then
    SendChatMessage(msg, "PARTY")
  end
end

-- Buffers a same-session award for a short debounce window instead of
-- broadcasting immediately -- same one-shot-debounce shape as
-- QueueItemAdded/FlushItemAddedBatch above (a master working through
-- several drops back-to-back is a short burst, not sustained load). Only
-- the WIRE broadcast is deferred; the local apply (client update, trade
-- queue, row reload) in OnAssignItem still happens synchronously so the
-- master's own UI never lags behind their own click.
function Master:QueueAssignBroadcast(session, itemId, winner, isByRandom, revision, reason, holder, previousWinner, previousReason)
  if not session or not session.sessionId or not itemId then return end

  self._assignBatch = self._assignBatch or NewBatchState()

  -- Last click wins: a re-award of the same item before the flush replaces
  -- the pending entry (QueueBatchEntry keys by itemId), so only the final
  -- winner is broadcast and announced. But "from" must stay what the raid
  -- last SAW -- the pending entry's own baseline, not the never-announced
  -- in-between winner this call's previousWinner would otherwise be.
  local bucket = self._assignBatch.buckets[session.sessionId]
  local pendingIndex = bucket and bucket.entryIndexByKey[itemId]
  local pending = pendingIndex and bucket.entries[pendingIndex]
  if pending then
    previousWinner, previousReason = pending.previousWinner, pending.previousReason
  end

  QueueBatchEntry(self._assignBatch, session.sessionId, itemId, {
    itemId = itemId,
    revision = revision,
    winner = winner,
    isByRandom = isByRandom and true or false,
    reason = reason or AQLoot.Protocol.ASSIGNMENT.STANDARD,
    holder = holder,
    previousWinner = previousWinner,
    previousReason = previousReason,
  })

  self:ScheduleAssignFlush(session.sessionId)
end

function Master:ScheduleAssignFlush(sessionId)
  self._assignBatch = self._assignBatch or NewBatchState()
  ScheduleBatchFlush(self._assignBatch, sessionId, ASSIGN_ITEM_FLUSH_INTERVAL, function(id)
    self:FlushAssignBatch(id)
  end)
end

function Master:FlushAssignBatch(sessionId)
  local entries = self._assignBatch and DrainBatchBucket(self._assignBatch, sessionId)
  if not entries or #entries == 0 then return end

  local session = self.ownSession
  if not session or session.sessionId ~= sessionId or not session.published then return end

  -- One combined chat line per flush, not one SendChatMessage per item --
  -- a burst of back-to-back awards firing individual SendChatMessage calls
  -- risks Blizzard's own rapid-fire chat throttle silently dropping some
  -- of them (confirmed live prior to this batching; see git history).
  local announceParts = {}
  for _, e in ipairs(entries) do
    local awardedItem = session:GetItemById(e.itemId)
    if awardedItem and awardedItem.link then
      local part = FormatAssignAnnounce(awardedItem.link, e.winner, e.isByRandom, e.reason,
        e.previousWinner, e.previousReason)
      if part then announceParts[#announceParts + 1] = part end
    end
  end
  for _, msg in ipairs(PackAnnounceMessages(announceParts)) do
    self:SendAssignAnnounceChat(msg)
  end

  if #entries == 1 then
    -- Identical wire shape to before this change existed for the common
    -- light-load case (a single award on its own).
    local e = entries[1]
    AQLoot:BroadcastProtocolImmediate(
      AQLoot.Protocol.COMMAND.ASSIGN_ITEM,
      sessionId,
      e.revision or session.bidRevision,
      e.itemId,
      { winner = e.winner, isByRandom = e.isByRandom, reason = e.reason, holder = e.holder }
    )
    return
  end

  local list = {}
  for i, e in ipairs(entries) do
    list[i] = {
      itemId = e.itemId,
      revision = e.revision,
      payload = { winner = e.winner, isByRandom = e.isByRandom, reason = e.reason, holder = e.holder },
    }
  end
  AQLoot:BroadcastProtocolImmediate(
    AQLoot.Protocol.COMMAND.ASSIGN_ITEM_BATCH,
    sessionId,
    session.bidRevision,
    nil,
    { entries = list }
  )
end

-- Session teardown must not leave a stale assign flush timer firing after
-- the session it was queued for is gone -- mirrors CancelItemAddedBatch.
function Master:CancelAssignBatch(sessionId)
  if self._assignBatch then
    CancelBatchGroup(self._assignBatch, sessionId)
  end
end

-- A removal landing on the LAST item (GetItemCount() hits 0) must not end
-- the session -- same principle as the client-side fix in
-- CreateRemoteSessionShell/OnProtocolRemoteItemRemoved (Client.lua): a
-- session hitting zero items locally is not the same as the session
-- ending, only an explicit SESSION_END means that. This used to call
-- PublishOwnedSessionEnd("empty") the instant the count hit zero regardless
-- of published state, which tore the whole session down (broadcast
-- SESSION_END, fresh replacement session, wiped presence/viewers) every
-- time the owner cleared old items before adding the next batch -- forcing
-- a full preload/snapshot/open restart instead of just continuing the same
-- session. Branch purely on published state now, same as any other removal.
function Master:OnDeleteItem(session, index, item, itemId, revision)
  if session == self.ownSession then
    if session.published then
      AQLoot:BroadcastProtocol(
        AQLoot.Protocol.COMMAND.ITEM_REMOVED,
        session.sessionId,
        revision or session.itemRevision,
        itemId or (item and item.itemId),
        { index = index }
      )
      self:PersistRecoverySoon()
      AQLoot.client:OnProtocolItemRemoved(session, itemId or (item and item.itemId), index)
    else
      -- Pre-announce remove: drop pending warm + resync so revision gaps never form.
      self:DropPreloadItem(itemId or (item and item.itemId))
      if self.preloadActive then
        self:SchedulePreloadResync()
      end
      AQLoot.client:OnProtocolItemRemoved(session, itemId or (item and item.itemId), index)
      self:UpdatePreloadProgress()
    end
  end

  if session == self.session and self.window and self.window:IsShown() then
    if self.selectedItemId == itemId then self.selectedItemId = nil end
    self:UpdateSessionDropdown()
    self:UpdateStatusText()
    self:ScheduleReloadTable()
  end
  if session == self.ownSession and AQLoot.rollPanel then
    AQLoot.rollPanel:ScheduleRefresh()
  end
end

function Master:OnAssignItem(session, item, winner, isByRandom, revision, reason, previousWinner, previousReason)
  local index = session:GetIndexOfItem(item)
  if not index or not winner then return end

  if session == self.ownSession then
    if session.published then
      self:QueueAssignBroadcast(session, item.itemId, winner, isByRandom, revision, reason,
        session:GetAssignmentHolder(item), previousWinner, previousReason)
      self:PersistRecoverySoon()
    end
    -- TradeQueue population now happens inside Client:OnProtocolAssignItem
    -- itself (it needs to run for every raider anyway, not just the ML --
    -- see the holder/winner branch there), so this local call already
    -- covers the ML's own queue; no separate AQLoot.tradeQueue call here.
    AQLoot.client:OnProtocolAssignItem(session, item.itemId, winner, isByRandom, reason)
    if item.itemId == self.selectedItemId then
      self:SelectNextUnassigned(item.itemId)
    end
    self:ScheduleReloadTable()
    if AQLoot.rollPanel then AQLoot.rollPanel:ScheduleRefresh() end
  end
end

-- Sends a session's pending award batch right now instead of waiting out
-- the debounce. Used before a reopen: REOPEN_ITEM goes out immediately, so
-- a still-queued award for the same item would otherwise reach raiders
-- AFTER the reopen (out of order, re-applying a stale winner) and be
-- announced after it too.
function Master:FlushAssignBatchNow(sessionId)
  local state = self._assignBatch
  if not state or not sessionId or not state.buckets[sessionId] then return end
  local handle = state.handles[sessionId]
  if handle then
    if handle.Cancel then handle:Cancel() end
    state.handles[sessionId] = nil
  end
  self:FlushAssignBatch(sessionId)
end

-- Mirrors OnAssignItem's shape (index guard, broadcast, direct client call,
-- reload). previousWinner is who had it before the reopen (see
-- Session:ReopenItem) -- announced so the raid knows it's back up.
function Master:OnReopenItem(session, item, revision, previousWinner)
  local index = session:GetIndexOfItem(item)
  if not index then return end

  if session == self.ownSession then
    if session.published then
      self:FlushAssignBatchNow(session.sessionId)
      if previousWinner and item.link then
        self:SendAssignAnnounceChat(string.format("%s assigned to %s was re-opened for bidding",
          item.link, ShortAnnounceName(previousWinner)))
      end
      AQLoot:BroadcastProtocolImmediate(
        AQLoot.Protocol.COMMAND.REOPEN_ITEM,
        session.sessionId,
        revision or session.bidRevision,
        item.itemId,
        {}
      )
      self:PersistRecoverySoon()
    end
    -- TradeQueue removal now happens inside Client:OnProtocolReopenItem
    -- itself, same reasoning as OnAssignItem above.
    AQLoot.client:OnProtocolReopenItem(session, item.itemId)
    self:ScheduleReloadTable()
  end
end

function Master:OnRemoteInit(sender, version)
  -- If sender was previously a viewer it's not now due to reload or relog
  if sender and self.viewers[sender] then
    self.viewers[sender] = nil
    self:UpdateStatusText()
  end

  -- Check for version upgrade
  if version then AQLoot:OnVersionReceived(version) end
end

function Master:OnProtocolBidRequest(sender, envelope)
  if not envelope or not envelope.sessionId then return end
  if envelope.sessionId ~= self.ownSession.sessionId then return end

  local itemId = envelope.itemId
  local payload = envelope.payload or {}
  self:ApplyBidRequest(sender, self.ownSession, itemId, payload)
end

-- Several items from the same bidder's client-side batch (Client:FlushBidBatch)
-- in one envelope. Applies each through the same ApplyBidRequest path a lone
-- BID_REQUEST uses, collecting successful applies into one BID_APPLIED_BATCH
-- reply instead of N individual whispers -- rejections still go out
-- individually (see ApplyBidRequest's `collector` doc comment).
function Master:OnProtocolBidRequestBatch(sender, envelope)
  if not envelope or not envelope.sessionId then return end
  if not self.ownSession or envelope.sessionId ~= self.ownSession.sessionId then return end

  local items = envelope.payload and envelope.payload.items
  if type(items) ~= "table" or #items == 0 then return end

  -- No reply built here at all: the bidder already applied every one of
  -- these bids locally at send time (see Client:BidOnItem), and everyone
  -- else already applied them straight off this same BID_REQUEST_BATCH
  -- broadcast (see Client:OnProtocolRemoteBidRequestBatch). There's
  -- nothing left for a confirmation to add.
  for _, entry in ipairs(items) do
    if entry and entry.itemId then
      self:ApplyBidRequest(sender, self.ownSession, entry.itemId, entry.payload or {})
    end
  end
end

-- Best-effort permission check for the guild Officer chat channel. There is
-- no clean, version-stable API to positively confirm a rank has officer-chat
-- send permission (unlike raid-warning's UnitIsGroupLeader/UnitIsGroupAssistant,
-- which are unambiguous), so this reuses IsTrustedOfficer's guild-rank-flag
-- read rather than probing the channel live (a real SendChatMessage would be
-- visible to every other officer, every login, for anyone not yet confirmed
-- -- exactly the human-visible chat-spam equivalent of the wire traffic this
-- addon otherwise avoids) or defaulting to a manual pref nobody sets. A false
-- negative here (rankFlags[4] under-reporting a genuine officer -- confirmed
-- to happen live, see view_request_officer_trust_smoke.py) only costs the
-- whisper-fallback's extra bytes, never a security or correctness problem --
-- unlike trusting a self-reported claim, which IsTrustedOfficer already
-- refuses to do for anyone else's request.
function Master:CanUseOfficerChat()
  return self:IsTrustedOfficer(AQLoot.player)
end

-- Note: bid confirmations below use Protocol's positional wire encoding
-- unconditionally (Protocol:Encode applies it automatically whenever a
-- command has a schema, see Protocol.PAYLOAD_SCHEMAS) -- the whole raid is
-- required to run >=6.3.2 as an out-of-band policy, so there's no per-peer
-- "does this recipient support it" negotiation to do here. An earlier
-- design gated this via HELLO capability negotiation, but that only ran
-- when someone manually opened Raid Versions and silently never engaged in
-- practice; re-triggering it automatically would also reintroduce an
-- O(N)-whisper-per-peer fanout cost (~368 bytes each) just to ask a
-- question this policy already answers.


-- Never replies, success or failure. A successful apply doesn't need to --
-- the bid was already public via the BID_REQUEST broadcast that got
-- everyone (including the bidder, applied locally at send time) here. A
-- failed apply doesn't either (see the comment where it's handled below):
-- there's nothing a bidder could do with a rejection reason anyway.
function Master:ApplyBidRequest(sender, session, itemId, payload)
  session = session or self.ownSession
  payload = payload or {}

  if not session or session ~= self.ownSession or not session:IsLocallyOwned() then
    return false
  end
  if session:GetItemCount() == 0 then
    return false
  end

  local item = session:GetItemById(itemId)
  if not item then
    return false
  end

  -- Transport sender is authoritative; payload bidder names never override it.
  local bidderName = AQLoot.Identity:GetFullName(sender) or sender

  -- No presence bookkeeping here, deliberately. Bids are the highest-
  -- frequency event in the system (once per bidder, up to ~20+ times a
  -- session) -- attaching any per-bid side effect, wire-costing or not,
  -- reintroduces the reactive-per-participant-event shape tonight's work
  -- removed everywhere else. Presence/"who's ready" is a display concern,
  -- not a bid-correctness one, and doesn't belong on this path at all.

  -- No sequence/epoch dedup here -- a real player bids once and rarely
  -- changes it, so defending against a reordered stale retry silently
  -- winning over a newer one was resiliency for a case that essentially
  -- never occurs in practice. ApplyOwnerBidAndGear already no-ops cleanly
  -- (bidChanged/gearChanged/noteChanged all false) if this exact bid was
  -- already applied, so a genuine duplicate costs nothing extra either way.
  local noteSpecified = payload.hasNote == true or payload.note ~= nil
  local ok, revision, semanticBid, changed = session:ApplyOwnerBidAndGear(
    bidderName,
    item,
    payload.bid,
    payload.gear1,
    payload.gear2,
    payload.classId,
    payload.note,
    noteSpecified,
    payload.autobid,
    payload.roll
  )
  if not ok then
    -- `revision` doubles as the rejection reason on failure (ApplyOwnerBid-
    -- AndGear's second return value) -- logged, not replied. A bidder has
    -- no way to act on "bad_args"/"read_only"/"unknown_bid" even if told,
    -- and it's a malformed-request edge case, not something worth a wire
    -- reply over. Silent failure is correct here.
    AQLoot:Debug("Rejected BID_REQUEST from", sender, revision)
    return false
  end

  -- No confirmation broadcast anymore -- the master applied this bid to
  -- its own authoritative state via ApplyOwnerBidAndGear above, and every
  -- OTHER raid member already applied the same bid directly off the
  -- BID_REQUEST broadcast that got them here (see
  -- Client:OnProtocolRemoteBidRequest). There's nothing left to send out.
  if changed then
    self:PersistRecoverySoon()
  end

  self:ReloadItem(session, item)
  if AQLoot.rollPanel then AQLoot.rollPanel:ScheduleRefresh() end
  return true
end

function Master:OnProtocolVoteRequest(sender, envelope)
  if not envelope or not envelope.sessionId then return end
  if envelope.sessionId ~= self.ownSession.sessionId then return end

  local itemId = envelope.itemId
  local payload = envelope.payload or {}
  self:ApplyVoteRequest(sender, self.ownSession, itemId, payload)
end

-- Officer voting is advisory only -- this never touches bids, gear, ACL, or
-- award authority. IsTrustedOfficer here is a fresh, local, unspoofable
-- re-check against a forged/replayed VOTE_REQUEST -- trust is never cached
-- or revocable state, just recomputed from guild rank every time.
function Master:ApplyVoteRequest(sender, session, itemId, payload)
  session = session or self.ownSession
  payload = payload or {}

  if not session or session ~= self.ownSession or not session:IsLocallyOwned() then
    return false
  end
  -- Same defense-in-depth as ApplyBidRequest -- a viewer can only ever be
  -- granted access to a published session (AllowViewRequest's own check),
  -- and a stale request against a since-cleared session already fails the
  -- sessionId check upstream in OnProtocolVoteRequest, so this shouldn't be
  -- reachable in practice. Cheap enough to just close it rather than rely
  -- on those other guards holding.
  if not session.published or session:GetItemCount() == 0 then
    return false
  end
  if not self:IsTrustedOfficer(sender) then
    return false
  end

  local item = session:GetItemById(itemId)
  if not item then return false end

  local voterGuid = AQLoot.Identity:GetGuid(sender)
  local voterName = AQLoot.Identity:GetFullName(sender) or sender
  if not voterGuid then return false end

  session:SetVote(item, voterGuid, voterName, payload.candidate)

  -- SetVote toggles (voting for your existing pick retracts it), so the
  -- resulting choice can differ from what was requested -- resolve the real
  -- outcome before telling viewers, not the raw click.
  local resultCandidate = session:GetVoterChoice(item, voterGuid)
  local count, voters = 0, nil
  if resultCandidate then
    count, voters = session:GetVotesForCandidate(item, resultCandidate)
  end
  local votePayload = {
    candidate = resultCandidate,
    voterGuid = voterGuid,
    voterName = voterName,
    count = count,
    voters = voters,
  }

  -- Viewer-only data -- coalesced per session/item and flushed as one
  -- Officer-channel broadcast (or batched per-viewer whisper fallback),
  -- never a RAID broadcast since only trusted officers can act on this.
  self:QueueVoteConfirmation(session, item.itemId, session.itemRevision, votePayload)

  self:PersistRecoverySoon()
  self:ReloadItem(session, item)
  return true
end

-- Coalesces per (session, itemId, voter) -- a second vote on the same item
-- from the SAME voter before this flushes replaces their earlier entry, not
-- appended. A DIFFERENT voter on the same item is a separate confirmation:
-- the payload only reports the resolved tally for whichever single
-- candidate that voter just chose, not the full item state, so keying by
-- item alone (the old behavior) silently dropped whichever voter's entry
-- queued first whenever two people voted on the same item within the same
-- window -- fine with a couple of test voters, routine once a real raid has
-- several officers voting during the same window.
function Master:QueueVoteConfirmation(session, itemId, revision, payload)
  if not session or not session.sessionId then return end

  self._voteBatch = self._voteBatch or NewBatchState()
  local key = itemId .. "|" .. (payload.voterGuid or "")
  QueueBatchEntry(self._voteBatch, session.sessionId, key, { itemId = itemId, revision = revision, payload = payload })

  self:ScheduleVoteBatchFlush(session.sessionId)
end

function Master:ScheduleVoteBatchFlush(sessionId)
  self._voteBatch = self._voteBatch or NewBatchState()
  ScheduleBatchFlush(self._voteBatch, sessionId, VOTE_BATCH_FLUSH_INTERVAL, function(id)
    self:FlushVoteBatch(id)
  end)
end

-- Votes have no raid-wide audience (unlike bids' lean-RAID copy) -- only
-- currently-trusted officers can ever see or act on them, so there's just
-- one send path here: one Officer-channel broadcast when available, or a
-- batched per-viewer whisper fallback (QueueVoteAppliedForBatch) otherwise.
-- Targets Master:GetTrustedOfficerGuids() live, not session.viewerAcl --
-- trust is never something that needs to have been synced/granted first,
-- so a newly-trusted officer starts receiving live vote updates the moment
-- they'd qualify, with no VIEW_REQUEST/grant round trip in between.
function Master:FlushVoteBatch(sessionId)
  local entries = self._voteBatch and DrainBatchBucket(self._voteBatch, sessionId)
  if not entries or #entries == 0 then return end

  local session = self.ownSession
  if not session or session.sessionId ~= sessionId then return end

  local trustedGuids = self:GetTrustedOfficerGuids()
  if #trustedGuids == 0 then return end

  if self:CanUseOfficerChat() then
    if #entries == 1 then
      local e = entries[1]
      AQLoot:SendProtocolImmediate(AQLoot.Protocol.COMMAND.VOTE_APPLIED, sessionId, e.revision, e.itemId, e.payload, "OFFICER")
    else
      AQLoot:SendProtocolImmediate(
        AQLoot.Protocol.COMMAND.VOTE_APPLIED_BATCH,
        sessionId,
        session.itemRevision,
        nil,
        { entries = entries },
        "OFFICER"
      )
    end
    return
  end

  -- Relay: our own rank can't send to OFFICER, but a fellow trusted officer
  -- confirmed running AQLoot may be able to -- hand them the whole batch in
  -- ONE whisper instead of whispering every trusted officer individually.
  -- Picked fresh every flush (no caching, no confirmation round trip) -- a
  -- stale/wrong pick just costs one missed flush; see FindVoteRelayOfficer.
  local relayTarget = self:FindVoteRelayOfficer()
  if relayTarget then
    AQLoot:WhisperProtocol(
      AQLoot.Protocol.COMMAND.VOTE_RELAY_REQUEST,
      sessionId,
      session.itemRevision,
      nil,
      { entries = entries },
      relayTarget
    )
    return
  end

  -- Last resort: no relay-capable officer either -- whisper each trusted
  -- officer individually, batched per viewer.
  for _, viewerGuid in ipairs(trustedGuids) do
    local viewerName = AQLoot.Identity:GetFullName(viewerGuid) or viewerGuid
    if viewerName then
      for _, e in ipairs(entries) do
        self:QueueVoteAppliedForBatch(session, viewerName, e.itemId, e.revision, e.payload)
      end
    end
  end
end

-- Per-(session, viewer) whisper batching -- the fallback path when
-- CanUseOfficerChat() is false.
function Master:QueueVoteAppliedForBatch(session, viewerTarget, itemId, revision, payload)
  if not session or not session.sessionId or not viewerTarget then return end

  self._voteBatchPending = self._voteBatchPending or {}
  local sessionBuckets = self._voteBatchPending[session.sessionId]
  if not sessionBuckets then
    sessionBuckets = {}
    self._voteBatchPending[session.sessionId] = sessionBuckets
  end
  local bucket = sessionBuckets[viewerTarget]
  if not bucket then
    bucket = { entries = {}, entryIndexByItem = {} }
    sessionBuckets[viewerTarget] = bucket
  end

  -- Keyed by item+voter, not item alone -- see QueueVoteConfirmation's
  -- comment for why: a different voter's confirmation for the same item
  -- must not overwrite an earlier one still queued for this same viewer.
  local key = itemId .. "|" .. (payload.voterGuid or "")
  local entry = { itemId = itemId, revision = revision, payload = payload }
  local existingIndex = bucket.entryIndexByItem[key]
  if existingIndex then
    bucket.entries[existingIndex] = entry
  else
    bucket.entries[#bucket.entries + 1] = entry
    bucket.entryIndexByItem[key] = #bucket.entries
  end

  self:SchedulePerViewerVoteBatchFlush(session.sessionId, viewerTarget)
end

function Master:SchedulePerViewerVoteBatchFlush(sessionId, viewerTarget)
  self._voteBatchPendingHandles = self._voteBatchPendingHandles or {}
  local sessionHandles = self._voteBatchPendingHandles[sessionId]
  if not sessionHandles then
    sessionHandles = {}
    self._voteBatchPendingHandles[sessionId] = sessionHandles
  end
  if sessionHandles[viewerTarget] then return end
  sessionHandles[viewerTarget] = C_Timer.NewTimer(VOTE_BATCH_FLUSH_INTERVAL, function()
    sessionHandles[viewerTarget] = nil
    self:FlushPerViewerVoteBatch(sessionId, viewerTarget)
  end)
end

function Master:FlushPerViewerVoteBatch(sessionId, viewerTarget)
  local sessionBuckets = self._voteBatchPending and self._voteBatchPending[sessionId]
  local bucket = sessionBuckets and sessionBuckets[viewerTarget]
  if not bucket then return end
  sessionBuckets[viewerTarget] = nil

  local entries = bucket.entries
  if not entries or #entries == 0 then return end

  local session = self.ownSession
  if not session or session.sessionId ~= sessionId then return end

  if #entries == 1 then
    local e = entries[1]
    AQLoot:WhisperProtocol(AQLoot.Protocol.COMMAND.VOTE_APPLIED, sessionId, e.revision, e.itemId, e.payload, viewerTarget)
    return
  end

  AQLoot:WhisperProtocol(
    AQLoot.Protocol.COMMAND.VOTE_APPLIED_BATCH,
    sessionId,
    session.itemRevision,
    nil,
    { entries = entries },
    viewerTarget
  )
end

-- Session teardown must not leave stale vote-batch timers that fire after
-- the session they were queued for is gone -- mirrors CancelItemAddedBatch.
function Master:CancelVoteBatch(sessionId)
  if not sessionId then return end
  if self._voteBatchPending then
    self._voteBatchPending[sessionId] = nil
  end
  local sessionHandles = self._voteBatchPendingHandles and self._voteBatchPendingHandles[sessionId]
  if sessionHandles then
    for _, handle in pairs(sessionHandles) do
      if handle.Cancel then handle:Cancel() end
    end
    self._voteBatchPendingHandles[sessionId] = nil
  end
  if self._voteBatch then
    CancelBatchGroup(self._voteBatch, sessionId)
  end
end

-- Shared session resolution for both the single-entry and batch VOTE_APPLIED
-- handlers below.
function Master:GetSessionForVoteApplied(sender, envelope)
  if not envelope or not envelope.sessionId then return nil end

  local session = (self.session and self.session.sessionId == envelope.sessionId and self.session)
    or (AQLoot.client and AQLoot.client:GetSessionById(envelope.sessionId))
  if not session or session == self.ownSession then return nil end

  -- VOTE_APPLIED is normally owner-canonical, same as BID_APPLIED -- reject
  -- anything not genuinely whispered/broadcast by the session's real owner
  -- (transport sender, unforgeable, same trust anchor as everywhere else --
  -- see Client:RejectNonOwnerMutation). The one deliberate exception: a
  -- fellow currently-trusted officer relaying on the owner's behalf
  -- (Master:OnProtocolVoteRelayRequest, when the owner's own rank can't send
  -- to OFFICER directly) -- safe specifically because votes are advisory
  -- only and already visible to every trusted officer regardless (never
  -- touches bids/gear/ACL/award authority), so a bad-faith relay could only
  -- ever forge a misleading tally for people who could already see the real
  -- one, self-correcting on the next vote. Never extended to any
  -- award-consequential command.
  if not session:IsOwnedBy(sender) and not self:IsTrustedOfficer(sender) then return nil end

  return session
end

-- Received by a fellow trusted officer picked (Master:FindVoteRelayOfficer)
-- to relay vote confirmations to OFFICER on behalf of a session owner whose
-- own rank can't send there. Re-verifies ownership locally -- the whisper's
-- sender is unforgeable, same trust anchor as everywhere else -- and
-- re-checks our own CanUseOfficerChat fresh rather than trusting the
-- owner's possibly-stale pick. Either check failing just silently drops:
-- the owner picks fresh again next flush window, no retry/ack protocol.
function Master:OnProtocolVoteRelayRequest(sender, envelope)
  if not envelope or not envelope.sessionId then return end
  local entries = envelope.payload and envelope.payload.entries
  if type(entries) ~= "table" or #entries == 0 then return end

  local session = (self.session and self.session.sessionId == envelope.sessionId and self.session)
    or (AQLoot.client and AQLoot.client:GetSessionById(envelope.sessionId))
  if not session or not session:IsOwnedBy(sender) then return end

  if not self:CanUseOfficerChat() then return end

  -- Apply to our own local copy too, exactly as OnProtocolVoteAppliedBatch
  -- would for any other officer receiving this broadcast -- a WoW addon
  -- broadcast never loops back to its own sender, so without this the relay
  -- officer's own view of the session never learns these votes at all. Only
  -- matters when this local `session` is non-nil (i.e. we're actually
  -- viewing/tracking it, same gate as above), so it's a no-op for a relay
  -- that's purely forwarding for a session they otherwise have no local
  -- copy of. Genuinely necessary, not just cosmetic, whenever the relay
  -- happens to be the ONLY trusted officer -- the OFFICER broadcast below
  -- then has zero other listeners, and this is the only place the vote data
  -- ever reaches this client at all.
  for _, entry in ipairs(entries) do
    if entry and entry.itemId then
      self:ApplyVoteAppliedEntry(session, entry.itemId, entry.payload)
    end
  end

  AQLoot:SendProtocolImmediate(
    AQLoot.Protocol.COMMAND.VOTE_APPLIED_BATCH,
    envelope.sessionId,
    envelope.revision,
    nil,
    { entries = entries },
    "OFFICER"
  )
end

-- First qualifying reply to our own RELAY_VOLUNTEER_REQUEST wins -- see
-- Master:FindVoteRelayOfficer. Re-verifies the sender is genuinely a
-- trusted officer CURRENTLY IN THIS RAID (GetTrustedOfficerGuids, not the
-- bare guild-rank check IsTrustedOfficer alone) -- RELAY_VOLUNTEER_REQUEST
-- only ever reaches raid members (BroadcastProtocol routes RAID/PARTY, never
-- GUILD), so a legitimate reply can only ever come from someone who was
-- actually in the raid to receive it; a guild officer from an unrelated
-- raid (or a forged whisper) has no genuine trigger to send this at all.
-- Same trust anchor as everywhere else -- never trust a self-report over
-- transport sender. A rejected sender just doesn't consume the slot, so a
-- later legitimate reply can still be accepted.
function Master:OnProtocolRelayVolunteerAck(sender, envelope)
  if self.voteRelayOfficer then return end
  if not self.ownSession or not self.ownSession.published then return end
  local isCurrentRaidOfficer = false
  for _, guid in ipairs(self:GetTrustedOfficerGuids()) do
    if AQLoot.Identity:IsSamePlayer(sender, guid) then
      isCurrentRaidOfficer = true
      break
    end
  end
  if not isCurrentRaidOfficer then return end
  self.voteRelayOfficer = sender
end

-- Shared by OnProtocolVoteApplied (one entry) and OnProtocolVoteAppliedBatch
-- (many entries folded into one envelope by Master:FlushVoteBatch).
function Master:ApplyVoteAppliedEntry(session, itemId, payload)
  local item = session:GetItemById(itemId)
  if not item then return end

  payload = payload or {}
  if not payload.voterGuid then return end

  -- The owner already resolved the tally server-side (this payload is the
  -- outcome, not a request) -- but a prior vote by the same voter needs
  -- retracting locally too, same as Session:SetVote does on the owner.
  session:SetVote(item, payload.voterGuid, payload.voterName, payload.candidate)

  self:ReloadItem(session, item)
end

function Master:OnProtocolVoteApplied(sender, envelope)
  local session = self:GetSessionForVoteApplied(sender, envelope)
  if not session then return end

  self:ApplyVoteAppliedEntry(session, envelope.itemId, envelope.payload)
end

function Master:OnProtocolVoteAppliedBatch(sender, envelope)
  local session = self:GetSessionForVoteApplied(sender, envelope)
  if not session then return end

  local entries = envelope.payload and envelope.payload.entries
  if type(entries) ~= "table" then return end

  for _, entry in ipairs(entries) do
    if entry and entry.itemId then
      self:ApplyVoteAppliedEntry(session, entry.itemId, entry.payload)
    end
  end
end

function Master:OnSyncRequest(sender)
  -- Legacy sync is detect-only now; protocol clients use SYNC_REQUEST envelopes.
end

-- Individual (below-fanout-threshold) sync replies are queued and drip-fed
-- in small groups rather than whispered the instant each SYNC_REQUEST
-- arrives -- smooths a burst of stragglers (e.g. several people syncing
-- within the same second or two) into a controlled trickle instead of N
-- ~2-3KB snapshots landing on the wire at once.
-- The actual storm-mitigation mechanism (see the plan's measured
-- byte-size comparisons): a requester already caught up on one axis
-- doesn't need it re-sent. Only reachable for a requester with SOME prior
-- awareness (knownItemRevision > 0) -- genuinely zero awareness always
-- gets the full bootstrap, same as before. Returns command, payload,
-- revision, autoOpen-eligible; or nil if the requester is already caught
-- up on both axes (nothing to send at all).
function Master:BuildScopedSyncReply(session, knownItemRevision, knownBidRevision, wantAutoOpen)
  local itemCaughtUp = knownItemRevision and knownItemRevision >= (session.itemRevision or 0)
  local bidCaughtUp = knownBidRevision and knownBidRevision >= (session.bidRevision or 0)

  if itemCaughtUp and bidCaughtUp then
    return nil
  end

  if itemCaughtUp and not bidCaughtUp then
    return AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT, session:BuildBidPoolSnapshot(), session.bidRevision, false
  end

  if bidCaughtUp and not itemCaughtUp then
    return AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT, session:BuildItemPoolSnapshot(), session.itemRevision, false
  end

  -- Behind on both (or the "genuinely zero session awareness" case this
  -- is still reachable for, via the untargeted/fanout paths that don't
  -- pre-filter on knownItemRevision > 0 the way QueueSyncReply's caller
  -- does) -- full bootstrap, everything.
  local snapshot = self:ClonePublicSnapshot({ autoOpen = wantAutoOpen })
  return AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT, snapshot, session.itemRevision, true
end

function Master:QueueSyncReply(sender, wantAutoOpen, knownItemRevision, knownBidRevision)
  self._syncReplyQueue = self._syncReplyQueue or {}
  self._syncReplyQueue[#self._syncReplyQueue + 1] = {
    sender = sender,
    wantAutoOpen = wantAutoOpen,
    knownItemRevision = knownItemRevision,
    knownBidRevision = knownBidRevision,
  }
  if self._syncReplyFlushHandle then return end
  self._syncReplyFlushHandle = C_Timer.NewTimer(0.15, function()
    self._syncReplyFlushHandle = nil
    self:FlushSyncReplyQueue()
  end)
end

function Master:FlushSyncReplyQueue()
  local queue = self._syncReplyQueue
  if not queue or #queue == 0 then return end

  local batchSize = math.min(SYNC_REPLY_BATCH_SIZE, #queue)
  local batch = {}
  for i = 1, batchSize do
    batch[i] = table.remove(queue, 1)
  end

  for index, target in ipairs(batch) do
    local delay = (index - 1) * SYNC_REPLY_BATCH_STAGGER
    local function send()
      local session = self.ownSession
      if not session or not session.published then return end
      local command, payload, revision, isFull = self:BuildScopedSyncReply(
        session, target.knownItemRevision, target.knownBidRevision, target.wantAutoOpen)
      if not command then
        AQLoot:Debug("SyncReqTrace reply", "target already caught up on both axes, nothing to send", target.sender)
        return
      end
      if isFull and target.wantAutoOpen then
        payload.autoOpen = true
      end
      AQLoot:Debug("SyncReqTrace reply", "whispering targeted SESSION_SNAPSHOT (batched)", target.sender,
        "scope="..tostring(payload.scope or "full"),
        "itemRevision="..tostring(session.itemRevision), "bidRevision="..tostring(session.bidRevision))
      AQLoot:WhisperProtocol(
        command,
        session.sessionId,
        revision,
        nil,
        payload,
        target.sender
      )
    end
    if delay <= 0 then
      send()
    else
      C_Timer.After(delay, send)
    end
  end

  if #queue > 0 then
    C_Timer.After(batchSize * SYNC_REPLY_BATCH_STAGGER, function()
      self:FlushSyncReplyQueue()
    end)
  end
end

function Master:OnProtocolSyncRequest(sender, envelope)
  local session = self.ownSession
  local reqId = envelope and envelope.sessionId
  AQLoot:Debug("SyncReqTrace entry", "sender="..tostring(sender), "reqId="..tostring(reqId),
    "ownId="..tostring(session and session.sessionId), "itemCount="..tostring(session and session:GetItemCount()),
    "published="..tostring(session and session.published), "preloadActive="..tostring(self.preloadActive),
    "reason="..tostring(envelope and envelope.payload and envelope.payload.reason))

  if not session then
    AQLoot:Debug("SyncReqTrace bail", "no ownSession")
    return
  end
  if session:GetItemCount() == 0 then
    AQLoot:Debug("SyncReqTrace bail", "item count is 0")
    return
  end
  if not session.published and not self.preloadActive then
    AQLoot:Debug("SyncReqTrace bail", "not published and not preloading")
    return
  end

  if reqId and reqId ~= "" and reqId ~= session.sessionId then
    -- Only redirect a stale ID we actually recognize as our own prior
    -- session -- never reply just because some sessionId we've never owned
    -- doesn't match (that's routinely another loot master's session in a
    -- raid running more than one; replying with ours would hand them the
    -- wrong session or leak one they never asked about).
    if not (self.priorOwnSessionIds and self.priorOwnSessionIds[reqId]) then
      AQLoot:Debug("SyncReqTrace bail", "sessionId mismatch, not a recognized prior session", reqId)
      return
    end
    AQLoot:Debug("SyncReqTrace redirect", "recognized prior session, redirecting to current", reqId, "->", session.sessionId)
  end

  local payload = envelope and envelope.payload or {}
  local reason = payload.reason
  if type(payload.reasons) == "table" and not reason then
    reason = payload.reasons[1]
  end

  if session.published then
    local now = GetTime()
    local replyKey = sender or "*"
    self._syncReplyAt = self._syncReplyAt or {}
    local lastReply = self._syncReplyAt[replyKey] or 0
    if (now - lastReply) < SYNC_REPLY_COOLDOWN then
      AQLoot:Debug("SyncReqTrace bail", "per-sender cooldown active", replyKey,
        "elapsed="..tostring(now - lastReply), "cooldown="..tostring(SYNC_REPLY_COOLDOWN))
      return
    end
    self._syncReplyAt[replyKey] = now

    if reason == "invite_miss" and sender then
      self._inviteMissAt = self._inviteMissAt or {}
      local lastMiss = self._inviteMissAt[sender] or 0
      if (now - lastMiss) >= INVITE_MISS_COOLDOWN then
        self._inviteMissAt[sender] = now
        local guid = AQLoot.Identity:GetGuid(sender)
        if guid and self.presence and self.presence[guid]
          and self.presence[guid].state == AQLoot.Protocol.PRESENCE.OFFLINE
        then
          self.presence[guid].state = AQLoot.Protocol.PRESENCE.AWAITING
          self:UpdateRetryOfflineButton()
        end
      end
    end

    -- Targeted whisper for one or two holdouts. Never RAID-blast a fat
    -- snapshot for a single straggler -- but if enough distinct holdouts
    -- converge on us close together, individual whispers stop being cheap
    -- (see SYNC_FANOUT_THRESHOLD above).
    if sender then
      local wantAutoOpen = reason == "invite_miss" or reason == "client_wake" or reason == "open_client"

      local now2 = GetTime()
      if not self._syncFanoutWindowStart or (now2 - self._syncFanoutWindowStart) > SYNC_FANOUT_WINDOW then
        self._syncFanoutWindowStart = now2
        self._syncFanoutCount = 0
      end
      self._syncFanoutCount = (self._syncFanoutCount or 0) + 1

      if self._syncFanoutCount > SYNC_FANOUT_THRESHOLD then
        local nowBroadcast = GetTime()
        if self._lastFanoutBroadcastAt and (nowBroadcast - self._lastFanoutBroadcastAt) < SYNC_BROADCAST_COOLDOWN then
          -- A sustained flood (mass reconnect/reload) keeps re-crossing the
          -- fanout threshold in every fresh window -- a live-raid log showed
          -- this fire 5 near-duplicate broadcasts in 4 seconds. Anyone
          -- syncing within this cooldown of the last broadcast is already
          -- covered by it (or the next one shortly after); don't re-fire.
          AQLoot:Debug("SyncReqTrace fanout", "broadcast cooldown active, absorbing into recent broadcast",
            "elapsed="..tostring(nowBroadcast - self._lastFanoutBroadcastAt))
          return
        end
        self._lastFanoutBroadcastAt = nowBroadcast
        AQLoot:Debug("SyncReqTrace fanout", "downgrading to coalesced public snapshot",
          "count="..tostring(self._syncFanoutCount), "threshold="..tostring(SYNC_FANOUT_THRESHOLD))
        self:SchedulePublicSnapshot(wantAutoOpen)
        return
      end

      AQLoot:Debug("SyncReqTrace reply", "queuing targeted SESSION_SNAPSHOT", sender)
      self:QueueSyncReply(sender, wantAutoOpen, payload.knownItemRevision, payload.knownBidRevision)
    else
      -- Untargeted group wake: one coalesced RAID lean snapshot (rate-limited above).
      AQLoot:Debug("SyncReqTrace reply", "untargeted, scheduling coalesced RAID snapshot")
      self:SchedulePublicSnapshot()
    end
  else
    -- Late joiner during preload: catch them up without opening clients.
    if not sender then
      AQLoot:Debug("SyncReqTrace bail", "preload branch, no sender (untargeted)")
      return
    end
    local snapshot = session:BuildPublicSnapshot()
    snapshot.preload = true
    snapshot.autoOpen = false
    AQLoot:Debug("SyncReqTrace reply", "preload catch-up whisper", sender)
    AQLoot:WhisperProtocol(
      AQLoot.Protocol.COMMAND.SESSION_SNAPSHOT,
      session.sessionId,
      session.itemRevision,
      nil,
      snapshot,
      sender
    )
  end
end

function Master:OnProtocolViewRequest(sender, envelope)
  local want = envelope and envelope.payload and envelope.payload.want
  AQLoot:Debug("ViewReqTrace entry", "sender="..tostring(sender), "reqId="..tostring(envelope and envelope.sessionId),
    "ownId="..tostring(self.ownSession and self.ownSession.sessionId), "want="..tostring(want))

  if not envelope or not envelope.sessionId then
    AQLoot:Debug("ViewReqTrace bail", "no envelope/sessionId")
    return
  end
  if not self.ownSession then
    AQLoot:Debug("ViewReqTrace bail", "no ownSession")
    return
  end

  if envelope.sessionId ~= self.ownSession.sessionId then
    -- Same reasoning as OnProtocolSyncRequest: only recognized prior-own
    -- session IDs get redirected to whatever replaced them (e.g. their
    -- SESSION_END was missed in a comms gap) -- an ID we've never owned is
    -- routinely just another loot master's session and must stay silent.
    if not (self.priorOwnSessionIds and self.priorOwnSessionIds[envelope.sessionId]) then
      AQLoot:Debug("ViewReqTrace bail", "sessionId mismatch, not a recognized prior session", envelope.sessionId)
      return
    end
    -- A stale "I'm no longer viewing" (want=false) for a session that's
    -- already gone on our end has nothing left to revoke.
    if not want then
      AQLoot:Debug("ViewReqTrace bail", "stale want=false for dead prior session, nothing to revoke")
      return
    end
    AQLoot:Debug("ViewReqTrace redirect", "recognized prior session, redirecting to current",
      envelope.sessionId, "->", self.ownSession.sessionId)
  end

  if want then
    if not self:IsTrustedOfficer(sender) then
      AQLoot:Debug("ViewReqTrace decline", "not a guild officer", sender)
      AQLoot:Info("Denied session view request from", sender, "(guild officer access required).")
      self:DeclineViewRequest(sender)
      return
    end
    AQLoot:Debug("ViewReqTrace confirm", "guild officer, confirming view request", sender)
    self:ConfirmViewRequest(sender,
      envelope.payload and envelope.payload.knownItemRevision,
      envelope.payload and envelope.payload.knownBidRevision)
  else
    -- Fire-and-forget "I stopped viewing" -- update the viewer COUNTER
    -- only, no reply, no broadcast. Trust (IsTrustedOfficer) is never
    -- revocable state, so stopping viewing has nothing to revoke -- this
    -- also means re-entering later stays the instant local fast path
    -- (RequestToViewRemoteSession) instead of needing to be re-granted.
    AQLoot.GUI:HideViewConfirmation(sender)
    self.viewers[sender] = nil
    self:UpdateStatusText()
  end
end

function Master:EnterRemoteView(session)
  if not session or session:IsLocallyOwned() then return end
  if not self:IsTrustedOfficer(AQLoot.player) then
    AQLoot:Info("Only guild officers can view another loot master's session.")
    self:StopViewingRemoteSession()
    return
  end
  if session:GetItemCount() == 0 then
    self:StopViewingRemoteSession()
    return
  end

  self.session = session
  self.pendingViewRequestSessionId = nil

  AQLoot:HookMessageSystem(session, function(msg, hookedSession, ...)
    if hookedSession == self.session then
      self:OnViewedSessionMessage(hookedSession, msg, ...)
    end
  end)

  self:OnSessionChanged(session)
end

-- Called after a SESSION_SNAPSHOT lands (Client:OnProtocolSessionStart) to
-- see whether it just completed a pending view request. There's no grant/
-- revoke concept left to detect here (see Master.lua's viewerAcl-removal
-- comments) -- trust is IsTrustedOfficer, computed fresh and locally, never
-- narrowed by a message. This only ever moves a pending request forward
-- once the session actually has data to view.
function Master:RecheckPendingView(session)
  if not session or session:IsLocallyOwned() then return end
  if self.pendingViewRequestSessionId ~= session.sessionId then return end
  if session:GetItemCount() == 0 then return end
  self:EnterRemoteView(session)
end

function Master:OnClearButtonClicked()
  if self:IsViewingRemote() then
    self:StopViewingRemoteSession()
    return
  end

  local function doClear()
    local endedSessionId = self:PublishOwnedSessionEnd("cleared")
    if endedSessionId then
      AQLoot.client:OnProtocolSessionEnd(endedSessionId)
    end
    if AQLoot.tradeQueue and AQLoot.tradeQueue.ClearAllPending then
      AQLoot.tradeQueue:ClearAllPending()
    end
    AQLoot.client:BindOwnedSession(self.ownSession)
    self:OnSessionChanged(self.session)
    if AQLoot.rollPanel then
      if AQLoot.rollPanel.OnSessionCleared then
        AQLoot.rollPanel:OnSessionCleared()
      end
      if AQLoot.rollPanel.window and AQLoot.rollPanel.window:IsShown() then
        AQLoot.rollPanel:Refresh()
      else
        AQLoot.rollPanel:ScheduleRefresh()
      end
    end
  end

  if not AQLoot:GetPref("ConfirmClearSession", true) then
    doClear()
    return
  end

  StaticPopupDialogs["AQLOOT_CONFIRM_CLEAR"] = StaticPopupDialogs["AQLOOT_CONFIRM_CLEAR"] or {
    text = "Clear your entire loot session?\nThis ends the session for the raid.",
    button1 = "Yes",
    button2 = "No",
    OnAccept = function()
      if AQLoot.master then
        AQLoot.master:_ConfirmClearSession()
      end
    end,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    preferredIndex = 3,
  }
  self._pendingClearFn = doClear
  StaticPopup_Show("AQLOOT_CONFIRM_CLEAR")
end

function Master:_ConfirmClearSession()
  local fn = self._pendingClearFn
  self._pendingClearFn = nil
  if fn then fn() end
end

function Master:AddAllTradeableItems()
  if self:IsViewingRemote() then
    AQLoot:Info("Items can't be added while viewing another session.")
    return
  end

  local added, already, skipped = 0, 0, 0
  local firstBag = Enum.BagIndex.Backpack
  local lastBag = Enum.BagIndex.ReagentBag

  -- Add All is a one-shot end-of-raid bulk add, not the gradual alt-click
  -- drip-feed warming exists for -- see Master:OnAddItem's noWarmItemIds
  -- branch. Flag lives only for the duration of this loop.
  self.suppressWarmForAddAll = true

  -- Match TradeTimers bag range. Trade timer alone is enough (class does not matter).
  for bag = firstBag, lastBag do
    for slot = 1, GetContainerNumSlots(bag) or 0 do
      local item = AQLoot.Item:CreateFromContainer(bag, slot)
      if item and item:IsTradeable() then
        -- Loot-trade window implies bind-on-pickup trade window; keep Session checks happy.
        item.isBound = true
        if self.ownSession:Contains(item) then
          already = already + 1
        elseif self.ownSession:AddItem(item, nil, true) then
          added = added + 1
        else
          skipped = skipped + 1
        end
      end
    end
  end

  self.suppressWarmForAddAll = nil
  if AQLoot.rollPanel then AQLoot.rollPanel:ScheduleRefresh() end
  -- One refresh for the whole batch now that suppression is lifted --
  -- see the comment in OnAddItem for why this isn't called per-item above.
  self:UpdatePreloadProgress()

  if added > 0 then
    AQLoot:Info(string.format("Added %d item%s with loot timers to the session", added, added == 1 and "" or "s"))
  elseif already > 0 then
    AQLoot:Info(string.format(
      "All %d loot-timer item%s already in the session.",
      already,
      already == 1 and "" or "s"
    ))
  else
    AQLoot:Info("No new items with loot timers found in your bags")
  end
end

function Master:OnTradeOpened()
  -- The persistent trade queue owns trade-window population now.
  if AQLoot.tradeQueue then return end
  if not self.window or not TradeFrame:IsShown() then return end

  -- I guess trading acts like an NPC interaction
  local sender = AQLoot.Identity:GetUnitFullName("NPC")

  local items = self.ownSession:GetItemsAssignedToPlayer(sender)
  local itemCount = #items
  if itemCount == 0 then return end

  if InCombatLockdown() then
    AQLoot:Info("Auto-trading is disabled during combat.")
    return
  end

  local itemIdx, tradeIdx = 1, 1

  -- Add items to trade window
  while itemIdx <= itemCount and tradeIdx <= MAX_TRADABLE_ITEMS do
    local item = items[itemIdx]
    itemIdx = itemIdx + 1

    item:UpdateLocation()

    if item.location then
      -- Introducing a slight delay allows multiple tradeable soulbound items
      -- to be added to the window. No delay results in only 1
      local bag, slot = item.location:GetBagAndSlot()
      C_Timer.After((tradeIdx - 1) * 0.05, function()
        UseContainerItem(bag, slot)
      end)

      tradeIdx = tradeIdx + 1
    end
  end
end

function Master:OnSessionChanged(session, index)
  self:UpdateSessionDropdown()
  if session ~= self.session then return end

  self:UpdateStatusText()
  -- Coalesce with OnAddItem/OnDeleteItem so ADD_ITEM + ON_CHANGE is one redraw.
  self:ScheduleReloadTable()
end

function Master:OnViewedSessionMessage(session, msg, ...)
  if msg == AQLoot.MESSAGE.ADD_ITEM then
    self:OnAddItem(session, ...)
  elseif msg == AQLoot.MESSAGE.DELETE_ITEM then
    self:OnDeleteItem(session, ...)
  elseif msg == AQLoot.MESSAGE.BID_ITEM
    or msg == AQLoot.MESSAGE.BID_GEAR
    or msg == AQLoot.MESSAGE.ASSIGN_ITEM
    or msg == AQLoot.MESSAGE.REOPEN_ITEM
  then
    self:ReloadItem(session, ...)
  elseif msg == AQLoot.MESSAGE.ON_CHANGE then
    self:OnSessionChanged(session, ...)
  end
end

function Master:OnLootMessage(text, ...)
  if not AQLoot:GetPref("AutoAdd") then return end -- Skip if pref not set

  local player = select(4, ... )
  if player ~= AQLoot.player then return end

  local itemLink = text:match(LOOT_ITEM_SELF:sub(1, -4)..".*(|c[^|]+|Hitem:.+|r)")
  if not itemLink then return end

  local item = AQLoot.Item:CreateForLink(itemLink)
  local minQuality = tonumber(AQLoot:GetPref("AutoAddQuality", 4)) or 4
  if item.quality and item.quality >= minQuality then
    table.insert(self.pendingAutoAddedItems, item)
  end
end

function Master:ScheduleInventoryUpdate()
  if self.inventoryUpdateHandle and self.inventoryUpdateHandle.Cancel then
    self.inventoryUpdateHandle:Cancel()
  end
  -- Coalesce bag bursts; 0.001 previously scheduled N full scans per loot storm.
  self.inventoryUpdateHandle = C_Timer.NewTimer(0.35, function()
    self.inventoryUpdateHandle = nil
    self:OnInventoryUpdate()
  end)
end

function Master:OnInventoryUpdate()
  -- One bag walk for AutoRemove's per-item UpdateLocation calls.
  if AQLoot.Item.InvalidateBagGuidIndex then
    AQLoot.Item:InvalidateBagGuidIndex()
  end
  if AQLoot.Item.EnsureBagGuidIndex then
    AQLoot.Item:EnsureBagGuidIndex()
  end

  if AQLoot:GetPref("AutoAdd") then
    self:ProcessAutoAddedItems()
  end

  if AQLoot:GetPref("AutoRemove", true) then
    self.ownSession:RemoveItemsWithoutLocation()
  end

  if AQLoot.Item.InvalidateBagGuidIndex then
    AQLoot.Item:InvalidateBagGuidIndex()
  end
end

-- Alt+click an item link in chat to add it to the session, for unique items
-- someone else is holding (an alt/second looter) rather than sitting in the
-- master's own bags -- there's no bag/slot/guid to get for those, so this
-- builds a placeholder Item straight from the link (Item:CreateForLink
-- already leaves isBound false / no location, same as the wire-format items
-- Protocol.lua decodes from remote sessions), skipping the soulbound-confirm
-- branch FinishAddItem's bag-click sibling uses below. Award/bid/history all
-- run unchanged; only auto-trade doesn't apply, same as it wouldn't for any
-- item the master doesn't physically hold.
function Master:SetItemRef(link, text, button)
  if not IsAltKeyDown() or button ~= "LeftButton" then return end
  if not link or not link:match("^item:") then return end
  -- Chat-link add only while the ML window is open, same gate as the bag alt-click path.
  if not self.window or not self.window:IsShown() then return end

  local item = AQLoot.Item:CreateForLink(text)
  if not item then return end

  self:ShowItemHolderMenu(item)
end

-- A chat-link add has no bag/slot of its own -- unlike the bag-click path,
-- there's no way to infer who actually looted it, so ask. Picking a holder
-- here is what lets TradeQueue later route the winner's trade prompt at the
-- right person instead of assuming the session owner always has it.
function Master:ShowItemHolderMenu(item)
  if not self.window then
    -- No window to anchor to (not built yet) -- still must not drop the add
    -- on the floor, same as the no-candidates case below.
    AQLoot:Info("The holder-picker menu is unavailable right now -- defaulting to you.")
    item:SetHolder(AQLoot.Identity:GetLocalFullName() or AQLoot.player)
    self:FinishAddItem(item)
    return
  end

  local candidates = {}
  AQLoot.Identity:ForEachRoster(function(_, entry)
    if entry and entry.fullName then
      candidates[#candidates + 1] = entry
    end
  end)
  table.sort(candidates, function(a, b)
    return (a.shortName or a.fullName) < (b.shortName or b.fullName)
  end)

  if #candidates == 0 then
    AQLoot:Info("No raid roster available to pick a holder from -- defaulting to you.")
    item:SetHolder(AQLoot.Identity:GetLocalFullName() or AQLoot.player)
    self:FinishAddItem(item)
    return
  end

  local menu = {
    { text = "Who is holding "..(item.link or "this item").."?", isTitle = true, notCheckable = true },
  }
  for _, candidate in ipairs(candidates) do
    local candidateName = candidate.fullName
    menu[#menu + 1] = {
      text = candidate.shortName or candidateName,
      notCheckable = true,
      func = function()
        CloseDropDownMenus()
        item:SetHolder(candidateName)
        self:FinishAddItem(item)
      end,
    }
  end

  AQLoot.GUI:ShowContextMenu(self.window.frame, menu)
end

function Master:ContainerFrameItemButton_OnModifiedClick(button, type)
  if not IsAltKeyDown() or type ~= "LeftButton" then return end
  -- Bag alt-click works while either /aqlm or /aqpanel is open.
  local panelShown = AQLoot.rollPanel and AQLoot.rollPanel.window and AQLoot.rollPanel.window:IsShown()
  if (not self.window or not self.window:IsShown()) and not panelShown then return end

  local bag = button:GetBagID()
  local slot = button:GetID()
  local item = AQLoot.Item:CreateFromContainer(bag, slot)
  if not item then return end

  if item.isBound and not item:IsTradeable() then
    self:ConfirmSoulboundAdd(item)
    return
  end

  self:FinishAddItem(item)
  if AQLoot.rollPanel then AQLoot.rollPanel:ScheduleRefresh() end
end

-- Shared by the direct (tradeable) path above and ConfirmSoulboundAdd's
-- OnAccept below -- actually adds the item and drives the same UI refresh.
function Master:FinishAddItem(item, allowSoulbound)
  -- Default holder to whoever's adding it (the normal bag-item case). A
  -- chat-link add (ShowItemHolderMenu) already set this explicitly before
  -- calling here, so don't stomp a real pick.
  if item.GetHolder and not item:GetHolder() then
    item:SetHolder(AQLoot.Identity:GetLocalFullName() or AQLoot.player)
  end

  local added, itemId, revision = self.ownSession:AddItem(item, nil, nil, allowSoulbound)
  if added then
    -- FireMessage(ADD_ITEM)'s registered callback has been observed, via
    -- extensive live diagnosis, to silently never fire for sessions restored
    -- via Recovery -- registration and Fire's own dispatch precondition were
    -- both verified correct, but the handler still never runs. Root cause
    -- not identified; call OnAddItem directly instead of depending on that
    -- delivery, same as the earlier sidebar-refresh fix in this function.
    local index = self.ownSession:GetIndexOfItemId(itemId)
    self:OnAddItem(self.ownSession, index, item, itemId, revision)
    if AQLoot.rollPanel and AQLoot.rollPanel.window and AQLoot.rollPanel.window:IsShown() then
      AQLoot.rollPanel:Refresh()
    end
  end
end

-- A soulbound (no trade window left) item can't actually be handed to
-- whoever "wins" it -- alt-click still allows adding one anyway, for
-- record-keeping/loot-council tracking purposes, but only after an
-- explicit per-item confirmation. Mirrors the AQLOOT_CONFIRM_CLEAR pattern
-- just above (single master-only confirmation, not the multi-sender
-- queued view-request popup in GUI.lua).
function Master:ConfirmSoulboundAdd(item)
  StaticPopupDialogs["AQLOOT_CONFIRM_SOULBOUND_ADD"] = StaticPopupDialogs["AQLOOT_CONFIRM_SOULBOUND_ADD"] or {
    text = "%s is a soulbound item. Are you sure?",
    button1 = "Yes",
    button2 = "No",
    OnAccept = function()
      local pending = AQLoot.master and AQLoot.master._pendingSoulboundItem
      if pending then
        AQLoot.master:FinishAddItem(pending, true)
      end
    end,
    OnHide = function()
      if AQLoot.master then AQLoot.master._pendingSoulboundItem = nil end
    end,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    preferredIndex = 3,
  }
  self._pendingSoulboundItem = item
  StaticPopup_Show("AQLOOT_CONFIRM_SOULBOUND_ADD", item.link or item.name)
end
