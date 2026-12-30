local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")

local TradeQueue = {}
TradeQueue.__index = TradeQueue
RqLoot.TradeQueue = TradeQueue

local pairs, ipairs, setmetatable, table, time, tonumber = pairs, ipairs, setmetatable, table, time, tonumber
local string = string

local C_Item, C_Timer, CreateFrame, GameTooltip, UIParent = C_Item, C_Timer, CreateFrame, GameTooltip, UIParent
local GetTime = GetTime
local ItemLocation, InCombatLockdown = ItemLocation, InCombatLockdown
local GetContainerNumSlots = C_Container.GetContainerNumSlots
local GetContainerItemLink = C_Container.GetContainerItemLink
local GetContainerItemInfo = C_Container.GetContainerItemInfo
local PickupContainerItem = C_Container.PickupContainerItem
local SplitContainerItem = C_Container.SplitContainerItem
local FIRST_BAG = Enum.BagIndex.Backpack
local LAST_BAG = Enum.BagIndex.ReagentBag
local MAX_ITEMS_IN_TRADE = (MAX_TRADE_ITEMS or 7) - 1

-- RCLootCouncil TradeUI layout
local ROW_HEIGHT = 30
local VISIBLE_ROWS = 5
local COL = {
  icon = 30,
  link = 140,
  arrow = 25,
  recipient = 110,
  trade = 50,
  delete = 16,
}
local CONTENT_WIDTH = COL.icon + COL.link + COL.arrow + COL.recipient + COL.trade + COL.delete + 20
local FRAME_HEIGHT = 52 + ROW_HEIGHT * VISIBLE_ROWS + 36
local MIN_FRAME_WIDTH = CONTENT_WIDTH + 20
local MIN_FRAME_HEIGHT = 52 + ROW_HEIGHT * 2 + 36
local MAX_FRAME_HEIGHT = 52 + ROW_HEIGHT * 30 + 36

-- Same collapse-to-a-header-strip behavior as every other rclcSkin window
-- (GUI.lua's CreateWindow), reimplemented by hand here since this window is
-- a hand-built frame rather than an AceGUI one.
local MINIMIZED_HEIGHT = 26
local MINIMIZED_WIDTH_PADDING = 20
local DOUBLE_CLICK_SECONDS = 0.4

-- Survive reload/zone: bags often look empty briefly. Never prune on a short blip.
local MISSING_GRACE = 45
local BAGS_READY_DELAY = 3
local ZERO_TIMER_CONFIRM = 3
local TIMER_SAMPLE_PERIOD = 15

local TRADE_COLORS = {
  red = { 1, 0, 0, 1 },
  yellow = { 1, 1, 0, 1 },
  green = { 0, 1, 0, 1 },
}

local function NowServer()
  return GetServerTime()
end

local function NowClient()
  return GetTime()
end

local function QueueDB()
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = {} end
  if type(AntiquityLootCharDB.tradeQueue) ~= "table" then AntiquityLootCharDB.tradeQueue = {} end
  return AntiquityLootCharDB.tradeQueue
end

local function QueueUiDB()
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = {} end
  if type(AntiquityLootCharDB.tradeQueueUi) ~= "table" then
    AntiquityLootCharDB.tradeQueueUi = { userHidden = true }
  end
  return AntiquityLootCharDB.tradeQueueUi
end

local function ShortName(name)
  if not name then return nil end
  return RqLoot.Identity:GetShortName(name) or name
end

local function SamePlayer(left, right)
  return left and right and RqLoot.Identity:IsSamePlayer(left, right)
end

local function FormatRemaining(seconds)
  seconds = math.max(0, tonumber(seconds) or 0)
  if seconds >= 3600 then
    return string.format("%dh %02dm", math.floor(seconds / 3600), math.floor((seconds % 3600) / 60))
  end
  return string.format("%dm", math.floor(seconds / 60))
end

function TradeQueue:Create()
  local ui = QueueUiDB()
  local module = {
    db = QueueDB(),
    rows = {},
    userHidden = ui.userHidden and true or false,
    bagsReady = false,
    tradeTarget = nil,
    tradedLinks = {},
    tradedTargetLinks = {},
    pendingAutoFill = {},
  }
  setmetatable(module, TradeQueue)

  -- Entries live in AntiquityLootCharDB independently of loot sessions. Only drop
  -- clearly corrupt rows; keep expiresAtServer across reload.
  for key, entry in pairs(module.db) do
    if type(entry) ~= "table" or not entry.link or not entry.winner then
      module.db[key] = nil
    else
      entry.timerSampledAt = nil
      entry.tradeExpiresAt = nil
      entry.missingSince = nil
      entry.zeroTimerStreak = nil
    end
  end

  local events = CreateFrame("Frame")
  events:RegisterEvent("PLAYER_ENTERING_WORLD")
  events:RegisterEvent("BAG_UPDATE")
  pcall(events.RegisterEvent, events, "BAG_UPDATE_DELAYED")
  events:RegisterEvent("TRADE_SHOW")
  events:RegisterEvent("TRADE_CLOSED")
  events:RegisterEvent("TRADE_ACCEPT_UPDATE")
  events:RegisterEvent("UI_INFO_MESSAGE")
  events:SetScript("OnEvent", function(_, event, ...)
    if event == "PLAYER_ENTERING_WORLD" then
      module:OnEnteringWorld()
    elseif event == "BAG_UPDATE" or event == "BAG_UPDATE_DELAYED" then
      module:ScheduleRefresh()
    elseif event == "TRADE_SHOW" then
      module:OnTradeShow()
    elseif event == "TRADE_CLOSED" then
      -- Confirmed via TradeCompleteTrace: TRADE_CLOSED fires BEFORE
      -- UI_INFO_MESSAGE's TRADE_COMPLETE on completed trades, so wiping
      -- tradeTarget/tradedLinks here synchronously erased the data
      -- OnInfoMessage needed before it ever ran (removed 0 of 0, every
      -- time). Defer the wipe by one frame so a same-instant completion
      -- message still has intact state to consume; OnInfoMessage already
      -- clears these itself when it runs, so this deferred wipe is a
      -- harmless no-op in that case and only matters for a genuinely
      -- cancelled/failed trade (no completion message ever arrives).
      RqLoot:Debug("TradeCompleteTrace TRADE_CLOSED wiping state")
      C_Timer.After(0, function()
        module.tradeTarget = nil
        module.tradedLinks = {}
        module.tradedTargetLinks = {}
        module.pendingAutoFill = {}
        module:Refresh()
      end)
    elseif event == "TRADE_ACCEPT_UPDATE" then
      module:CaptureTradeLinks(...)
    elseif event == "UI_INFO_MESSAGE" then
      module:OnInfoMessage(...)
    end
  end)
  module.eventFrame = events

  -- First boot may miss PLAYER_ENTERING_WORLD if it already fired.
  module:OnEnteringWorld()
  return module
end

function TradeQueue:OnEnteringWorld()
  self.bagsReady = false
  if self.bagsReadyHandle and self.bagsReadyHandle.Cancel then
    self.bagsReadyHandle:Cancel()
  end
  self.bagsReadyHandle = C_Timer.NewTimer(BAGS_READY_DELAY, function()
    self.bagsReadyHandle = nil
    self.bagsReady = true
    self:Reconcile()
    -- Re-open the list after reload/zone if the user had it open and items remain.
    if RqLoot:CanAccessLootMaster() and self:GetCount() > 0 and not self.userHidden then
      self:Show(false)
    end
  end)
end

function TradeQueue:SetUserHidden(hidden)
  self.userHidden = hidden and true or false
  QueueUiDB().userHidden = self.userHidden
end

function TradeQueue:GetEntries()
  local entries = {}
  for key, entry in pairs(self.db) do
    if type(entry) == "table" then
      entry.key = key
      entries[#entries + 1] = entry
    end
  end
  table.sort(entries, function(a, b)
    if (a.assignedAt or 0) ~= (b.assignedAt or 0) then
      return (a.assignedAt or 0) < (b.assignedAt or 0)
    end
    return (a.link or "") < (b.link or "")
  end)
  return entries
end

function TradeQueue:GetCount()
  local count = 0
  for _ in pairs(self.db) do count = count + 1 end
  return count
end

function TradeQueue:FindBagSlot(entry, reserved)
  if not entry then return end
  if type(entry.bag) == "number" and type(entry.slot) == "number" then
    local slotKey = entry.bag..":"..entry.slot
    if not reserved or not reserved[slotKey] then
      local cachedLocation = ItemLocation:CreateFromBagAndSlot(entry.bag, entry.slot)
      if C_Item.DoesItemExist(cachedLocation) then
        local cachedGuid = C_Item.GetItemGUID(cachedLocation)
        local cachedLink = GetContainerItemLink(entry.bag, entry.slot)
        if (entry.guid and cachedGuid == entry.guid)
          or (not entry.guid and entry.link and cachedLink == entry.link)
        then
          return entry.bag, entry.slot, cachedLink
        end
      end
    end
  end

  local location = ItemLocation:CreateEmpty()
  for bag = FIRST_BAG, LAST_BAG do
    for slot = 1, GetContainerNumSlots(bag) or 0 do
      local slotKey = bag..":"..slot
      if not reserved or not reserved[slotKey] then
        location:SetBagAndSlot(bag, slot)
        if C_Item.DoesItemExist(location) then
          local guid = C_Item.GetItemGUID(location)
          local link = GetContainerItemLink(bag, slot)
          if (entry.guid and guid == entry.guid)
            or (not entry.guid and entry.link and link == entry.link)
          then
            return bag, slot, link
          end
        end
      end
    end
  end
end

-- Every guid already claimed by a queue entry sharing this link -- an entry
-- resolved earlier in the same batch of awards is ground truth for "that
-- physical slot is taken," so a later duplicate's scan below must not
-- re-claim it.
function TradeQueue:GetClaimedGuidsForLink(link)
  local claimed = {}
  if not link then return claimed end
  for _, entry in pairs(self.db) do
    if entry.link == link and entry.guid then
      claimed[entry.guid] = true
    end
  end
  return claimed
end

-- Full bag scan for a slot matching `link` whose guid isn't already spoken
-- for by a sibling queue entry (see GetClaimedGuidsForLink). This is the
-- ONLY way to tell two physically identical items apart when the item
-- object never had live bag data of its own (chat-link add, or anything
-- reconstructed off the wire) -- item.location was never set, so the
-- ordinary UpdateLocation path in OnItemAssigned has nothing to work from.
-- Returns nil if every matching slot's guid is already claimed -- WoW
-- itself stacked the duplicates into one slot (one shared client-side
-- guid), which is genuinely unresolvable by scanning and must be surfaced,
-- not guessed at.
function TradeQueue:FindUnclaimedGuidByLink(link, excludeGuids)
  if not link then return nil end
  local location = ItemLocation:CreateEmpty()
  for bag = FIRST_BAG, LAST_BAG do
    for slot = 1, GetContainerNumSlots(bag) or 0 do
      location:SetBagAndSlot(bag, slot)
      if C_Item.DoesItemExist(location) then
        local candidateLink = GetContainerItemLink(bag, slot)
        if candidateLink == link then
          local candidateGuid = C_Item.GetItemGUID(location)
          if candidateGuid and not excludeGuids[candidateGuid] then
            return candidateGuid
          end
        end
      end
    end
  end
  return nil
end

-- C_Container.GetContainerItemInfo returns a single info table (stackCount
-- field).
local function GetStackCountAt(bag, slot)
  local info = GetContainerItemInfo(bag, slot)
  return info and info.stackCount or 1
end

-- holder is whoever physically has the item -- normally the session owner,
-- but can be a different raider for a chat-link add (see Item:GetHolder).
-- Three roles fall out of comparing holder/winner/local player, and this is
-- the single place all of them get decided:
--   holder == winner            -> nobody needs to trade anybody (this is
--                                   the general form of "ML awards himself,"
--                                   but applies just as well to any holder).
--   holder == me, winner ~= me  -> OUTGOING: I have it, queue it with the
--                                   bag-scan/auto-fill machinery below.
--   winner == me, holder ~= me  -> INCOMING: I'm owed it, just a reminder +
--                                   one-click InitiateTrade(holder), no bag
--                                   data to find since I don't have it yet.
--   neither is me                -> not my trade, nothing to track.
function TradeQueue:OnItemAssigned(session, item, winner, reason, holder)
  if not session or not item or not winner then return end
  for key, entry in pairs(self.db) do
    if entry.sessionId == session.sessionId and entry.itemId == item.itemId then
      self.db[key] = nil
    end
  end

  local localName = RqLoot.Identity:GetLocalFullName() or RqLoot.player
  holder = holder or session.ownerName or session.owner

  if SamePlayer(holder, winner) then
    self:Refresh()
    return
  end

  local isHolder = SamePlayer(holder, localName)
  local isWinner = SamePlayer(winner, localName)
  if not isHolder and not isWinner then
    self:Refresh()
    return
  end

  local direction = isHolder and "outgoing" or "incoming"
  local counterparty = isHolder and winner or holder

  local guid, key, ambiguousDuplicate
  if direction == "outgoing" then
    -- Only the holder's own client ever has real bag data for this item.
    if item.UpdateLocation then item:UpdateLocation() end
    guid = item.guid

    -- item.location (and therefore the UpdateLocation path above) only
    -- ever resolves for an item that came from THIS client's own live bag
    -- scan at add time -- a chat-link add or anything reconstructed off
    -- the wire never had a location to begin with, so that path has
    -- nothing to fall back to. Do a fresh, claim-aware bag scan by link
    -- instead: skip any slot whose guid a sibling entry (an identical
    -- token already queued this batch) has already claimed, so two
    -- duplicates can never resolve to the same physical slot.
    if not guid and item.link then
      local claimed = self:GetClaimedGuidsForLink(item.link)
      guid = self:FindUnclaimedGuidByLink(item.link, claimed)
      if guid then
        item.guid = guid
      else
        -- Every slot matching this link is already claimed -- WoW itself
        -- stacked the duplicates into one bag slot (one shared guid), so
        -- there is genuinely no way to tell them apart by scanning.
        -- Surface it instead of silently guessing via link (OnTradeShow
        -- checks this flag before trusting a link match).
        ambiguousDuplicate = true
      end
    end
  end
  key = guid or table.concat({ session.sessionId or "session", item.itemId or item.id or "item" }, ":")

  -- sessionId is informational only; entries outlive SESSION_END / Clear All.
  self.db[key] = {
    guid = guid,
    link = item.link,
    texture = item.texture,
    winner = RqLoot.Identity:GetFullName(winner) or winner,
    counterparty = RqLoot.Identity:GetFullName(counterparty) or counterparty,
    direction = direction,
    sessionId = session.sessionId,
    itemId = item.itemId,
    reason = reason or RqLoot.Protocol.ASSIGNMENT.STANDARD,
    assignedAt = NowServer(),
    ambiguousDuplicate = ambiguousDuplicate,
  }

  self:Reconcile()
  if RqLoot:CanAccessLootMaster() then
    self:SetUserHidden(false)
    self:Show()
  end
end

-- Re-open: same "clear any existing entry for this session+item" step
-- OnItemAssigned already does before recording a new award, just without
-- the new-entry part -- there's no new winner to queue a trade for.
function TradeQueue:OnItemReopened(session, item)
  if not session or not item then return end
  local changed = false
  for key, entry in pairs(self.db) do
    if entry.sessionId == session.sessionId and entry.itemId == item.itemId then
      self.db[key] = nil
      changed = true
    end
  end
  if changed then
    self:Reconcile()
    self:Refresh()
  end
end

function TradeQueue:Remove(key)
  if key then self.db[key] = nil end
  self:Refresh()
end

function TradeQueue:ScheduleRefresh()
  if self.refreshHandle and self.refreshHandle.Cancel then self.refreshHandle:Cancel() end
  self.refreshHandle = C_Timer.NewTimer(0.35, function()
    self.refreshHandle = nil
    self:Reconcile()
  end)
end

-- Update persisted trade-timer state. Returns true when the entry should be dropped
-- because the loot trade window has closed (timer ran out / item bound).
function TradeQueue:UpdateTradeExpiry(entry, bag, slot)
  if not entry or not bag or not slot then return false end

  local serverNow = NowServer()
  if entry.expiresAtServer and serverNow >= entry.expiresAtServer then
    return true
  end

  local clientNow = NowClient()
  if entry.timerSampledAt and clientNow - entry.timerSampledAt < TIMER_SAMPLE_PERIOD then
    return false
  end

  local remaining = RqLoot.Item.GetContainerTradeTimeRemaining(bag, slot)
  entry.timerSampledAt = clientNow

  if remaining == 0 then
    -- Keep a known future expiry if the tooltip is empty/not ready yet.
    if entry.expiresAtServer and serverNow < entry.expiresAtServer then
      return false
    end
    entry.zeroTimerStreak = (entry.zeroTimerStreak or 0) + 1
    if entry.zeroTimerStreak < ZERO_TIMER_CONFIRM then
      return false
    end
    -- Confirmed repeatedly at 0 → bound / trade timer elapsed.
    return true
  end

  entry.zeroTimerStreak = nil
  if remaining >= 17999 then
    entry.noTradeExpiry = true
    entry.expiresAtServer = nil
    entry.tradeExpiresAt = nil
    return false
  end

  entry.noTradeExpiry = false
  entry.expiresAtServer = serverNow + remaining
  entry.tradeExpiresAt = clientNow + remaining
  return false
end

function TradeQueue:Reconcile()
  local now = NowClient()
  local serverNow = NowServer()
  local changed = false

  for key, entry in pairs(self.db) do
    -- An incoming entry has nothing in MY bags to find by design -- I'm the
    -- winner, not the holder, so there's no bag/slot until the trade
    -- actually happens. Skip the whole bag-presence check for these, or the
    -- MISSING_GRACE branch below would silently prune every one of them
    -- ~45s after they're created, long before anyone's had a chance to
    -- trade. They only ever leave the queue via OnInfoMessage (traded) or
    -- OnItemReopened (un-awarded) or an explicit user Remove.
    if entry.direction == "incoming" then
      -- no-op: nothing to reconcile against bags for this entry
    -- Absolute timer from a prior sample survives reload/instance change.
    elseif entry.expiresAtServer and serverNow >= entry.expiresAtServer then
      self.db[key] = nil
      changed = true
    else
      local bag, slot = self:FindBagSlot(entry)
      if bag then
        entry.bag, entry.slot = bag, slot
        entry.missingSince = nil
        if self:UpdateTradeExpiry(entry, bag, slot) then
          self.db[key] = nil
          changed = true
        end
      elseif not self.bagsReady then
        -- Inventory not trustworthy yet (reload / loading screen / instance).
        entry.missingSince = nil
      elseif not entry.missingSince then
        entry.missingSince = now
      elseif now - entry.missingSince > MISSING_GRACE then
        -- Item truly left bags (traded outside our complete event, destroyed, etc.).
        self.db[key] = nil
        changed = true
      end
    end
  end

  if changed or self.frame then self:Refresh() end
end

function TradeQueue:GetTradeTarget()
  -- Unit name first: its two-part shape is known on Forever, while what the
  -- trade frame's recipient label shows there is not.
  local text = RqLoot.Identity:GetUnitFullName("NPC")
  if not text or text == "" then
    text = TradeFrameRecipientNameText:GetText()
    if text and text ~= "" then
      text = text:gsub("%(%*%)", ""):gsub("%s+$", "")
    end
  end
  return text and (RqLoot.Identity:GetFullName(text) or text) or nil
end

function TradeQueue:GetTradeTimeText(entry, bag, slot)
  if not bag or not slot then return "|cffff6868Missing|r" end
  self:UpdateTradeExpiry(entry, bag, slot)
  if entry.noTradeExpiry then return "Tradable" end
  local serverNow = NowServer()
  if entry.expiresAtServer then
    return FormatRemaining(math.max(0, entry.expiresAtServer - serverNow))
  end
  local now = NowClient()
  return FormatRemaining(math.max(0, (entry.tradeExpiresAt or now) - now))
end

function TradeQueue:GetTradeLabelColor(target)
  if InCombatLockdown() then
    return TRADE_COLORS.yellow
  end
  local short = ShortName(target)
  if short and CheckInteractDistance(short, 2) then
    return TRADE_COLORS.green
  end
  return TRADE_COLORS.red
end

function TradeQueue:StartTrade(entry)
  if not entry or not entry.counterparty then
    RqLoot:Debug("TradeStartTrace bail", "no entry or no entry.counterparty")
    return
  end
  if InCombatLockdown() then
    RqLoot:Debug("TradeStartTrace bail", "in combat lockdown", entry.counterparty)
    RqLoot:Info("The trade list stays open in combat, but WoW blocks starting a trade.")
    return
  end

  -- entry.counterparty is already the full Name-Realm session identity (see
  -- Identity:GetFullName/GetShortName) -- InitiateTrade and
  -- CheckInteractDistance both resolve a specific unit, so they need that
  -- disambiguated form, not the short display name. Shortening it here used
  -- to make InitiateTrade fail to resolve a unit with zero feedback whenever
  -- the short name was ambiguous across a connected-realm cluster (a same
  -- name existing on more than one linked realm in the raid).
  local target = entry.counterparty
  RqLoot:Debug("TradeStartTrace attempt", "counterparty="..tostring(entry.counterparty), "target="..tostring(target),
    "link="..tostring(entry.link))
  if not CheckInteractDistance(target, 2) then
    RqLoot:Debug("TradeStartTrace bail", "not in interact range", target)
    RqLoot:Info(ShortName(entry.counterparty) or target, "is not in trade range.")
    return
  end
  self.lastAttemptedTarget = entry.counterparty
  RqLoot:Debug("TradeStartTrace InitiateTrade", target)
  InitiateTrade(target)
end

function TradeQueue:OnTradeShow()
  self.tradeTarget = self:GetTradeTarget() or self.lastAttemptedTarget
  self.tradedLinks = {}
  self.tradedTargetLinks = {}
  -- slot index -> db key, for whichever entries THIS trade window's
  -- auto-fill actually placed -- lets OnInfoMessage close out the exact
  -- entry a slot came from instead of guessing by link, which is
  -- ambiguous whenever two outgoing entries share a link (see
  -- OnItemAssigned's ambiguousDuplicate handling above).
  self.pendingAutoFill = {}
  RqLoot:Debug("TradeShowTrace entry", "resolvedTarget="..tostring(self.tradeTarget),
    "lastAttempted="..tostring(self.lastAttemptedTarget))
  if not self.tradeTarget then
    RqLoot:Debug("TradeShowTrace bail", "no trade target resolved")
    return
  end

  local reserved = {}
  local matches = {}
  for _, entry in ipairs(self:GetEntries()) do
    -- Auto-fill only ever applies to entries where I'M the one holding the
    -- item (outgoing) -- an incoming entry has nothing in my bags to place;
    -- whoever's holding it fills their own side when the trade opens, same
    -- as always. entry.direction ~= "incoming" also covers pre-upgrade
    -- entries with no direction field at all (they're all outgoing).
    if entry.direction ~= "incoming" and SamePlayer(entry.counterparty, self.tradeTarget) then
      if entry.ambiguousDuplicate then
        -- Can't tell this one apart from a sibling duplicate by guid or
        -- link (see OnItemAssigned) -- guessing here risks handing the
        -- wrong physical copy to the wrong person, so leave it for manual
        -- drag-and-drop instead.
        RqLoot:Debug("TradeShowTrace skipped, ambiguous duplicate, needs manual trade", entry.link, entry.counterparty)
      else
        local bag, slot = self:FindBagSlot(entry, reserved)
        if bag then
          reserved[bag..":"..slot] = true
          matches[#matches + 1] = { entry = entry, bag = bag, slot = slot }
        else
          RqLoot:Debug("TradeShowTrace no bag slot found for queued item", entry.link, entry.counterparty)
        end
      end
    end
  end
  RqLoot:Debug("TradeShowTrace matched", #matches, "item(s) for", self.tradeTarget)

  self.tradeSessionId = (self.tradeSessionId or 0) + 1
  local showId = self.tradeSessionId
  local expectedTarget = self.tradeTarget
  for index = 1, math.min(#matches, MAX_ITEMS_IN_TRADE) do
    local match = matches[index]
    C_Timer.After(index * 0.1, function()
      if not TradeFrame:IsShown() or self.tradeSessionId ~= showId or self.tradeTarget ~= expectedTarget then
        RqLoot:Debug("TradeShowTrace bail", "Trade window changed/closed before slot", index, "could be filled")
        return
      end
      local bag, slot = match.bag, match.slot
      local location = ItemLocation:CreateFromBagAndSlot(bag, slot)
      local currentGuid = C_Item.DoesItemExist(location) and C_Item.GetItemGUID(location)
      local currentLink = GetContainerItemLink(bag, slot)
      if match.entry.guid and currentGuid ~= match.entry.guid then
        RqLoot:Debug("TradeShowTrace bail", "item moved (guid mismatch)", match.entry.link, bag, slot)
        return
      end
      if not match.entry.guid and currentLink ~= match.entry.link then
        RqLoot:Debug("TradeShowTrace bail", "item moved (link mismatch)", match.entry.link, bag, slot)
        return
      end
      RqLoot:Debug("TradeShowTrace filling slot", index, match.entry.link, "bag="..tostring(bag), "slot="..tostring(slot))
      self.pendingAutoFill[index] = match.entry.key
      ClearCursor()
      -- An award is always exactly 1 of an item -- if this slot's stack
      -- holds more (e.g. two identical tokens the ML looted separately
      -- happened to merge into one stack), PickupContainerItem would lift
      -- the WHOLE stack and hand the winner every copy, not just theirs.
      -- Split off exactly 1 instead whenever the slot has more than that.
      local stackCount = GetStackCountAt(bag, slot)
      if stackCount and stackCount > 1 then
        SplitContainerItem(bag, slot, 1)
      else
        PickupContainerItem(bag, slot)
      end
      ClickTradeButton(index)
    end)
  end
  self:Refresh()
end

function TradeQueue:CaptureTradeLinks(playerAccepted, targetAccepted)
  RqLoot:Debug("TradeCompleteTrace CaptureTradeLinks", "playerAccepted="..tostring(playerAccepted),
    "targetAccepted="..tostring(targetAccepted))
  if playerAccepted ~= 1 and targetAccepted ~= 1 then return end
  self.tradedLinks = {}
  self.tradedTargetLinks = {}
  -- Indexed by trade-window slot number, holes and all (not compacted) --
  -- OnInfoMessage needs the real slot index to line up against
  -- pendingAutoFill (OnTradeShow), which is what lets it close out the
  -- exact queue entry a slot came from instead of guessing by link.
  local mineCount, theirsCount = 0, 0
  for slot = 1, MAX_ITEMS_IN_TRADE do
    local link = GetTradePlayerItemLink(slot)
    if link then
      self.tradedLinks[slot] = link
      mineCount = mineCount + 1
    end
    -- What the OTHER party placed -- what an incoming (I'm the winner)
    -- entry needs to detect completion against, since I never place
    -- anything myself for one of those.
    local targetLink = GetTradeTargetItemLink(slot)
    if targetLink then
      self.tradedTargetLinks[slot] = targetLink
      theirsCount = theirsCount + 1
    end
  end
  RqLoot:Debug("TradeCompleteTrace captured", mineCount, "mine,", theirsCount, "theirs")
end

function TradeQueue:OnInfoMessage(messageType)
  -- LE_GAME_ERR_TRADE_COMPLETE gates this entirely -- if that global isn't
  -- actually defined on this client, messageType would never match it and
  -- this function would silently no-op on every trade, which reads
  -- identically to "traded items never clear from the Trade UI" with no
  -- error anywhere. Tracing both sides so a real trade proves it one way
  -- or the other instead of guessing from code inspection alone.
  RqLoot:Debug("TradeCompleteTrace OnInfoMessage", "messageType="..tostring(messageType),
    "LE_GAME_ERR_TRADE_COMPLETE="..tostring(LE_GAME_ERR_TRADE_COMPLETE),
    "tradeTarget="..tostring(self.tradeTarget))
  if messageType ~= LE_GAME_ERR_TRADE_COMPLETE then return end

  local target = self.tradeTarget
  local pendingAutoFill = self.pendingAutoFill or {}
  local used = {}
  local removed = 0

  -- Outgoing entries close on what I placed. Prefer the exact db key THIS
  -- trade window's own auto-fill recorded for that slot (OnTradeShow) --
  -- unambiguous even when two outgoing entries share a link (see
  -- OnItemAssigned's claim-aware guid capture / ambiguousDuplicate). Only
  -- fall back to matching by link+counterparty for a slot nothing was
  -- auto-filled into -- i.e. something the user dragged in manually.
  for slot = 1, MAX_ITEMS_IN_TRADE do
    local link = self.tradedLinks and self.tradedLinks[slot]
    if link then
      local key = pendingAutoFill[slot]
      local queued = key and self.db[key] or nil
      if queued and not used[key] and queued.link == link then
        used[key] = true
        self.db[key] = nil
        removed = removed + 1
      else
        for dbKey, entry in pairs(self.db) do
          if not used[dbKey] and entry.direction ~= "incoming" and SamePlayer(entry.counterparty, target) and entry.link == link then
            used[dbKey] = true
            self.db[dbKey] = nil
            removed = removed + 1
            break
          end
        end
      end
    end
  end

  -- Incoming entries close on what the other party placed -- I never place
  -- anything myself for one of those, so there's no auto-fill slot to key
  -- off; link+counterparty matching is the only signal available.
  for slot = 1, MAX_ITEMS_IN_TRADE do
    local link = self.tradedTargetLinks and self.tradedTargetLinks[slot]
    if link then
      for dbKey, entry in pairs(self.db) do
        if not used[dbKey] and entry.direction == "incoming" and SamePlayer(entry.counterparty, target) and entry.link == link then
          used[dbKey] = true
          self.db[dbKey] = nil
          removed = removed + 1
          break
        end
      end
    end
  end

  RqLoot:Debug("TradeCompleteTrace removed", removed, "traded link(s) from queue.db")
  self.tradedLinks = {}
  self.tradedTargetLinks = {}
  self.pendingAutoFill = {}
  self:Refresh()
end

function TradeQueue:CreateRow(parent, index)
  local row = CreateFrame("Button", nil, parent)
  row:SetHeight(ROW_HEIGHT)
  row:EnableMouse(true)
  row:RegisterForClicks("AnyUp")

  local x = 0
  row.iconBtn = CreateFrame("Button", nil, row)
  row.iconBtn:SetSize(ROW_HEIGHT, ROW_HEIGHT)
  row.iconBtn:SetPoint("LEFT", x, 0)
  row.iconBtn:SetNormalTexture("Interface\\InventoryItems\\WoWUnknownItem01")
  x = x + COL.icon

  row.linkText = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.linkText:SetPoint("LEFT", x, 0)
  row.linkText:SetWidth(COL.link)
  row.linkText:SetJustifyH("LEFT")
  row.linkText:SetWordWrap(false)
  x = x + COL.link

  row.arrow = row:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  row.arrow:SetPoint("LEFT", x, 0)
  row.arrow:SetWidth(COL.arrow)
  row.arrow:SetJustifyH("CENTER")
  row.arrow:SetText("-->")
  x = x + COL.arrow

  row.recipient = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  row.recipient:SetPoint("LEFT", x, 0)
  row.recipient:SetWidth(COL.recipient)
  row.recipient:SetJustifyH("LEFT")
  row.recipient:SetWordWrap(false)
  x = x + COL.recipient

  row.tradeLabel = row:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  row.tradeLabel:SetPoint("LEFT", x, 0)
  row.tradeLabel:SetWidth(COL.trade)
  row.tradeLabel:SetJustifyH("CENTER")
  row.tradeLabel:SetText(TRADE or "TRADE")
  x = x + COL.trade

  row.remove = CreateFrame("Button", nil, row)
  row.remove:SetSize(COL.delete, ROW_HEIGHT / 2)
  row.remove:SetPoint("LEFT", x, 0)
  row.remove:SetNormalTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Up")
  row.remove:SetHighlightTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Highlight")
  row.remove:SetPushedTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Down")
  row.remove:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    GameTooltip:SetText("Double click to delete this entry.")
    GameTooltip:Show()
  end)
  row.remove:SetScript("OnLeave", function() GameTooltip:Hide() end)
  row.remove:SetScript("OnClick", function(button)
    if not row.entry then return end
    local now = GetTime()
    if button.lastClick and now - button.lastClick <= 0.5 then
      button.lastClick = nil
      self:Remove(row.entry.key)
    else
      button.lastClick = now
    end
  end)

  local function OnRowClick(_, mouseButton)
    if not row.entry then return end
    if IsModifiedClick() then
      HandleModifiedItemClick(row.entry.link)
    elseif mouseButton == "LeftButton" then
      self:StartTrade(row.entry)
    end
  end

  row:SetScript("OnClick", OnRowClick)
  row.iconBtn:SetScript("OnClick", OnRowClick)
  row.iconBtn:SetScript("OnEnter", function(button)
    if not row.entry then return end
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink(row.entry.link)
    GameTooltip:Show()
  end)
  row.iconBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)

  row:SetScript("OnEnter", function()
    if not row.entry then return end
    GameTooltip:SetOwner(row, "ANCHOR_CURSOR")
    GameTooltip:SetText("Click to trade with "..ShortName(row.entry.counterparty), 1, 1, 1)
    if row.copyGroupSize then
      GameTooltip:AddLine(string.format("Copy %d of %d", row.copyOrdinal, row.copyGroupSize), 0.8, 0.8, 0.8)
    end
    if row.entry.ambiguousDuplicate then
      -- Every bag slot matching this item's link was already claimed by a
      -- sibling copy (see TradeQueue:OnItemAssigned) -- WoW itself stacked
      -- the duplicates into one slot, so the addon genuinely can't tell
      -- them apart and won't auto-fill this one (OnTradeShow skips it).
      GameTooltip:AddLine("Ambiguous duplicate -- trade this one manually", 1, 0.3, 0.3)
    elseif row.entry.direction == "incoming" then
      -- Nothing in my bags to look up yet -- this item hasn't been traded
      -- to me. GetTradeTimeText's bag-based "Missing" wording is for an
      -- outgoing item that's unexpectedly gone; that's not the case here.
      GameTooltip:AddLine("Not yet received", 0.8, 0.8, 0.8)
    else
      local bag, slot = self:FindBagSlot(row.entry)
      GameTooltip:AddLine(self:GetTradeTimeText(row.entry, bag, slot), 0.8, 0.8, 0.8)
    end
    GameTooltip:Show()
  end)
  row:SetScript("OnLeave", function() GameTooltip:Hide() end)

  return row
end

function TradeQueue:CreateWindow()
  local frame = CreateFrame("Frame", "RqLootTradeQueue", UIParent, "BackdropTemplate")
  local savedWidth = math.max(MIN_FRAME_WIDTH, RqLoot:GetPref("TradeQueueWidth") or (CONTENT_WIDTH + 20))
  local savedHeight = math.max(MIN_FRAME_HEIGHT, math.min(MAX_FRAME_HEIGHT, RqLoot:GetPref("TradeQueueHeight") or FRAME_HEIGHT))
  frame:SetSize(savedWidth, savedHeight)
  frame:SetFrameStrata("DIALOG")
  frame:SetToplevel(true)
  frame:SetClampedToScreen(true)
  frame:SetMovable(true)
  frame:SetResizable(true)
  if frame.SetResizeBounds then -- WoW 10.0+
    frame:SetResizeBounds(MIN_FRAME_WIDTH, MIN_FRAME_HEIGHT)
  else
    frame:SetMinResize(MIN_FRAME_WIDTH, MIN_FRAME_HEIGHT)
  end
  frame:EnableMouse(true)
  frame:RegisterForDrag("LeftButton")
  frame:SetScript("OnDragStart", frame.StartMoving)
  frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
  RqLoot.GUI:ApplyRclcBackdrop(frame, true)

  -- Bottom-right resize grip, same affordance as TradeTimers (Gargul-style)
  -- and every AceGUI-based RqLoot window (GUI.lua's CreateWindow) -- this
  -- window is hand-built rather than AceGUI, so it's reimplemented by hand.
  local resize = CreateFrame("Button", "RqLootTradeQueueResize", frame)
  resize:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -3, 2)
  resize:SetSize(10, 10)
  resize:SetFrameLevel(500)

  local resizeTex = resize:CreateTexture(nil, "OVERLAY")
  resizeTex:SetAllPoints(resize)
  resizeTex:SetColorTexture(0.62, 0.86, 0.87, 0.40)

  resize:SetHitRectInsets(-6, -6, -6, -6)
  resize:SetScript("OnMouseDown", function(_, button)
    if button ~= "LeftButton" or self.minimized then return end
    frame:StartSizing("BOTTOMRIGHT")
  end)
  resize:SetScript("OnMouseUp", function()
    frame:StopMovingOrSizing()
    RqLoot:SetPref("TradeQueueWidth", math.floor(frame:GetWidth() + 0.5))
    RqLoot:SetPref("TradeQueueHeight", math.floor(frame:GetHeight() + 0.5))
  end)
  frame.resize = resize

  -- Ctrl+scroll rescale, same as every other RqLoot window (GUI:CreateWindow).
  -- Scale must be restored BEFORE the initial CENTER anchor below -- SetPoint's
  -- offset is interpreted in the frame's OWN scale, so restoring afterward
  -- would multiply the -300 offset by the saved scale instead of leaving it
  -- as a fixed 300 screen pixels.
  local MIN_SCALE, MAX_SCALE, SCALE_STEP = 0.6, 1.6, 0.05
  local scaleKey = "TradeQueueScale"
  local savedScale = RqLoot:GetPref(scaleKey)
  if savedScale then
    frame:SetScale(math.max(MIN_SCALE, math.min(MAX_SCALE, savedScale)))
  end
  local scale = frame:GetScale() or 1
  frame:SetPoint("CENTER", UIParent, "CENTER", -300 / scale, 0)
  RqLoot.GUI:AttachScaleHandler(frame, scaleKey, MIN_SCALE, MAX_SCALE, SCALE_STEP, false)

  local title = RqLoot.GUI:CreateTitlePill(frame, "AntiquityLoot Trade UI", 220)
  title:EnableMouse(true)
  title:RegisterForDrag("LeftButton")
  title:SetScript("OnDragStart", function() frame:StartMoving() end)
  title:SetScript("OnDragStop", function() frame:StopMovingOrSizing() end)
  frame.title = title

  local content = CreateFrame("Frame", nil, frame)
  content:SetPoint("TOPLEFT", 10, -20)
  content:SetPoint("BOTTOMRIGHT", -10, 36)
  frame.content = content

  local scroll = CreateFrame("ScrollFrame", nil, content)
  scroll:SetPoint("TOPLEFT", 0, 0)
  scroll:SetPoint("BOTTOMRIGHT", 0, 0)
  scroll:EnableMouseWheel(true)
  scroll:SetScript("OnMouseWheel", function(frameScroll, delta)
    -- The scrollframe sits on top of the outer frame, so it -- not the
    -- outer frame -- is what actually receives the wheel event. Forward
    -- ctrl+wheel up to the outer frame's rescale handler instead of also
    -- scrolling the list underneath it; plain scroll still hits the
    -- original list-scroll behavior untouched.
    if IsControlKeyDown() then
      local frameOnMouseWheel = frame:GetScript("OnMouseWheel")
      if frameOnMouseWheel then frameOnMouseWheel(frame, delta) end
      return
    end
    local maxScroll = math.max(0, frameScroll:GetVerticalScrollRange() or 0)
    frameScroll:SetVerticalScroll(math.max(0, math.min(maxScroll, frameScroll:GetVerticalScroll() - delta * ROW_HEIGHT)))
  end)
  local child = CreateFrame("Frame", nil, scroll)
  child:SetSize(CONTENT_WIDTH, ROW_HEIGHT)
  scroll:SetScrollChild(child)
  frame.scroll, frame.child = scroll, child

  local empty = child:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  empty:SetPoint("TOP", 0, -20)
  empty:SetText("Nothing waiting to be traded.")
  empty:SetTextColor(0.8, 0.85, 0.9)
  frame.empty = empty

  local close = RqLoot.GUI:CreateSkinnableButton(frame, CLOSE or "Close")
  close:SetSize(100, 25)
  close:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -10, 10)
  close:SetScript("OnClick", function() self:Hide(true) end)
  frame.closeBtn = close

  title:SetScript("OnEnter", function()
    GameTooltip:SetOwner(title, "ANCHOR_TOP")
    GameTooltip:SetText(self.minimized and "Double-click to maximize" or "Double-click to minimize")
    GameTooltip:Show()
  end)
  title:SetScript("OnLeave", function() GameTooltip:Hide() end)

  local lastPillClick = 0
  title:SetScript("OnMouseUp", function(_, button)
    if button ~= "LeftButton" then return end
    local now = GetTime()
    if now - lastPillClick < DOUBLE_CLICK_SECONDS then
      lastPillClick = 0
      self:ToggleMinimized()
    else
      lastPillClick = now
    end
  end)

  self.frame = frame

  if RqLoot:GetPref("TradeQueueMinimized", false) then
    self:SetMinimized(true)
  end

  return frame
end

-- Collapse to a thin header strip (content + close button hidden, size
-- pinned to the pill), same shape as GUI.lua's CreateWindow minimize.
function TradeQueue:SetMinimized(minimized)
  minimized = minimized and true or false
  if minimized == self.minimized then return end
  self.minimized = minimized
  RqLoot:SetPref("TradeQueueMinimized", minimized)

  local frame = self.frame
  if not frame then return end
  local titlePill = frame.title

  local centerX = frame:GetCenter()
  local top = frame:GetTop()

  if minimized then
    self.expandedWidth = frame:GetWidth()
    self.expandedHeight = frame:GetHeight()
    self._hiddenByMinimize = self._hiddenByMinimize or {}
    for i = #self._hiddenByMinimize, 1, -1 do self._hiddenByMinimize[i] = nil end
    for _, child in ipairs({ frame:GetChildren() }) do
      if child ~= titlePill and child:IsShown() then
        child:Hide()
        table.insert(self._hiddenByMinimize, child)
      end
    end
    frame:SetResizable(false)
    frame:SetSize(titlePill:GetWidth() + MINIMIZED_WIDTH_PADDING, MINIMIZED_HEIGHT)
  else
    for _, child in ipairs(self._hiddenByMinimize or {}) do
      child:Show()
    end
    self._hiddenByMinimize = nil
    frame:SetResizable(true)
    frame:SetSize(self.expandedWidth or (CONTENT_WIDTH + 20), self.expandedHeight or FRAME_HEIGHT)
  end

  if centerX and top then
    frame:ClearAllPoints()
    frame:SetPoint("TOP", UIParent, "BOTTOMLEFT", centerX, top)
  end
end

function TradeQueue:ToggleMinimized()
  self:SetMinimized(not self.minimized)
end

function TradeQueue:Refresh()
  if RqLoot.master and RqLoot.master.UpdateStatusText then
    RqLoot.master:UpdateStatusText()
  end
  if not self.frame then return end
  local entries = self:GetEntries()
  if self.frame.title and self.frame.title.text then
    self.frame.title.text:SetText(string.format("AntiquityLoot Trade UI (%d)", #entries))
  end
  self.frame.child:SetHeight(math.max(ROW_HEIGHT, #entries * ROW_HEIGHT))
  self.frame.empty:SetShown(#entries == 0)

  -- Two entries sharing a link are physically identical items (same real
  -- item, no per-drop unique suffix in TBC) -- label them "Copy #N" so a
  -- human can tell them apart in the list, ordered by itemId (Session's
  -- own stable, already-unique per-copy counter) so the numbering doesn't
  -- reshuffle on every refresh.
  local linkGroups = {}
  for _, entry in ipairs(entries) do
    if entry.link then
      linkGroups[entry.link] = linkGroups[entry.link] or {}
      table.insert(linkGroups[entry.link], entry)
    end
  end
  local copyOrdinal, copyGroupSize = {}, {}
  for _, group in pairs(linkGroups) do
    if #group > 1 then
      table.sort(group, function(a, b) return (a.itemId or 0) < (b.itemId or 0) end)
      for ordinal, entry in ipairs(group) do
        copyOrdinal[entry] = ordinal
        copyGroupSize[entry] = #group
      end
    end
  end

  for index, entry in ipairs(entries) do
    local row = self.rows[index] or self:CreateRow(self.frame.child, index)
    self.rows[index] = row
    row.entry = entry
    row.copyOrdinal = copyOrdinal[entry]
    row.copyGroupSize = copyGroupSize[entry]
    row:ClearAllPoints()
    row:SetPoint("TOPLEFT", 0, -(index - 1) * ROW_HEIGHT)
    row:SetPoint("RIGHT", -2, 0)

    local texture = entry.texture or select(5, C_Item.GetItemInfoInstant(entry.link))
    row.iconBtn:SetNormalTexture(texture or "Interface\\InventoryItems\\WoWUnknownItem01")
    local copySuffix = row.copyGroupSize and string.format(" (Copy #%d)", row.copyOrdinal) or ""
    row.linkText:SetText((entry.link or "Unknown item")..copySuffix)

    -- Incoming rows point the other way -- I'm receiving, not giving.
    row.arrow:SetText(entry.direction == "incoming" and "<--" or "-->")

    local reason = entry.reason == RqLoot.Protocol.ASSIGNMENT.DISENCHANT and " (DE)" or ""
    row.recipient:SetText((ShortName(entry.counterparty) or "?")..reason)
    local classColor = RAID_CLASS_COLORS and RAID_CLASS_COLORS[(RqLoot.Identity:Resolve(entry.counterparty) or {}).classFile]
    if classColor then
      row.recipient:SetTextColor(classColor.r, classColor.g, classColor.b)
    else
      row.recipient:SetTextColor(1, 1, 1)
    end

    local color = self:GetTradeLabelColor(entry.counterparty)
    row.tradeLabel:SetTextColor(color[1], color[2], color[3], color[4])
    row:Show()
  end
  for index = #entries + 1, #self.rows do
    self.rows[index]:Hide()
    self.rows[index].entry = nil
  end

  if #entries == 0 and not self.forceShown then
    self:Hide(false)
  end
end

function TradeQueue:Show(force)
  if not RqLoot:CanAccessLootMaster() then
    if force then
      RqLoot:Info("Only the Loot Master, Raid Leader, or Assistants can open the Trade Queue.")
    end
    return
  end
  if not self.frame then self:CreateWindow() end
  self.forceShown = force and true or false
  self:SetUserHidden(false)
  self.frame:Show()
  if not self.refreshTicker then
    self.refreshTicker = C_Timer.NewTicker(1, function()
      self:Reconcile()
    end)
  end
  self:Refresh()
end

function TradeQueue:Hide(userAction)
  if userAction then self:SetUserHidden(true) end
  self.forceShown = false
  if self.refreshTicker and self.refreshTicker.Cancel then
    self.refreshTicker:Cancel()
  end
  self.refreshTicker = nil
  if self.frame then self.frame:Hide() end
end

function TradeQueue:Toggle()
  if self.frame and self.frame:IsShown() then
    self:Hide(true)
  else
    self:Show(true)
  end
end

function TradeQueue:ClearAllPending()
  if type(self.db) == "table" then
    for k in pairs(self.db) do
      self.db[k] = nil
    end
  end
  if type(AntiquityLootCharDB) == "table" and type(AntiquityLootCharDB.tradeQueue) == "table" then
    for k in pairs(AntiquityLootCharDB.tradeQueue) do
      AntiquityLootCharDB.tradeQueue[k] = nil
    end
  end
  if type(self.pendingAutoFill) == "table" then
    for k in pairs(self.pendingAutoFill) do
      self.pendingAutoFill[k] = nil
    end
  end
  self:Hide(false)
  self:Refresh()
  if RqLoot.rollPanel and RqLoot.rollPanel.ScheduleRefresh then
    RqLoot.rollPanel:ScheduleRefresh()
  end
end
