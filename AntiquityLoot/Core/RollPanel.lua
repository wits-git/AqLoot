local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")

local RollPanel = {}
RollPanel.__index = RollPanel
RqLoot.RollPanel = RollPanel

-- Lua APIs
local ipairs, pairs, next, tonumber, tostring, type = ipairs, pairs, next, tonumber, tostring, type
local math, string, table = math, string, table

-- WoW APIs
local CreateFrame, C_Timer, GameTooltip, GetServerTime = CreateFrame, C_Timer, GameTooltip, GetServerTime
local IsInRaid, IsInGroup, SendChatMessage = IsInRaid, IsInGroup, SendChatMessage
local RAID_CLASS_COLORS, ITEM_QUALITY_COLORS = RAID_CLASS_COLORS, ITEM_QUALITY_COLORS
local MAX_CHAT_MESSAGE_LENGTH = 255

local function strtrim_local(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function NormalizeKey(name)
  if not name or name == "" then return nil end
  local short = RqLoot.Identity and RqLoot.Identity:GetShortName(name) or name
  short = short:gsub("%-.*$", "")
  return string.lower(strtrim_local(short))
end

local function DisplayName(name)
  if not name or name == "" then return "?" end
  return (RqLoot.Identity and RqLoot.Identity:GetShortName(name)) or name:gsub("%-.*$", "")
end

local function ClassColoredName(name)
  local short = DisplayName(name)
  local classFile
  if RqLoot.Identity and RqLoot.Identity.ForEachRoster then
    local targetKey = NormalizeKey(name)
    RqLoot.Identity:ForEachRoster(function(_, entry)
      if not classFile and entry and entry.shortName and NormalizeKey(entry.shortName) == targetKey then
        classFile = entry.classFile
      end
    end)
  end
  local c = classFile and RAID_CLASS_COLORS and RAID_CLASS_COLORS[classFile]
  if c then
    return string.format("|cff%02x%02x%02x%s|r", c.r * 255, c.g * 255, c.b * 255, short)
  end
  return short
end

local function PlayerRankTag(name)
  local rank = RqLoot.Identity and RqLoot.Identity.GetGuildRankName and RqLoot.Identity:GetGuildRankName(name)
  if rank and rank ~= "" then
    return "|cff66ff99[" .. rank .. "]|r"
  end
  return "|cffffb347[Pug]|r"
end

local function GetPlayerClassFile(name)
  if not name or not RqLoot.Identity or not RqLoot.Identity.ForEachRoster then return nil end
  local targetKey = NormalizeKey(name)
  local found
  RqLoot.Identity:ForEachRoster(function(_, entry)
    if not found and entry and entry.shortName and NormalizeKey(entry.shortName) == targetKey then
      found = entry.classFile
    end
  end)
  return found
end

local function SendRaidChat(msg)
  if not msg or msg == "" then return end
  -- Avoid cutting inside a WoW |Hitem:...|h[Name]|h|r hyperlink
  if #msg > MAX_CHAT_MESSAGE_LENGTH then
    msg = msg:sub(1, MAX_CHAT_MESSAGE_LENGTH - 3) .. "..."
  end
  if IsInRaid() then
    SendChatMessage(msg, "RAID")
  elseif IsInGroup() then
    SendChatMessage(msg, "PARTY")
  else
    RqLoot:Info("[Announce] " .. msg)
  end
end

local function PackAndSendChat(parts)
  local current
  for _, part in ipairs(parts) do
    if part and part ~= "" then
      if current and #current + 2 + #part <= MAX_CHAT_MESSAGE_LENGTH then
        current = current .. "; " .. part
      else
        if current then SendRaidChat(current) end
        current = part
      end
    end
  end
  if current then SendRaidChat(current) end
end

local function BuildRollPattern()
  if type(RANDOM_ROLL_RESULT) == "string" then
    local p = RANDOM_ROLL_RESULT
    p = p:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
    p = p:gsub("%%%%s", "(.+)")
    p = p:gsub("%%%%d", "(%%d+)")
    return "^" .. p .. "$"
  end
  return "^(.+) rolls (%d+) %((%d+)%-(%d+)%)$"
end

local ROLL_PATTERN = BuildRollPattern()

local function AccountDB()
  if type(AntiquityLootAccountDB) ~= "table" then AntiquityLootAccountDB = {} end
  if type(AntiquityLootAccountDB.rankedLists) ~= "table" then AntiquityLootAccountDB.rankedLists = {} end
  if type(AntiquityLootAccountDB.playerRoles) ~= "table" then AntiquityLootAccountDB.playerRoles = {} end
  if type(AntiquityLootAccountDB.rankedListMeta) ~= "table" then
    AntiquityLootAccountDB.rankedListMeta = { playerCount = 0, entryCount = 0, importedAt = 0 }
  end
  return AntiquityLootAccountDB
end

-- Short designation label for unlisted bid display & raid chat announcements.
local function ShortBidLabel(bid)
  local P = RqLoot.Protocol
  local norm = (P and P:NormalizeBid(bid)) or bid
  if not norm then return "Bid" end
  if norm == "MAIN_BIS" or norm == "ALT_BIS" then return "BiS" end
  if norm == "MAIN_UPGRADE" or norm == "ALT_UPGRADE" then return "Upgrade" end
  if norm == "MAIN_CONDITIONAL" or norm == "ALT_CONDITIONAL" then return "Conditional" end
  if norm == "MAIN_PVP" or norm == "ALT_PVP" then return "PvP" end
  if type(norm) == "string" and norm:find("OFFSPEC") then return "Offspec" end
  if P and P:IsPassLike(norm) then return "Pass" end
  return tostring(norm)
end

local function IsAltBid(bid)
  return type(bid) == "string" and bid:sub(1, 4) == "ALT_"
end

-- Determines whether a player is treated as an Alt using Guild Rank first:
--   "Officer Alt" (or any rank containing "alt")  -> ALT (checked BEFORE "officer")
--   "Guild Master", "Officer" (or rank containing "main") -> MAIN
--   Fallback (unranked / Pug / other rank) -> TMB playerRoles override, then fallbackIsAlt.
local function ResolveIsAlt(player, key, fallbackIsAlt)
  local rank = RqLoot.Identity and RqLoot.Identity.GetGuildRankName and RqLoot.Identity:GetGuildRankName(player)
  if type(rank) == "string" and rank ~= "" then
    local lr = string.lower(strtrim_local(rank))
    if lr:find("officer alt", 1, true) or lr:find("alt", 1, true) then
      return true
    end
    if lr == "guild master" or lr:find("guild master", 1, true)
      or lr == "gm"
      or lr:find("officer", 1, true)
      or lr:find("main", 1, true) then
      return false
    end
  end
  local db = AccountDB()
  local k = key or NormalizeKey(player)
  if k then
    local roleOverride = db.playerRoles[k]
    if roleOverride == "ALT" then return true end
    if roleOverride == "MAIN" then return false end
  end
  return fallbackIsAlt and true or false
end

-- Enforces:
--   main list (1) > main upgrade (2) > main conditional (3) > main offspec (4) > main pvp (5)
--   > alt list (6) > alt upgrade (7) > alt conditional (8) > alt offspec (9) > alt pvp (10)
local function BidPriorityRank(bid, isAlt)
  local P = RqLoot.Protocol
  local norm = (P and P:NormalizeBid(bid)) or bid
  if type(norm) ~= "string" then return 99 end
  local altOffset = isAlt and 5 or 0
  if norm == "MAIN_BIS" or norm == "ALT_BIS" then return 1 + altOffset end
  if norm == "MAIN_UPGRADE" or norm == "ALT_UPGRADE" then return 2 + altOffset end
  if norm == "MAIN_CONDITIONAL" or norm == "ALT_CONDITIONAL" then return 3 + altOffset end
  if norm == "MAIN_OFFSPEC" or norm == "ALT_OFFSPEC"
    or norm:find("^MAIN_OFFSPEC_") or norm:find("^ALT_OFFSPEC_") then
    return 4 + altOffset
  end
  if norm == "MAIN_PVP" or norm == "ALT_PVP" then return 5 + altOffset end
  return 99
end

local function ParseCsvLine(line)
  local fields = {}
  local i, len = 1, #line
  while i <= len do
    local c = line:sub(i, i)
    if c == '"' then
      local j = i + 1
      local buf = {}
      while j <= len do
        local cj = line:sub(j, j)
        if cj == '"' then
          if line:sub(j + 1, j + 1) == '"' then
            buf[#buf + 1] = '"'
            j = j + 2
          else
            j = j + 1
            break
          end
        else
          buf[#buf + 1] = cj
          j = j + 1
        end
      end
      fields[#fields + 1] = strtrim_local(table.concat(buf))
      if line:sub(j, j) == "," then j = j + 1 end
      i = j
    else
      local comma = line:find(",", i, true)
      if comma then
        fields[#fields + 1] = strtrim_local(line:sub(i, comma - 1))
        i = comma + 1
      else
        fields[#fields + 1] = strtrim_local(line:sub(i))
        break
      end
    end
  end
  return fields
end

function RollPanel:Create()
  local module = setmetatable({
    window = nil,
    importWindow = nil,
    showAssigned = false,
    selectedWinners = {}, -- itemId -> playerName (manual officer click override)
    autoRollWinners = {}, -- itemId -> playerName (automatic roll winner, invalidated on tier change)
    tieRolls = {},        -- itemId -> { [normalizedPlayer] = { name=..., roll=... } }
    rerollSurvivors = {}, -- itemId -> { [normalizedPlayer] = true } for active tiebreaker rounds
    activePublicRoll = nil, -- current serialized Blizzard /roll (1-100) round
    publicRollSeq = 0,
    refreshPending = false,
    rowPool = {},
  }, RollPanel)

  if RqLoot.Protocol and RqLoot.Protocol.COMMAND and RqLoot.Protocol.COMMAND.LIST_STATUS_SYNC then
    RqLoot:AddCommandHandler(RqLoot.Protocol.COMMAND.LIST_STATUS_SYNC, function(sender, envelope)
      module:OnProtocolListStatusSync(sender, envelope)
    end)
  end

  -- Capture standard Blizzard /roll (1-100) lines from CHAT_MSG_SYSTEM for tied raiders.
  local eventFrame = CreateFrame("Frame")
  eventFrame:RegisterEvent("CHAT_MSG_SYSTEM")
  eventFrame:SetScript("OnEvent", function(_, event, text)
    if event == "CHAT_MSG_SYSTEM" and text then
      module:OnSystemMessage(text)
    end
  end)
  module.eventFrame = eventFrame

  return module
end

function RollPanel:GetSession()
  local master = RqLoot.master
  if master and master.session then return master.session end
  if master and master.ownSession then return master.ownSession end
  return RqLoot.client and RqLoot.client.activeSession
end

local function ResolveBlizzardItemId(item)
  if not item then return nil end
  local itemId = tonumber(item.blizzardItemId) or tonumber(item.id)
  if not itemId and item.link and RqLoot.Protocol and RqLoot.Protocol.ExtractItemId then
    itemId = tonumber(RqLoot.Protocol:ExtractItemId(item.link))
  end
  return itemId
end

function RollPanel:MarkListItemAwarded(item, playerName)
  local itemId = ResolveBlizzardItemId(item)
  local key = NormalizeKey(playerName)
  if not itemId or not key then return end
  local db = AccountDB()
  db.awardedListEntries = db.awardedListEntries or {}
  db.awardedListEntries[itemId] = db.awardedListEntries[itemId] or {}
  db.awardedListEntries[itemId][key] = true
end

function RollPanel:IsListItemAwarded(itemId, playerKey)
  if not itemId or not playerKey then return false end
  local db = AccountDB()
  local bucket = db.awardedListEntries and db.awardedListEntries[itemId]
  return bucket and bucket[playerKey] and true or false
end

function RollPanel:GetRankedEntriesForItem(item)
  local itemId = ResolveBlizzardItemId(item)
  if not itemId then return {} end
  local db = AccountDB()
  return db.rankedLists[itemId] or {}
end

-- Returns only ranked entries whose owner is currently in the raid roster (or all if solo/testing),
-- excluding anyone already awarded this same item ID so duplicate drops promote the next player.
function RollPanel:GetPresentRankedEntries(item)
  local all = self:GetRankedEntriesForItem(item)
  if #all == 0 then return {} end
  local blizzId = ResolveBlizzardItemId(item)

  local inGroup = IsInRaid() or IsInGroup()
  if not inGroup then
    local copy = {}
    for _, e in ipairs(all) do
      local key = NormalizeKey(e.player)
      if not self:IsListItemAwarded(blizzId, key) then
        copy[#copy + 1] = {
          player = e.player,
          key = key,
          rank = e.rank or 999,
          isAlt = ResolveIsAlt(e.player, key, e.isAlt),
          isOffspec = e.isOffspec and true or false,
        }
      end
    end
    table.sort(copy, function(a, b)
      if a.isAlt ~= b.isAlt then return not a.isAlt end
      if a.isOffspec ~= b.isOffspec then return not a.isOffspec end
      if a.rank ~= b.rank then return a.rank < b.rank end
      return a.player < b.player
    end)
    return copy
  end

  local rosterMap = {}
  if RqLoot.Identity and RqLoot.Identity.ForEachRoster then
    RqLoot.Identity:ForEachRoster(function(_, entry)
      if entry and entry.shortName then
        rosterMap[NormalizeKey(entry.shortName)] = entry.fullName or entry.shortName
      end
    end)
  end

  local db = AccountDB()
  local matched = {}
  for _, e in ipairs(all) do
    local key = NormalizeKey(e.player)
    local liveName = key and rosterMap[key]
    if liveName and not self:IsListItemAwarded(blizzId, key) then
      local isAlt = ResolveIsAlt(liveName, key, e.isAlt)
      matched[#matched + 1] = {
        player = liveName,
        key = key,
        rank = e.rank or 999,
        isAlt = isAlt and true or false,
        isOffspec = e.isOffspec and true or false,
      }
    end
  end

  table.sort(matched, function(a, b)
    if a.isAlt ~= b.isAlt then return not a.isAlt end
    if a.isOffspec ~= b.isOffspec then return not a.isOffspec end
    if a.rank ~= b.rank then return a.rank < b.rank end
    return a.player < b.player
  end)
  return matched
end

-- Splits a session item into one of:
--   "assigned" (if already assigned)
--   "unique"   (on ranked list, 1 top-priority player)
--   "tied"     (on ranked list, 2+ players tied at top rank)
--   "unlisted" (no present raider has it on their ranked list)
function RollPanel:ClassifyItem(session, item)
  local winner = item:GetWinner()
  if winner then
    return "assigned", { winner = winner }
  end

  -- Gather all non-pass bidders first (resolved via Guild Rank) so a Main's
  -- Upgrade / Conditional / Offspec bid always outranks an Alt's loot list.
  local candidates = {}
  local hasMainBid = false
  local passCount, upgCount, condCount, osCount = 0, 0, 0, 0
  for player, bid in pairs(session.bids[item.itemId] or {}) do
    local norm = RqLoot.Protocol:NormalizeBid(bid) or bid
    if norm and RqLoot.Protocol:IsPassLike(norm) then
      passCount = passCount + 1
    elseif norm then
      local lbl = ShortBidLabel(norm)
      if lbl == "Upgrade" then upgCount = upgCount + 1
      elseif lbl == "Conditional" then condCount = condCount + 1
      else osCount = osCount + 1 end
      local key = NormalizeKey(player)
      local isAlt = ResolveIsAlt(player, key, IsAltBid(norm))
      if not isAlt then hasMainBid = true end
      local roll = (session.GetBidderRoll and session:GetBidderRoll(item, player)) or nil
      candidates[#candidates + 1] = {
        player = player,
        key = key,
        bid = norm,
        label = lbl,
        isAlt = isAlt,
        sort = BidPriorityRank(norm, isAlt),
        roll = roll,
      }
    end
  end

  local present = self:GetPresentRankedEntries(item)
  if #present > 0 then
    -- Exclude anyone who explicitly clicked Pass on this item
    local active = {}
    for _, entry in ipairs(present) do
      local bid = session:GetBidForPlayer(item, entry.player)
      if not bid or not RqLoot.Protocol:IsPassLike(bid) then
        active[#active + 1] = entry
      end
    end
    if #active > 0 then
      local top = active[1]
      -- Only use the list section immediately if the top entry is a Main,
      -- OR if no Main has placed a non-pass bid (so Main Upgrade/Cond/OS beats Alt List).
      if (not top.isAlt) or (not hasMainBid) then
        local topGroup = {}
        for _, entry in ipairs(active) do
          if entry.isAlt == top.isAlt and entry.isOffspec == top.isOffspec and entry.rank == top.rank then
            topGroup[#topGroup + 1] = entry
          else
            break
          end
        end
        if #topGroup == 1 then
          return "unique", { winnerEntry = topGroup[1], allEntries = active }
        else
          -- If a tiebreaker round is active, restrict to surviving players so eliminated round-1 rolls can't win.
          local surv = self.rerollSurvivors and self.rerollSurvivors[item.itemId]
          if surv then
            local filtered = {}
            for _, entry in ipairs(topGroup) do
              local key = entry.key or NormalizeKey(entry.player)
              if key and surv[key] then filtered[#filtered + 1] = entry end
            end
            if #filtered >= 1 then topGroup = filtered end
          end
          -- Attach any verified public /roll (1-100) captured for each tied player (no hidden random rolls).
          self.tieRolls[item.itemId] = self.tieRolls[item.itemId] or {}
          local itemRolls = self.tieRolls[item.itemId]
          for _, entry in ipairs(topGroup) do
            local key = entry.key or NormalizeKey(entry.player)
            local rec = key and itemRolls[key]
            local sessRoll = session.GetBidderRoll and session:GetBidderRoll(item, entry.player) or nil
            entry.roll = (rec and rec.roll) or sessRoll or nil
          end
          table.sort(topGroup, function(a, b)
            local ra, rb = a.roll or -1, b.roll or -1
            if ra ~= rb then return ra > rb end
            return a.player < b.player
          end)
          return "tied", { tiedEntries = topGroup, rank = top.rank, isAlt = top.isAlt }
        end
      end
    end
  end
  table.sort(candidates, function(a, b)
    if a.sort ~= b.sort then return a.sort < b.sort end
    local ra, rb = a.roll or -1, b.roll or -1
    if ra ~= rb then return ra > rb end
    return a.player < b.player
  end)

  local totalResp = #candidates + passCount
  local groupSize = 1
  if IsInRaid() then groupSize = GetNumGroupMembers and GetNumGroupMembers() or 1
  elseif IsInGroup() then groupSize = GetNumGroupMembers and GetNumGroupMembers() or 1 end
  return "unlisted", {
    candidates = candidates,
    passCount = passCount,
    upgCount = upgCount,
    condCount = condCount,
    osCount = osCount,
    totalResp = totalResp,
    groupSize = groupSize,
  }
end

function RollPanel:RecordTieRoll(itemId, playerName, roll)
  roll = tonumber(roll)
  if not itemId or not playerName or not roll or roll < 1 or roll > 100 then return false end
  local key = NormalizeKey(playerName)
  if not key then return false end

  self.tieRolls[itemId] = self.tieRolls[itemId] or {}
  -- Lock first roll per tied item so raiders can't fish for a higher number.
  if self.tieRolls[itemId][key] then return false end

  self.tieRolls[itemId][key] = { name = playerName, roll = math.floor(roll) }

  local session = self:GetSession()
  if session and session.SetBidderRoll then
    local item = session:GetItemById(itemId)
    if item then
      session:SetBidderRoll(item, playerName, math.floor(roll), false)
    end
  end

  self:ScheduleRefresh()
  return true
end

function RollPanel:GetListedItemStatus(session, item)
  if not session or not item then return nil end
  local cat, data = self:ClassifyItem(session, item)
  if cat == "unique" and data and data.winnerEntry then
    return {
      status = "unique",
      rank = data.winnerEntry.rank,
      label = "List #" .. tostring(data.winnerEntry.rank or "?"),
      winner = DisplayName(data.winnerEntry.player),
    }
  elseif cat == "tied" and data then
    return {
      status = "tied",
      rank = data.rank,
      label = "Tied #" .. tostring(data.rank or "?"),
    }
  end
  return nil
end

function RollPanel:BroadcastListedItems(session)
  session = session or self:GetSession()
  if not session or not session.sessionId or not session:IsLocallyOwned() then return end
  if not (IsInRaid() or IsInGroup()) then return end

  local map = {}
  local count = 0
  for _, itemId in ipairs(session.itemOrder or {}) do
    local item = session:GetItemById(itemId)
    if item then
      local info = self:GetListedItemStatus(session, item)
      if info then
        map[itemId] = info
        count = count + 1
      end
    end
  end

  if RqLoot.client then
    RqLoot.client.listedItemStatus = RqLoot.client.listedItemStatus or {}
    RqLoot.client.listedItemStatus[session.sessionId] = map
  end

  if RqLoot.Protocol and RqLoot.Protocol.COMMAND and RqLoot.Protocol.COMMAND.LIST_STATUS_SYNC then
    RqLoot:BroadcastProtocol(
      RqLoot.Protocol.COMMAND.LIST_STATUS_SYNC,
      session.sessionId,
      0,
      nil,
      { items = map, count = count }
    )
  end
end

function RollPanel:OnProtocolListStatusSync(sender, envelope)
  local sessionId = envelope and envelope.sessionId
  local payload = envelope and envelope.payload
  if not sessionId or type(payload) ~= "table" then return end
  local map = type(payload.items) == "table" and payload.items or {}
  if RqLoot.client then
    RqLoot.client.listedItemStatus = RqLoot.client.listedItemStatus or {}
    RqLoot.client.listedItemStatus[sessionId] = map
    if RqLoot.client.activeSession and RqLoot.client.activeSession.sessionId == sessionId then
      if RqLoot.client.ReloadTable then
        RqLoot.client:ReloadTable()
      end
    end
  end
end

function RollPanel:GetActiveRollProgress(itemId)
  local active = self.activePublicRoll
  if not active or active.itemId ~= itemId then return nil end
  local rolled, total = 0, #active.eligibleOrder
  for _, key in ipairs(active.eligibleOrder) do
    if active.eligible[key] and active.eligible[key].roll then
      rolled = rolled + 1
    end
  end
  return rolled, total
end

function RollPanel:FinishActivePublicRoll()
  local active = self.activePublicRoll
  if not active then return end
  self.activePublicRoll = nil

  local entries = {}
  for _, key in ipairs(active.eligibleOrder) do
    local rec = active.eligible[key]
    if rec then
      entries[#entries + 1] = { key = key, player = rec.name, roll = rec.roll or 0 }
    end
  end
  table.sort(entries, function(a, b)
    if a.roll ~= b.roll then return a.roll > b.roll end
    return a.player < b.player
  end)
  if #entries == 0 then
    self:ScheduleRefresh()
    return
  end

  local topRoll = entries[1].roll
  local winners = {}
  for _, e in ipairs(entries) do
    if e.roll == topRoll then winners[#winners + 1] = e end
  end

  local itemLink = active.itemLink or ("Item #" .. tostring(active.itemId))
  if #winners == 1 then
    local w = winners[1]
    self.autoRollWinners = self.autoRollWinners or {}
    self.autoRollWinners[active.itemId] = w.player
    local others = {}
    for i = 2, #entries do
      others[#others + 1] = string.format("%s %d", DisplayName(entries[i].player), entries[i].roll)
    end
    local otherText = #others > 0 and (" (" .. table.concat(others, ", ") .. ")") or ""
    if active.mode == "list_tie" then
      SendRaidChat(string.format("%s won the tied list roll for %s with a roll of %d%s",
        DisplayName(w.player), itemLink, w.roll, otherText))
    else
      SendRaidChat(string.format("%s won the roll for %s with a roll of %d%s",
        DisplayName(w.player), itemLink, w.roll, otherText))
    end
  else
    local names = {}
    for _, w in ipairs(winners) do
      names[#names + 1] = DisplayName(w.player)
    end
    if active.mode == "list_tie" then
      SendRaidChat(string.format("Tie on tied list item %s at %d: %s — click Reroll Tie to roll again",
        itemLink, topRoll, table.concat(names, ", ")))
    else
      SendRaidChat(string.format("Tie on %s at %d: %s — click Reroll Tie to roll again",
        itemLink, topRoll, table.concat(names, ", ")))
    end
  end

  self:ScheduleRefresh()
end

function RollPanel:OnItemReopened(item, prevWinner)
  if not item then return end
  local db = AccountDB()
  local blizzId = ResolveBlizzardItemId(item)
  local wKey = prevWinner and NormalizeKey(prevWinner) or nil
  if blizzId and wKey and db.awardedListEntries and db.awardedListEntries[blizzId] then
    db.awardedListEntries[blizzId][wKey] = nil
  end
  if db.sessionLootLog and wKey then
    for i = #db.sessionLootLog, 1, -1 do
      local e = db.sessionLootLog[i]
      local sameDrop = (e.sessionItemId ~= nil and item.itemId ~= nil)
        and (e.sessionItemId == item.itemId)
        or (e.sessionItemId == nil and (not blizzId or tonumber(e.itemId) == blizzId))
      if e and NormalizeKey(e.winner) == wKey and sameDrop then
        table.remove(db.sessionLootLog, i)
        break
      end
    end
  end
  self.selectedWinners[item.itemId] = nil
  if self.autoRollWinners then self.autoRollWinners[item.itemId] = nil end
  if self.rerollSurvivors then self.rerollSurvivors[item.itemId] = nil end
  if self.activePublicRoll and self.activePublicRoll.itemId == item.itemId then
    self.activePublicRoll = nil
  end
  self:ScheduleRefresh()
end

function RollPanel:OnSessionCleared()
  self.selectedWinners = {}
  self.autoRollWinners = {}
  self.tieRolls = {}
  self.rerollSurvivors = {}
  self.activePublicRoll = nil
  local db = AccountDB()
  db.awardedListEntries = {}
end

function RollPanel:CancelActivePublicRoll(silent)
  if not self.activePublicRoll then return end
  local link = self.activePublicRoll.itemLink or "item"
  self.activePublicRoll = nil
  if not silent then
    RqLoot:Info("Cancelled pending public roll for " .. link .. ".")
  end
  self:ScheduleRefresh()
end

function RollPanel:StartPublicRoll(item, mode, targets, label)
  local session = self:GetSession()
  if not session or not item or not targets or #targets == 0 then return end

  if self.activePublicRoll and self.activePublicRoll.itemId ~= item.itemId then
    RqLoot:Info("Another public roll is active for " .. tostring(self.activePublicRoll.itemLink or "another item") .. " — cancel it first or clear the session.")
    return
  end

  local itemLink = item.link or item.name or ("Item #" .. tostring(item.itemId))
  if #targets == 1 then
    local only = targets[1]
    self.selectedWinners[item.itemId] = only.player
    RqLoot:Info("Only " .. DisplayName(only.player) .. " is eligible for " .. itemLink .. " — ready to Award & Announce.")
    self:Refresh()
    return
  end

  -- Clear prior stored rolls for just these rolling targets so the new public /roll is clean.
  if mode == "list_tie" then
    self.tieRolls[item.itemId] = self.tieRolls[item.itemId] or {}
  end
  if session.bidderRolls and session.bidderRolls[item.itemId] then
    for _, t in ipairs(targets) do
      local key = t.key or NormalizeKey(t.player)
      if mode == "list_tie" and key then
        self.tieRolls[item.itemId][key] = nil
      end
      session.bidderRolls[item.itemId][t.player] = nil
    end
  end
  self.selectedWinners[item.itemId] = nil

  self.publicRollSeq = (self.publicRollSeq or 0) + 1
  local token = string.format("%s:%d:%d:%d", tostring(session.sessionId or "s"), item.itemId, self.publicRollSeq, GetServerTime and GetServerTime() or 0)

  local eligible = {}
  local eligibleOrder = {}
  local eligibleKeys = {}
  local eligibleGuids = {}
  local displayNames = {}
  local myFull = (RqLoot.Identity and RqLoot.Identity.GetLocalFullName and RqLoot.Identity:GetLocalFullName()) or ""
  local myFullKey = NormalizeKey(myFull) or ""
  local myName = (UnitName("player") or ""):match("^([^%-]+)") or ""
  local myKey = myFullKey ~= "" and myFullKey or myName:lower()
  local myGuid = UnitGUID and UnitGUID("player") or nil
  local selfIsEligible = false

  for _, t in ipairs(targets) do
    local key = t.key or NormalizeKey(t.player)
    if key and not eligible[key] then
      eligible[key] = { name = t.player, roll = nil }
      eligibleOrder[#eligibleOrder + 1] = key
      eligibleKeys[#eligibleKeys + 1] = key
      local g = RqLoot.Identity and RqLoot.Identity.GetGuid and RqLoot.Identity:GetGuid(t.player) or nil
      if g then eligibleGuids[#eligibleGuids + 1] = g end
      displayNames[#displayNames + 1] = DisplayName(t.player)
      if (myGuid and g and g == myGuid) or key == myKey or key == myName:lower() or (RqLoot.Identity and RqLoot.Identity.IsSamePlayer and RqLoot.Identity:IsSamePlayer(t.player, myFull ~= "" and myFull or UnitName("player"))) then
        selfIsEligible = true
      end
    end
  end

  self.activePublicRoll = {
    sessionId = session.sessionId,
    itemId = item.itemId,
    itemLink = itemLink,
    mode = mode,
    label = label,
    eligible = eligible,
    eligibleOrder = eligibleOrder,
    token = token,
  }

  local listStr = table.concat(displayNames, ", ")
  if mode == "list_tie" then
    SendRaidChat(string.format("Tied list item %s (%s): %s — those players will now roll",
      itemLink, label or "List Tie", listStr))
  else
    SendRaidChat(string.format("%s selected %s for %s — those players will now roll",
      listStr, label or "Upgrade", itemLink))
  end

  if RqLoot.Protocol and RqLoot.Protocol.COMMAND and RqLoot.Protocol.COMMAND.PUBLIC_ROLL_REQUEST then
    local reqPayload = {
      token = token,
      itemLink = itemLink,
      mode = mode,
      label = label,
      eligibleKeys = eligibleKeys,
      eligibleGuids = eligibleGuids,
    }
    if IsInRaid() or IsInGroup() then
      RqLoot:BroadcastProtocolImmediate(
        RqLoot.Protocol.COMMAND.PUBLIC_ROLL_REQUEST,
        session.sessionId,
        session.itemRevision or 0,
        item.itemId,
        reqPayload
      )
    end
    for _, t in ipairs(targets) do
      local key = t.key or NormalizeKey(t.player)
      if key and key ~= myKey and RqLoot.WhisperProtocolImmediate then
        local whisperTarget = (RqLoot.Identity and RqLoot.Identity.GetFullName and RqLoot.Identity:GetFullName(t.player)) or t.player
        RqLoot:WhisperProtocolImmediate(
          RqLoot.Protocol.COMMAND.PUBLIC_ROLL_REQUEST,
          session.sessionId,
          session.itemRevision or 0,
          item.itemId,
          reqPayload,
          whisperTarget
        )
      end
    end
  end

  if selfIsEligible then
    local rollToken = token
    local doLocalRoll = function()
      local rr = _G.RandomRoll
      if type(rr) ~= "function" then
        RqLoot:Info("Auto-roll API (_G.RandomRoll) unavailable — please type /roll (1-100) for " .. itemLink .. ".")
        if RqLoot.client and RqLoot.client.ShowRollPrompt then
          RqLoot.client:ShowRollPrompt(itemLink)
        end
        return
      end
      local ok, err = pcall(rr, 1, 100)
      if not ok then
        RqLoot:Info("Auto-roll blocked (" .. tostring(err) .. ") — click Roll (1-100) for " .. itemLink .. ".")
        if RqLoot.client and RqLoot.client.ShowRollPrompt then
          RqLoot.client:ShowRollPrompt(itemLink)
        end
        return
      end
      if C_Timer and C_Timer.After then
        C_Timer.After(1.0, function()
          local active = self.activePublicRoll
          if active and active.token == rollToken and active.eligible[myKey] and active.eligible[myKey].roll == nil then
            RqLoot:Info("Auto-roll did not fire — click Roll (1-100) or type /roll for " .. itemLink .. ".")
            if RqLoot.client and RqLoot.client.ShowRollPrompt then
              RqLoot.client:ShowRollPrompt(itemLink)
            end
          end
        end)
      end
    end
    if C_Timer and C_Timer.After then
      C_Timer.After(0.05, doLocalRoll)
    else
      doLocalRoll()
    end
  end

  self:Refresh()
end

function RollPanel:OnSystemMessage(text)
  local roller, rollVal, minVal, maxVal = text:match(ROLL_PATTERN)
  if not roller or not rollVal then return end
  if tonumber(minVal) ~= 1 or tonumber(maxVal) ~= 100 then return end

  local active = self.activePublicRoll
  if not active then return end

  local rollNum = tonumber(rollVal)
  local rollerKey = NormalizeKey(roller)
  if not rollerKey or not rollNum then return end

  local rec = active.eligible[rollerKey]
  if not rec or rec.roll ~= nil then return end

  rec.roll = math.floor(rollNum)

  local session = self:GetSession()
  if session then
    local item = session:GetItemById(active.itemId)
    if item and session.SetBidderRoll then
      session:SetBidderRoll(item, rec.name, rec.roll, true)
    end
  end
  if active.mode == "list_tie" then
    self.tieRolls[active.itemId] = self.tieRolls[active.itemId] or {}
    self.tieRolls[active.itemId][rollerKey] = { name = rec.name, roll = rec.roll }
  end

  local rolled, total = self:GetActiveRollProgress(active.itemId)
  if rolled and total and rolled >= total then
    self:FinishActivePublicRoll()
  else
    self:ScheduleRefresh()
  end
end

-- Parses either ThatsMyBiS CSV exports (e.g. Just Wishlists / combined export)
-- OR simple lines:  PlayerName,ItemID,Rank[,MAIN|ALT]
function RollPanel:ImportRankedListText(text)
  if type(text) ~= "string" then return 0, 0, "No text provided." end
  local lists = {}
  local playerSet = {}
  local playerRoles = {}
  local entryCount = 0
  local skippedReceived = 0

  local colType, colPlayer, colItemId, colRank, colRole, colIsAlt, colReceived, colOffspec
  local sawHeader = false

  for rawLine in (text .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local line = strtrim_local(rawLine)
    if line ~= "" and not line:match("^#") then
      local cols = ParseCsvLine(line)
      if #cols >= 2 then
        -- Auto-detect header row (supports TMB exports starting with "type" OR custom CSVs starting with "character_name"/"player")
        if not sawHeader then
          local hasItemIdHeader, hasPlayerHeader = false, false
          for _, h in ipairs(cols) do
            local hl = string.lower(strtrim_local(h))
            if hl == "item_id" or hl == "itemid" or hl == "item id" then hasItemIdHeader = true end
            if hl == "character_name" or hl == "character" or hl == "player" or hl == "name" or hl == "raider" then hasPlayerHeader = true end
          end
          if hasItemIdHeader or hasPlayerHeader then
            sawHeader = true
            for idx, h in ipairs(cols) do
              local hl = string.lower(strtrim_local(h))
              if not colType and hl == "type" then
                colType = idx
              elseif not colPlayer and (hl == "character_name" or hl == "character" or hl == "player" or hl == "name" or hl == "raider") then
                colPlayer = idx
              elseif not colItemId and (hl == "item_id" or hl == "itemid" or hl == "item id" or hl == "id") then
                colItemId = idx
              elseif not colRank and (hl == "sort_order" or hl == "priority" or hl == "prio" or hl == "rank" or hl == "order" or hl == "tier") then
                colRank = idx
              elseif not colIsAlt and (hl == "character_is_alt" or hl == "is_alt") then
                colIsAlt = idx
              elseif not colRole and (hl == "role" or hl == "main_alt" or hl == "status") then
                colRole = idx
              elseif not colReceived and (hl == "received_at" or hl == "received") then
                colReceived = idx
              elseif not colOffspec and (hl == "is_offspec" or hl == "offspec") then
                colOffspec = idx
              end
            end
          end
        end

        if sawHeader and (colPlayer == nil or colItemId == nil) then
          return 0, 0, "CSV header recognized, but missing player (character_name) or item_id column."
        end

        -- Skip header line itself; parse all data lines
        local isHeaderLine = false
        if sawHeader then
          local cItem = string.lower(strtrim_local(cols[colItemId] or ""))
          if cItem == "item_id" or cItem == "itemid" or cItem == "item id" or cItem == "id" then
            isHeaderLine = true
          end
        end

        if not isHeaderLine then
          local skipRow = false
          if colType then
            local rowType = string.lower(strtrim_local(cols[colType] or ""))
            if rowType ~= "" and rowType ~= "wishlist" and rowType ~= "prio" and rowType ~= "priority" then
              skipRow = true
            end
          end
          if not skipRow and colReceived then
            local recAt = strtrim_local(cols[colReceived] or "")
            if recAt ~= "" then
              skipRow = true
              skippedReceived = skippedReceived + 1
            end
          end

          if not skipRow then
            local pName = strtrim_local(cols[colPlayer or 1] or "")
            local idRaw = cols[colItemId or 2]
            local rankRaw = colRank and cols[colRank] or (not sawHeader and cols[3] or nil)
            local roleRaw = colRole and cols[colRole] or (not sawHeader and cols[4] or nil)
            local isAltRaw = colIsAlt and strtrim_local(cols[colIsAlt] or "") or ""
            local offspecRaw = colOffspec and strtrim_local(cols[colOffspec] or "") or ""

            local itemId = tonumber(tostring(idRaw or ""):match("(%d+)"))
            local rankStr = strtrim_local(tostring(rankRaw or ""))
            local rank = rankStr:match("^%d+$") and tonumber(rankStr) or nil
            local isOffspec = (offspecRaw == "1" or string.lower(offspecRaw) == "true" or string.lower(offspecRaw) == "yes")
            if pName ~= "" and itemId and itemId > 0 and rank and rank > 0 then
              local pKey = NormalizeKey(pName)
              local isAlt = false
              if isAltRaw == "1" or string.lower(isAltRaw) == "true" or string.lower(isAltRaw) == "yes" then
                isAlt = true
              elseif roleRaw and type(roleRaw) == "string" then
                local rl = string.lower(roleRaw)
                if rl:find("alt") then isAlt = true end
              end
              if pKey then
                playerSet[pKey] = true
                playerRoles[pKey] = isAlt and "ALT" or "MAIN"
                lists[itemId] = lists[itemId] or {}
                local existingIdx = nil
                for idx, ex in ipairs(lists[itemId]) do
                  if ex.key == pKey then existingIdx = idx break end
                end
                if existingIdx then
                  local ex = lists[itemId][existingIdx]
                  if rank < ex.rank then
                    ex.rank = rank
                    ex.isOffspec = isOffspec
                  end
                else
                  lists[itemId][#lists[itemId] + 1] = {
                    player = pName,
                    key = pKey,
                    rank = rank,
                    isAlt = isAlt,
                    isOffspec = isOffspec,
                  }
                  entryCount = entryCount + 1
                end
              end
            end
          end
        end
      end
    end
  end

  local playerCount = 0
  for _ in pairs(playerSet) do playerCount = playerCount + 1 end
  if entryCount == 0 then
    return 0, 0, "No valid entries found. Expected TMB CSV (character_name, item_id, sort_order) or PlayerName,ItemID,Rank lines."
  end

  for _, entries in pairs(lists) do
    table.sort(entries, function(a, b)
      if a.isAlt ~= b.isAlt then return not a.isAlt end
      if a.rank ~= b.rank then return a.rank < b.rank end
      return a.player < b.player
    end)
  end

  local db = AccountDB()
  db.rankedLists = lists
  db.awardedListEntries = db.awardedListEntries or {}
  for k, v in pairs(playerRoles) do db.playerRoles[k] = v end
  db.rankedListMeta = {
    playerCount = playerCount,
    entryCount = entryCount,
    importedAt = GetServerTime(),
  }

  self:ScheduleRefresh()
  local activeSess = self:GetSession()
  if activeSess and activeSess.published and activeSess:IsLocallyOwned() then
    self:BroadcastListedItems(activeSess)
  end
  if RqLoot.client and RqLoot.client.ReloadTable then
    RqLoot.client:ReloadTable()
  end
  if skippedReceived > 0 then
    RqLoot:Info(string.format("Skipped %d already-received TMB item(s).", skippedReceived))
  end
  return playerCount, entryCount, nil
end

function RollPanel:ClearRankedLists()
  local db = AccountDB()
  db.rankedLists = {}
  db.playerRoles = {}
  db.awardedListEntries = {}
  db.rankedListMeta = { playerCount = 0, entryCount = 0, importedAt = 0 }
  self:ScheduleRefresh()
end

function RollPanel:RecordAwardLog(item, winner, tag, isOffspec)
  if not item or not winner then return end
  local db = AccountDB()
  db.sessionLootLog = db.sessionLootLog or {}
  local itemName = item.name
  if not itemName and item.link then
    itemName = item.link:match("%[(.-)%]") or item.link
  end
  local itemId = tonumber(item.blizzardItemId) or tonumber(item.id)
  if not itemId and item.link and RqLoot.Protocol and RqLoot.Protocol.ExtractItemId then
    itemId = tonumber(RqLoot.Protocol:ExtractItemId(item.link))
  end
  db.sessionLootLog[#db.sessionLootLog + 1] = {
    time = date and date("%H:%M") or "--:--",
    date = date and date("%Y-%m-%d %H:%M:%S") or "",
    item = itemName or "Item",
    itemId = itemId,
    sessionItemId = item.itemId,
    winner = DisplayName(winner),
    tag = (tag and tag ~= "") and tag or "Awarded",
    isOffspec = (isOffspec ~= nil) and (isOffspec and true or false) or nil,
  }
end

function RollPanel:ClearLootLog()
  local db = AccountDB()
  db.sessionLootLog = {}
end

function RollPanel:BuildLootLogText()
  local db = AccountDB()
  local entries = db.sessionLootLog or {}
  if #entries == 0 then
    return ""
  end
  local lines = {}
  for _, e in ipairs(entries) do
    lines[#lines + 1] = string.format("[%s] %s — %s (%s)",
      e.time or "--:--", e.item or "Item", e.winner or "?", e.tag or "Awarded")
  end
  return table.concat(lines, "\n")
end

local function CsvEscape(val)
  local s = tostring(val or ""):gsub("[\r\n]+", " ")
  if s:find("[,\"]") then
    return "\"" .. s:gsub("\"", "\"\"") .. "\""
  end
  return s
end

local function PlainItemName(raw)
  local s = tostring(raw or "Item")
  local bracket = s:match("%[(.-)%]")
  if bracket and bracket ~= "" then return bracket end
  s = s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|H[^|]*|h", ""):gsub("|h", "")
  return (s ~= "" and s) or "Item"
end

function RollPanel:BuildLootLogTmbCsv()
  local db = AccountDB()
  local entries = db.sessionLootLog or {}
  if #entries == 0 then
    return ""
  end
  local lines = { "character,item_id,item_name,date,offspec,response,public_note" }
  for _, e in ipairs(entries) do
    local tag = tostring(e.tag or "Awarded")
    local lowerTag = string.lower(tag)
    if not lowerTag:find("disenchant") then
      local isOffspec
      if e.isOffspec ~= nil then
        isOffspec = e.isOffspec and "1" or "0"
      else
        isOffspec = (lowerTag:find("offspec") or (" " .. lowerTag .. " "):find("[^%a]os[^%a]")) and "1" or "0"
      end
      local note = tag:sub(1, 140)
      local itemId = tonumber(e.itemId)
      if not itemId and type(e.item) == "string" then
        itemId = tonumber(e.item:match("item:(%d+)"))
      end
      local itemDate = (e.date and e.date ~= "") and e.date or (date and date("%Y-%m-%d %H:%M:%S") or "")
      lines[#lines + 1] = table.concat({
        CsvEscape(e.winner or ""),
        CsvEscape(itemId or ""),
        CsvEscape(PlainItemName(e.item)),
        CsvEscape(itemDate),
        isOffspec,
        CsvEscape(note),
        CsvEscape(note),
      }, ",")
    end
  end
  return table.concat(lines, "\n")
end

function RollPanel:CreateLootLogWindow()
  if self.lootLogWindow then
    self:RefreshLootLogWindow()
    return self.lootLogWindow
  end

  local T = RqLoot.Theme
  local f = CreateFrame("Frame", "RqLootLogFrame", UIParent, "BackdropTemplate")
  f:SetSize(580, 420)
  f:SetPoint("CENTER")
  f:SetFrameStrata("DIALOG")
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", f.StopMovingOrSizing)
  T:ApplyBackdrop(f, T.COLORS.bgShell, T.COLORS.borderStrong, 1)

  local hdr = CreateFrame("Frame", nil, f, "BackdropTemplate")
  hdr:SetPoint("TOPLEFT", 1, -1)
  hdr:SetPoint("TOPRIGHT", -1, -1)
  hdr:SetHeight(34)
  T:ApplyBackdrop(hdr, T.COLORS.bgHeader, T.COLORS.border, 1)

  local title = T:CreateFontString(hdr, 13, T.COLORS.textPrimary, "OUTLINE", "LEFT")
  title:SetPoint("LEFT", 12, 0)
  title:SetText("AntiquityLoot  |cff9edbdd·  Loot Log|r")

  local closeBtn = T:CreateFlatButton(hdr, "×", 22, 22, { fontSize = 14, textColor = T.COLORS.textMuted })
  closeBtn:SetPoint("RIGHT", -6, 0)
  closeBtn:SetScript("OnClick", function() f:Hide() end)

  local hint = T:CreateFontString(f, 10, T.COLORS.textMuted, "", "LEFT")
  hint:SetPoint("TOPLEFT", 14, -44)
  hint:SetText("Press Ctrl+C to copy. Switch to TMB CSV to paste into Loot > Assign Loot > Import Loot From CSV.")
  f.hintText = hint

  self.lootLogMode = self.lootLogMode or "text"
  local modeBtn = T:CreateFlatButton(hdr, (self.lootLogMode == "tmb") and "Format: TMB CSV" or "Format: Discord", 118, 22, {
    bg = { 0.11, 0.25, 0.27, 0.96 },
    bgHover = { 0.15, 0.34, 0.36, 0.98 },
    border = T.COLORS.borderStrong,
    textColor = T.COLORS.accent,
    fontSize = 10,
  })
  modeBtn:SetPoint("RIGHT", closeBtn, "LEFT", -8, 0)
  modeBtn:SetFrameLevel((hdr:GetFrameLevel() or 1) + 5)
  modeBtn:SetScript("OnClick", function()
    self.lootLogMode = (self.lootLogMode == "tmb") and "text" or "tmb"
    self:RefreshLootLogWindow()
  end)
  f.modeBtn = modeBtn

  local scrollBg = CreateFrame("Frame", nil, f, "BackdropTemplate")
  scrollBg:SetPoint("TOPLEFT", 12, -62)
  scrollBg:SetPoint("BOTTOMRIGHT", -12, 46)
  T:ApplyBackdrop(scrollBg, T.COLORS.bgInput, T.COLORS.border, 1)

  local scroll = CreateFrame("ScrollFrame", "RqLootLogScroll", scrollBg, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", 8, -8)
  scroll:SetPoint("BOTTOMRIGHT", -20, 8)
  T:SkinScrollbar(scroll)

  local edit = CreateFrame("EditBox", nil, scroll)
  edit:SetMultiLine(true)
  edit:EnableMouse(true)
  edit:SetFont(T:GetFontPath(), 11, "")
  edit:SetTextColor(0.93, 0.95, 0.97, 1)
  edit:SetWidth(520)
  edit:SetHeight(300)
  edit:SetMaxLetters(0)
  edit:SetAutoFocus(false)
  edit:SetTextInsets(4, 4, 4, 4)
  edit:SetScript("OnEscapePressed", function(eb) eb:ClearFocus() end)
  scroll:SetScrollChild(edit)
  scrollBg:EnableMouse(true)
  scrollBg:SetScript("OnMouseDown", function() edit:SetFocus() end)
  scroll:EnableMouse(true)
  scroll:SetScript("OnMouseDown", function() edit:SetFocus() end)
  f.editBox = edit

  local countText = T:CreateFontString(f, 10, T.COLORS.textDim, "", "LEFT")
  countText:SetPoint("BOTTOMLEFT", 14, 16)
  f.countText = countText

  local selectBtn = T:CreateFlatButton(f, "Select All", 84, 24)
  selectBtn:SetPoint("BOTTOMRIGHT", -12, 12)
  selectBtn:SetScript("OnClick", function()
    edit:SetFocus()
    edit:HighlightText()
  end)

  local clearLogBtn = T:CreateFlatButton(f, "Clear Log", 82, 24, { textColor = T.COLORS.danger })
  clearLogBtn:SetPoint("RIGHT", selectBtn, "LEFT", -6, 0)
  clearLogBtn:SetScript("OnClick", function()
    self:ClearLootLog()
    self:RefreshLootLogWindow()
  end)

  local refreshLogBtn = T:CreateFlatButton(f, "Refresh", 70, 24)
  refreshLogBtn:SetPoint("RIGHT", clearLogBtn, "LEFT", -6, 0)
  refreshLogBtn:SetScript("OnClick", function()
    self:RefreshLootLogWindow()
  end)

  f:SetScript("OnShow", function() self:RefreshLootLogWindow() end)
  f:Hide()
  self.lootLogWindow = f
  return f
end

function RollPanel:RefreshLootLogWindow()
  local f = self.lootLogWindow
  if not f then return end
  local db = AccountDB()
  local n = db.sessionLootLog and #db.sessionLootLog or 0
  local isTmb = (self.lootLogMode == "tmb")
  if f.modeBtn then
    f.modeBtn:SetText(isTmb and "Format: TMB CSV" or "Format: Discord")
  end
  if f.hintText then
    if isTmb then
      f.hintText:SetText("TMB CSV ready — press Ctrl+C, then paste into ThatsMyBiS: Loot > Assign Loot > Import Loot From CSV.")
    else
      f.hintText:SetText("Discord format — press Ctrl+C to copy. Click 'Format: Discord' above to switch to TMB CSV.")
    end
  end
  local ok, text = pcall(function()
    return isTmb and self:BuildLootLogTmbCsv() or self:BuildLootLogText()
  end)
  if not ok then
    text = "Error formatting Loot Log: " .. tostring(text)
    self.lootLogMode = "text"
  end
  if f.editBox then
    f.editBox:ClearFocus()
    f.editBox:SetText(text)
    if f.editBox.SetCursorPosition then f.editBox:SetCursorPosition(0) end
    if f.editBox.GetTextHeight then
      f.editBox:SetHeight(math.max(300, (f.editBox:GetTextHeight() or 0) + 24))
    end
    if text ~= "" then
      local eb = f.editBox
      local selectFn = function()
        if eb and f:IsShown() then
          eb:SetFocus()
          eb:HighlightText()
        end
      end
      if C_Timer and C_Timer.After then
        C_Timer.After(0, selectFn)
      else
        selectFn()
      end
    end
  end
  if f.countText then
    local modeLabel = isTmb and "TMB CSV" or "Discord"
    f.countText:SetText(string.format("%d awarded %s logged (%s)", n, (n == 1) and "item" or "items", modeLabel))
  end
end

function RollPanel:AwardAndAnnounce(item, winner, extraTag, otherRollsText, isRandom, isOffspec)
  local session = self:GetSession()
  if not session or not item or not winner then return end
  if not session:IsWritable() then
    RqLoot:Info("Only the session owner (Loot Master) can assign items.")
    return
  end

  local itemLink = item.link or item.name or "Item"
  local winnerShort = DisplayName(winner)
  local msg
  if extraTag and extraTag ~= "" then
    msg = string.format("%s -> %s (%s)", itemLink, winnerShort, extraTag)
  else
    msg = string.format("%s -> %s", itemLink, winnerShort)
  end
  RqLoot.master:AssignItem(item, winner, isRandom and true or false)
  if self.activePublicRoll and self.activePublicRoll.itemId == item.itemId then
    self.activePublicRoll = nil
  end
  self.selectedWinners[item.itemId] = nil
  if self.rerollSurvivors then self.rerollSurvivors[item.itemId] = nil end
  self:MarkListItemAwarded(item, winner)
  self:RecordAwardLog(item, winner, extraTag, isOffspec)
  if otherRollsText and otherRollsText ~= "" then
    local suffix = " -- Other rolls: " .. otherRollsText
    if #msg + #suffix <= MAX_CHAT_MESSAGE_LENGTH then
      SendRaidChat(msg .. suffix)
    else
      SendRaidChat(msg)
      SendRaidChat("Other rolls: " .. otherRollsText)
    end
  else
    SendRaidChat(msg)
  end
  self:ScheduleRefresh()
end

function RollPanel:AssignDisenchant(item, targetName)
  local session = self:GetSession()
  if not session or not item or not targetName then return end
  if not session:IsWritable() then
    RqLoot:Info("Only the session owner (Loot Master) can assign items.")
    return
  end
  local itemLink = item.link or item.name or "Item"
  local targetShort = DisplayName(targetName)
  RqLoot:SetPref("LastDisenchanter", targetName)
  RqLoot.master:AssignItem(item, targetName, false, RqLoot.Protocol.ASSIGNMENT.DISENCHANT)
  self:RecordAwardLog(item, targetName, "Disenchant")
  SendRaidChat(string.format("%s -> %s (Disenchant)", itemLink, targetShort))
  self:ScheduleRefresh()
end

function RollPanel:DisenchantItem(item, anchor, forceMenu)
  local session = self:GetSession()
  if not session or not item then return end
  if not session:IsWritable() then
    RqLoot:Info("Only the session owner (Loot Master) can assign items.")
    return
  end

  local enchanters = (RqLoot.Capabilities and RqLoot.Capabilities.ListEnchanters and RqLoot.Capabilities:ListEnchanters()) or {}
  local lastName = RqLoot:GetPref("LastDisenchanter")

  if not forceMenu and lastName then
    for _, enchanter in ipairs(enchanters) do
      if enchanter.name == lastName then
        self:AssignDisenchant(item, lastName)
        return
      end
    end
  end

  local menu = {
    {
      text = "Assign for Disenchanting",
      isTitle = true,
      notCheckable = true,
    },
  }
  if #enchanters > 0 then
    for _, enchanter in ipairs(enchanters) do
      local candidate = enchanter
      local prefix = (candidate.name == lastName) and "|cff00ff00\226\156\147|r " or ""
      menu[#menu + 1] = {
        text = string.format("%s%s  |cff8b95a5Enchanting %d|r", prefix, DisplayName(candidate.name), candidate.level or 0),
        notCheckable = true,
        func = function()
          CloseDropDownMenus()
          self:AssignDisenchant(item, candidate.name)
        end,
      }
    end
  else
    local selfName = (RqLoot.Identity and RqLoot.Identity:GetLocalFullName()) or RqLoot.player
    if selfName then
      menu[#menu + 1] = {
        text = string.format("%s  |cff8b95a5(no enchanters detected)|r", DisplayName(selfName)),
        notCheckable = true,
        func = function()
          CloseDropDownMenus()
          self:AssignDisenchant(item, selfName)
        end,
      }
    end
  end

  RqLoot.GUI:ShowContextMenu(anchor, menu)
end

function RollPanel:ConfirmAllUnique()
  local session = self:GetSession()
  if not session or not session:IsWritable() then
    RqLoot:Info("Only the session owner (Loot Master) can assign items.")
    return
  end
  local parts = {}
  for _, itemId in ipairs(session.itemOrder or {}) do
    local item = session:GetItemById(itemId)
    if item and not item:GetWinner() then
      local cat, data = self:ClassifyItem(session, item)
      if cat == "unique" and data and data.winnerEntry then
        local w = data.winnerEntry
        RqLoot.master:AssignItem(item, w.player, false)
        local roleTag = w.isAlt and "Alt " or ""
        local logTag = string.format("%sList #%d", roleTag, w.rank)
        self:MarkListItemAwarded(item, w.player)
        self:RecordAwardLog(item, w.player, logTag, w.isOffspec)
        parts[#parts + 1] = string.format("%s -> %s (%s)",
          item.link or item.name or "Item", DisplayName(w.player), logTag)
      end
    end
  end
  if #parts == 0 then
    RqLoot:Info("No unique ranked-list items ready to auto-assign.")
    return
  end
  PackAndSendChat(parts)
  self:ScheduleRefresh()
end

function RollPanel:RerollTieItem(item, data)
  if not item or not data or not data.tiedEntries then return end
  self.rerollSurvivors = self.rerollSurvivors or {}
  local surv = self.rerollSurvivors[item.itemId]
  local pool = {}
  if surv then
    for _, e in ipairs(data.tiedEntries) do
      local k = e.key or NormalizeKey(e.player)
      if k and surv[k] then pool[#pool + 1] = e end
    end
  end
  if #pool < 2 then pool = data.tiedEntries end

  local targets = pool
  local topRoll = nil
  local allRolled = true
  for _, e in ipairs(pool) do
    if e.roll == nil then
      allRolled = false
    elseif topRoll == nil or e.roll > topRoll then
      topRoll = e.roll
    end
  end
  if allRolled and topRoll ~= nil then
    local tiedTop = {}
    for _, e in ipairs(pool) do
      if e.roll == topRoll then tiedTop[#tiedTop + 1] = e end
    end
    if #tiedTop >= 2 then
      targets = tiedTop
    end
  end
  local newSurv = {}
  for _, e in ipairs(targets) do
    local k = e.key or NormalizeKey(e.player)
    if k then newSurv[k] = true end
  end
  self.rerollSurvivors[item.itemId] = newSurv
  local label = string.format("%sList #%d", data.isAlt and "Alt " or "", data.rank or 0)
  self:StartPublicRoll(item, "list_tie", targets, label)
end

function RollPanel:RerollUnlistedTie(item, cands)
  if not item or not cands or #cands < 2 then return end
  self.rerollSurvivors = self.rerollSurvivors or {}
  local surv = self.rerollSurvivors[item.itemId]
  local topSort = cands[1].sort
  local topTier = {}
  for _, c in ipairs(cands) do
    if c.sort == topSort then
      topTier[#topTier + 1] = c
    end
  end
  local pool = {}
  if surv then
    for _, c in ipairs(topTier) do
      local k = c.key or NormalizeKey(c.player)
      if k and surv[k] then pool[#pool + 1] = c end
    end
  end
  if #pool < 2 then pool = topTier end

  local topRoll = nil
  local allRolled = true
  for _, c in ipairs(pool) do
    if c.roll == nil then
      allRolled = false
    elseif topRoll == nil or c.roll > topRoll then
      topRoll = c.roll
    end
  end
  local targets = pool
  if allRolled and topRoll ~= nil then
    local tiedTop = {}
    for _, c in ipairs(pool) do
      if c.roll == topRoll then tiedTop[#tiedTop + 1] = c end
    end
    if #tiedTop >= 2 then
      targets = tiedTop
    end
  end
  if #targets < 2 then
    RqLoot:Info("Only one bidder is in the top tier for " .. (item.link or item.name or "item") .. " — ready to Award & Announce.")
    return
  end
  local newSurv = {}
  for _, c in ipairs(targets) do
    local k = c.key or NormalizeKey(c.player)
    if k then newSurv[k] = true end
  end
  self.rerollSurvivors[item.itemId] = newSurv
  local tierLabel = (targets[1].isAlt and "Alt " or "") .. (targets[1].label or "Upgrade")
  self:StartPublicRoll(item, "unlisted", targets, tierLabel)
end

-- === UI Construction ===

function RollPanel:SendLootForBids()
  local master = RqLoot.master
  local session = self:GetSession()
  if not master or not session then
    RqLoot:Info("No active session found.")
    return
  end
  if session ~= master.ownSession or not session:IsLocallyOwned() then
    RqLoot:Info("Only the session owner (Loot Master) can send loot for bids.")
    return
  end
  if session:GetItemCount() == 0 then
    RqLoot:Info("No items in this session yet. Click Add All or Alt + Left-Click bag items first.")
    return
  end
  if not RqLoot:CanPublishSession() then
    RqLoot:Info("Only the Raid Leader, Assistants, or Master Looter can send loot for bids.")
    return
  end
  if session.published then
    if master.ForceReopenClientForCurrentSession then
      master:ForceReopenClientForCurrentSession()
    end
  else
    master:PublishOwnedSessionStart()
    if IsInRaid() or IsInGroup() then
      local sid, rev = session.sessionId, session.itemRevision
      local sendForceOpen = function()
        RqLoot:BroadcastProtocolImmediate(
          RqLoot.Protocol.COMMAND.OPEN_CLIENT,
          sid,
          rev,
          nil,
          { force = true }
        )
      end
      if C_Timer and C_Timer.After then
        C_Timer.After(0.15, sendForceOpen)
      else
        sendForceOpen()
      end
    end
  end
  if RqLoot.client and RqLoot.client.ShowSessionById then
    RqLoot.client:ShowSessionById(session.sessionId)
  elseif RqLoot.client and RqLoot.client.Show then
    RqLoot.client:Show()
  end
  if RqLoot.Theme then RqLoot.Theme:PlaySoftSound() end
  self:ScheduleRefresh()
end

function RollPanel:CreateImportWindow()
  if self.importWindow then return self.importWindow end

  local T = RqLoot.Theme
  local f = CreateFrame("Frame", "RqLootRollPanelImport", UIParent, "BackdropTemplate")
  f:SetSize(580, 440)
  f:SetPoint("CENTER")
  f:SetFrameStrata("DIALOG")
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", f.StopMovingOrSizing)
  T:ApplyBackdrop(f, T.COLORS.bgShell, T.COLORS.borderStrong, 1)

  local hdr = CreateFrame("Frame", nil, f, "BackdropTemplate")
  hdr:SetPoint("TOPLEFT", 1, -1)
  hdr:SetPoint("TOPRIGHT", -1, -1)
  hdr:SetHeight(34)
  T:ApplyBackdrop(hdr, T.COLORS.bgHeader, T.COLORS.border, 1)

  local title = T:CreateFontString(hdr, 13, T.COLORS.textPrimary, "OUTLINE", "LEFT")
  title:SetPoint("LEFT", 12, 0)
  title:SetText("AntiquityLoot  |cff9edbdd·  Import TMB / List|r")

  local closeBtn = T:CreateFlatButton(hdr, "×", 22, 22, { fontSize = 14, textColor = T.COLORS.textMuted })
  closeBtn:SetPoint("RIGHT", -6, 0)
  closeBtn:SetScript("OnClick", function() f:Hide() end)

  local hint = T:CreateFontString(f, 10, T.COLORS.textMuted, "", "LEFT")
  hint:SetPoint("TOPLEFT", 14, -44)
  hint:SetWidth(552)
  hint:SetJustifyH("LEFT")
  hint:SetText("Paste a ThatsMyBiS CSV export (item_id, name, rank...) OR simple lines:  PlayerName, ItemID, Rank")

  local scrollBg = CreateFrame("Frame", nil, f, "BackdropTemplate")
  scrollBg:SetPoint("TOPLEFT", 12, -64)
  scrollBg:SetPoint("BOTTOMRIGHT", -12, 50)
  T:ApplyBackdrop(scrollBg, T.COLORS.bgInput, T.COLORS.border, 1)

  local scroll = CreateFrame("ScrollFrame", "RqLootImportScroll", scrollBg, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", 8, -8)
  scroll:SetPoint("BOTTOMRIGHT", -20, 8)
  T:SkinScrollbar(scroll)

  local edit = CreateFrame("EditBox", nil, scroll)
  edit:SetMultiLine(true)
  edit:EnableMouse(true)
  edit:SetFont(T:GetFontPath(), 11, "")
  edit:SetTextColor(0.93, 0.95, 0.97, 1)
  edit:SetWidth(520)
  edit:SetHeight(310)
  edit:SetMaxLetters(0)
  edit:SetAutoFocus(false)
  edit:SetTextInsets(4, 4, 4, 4)
  edit:SetScript("OnEscapePressed", function(eb) eb:ClearFocus() end)
  edit:SetScript("OnTextChanged", function(eb)
    if eb.GetTextHeight then
      local h = math.max(310, (eb:GetTextHeight() or 0) + 24)
      eb:SetHeight(h)
    end
  end)
  scroll:SetScrollChild(edit)
  scrollBg:EnableMouse(true)
  scrollBg:SetScript("OnMouseDown", function() edit:SetFocus() end)
  scroll:EnableMouse(true)
  scroll:SetScript("OnMouseDown", function() edit:SetFocus() end)
  f:SetScript("OnShow", function() edit:SetFocus() end)

  local status = T:CreateFontString(f, 10, T.COLORS.textDim, "", "LEFT")
  status:SetPoint("BOTTOMLEFT", 14, 18)

  local importBtn = T:CreateFlatButton(f, "Import List", 110, 26, {
    bg = { 0.11, 0.28, 0.29, 0.95 },
    bgHover = { 0.15, 0.36, 0.37, 0.98 },
    border = T.COLORS.borderStrong,
    textColor = T.COLORS.accent,
  })
  importBtn:SetPoint("BOTTOMRIGHT", -12, 12)
  importBtn:SetScript("OnClick", function()
    local players, entries, err = self:ImportRankedListText(edit:GetText())
    if err then
      status:SetText("|cffff6666" .. err .. "|r")
    else
      status:SetText(string.format("|cff66ff99Imported %d players / %d list entries.|r", players, entries))
      edit:SetText("")
      if RqLoot.Theme then RqLoot.Theme:PlaySoftSound() end
    end
  end)

  local clearBtn = T:CreateFlatButton(f, "Clear Lists", 90, 26, { textColor = T.COLORS.danger })
  clearBtn:SetPoint("RIGHT", importBtn, "LEFT", -6, 0)
  clearBtn:SetScript("OnClick", function()
    self:ClearRankedLists()
    status:SetText("|cffffd100Cleared all ranked lists.|r")
  end)

  f:Hide()
  self.importWindow = f
  return f
end

function RollPanel:CreateWindow()
  if self.window then return self.window end

  local T = RqLoot.Theme
  local f = CreateFrame("Frame", "RqLootRollPanel", UIParent, "BackdropTemplate")
  f:SetSize(1080, 640)
  f:SetPoint("CENTER")
  f:SetFrameStrata("HIGH")
  f:SetMovable(true)
  f:SetResizable(true)
  if f.SetResizeBounds then
    f:SetResizeBounds(940, 440, 1440, 980)
  elseif f.SetMinResize then
    f:SetMinResize(940, 440)
  end
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", f.StopMovingOrSizing)
  T:ApplyBackdrop(f, T.COLORS.bgShell, T.COLORS.borderStrong, 1)

  -- Top header bar
  local hdr = CreateFrame("Frame", nil, f, "BackdropTemplate")
  hdr:SetPoint("TOPLEFT", 1, -1)
  hdr:SetPoint("TOPRIGHT", -1, -1)
  hdr:SetHeight(36)
  T:ApplyBackdrop(hdr, T.COLORS.bgHeader, T.COLORS.border, 1)

  local title = T:CreateFontString(hdr, 14, T.COLORS.textPrimary, "OUTLINE", "LEFT")
  title:SetPoint("LEFT", 14, 0)
  title:SetText("AntiquityLoot  |cff9edbdd·  Parallel Roll Panel|r")

  local listMeta = T:CreateFontString(hdr, 10, T.COLORS.textMuted, "", "LEFT")
  listMeta:SetPoint("LEFT", title, "RIGHT", 14, 0)
  f.listMeta = listMeta

  local closeBtn = T:CreateFlatButton(hdr, "×", 24, 24, { fontSize = 15, textColor = T.COLORS.textMuted })
  closeBtn:SetPoint("RIGHT", -6, 0)
  closeBtn:SetScript("OnClick", function() f:Hide() end)

  local autoMlPill = T:CreateTogglePill(hdr, "Auto-ML", RqLoot.AutoML and RqLoot.AutoML:IsEnabled() or false, function(checked)
    if RqLoot.AutoML and RqLoot.AutoML.SetEnabled then
      RqLoot.AutoML:SetEnabled(checked)
    else
      RqLoot:SetPref("AutoML", checked)
    end
  end)
  autoMlPill:SetWidth(74)
  autoMlPill:SetPoint("RIGHT", closeBtn, "LEFT", -8, 0)
  autoMlPill:SetTooltipHandlers(function(button)
    local status = RqLoot.AutoML and RqLoot.AutoML:GetStatusText() or "Off"
    GameTooltip:SetOwner(button, "ANCHOR_BOTTOM")
    GameTooltip:SetText("Auto-ML to Self: " .. status, 1, 0.82, 0)
    GameTooltip:AddLine("When you are the Master Looter, automatically Master Loot eligible boss drops to yourself on loot open.", 1, 1, 1, true)
    GameTooltip:AddLine("Configure quality threshold and skips under /aql opt -> Loot Master.", 0.8, 0.9, 1, true)
    GameTooltip:Show()
  end, function() GameTooltip:Hide() end)
  f.autoMlPill = autoMlPill

  local countBadge = T:CreateFontString(hdr, 11, T.COLORS.textMuted, "", "RIGHT")
  countBadge:SetPoint("RIGHT", autoMlPill, "LEFT", -12, 0)
  countBadge:SetText("0 items")
  f.countBadge = countBadge

  -- Row 1 Toolbar
  local addAllBtn = T:CreateFlatButton(f, "Add All", 70, 24)
  addAllBtn:SetPoint("TOPLEFT", 12, -44)
  addAllBtn:SetScript("OnClick", function()
    if RqLoot.master and RqLoot.master.AddAllTradeableItems then
      RqLoot.master:AddAllTradeableItems()
    end
    self:ScheduleRefresh()
  end)
  addAllBtn:SetTooltipHandlers(function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Add All Tradeable Items", 1, 0.82, 0)
    GameTooltip:AddLine("Scans your bags and adds all tradeable raid drops to this session.", 1, 1, 1, true)
    GameTooltip:AddLine("Tip: You can also Alt + Left-Click individual bag items while this panel is open.", 0.8, 0.9, 1, true)
    GameTooltip:Show()
  end, function() GameTooltip:Hide() end)

  local sendBidsBtn = T:CreateFlatButton(f, "Send Loot for Bids", 126, 24, {
    bg = { 0.11, 0.25, 0.27, 0.96 },
    bgHover = { 0.15, 0.34, 0.36, 0.98 },
    border = T.COLORS.borderStrong,
    textColor = T.COLORS.accent,
  })
  sendBidsBtn:SetPoint("LEFT", addAllBtn, "RIGHT", 6, 0)
  sendBidsBtn:SetScript("OnClick", function()
    self:SendLootForBids()
  end)
  sendBidsBtn:SetTooltipHandlers(function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Send Loot for Bids", 1, 0.82, 0)
    GameTooltip:AddLine("Publishes this session and opens the bidding window (/aql) for all raiders in your group.", 1, 1, 1, true)
    GameTooltip:Show()
  end, function() GameTooltip:Hide() end)
  f.sendBidsBtn = sendBidsBtn

  local forceOpenBtn = T:CreateFlatButton(f, "Force Open", 86, 24)
  forceOpenBtn:SetPoint("LEFT", sendBidsBtn, "RIGHT", 6, 0)
  forceOpenBtn:SetScript("OnClick", function()
    if RqLoot.master and RqLoot.master.ForceReopenClientForCurrentSession then
      RqLoot.master:ForceReopenClientForCurrentSession()
    end
  end)
  forceOpenBtn:SetTooltipHandlers(function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Force Open", 1, 0.82, 0)
    GameTooltip:AddLine("Re-opens the bidding window (/aql) for all raiders in your group, even if they closed it.", 1, 1, 1, true)
    GameTooltip:Show()
  end, function() GameTooltip:Hide() end)
  f.forceOpenBtn = forceOpenBtn

  local importBtn = T:CreateFlatButton(f, "Import TMB", 92, 24)
  importBtn:SetPoint("LEFT", forceOpenBtn, "RIGHT", 6, 0)
  importBtn:SetScript("OnClick", function()
    local imp = self:CreateImportWindow()
    imp:Show()
  end)

  local confirmAllBtn = T:CreateFlatButton(f, "Confirm All Ready", 118, 24, {
    bg = { 0.08, 0.22, 0.14, 0.95 },
    bgHover = { 0.11, 0.30, 0.19, 0.98 },
    border = { 0.22, 0.72, 0.40, 0.80 },
    textColor = T.COLORS.unique,
  })
  confirmAllBtn:SetPoint("LEFT", importBtn, "RIGHT", 6, 0)
  confirmAllBtn:SetScript("OnClick", function() self:ConfirmAllUnique() end)

  local refreshBtn = T:CreateFlatButton(f, "Refresh", 64, 24)
  refreshBtn:SetPoint("LEFT", confirmAllBtn, "RIGHT", 6, 0)
  refreshBtn:SetScript("OnClick", function() self:Refresh() end)

  local tradeBtn = T:CreateFlatButton(f, "Trade (0)", 78, 24)
  tradeBtn:SetPoint("LEFT", refreshBtn, "RIGHT", 6, 0)
  tradeBtn:SetScript("OnClick", function()
    if RqLoot.tradeQueue then RqLoot.tradeQueue:Toggle() end
  end)
  tradeBtn:SetTooltipHandlers(function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Trade Queue", 1, 0.82, 0)
    GameTooltip:AddLine("Opens the pending trade list for awarded items.", 1, 1, 1, true)
    GameTooltip:Show()
  end, function() GameTooltip:Hide() end)
  f.tradeBtn = tradeBtn

  local showAssignedPill = T:CreateTogglePill(f, "Show Assigned", self.showAssigned, function(checked)
    self.showAssigned = checked
    self:Refresh()
  end)
  showAssignedPill:SetPoint("LEFT", tradeBtn, "RIGHT", 6, 0)
  f.showAssignedPill = showAssignedPill

  local clearSessionBtn = T:CreateFlatButton(f, "Clear Session", 96, 24, {
    bg = { 0.19, 0.08, 0.09, 0.95 },
    bgHover = { 0.28, 0.11, 0.12, 0.98 },
    border = { 0.70, 0.26, 0.26, 0.80 },
    textColor = T.COLORS.danger,
  })
  clearSessionBtn:SetPoint("TOPRIGHT", -12, -44)
  clearSessionBtn:SetScript("OnClick", function()
    if RqLoot.master and RqLoot.master.OnClearButtonClicked then
      RqLoot.master:OnClearButtonClicked()
    end
  end)
  clearSessionBtn:SetTooltipHandlers(function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Clear Session", 1, 0.35, 0.35)
    GameTooltip:AddLine("Ends the active loot session for the raid and clears all queued items so you can start fresh.", 1, 1, 1, true)
    GameTooltip:AddLine("Your imported ranked list and Loot Log stay intact.", 0.8, 0.9, 1, true)
    GameTooltip:Show()
  end, function() GameTooltip:Hide() end)
  f.clearSessionBtn = clearSessionBtn

  local lootLogBtn = T:CreateFlatButton(f, "Loot Log", 74, 24)
  lootLogBtn:SetPoint("RIGHT", clearSessionBtn, "LEFT", -6, 0)
  lootLogBtn:SetScript("OnClick", function()
    local win = self:CreateLootLogWindow()
    win:Show()
  end)
  lootLogBtn:SetTooltipHandlers(function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Copy Loot Log", 1, 0.82, 0)
    GameTooltip:AddLine("Opens a copy-pasteable list of awarded items for Discord or ThatsMyBiS updates.", 1, 1, 1, true)
    GameTooltip:Show()
  end, function() GameTooltip:Hide() end)
  f.lootLogBtn = lootLogBtn

  -- Row 2 subtle divider + hint + status summary
  local barLine = f:CreateTexture(nil, "ARTWORK")
  barLine:SetColorTexture(0.20, 0.25, 0.32, 0.65)
  barLine:SetHeight(1)
  barLine:SetPoint("TOPLEFT", 12, -74)
  barLine:SetPoint("TOPRIGHT", -12, -74)

  local hintText = T:CreateFontString(f, 10, T.COLORS.textDim, "", "LEFT")
  hintText:SetPoint("TOPLEFT", 14, -80)
  hintText:SetText("Tip: Alt + Left-Click bag items to add.  Right-click an icon on the left strip to remove a single item.")

  local summaryText = T:CreateFontString(f, 10, T.COLORS.textMuted, "", "RIGHT")
  summaryText:SetPoint("TOPRIGHT", -14, -80)
  f.summaryText = summaryText

  -- Scrollable content area
  local scroll = CreateFrame("ScrollFrame", "RqLootRollPanelScroll", f, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", 12, -98)
  scroll:SetPoint("BOTTOMRIGHT", -22, 16)
  T:SkinScrollbar(scroll)
  f.scroll = scroll

  local content = CreateFrame("Frame", nil, scroll)
  content:SetSize(960, 500)
  scroll:SetScrollChild(content)
  f.content = content

  -- Left-side attached icon strip (flat modern shell)
  local sideStrip = CreateFrame("Frame", nil, f, "BackdropTemplate")
  sideStrip:SetPoint("TOPRIGHT", f, "TOPLEFT", -4, 0)
  sideStrip:SetWidth(46)
  sideStrip:SetHeight(64)
  T:ApplyBackdrop(sideStrip, T.COLORS.bgShell, T.COLORS.borderStrong, 1)

  local stripCount = T:CreateFontString(sideStrip, 10, T.COLORS.accent, "OUTLINE", "CENTER")
  stripCount:SetPoint("TOP", 0, -7)
  stripCount:SetText("0")
  sideStrip.countLabel = stripCount
  sideStrip.icons = {}
  sideStrip:Hide()
  f.sideStrip = sideStrip

  -- Subtle resize grip
  local grip = CreateFrame("Button", nil, f)
  grip:SetSize(14, 14)
  grip:SetPoint("BOTTOMRIGHT", -2, 2)
  local gripTex = grip:CreateTexture(nil, "OVERLAY")
  gripTex:SetAllPoints()
  gripTex:SetColorTexture(0.62, 0.86, 0.87, 0.35)
  grip:SetScript("OnMouseDown", function() f:StartSizing("BOTTOMRIGHT") end)
  grip:SetScript("OnMouseUp", function()
    f:StopMovingOrSizing()
    self:Refresh()
  end)

  f:SetScript("OnShow", function() self:Refresh() end)
  f:SetScript("OnHide", function()
    if f.sendBidsBtn then T:SetGlow(f.sendBidsBtn, false) end
  end)
  f:Hide()
  self.window = f
  return f
end

function RollPanel:ScheduleRefresh()
  if not self.window or not self.window:IsShown() then return end
  if self.refreshPending then return end
  self.refreshPending = true
  C_Timer.After(0.08, function()
    self.refreshPending = false
    if self.window and self.window:IsShown() then
      self:Refresh()
    end
  end)
end

local function CreateSectionHeader(parent, y, titleText, subtitleText, countNum, r, g, b)
  local T = RqLoot.Theme
  local bar = CreateFrame("Frame", nil, parent, "BackdropTemplate")
  bar:SetPoint("TOPLEFT", 2, -y)
  bar:SetPoint("TOPRIGHT", -2, -y)
  bar:SetHeight(24)
  T:ApplyBackdrop(bar, { r * 0.25 + 0.04, g * 0.25 + 0.05, b * 0.25 + 0.07, 0.88 }, { r, g, b, 0.35 }, 1)
  T:CreateAccentBar(bar, r, g, b, 3)

  local t = T:CreateFontString(bar, 11, { 0.92, 0.94, 0.97 }, "OUTLINE", "LEFT")
  t:SetPoint("LEFT", 10, 0)
  t:SetText(string.upper(titleText))

  local pill = CreateFrame("Frame", nil, bar, "BackdropTemplate")
  pill:SetSize(26, 16)
  pill:SetPoint("LEFT", t, "RIGHT", 8, 0)
  T:ApplyBackdrop(pill, { r, g, b, 0.25 }, { r, g, b, 0.70 }, 1)
  local pt = T:CreateFontString(pill, 10, { 1, 1, 1 }, "", "CENTER")
  pt:SetPoint("CENTER")
  pt:SetText(tostring(countNum or 0))

  local st = T:CreateFontString(bar, 10, T.COLORS.textMuted, "", "RIGHT")
  st:SetPoint("RIGHT", -10, 0)
  st:SetText(subtitleText or "")
  return bar, y + 29
end

local function AttachItemTooltip(frame, item)
  frame:EnableMouse(true)
  frame:SetScript("OnEnter", function(selfBtn)
    if not item or not item.link then return end
    GameTooltip:SetOwner(selfBtn, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink(item.link)
    GameTooltip:Show()
  end)
  frame:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

function RollPanel:ClearRenderedRows()
  if self.renderedFrames then
    for _, child in ipairs(self.renderedFrames) do
      child:Hide()
      child:SetParent(nil)
    end
  end
  self.renderedFrames = {}
end

function RollPanel:TrackFrame(frame)
  self.renderedFrames[#self.renderedFrames + 1] = frame
  return frame
end

local SIDE_STRIP_COLORS = {
  unique = { 0.20, 0.86, 0.45, "Ready to Assign (List)" },
  tied = { 0.98, 0.78, 0.22, "Tied Roll-Off (List)" },
  unlisted = { 0.32, 0.68, 0.98, "Open Bids (Unlisted)" },
  assigned = { 0.48, 0.52, 0.58, "Assigned" },
}

function RollPanel:RefreshSideStrip(session, entries)
  local T = RqLoot.Theme
  local f = self.window
  if not f or not f.sideStrip then return end
  local strip = f.sideStrip
  for _, btn in ipairs(strip.icons) do
    btn:Hide()
  end

  local count = entries and #entries or 0
  if count == 0 then
    strip:Hide()
    return
  end

  strip.countLabel:SetText(tostring(count))
  local iconSize = 32
  local spacing = 5
  local topPad = 24
  local bottomPad = 8
  local maxVisible = math.max(1, math.floor((f:GetHeight() - topPad - bottomPad) / (iconSize + spacing)))
  local shown = math.min(count, maxVisible)

  for i = 1, shown do
    local entry = entries[i]
    local btn = strip.icons[i]
    if not btn then
      btn = CreateFrame("Button", nil, strip, "BackdropTemplate")
      btn:SetSize(iconSize + 2, iconSize + 2)
      btn:RegisterForClicks("RightButtonUp")
      local tex = btn:CreateTexture(nil, "ARTWORK")
      tex:SetPoint("TOPLEFT", 1, -1)
      tex:SetPoint("BOTTOMRIGHT", -1, 1)
      tex:SetTexCoord(0.07, 0.93, 0.07, 0.93)
      btn.icon = tex
      strip.icons[i] = btn
    end
    btn:ClearAllPoints()
    btn:SetPoint("TOP", 0, -(topPad + (i - 1) * (iconSize + spacing)))

    local col = SIDE_STRIP_COLORS[entry.cat] or SIDE_STRIP_COLORS.unlisted
    T:ApplyBackdrop(btn, { 0, 0, 0, 0.95 }, { col[1], col[2], col[3], 1 }, 1)

    local texture = entry.item.texture or entry.item.icon
    if not texture and entry.item.link then
      texture = GetItemIcon and GetItemIcon(entry.item.link) or select(10, GetItemInfo(entry.item.link))
    end
    btn.icon:SetTexture(texture or "Interface\\Icons\\INV_Misc_QuestionMark")

    local itemRef = entry.item
    local statusLabel = col[4]
    local sr, sg, sb = col[1], col[2], col[3]
    btn:SetScript("OnClick", function(_, mouseButton)
      if mouseButton == "RightButton" and session and session:IsWritable() and session.RemoveItem then
        if self.activePublicRoll and self.activePublicRoll.itemId == itemRef.itemId then
          self.activePublicRoll = nil
        end
        session:RemoveItem(itemRef)
        self:Refresh()
      end
    end)
    btn:SetScript("OnEnter", function(selfBtn)
      GameTooltip:SetOwner(selfBtn, "ANCHOR_RIGHT")
      if itemRef.link then
        GameTooltip:SetHyperlink(itemRef.link)
      else
        GameTooltip:SetText(itemRef.name or "Unknown Item", 1, 1, 1)
      end
      GameTooltip:AddLine(" ")
      GameTooltip:AddLine(statusLabel, sr, sg, sb)
      if session and not session.published then
        GameTooltip:AddLine("Draft — not sent for bids yet", 1, 0.82, 0)
      end
      if session and session:IsWritable() then
        GameTooltip:AddLine("Right-click to remove item", 0.75, 0.78, 0.84)
      end
      GameTooltip:Show()
    end)
    btn:SetScript("OnLeave", function() GameTooltip:Hide() end)
    btn:Show()
  end

  local totalH = topPad + shown * (iconSize + spacing) - spacing + bottomPad
  strip:SetHeight(math.min(f:GetHeight(), totalH))
  strip:Show()
end

function RollPanel:Refresh()
  local T = RqLoot.Theme
  local f = self.window or self:CreateWindow()
  local content = f.content
  local contentWidth = math.max(760, f:GetWidth() - 40)
  content:SetWidth(contentWidth)

  self:ClearRenderedRows()

  if f.showAssignedPill then f.showAssignedPill:SetChecked(self.showAssigned) end
  if f.autoMlPill and RqLoot.AutoML then f.autoMlPill:SetChecked(RqLoot.AutoML:IsEnabled()) end

  -- Update Trade Queue count badge
  if f.tradeBtn then
    local tc = (RqLoot.tradeQueue and RqLoot.tradeQueue.GetCount and RqLoot.tradeQueue:GetCount()) or 0
    f.tradeBtn:SetText(string.format("Trade (%d)", tc))
  end

  local db = AccountDB()
  local meta = db.rankedListMeta or {}
  if (meta.entryCount or 0) > 0 then
    f.listMeta:SetText(string.format("|cff66ff99List Loaded: %d players / %d entries|r",
      meta.playerCount or 0, meta.entryCount or 0))
  else
    f.listMeta:SetText("|cffffcc66No ranked list loaded (click Import TMB)|r")
  end

  local session = self:GetSession()
  local y = 4

  if not session or not session.itemOrder or #session.itemOrder == 0 then
    local empty = self:TrackFrame(CreateFrame("Frame", nil, content, "BackdropTemplate"))
    empty:SetPoint("TOPLEFT", 2, -10)
    empty:SetSize(contentWidth - 4, 48)
    T:ApplyBackdrop(empty, T.COLORS.bgCard, T.COLORS.border, 1)
    T:CreateAccentBar(empty, T.COLORS.accent[1], T.COLORS.accent[2], T.COLORS.accent[3], 3)
    local lbl = T:CreateFontString(empty, 11, T.COLORS.textMuted, "", "LEFT")
    lbl:SetPoint("LEFT", 14, 0)
    lbl:SetText("No items in the active session yet. Click Add All or Alt + Left-Click items in your bags to add loot.")
    content:SetHeight(120)
    f.summaryText:SetText("0 items")
    if f.countBadge then f.countBadge:SetText("|cff88929e0 items|r") end
    if f.sendBidsBtn then T:SetGlow(f.sendBidsBtn, false) end
    self:RefreshSideStrip(session, nil)
    return
  end

  local uniqueList, tiedList, unlistedList, assignedList, stripEntries = {}, {}, {}, {}, {}
  for _, itemId in ipairs(session.itemOrder) do
    local item = session:GetItemById(itemId)
    if item then
      local cat, data = self:ClassifyItem(session, item)
      local rec = { item = item, data = data }
      stripEntries[#stripEntries + 1] = { item = item, cat = cat }
      if cat == "unique" then uniqueList[#uniqueList + 1] = rec
      elseif cat == "tied" then tiedList[#tiedList + 1] = rec
      elseif cat == "unlisted" then unlistedList[#unlistedList + 1] = rec
      elseif cat == "assigned" then assignedList[#assignedList + 1] = rec
      end
    end
  end

  local totalItems = #stripEntries
  local itemWord = (totalItems == 1) and "item" or "items"
  if f.countBadge then
    if session.published then
      f.countBadge:SetText(string.format("|cff34db72%d %s (Live)|r", totalItems, itemWord))
    else
      f.countBadge:SetText(string.format("|cfffac738%d %s (Draft — not sent yet)|r", totalItems, itemWord))
    end
  end
  if f.sendBidsBtn then
    T:SetGlow(f.sendBidsBtn, (not session.published) and totalItems > 0, { 0.62, 0.86, 0.87, 0.95 })
  end
  self:RefreshSideStrip(session, stripEntries)

  f.summaryText:SetText(string.format("|cff34db72%d ready|r  ·  |cfffac738%d tied|r  ·  |cff52aef9%d unlisted|r  ·  |cff7b8594%d assigned|r",
    #uniqueList, #tiedList, #unlistedList, #assignedList))

  -- 1. Unique Ranked-List Auto-Assign
  local hdr1
  hdr1, y = CreateSectionHeader(content, y, "On List — Ready to Assign", "Highest unique rank", #uniqueList,
    T.COLORS.unique[1], T.COLORS.unique[2], T.COLORS.unique[3])
  self:TrackFrame(hdr1)

  if #uniqueList == 0 then
    local none = self:TrackFrame(CreateFrame("Frame", nil, content))
    none:SetPoint("TOPLEFT", 10, -y)
    none:SetSize(contentWidth - 20, 20)
    local nt = T:CreateFontString(none, 10, T.COLORS.textDim, "", "LEFT")
    nt:SetPoint("LEFT")
    nt:SetText("No unique ranked-list drops waiting for confirmation.")
    y = y + 24
  else
    for _, rec in ipairs(uniqueList) do
      local item = rec.item
      local w = rec.data.winnerEntry
      local row = self:TrackFrame(CreateFrame("Frame", nil, content, "BackdropTemplate"))
      row:SetPoint("TOPLEFT", 2, -y)
      row:SetSize(contentWidth - 4, 42)
      T:ApplyBackdrop(row, T.COLORS.bgCard, T.COLORS.border, 1)
      T:CreateAccentBar(row, T.COLORS.unique[1], T.COLORS.unique[2], T.COLORS.unique[3], 3)

      local iconBtn = CreateFrame("Frame", nil, row)
      iconBtn:SetSize(300, 32)
      iconBtn:SetPoint("TOPLEFT", 10, -5)
      AttachItemTooltip(iconBtn, item)

      local iconHolder = T:CreateCroppedIcon(iconBtn, item, 28)
      iconHolder:SetPoint("LEFT", 0, 0)

      local itemText = T:CreateFontString(iconBtn, 12, T.COLORS.textPrimary, "", "LEFT")
      itemText:SetPoint("LEFT", iconHolder, "RIGHT", 9, 0)
      itemText:SetWidth(260)
      itemText:SetText(item.link or item.name or "Item")

      local cIcon = T:CreateClassIcon(row, GetPlayerClassFile(w.player), 13)
      cIcon:SetPoint("LEFT", itemText, "RIGHT", 12, 0)

      local winText = T:CreateFontString(row, 11, T.COLORS.textPrimary, "", "LEFT")
      winText:SetPoint("LEFT", cIcon, "RIGHT", 6, 0)
      winText:SetText(string.format("%s %s  |cfffac738List #%d|r", PlayerRankTag(w.player), ClassColoredName(w.player), w.rank))

      local btn = T:CreateFlatButton(row, "Confirm & Announce", 142, 24, {
        bg = { 0.08, 0.24, 0.14, 0.96 },
        bgHover = { 0.12, 0.34, 0.20, 0.98 },
        border = { 0.22, 0.78, 0.42, 0.85 },
        textColor = T.COLORS.unique,
      })
      btn:SetPoint("RIGHT", -10, 0)
      btn:SetScript("OnClick", function(button)
        if item:GetWinner() then return end
        local liveCat, liveData = self:ClassifyItem(session, item)
        local liveWinner = liveCat == "unique" and liveData and liveData.winnerEntry
        if not liveWinner or not RqLoot.Identity:IsSamePlayer(liveWinner.player, w.player) then
          RqLoot:Info("Winner changed — panel refreshed. Please confirm again.")
          self:Refresh()
          return
        end
        button:Disable()
        local tag = (liveWinner.isAlt and "Alt " or "") .. "List #" .. tostring(liveWinner.rank)
        self:AwardAndAnnounce(item, liveWinner.player, tag, nil, false, liveWinner.isOffspec)
      end)

      y = y + 46
    end
  end

  y = y + 10

  -- 2. Tied Ranked-List Roll-Off
  local hdr2
  hdr2, y = CreateSectionHeader(content, y, "On List — Tied Roll-Off", "Public /roll 1–100 (click Roll Item)", #tiedList,
    T.COLORS.tied[1], T.COLORS.tied[2], T.COLORS.tied[3])
  self:TrackFrame(hdr2)

  if #tiedList == 0 then
    local none = self:TrackFrame(CreateFrame("Frame", nil, content))
    none:SetPoint("TOPLEFT", 10, -y)
    none:SetSize(contentWidth - 20, 20)
    local nt = T:CreateFontString(none, 10, T.COLORS.textDim, "", "LEFT")
    nt:SetPoint("LEFT")
    nt:SetText("No tied ranked-list items right now.")
    y = y + 24
  else
    for _, rec in ipairs(tiedList) do
      local item = rec.item
      local data = rec.data
      local tied = data.tiedEntries or {}
      local rowHeight = 46 + (math.max(1, #tied) * 20)

      local row = self:TrackFrame(CreateFrame("Frame", nil, content, "BackdropTemplate"))
      row:SetPoint("TOPLEFT", 2, -y)
      row:SetSize(contentWidth - 4, rowHeight)
      T:ApplyBackdrop(row, T.COLORS.bgCard, T.COLORS.border, 1)
      T:CreateAccentBar(row, T.COLORS.tied[1], T.COLORS.tied[2], T.COLORS.tied[3], 3)

      local iconBtn = CreateFrame("Frame", nil, row)
      iconBtn:SetSize(300, 32)
      iconBtn:SetPoint("TOPLEFT", 10, -6)
      AttachItemTooltip(iconBtn, item)

      local iconHolder = T:CreateCroppedIcon(iconBtn, item, 28)
      iconHolder:SetPoint("LEFT", 0, 0)

      local itemText = T:CreateFontString(iconBtn, 12, T.COLORS.textPrimary, "", "LEFT")
      itemText:SetPoint("LEFT", iconHolder, "RIGHT", 9, 0)
      itemText:SetWidth(260)
      itemText:SetText(item.link or item.name or "Item")

      local badge = T:CreateFontString(row, 10, T.COLORS.tied, "", "LEFT")
      badge:SetPoint("LEFT", itemText, "RIGHT", 12, 0)
      badge:SetText(string.format("Tied at #%d", data.rank or 0))

      local defaultWinner = self.selectedWinners[item.itemId] or (tied[1] and tied[1].player)

      for i, entry in ipairs(tied) do
        local isPicked = RqLoot.Identity:IsSamePlayer(defaultWinner, entry.player)
        local lineBtn = CreateFrame("Button", nil, row, "BackdropTemplate")
        lineBtn:SetSize(contentWidth - 280, 18)
        lineBtn:SetPoint("TOPLEFT", 44, -(38 + (i - 1) * 20))
        if isPicked then
          T:ApplyBackdrop(lineBtn, T.COLORS.winnerRowBg, { 0.20, 0.86, 0.45, 0.35 }, 1)
        end
        lineBtn:SetAlpha(isPicked and 1 or 0.72)
        lineBtn:SetScript("OnClick", function()
          self.selectedWinners[item.itemId] = entry.player
          self:Refresh()
        end)

        local cIcon = T:CreateClassIcon(lineBtn, GetPlayerClassFile(entry.player), 12)
        cIcon:SetPoint("LEFT", 6, 0)

        local lt = T:CreateFontString(lineBtn, 11, T.COLORS.textPrimary, "", "LEFT")
        lt:SetPoint("LEFT", cIcon, "RIGHT", 6, 0)
        lt:SetText(string.format("%s %s", PlayerRankTag(entry.player), ClassColoredName(entry.player)))

        local rollCol = T:CreateFontString(lineBtn, 11, entry.roll and T.COLORS.accent or T.COLORS.tied, isPicked and "OUTLINE" or "", "RIGHT")
        rollCol:SetPoint("RIGHT", -8, 0)
        rollCol:SetText(entry.roll and tostring(entry.roll) or "--")
      end

      local awardBtn = T:CreateFlatButton(row, "Award & Announce", 136, 24, {
        bg = { 0.08, 0.24, 0.14, 0.96 },
        bgHover = { 0.12, 0.34, 0.20, 0.98 },
        border = { 0.22, 0.78, 0.42, 0.85 },
        textColor = T.COLORS.unique,
      })
      awardBtn:SetPoint("TOPRIGHT", -10, -8)
      awardBtn:SetFrameLevel(row:GetFrameLevel() + 5)
      awardBtn:SetScript("OnClick", function(button)
        if item:GetWinner() then return end
        local manualPick = self.selectedWinners[item.itemId]
        local winEntry = nil
        if manualPick then
          for _, e in ipairs(tied) do
            if RqLoot.Identity:IsSamePlayer(manualPick, e.player) then winEntry = e break end
          end
          if not winEntry then
            self.selectedWinners[item.itemId] = nil
          end
        end
        if not winEntry then
          -- Require either all contenders to have rolled or an explicit manual click on a tie.
          local allRolled = true
          for _, e in ipairs(tied) do if e.roll == nil then allRolled = false break end end
          if not allRolled and #tied >= 2 then
            RqLoot:Info("Wait for all rolls, cancel the round, or click a player's name to award manually.")
            return
          end
          winEntry = tied[1]
        end
        if not winEntry then return end
        button:Disable()
        local winnerName = winEntry.player
        local winRoll = winEntry.roll
        local others = {}
        for _, e in ipairs(tied) do
          if not RqLoot.Identity:IsSamePlayer(winnerName, e.player) then
            others[#others + 1] = string.format("%s %s", DisplayName(e.player), e.roll and tostring(e.roll) or "no roll")
          end
        end
        local tag = string.format("%sList #%d%s",
          data.isAlt and "Alt " or "",
          data.rank or 0,
          winRoll and (", Roll: " .. winRoll) or "")
        local otherStr = #others > 0 and table.concat(others, ", ") or nil
        self:AwardAndAnnounce(item, winnerName, tag, otherStr, false, winEntry.isOffspec)
      end)

      local s2Rolled, s2Total = self:GetActiveRollProgress(item.itemId)
      local s2HasMissing = false
      for _, e in ipairs(tied) do if e.roll == nil then s2HasMissing = true break end end
      local s2BtnText = (s2Rolled and string.format("Cancel %d/%d", s2Rolled, s2Total)) or (s2HasMissing and "Roll Item") or "Reroll Tie"
      local rerollBtn = T:CreateFlatButton(row, s2BtnText, 92, 24, {
        border = s2Rolled and { 0.90, 0.35, 0.35, 0.80 } or { 0.98, 0.78, 0.22, 0.70 },
        textColor = s2Rolled and { 1.0, 0.55, 0.55, 1.0 } or T.COLORS.tied,
      })
      rerollBtn:SetPoint("RIGHT", awardBtn, "LEFT", -6, 0)
      rerollBtn:SetFrameLevel(row:GetFrameLevel() + 5)
      rerollBtn:SetScript("OnClick", function()
        if self.activePublicRoll and self.activePublicRoll.itemId == item.itemId then
          self:CancelActivePublicRoll()
        else
          self:RerollTieItem(item, data)
        end
      end)
      rerollBtn:SetTooltipHandlers(function(button)
        GameTooltip:SetOwner(button, "ANCHOR_TOP")
        GameTooltip:SetText("Public /roll for Tied List Item", 1, 0.82, 0)
        GameTooltip:AddLine("Announces the tied list players in raid/party chat and triggers a server-side /roll (1-100) for each player.", 1, 1, 1, true)
        GameTooltip:Show()
      end, function() GameTooltip:Hide() end)

      y = y + rowHeight + 6
    end
  end

  y = y + 10

  -- 3. Unlisted Items — Parallel Bid & Auto-Roll
  local hdr3
  hdr3, y = CreateSectionHeader(content, y, "Not on List — Parallel Bids", "Upgrade > Conditional > Offspec · Public /roll", #unlistedList,
    T.COLORS.unlisted[1], T.COLORS.unlisted[2], T.COLORS.unlisted[3])
  self:TrackFrame(hdr3)

  if #unlistedList == 0 then
    local none = self:TrackFrame(CreateFrame("Frame", nil, content))
    none:SetPoint("TOPLEFT", 10, -y)
    none:SetSize(contentWidth - 20, 20)
    local nt = T:CreateFontString(none, 10, T.COLORS.textDim, "", "LEFT")
    nt:SetPoint("LEFT")
    nt:SetText("No unlisted items waiting for awards.")
    y = y + 24
  else
    for _, rec in ipairs(unlistedList) do
      local item = rec.item
      local d = rec.data or {}
      local cands = d.candidates or {}
      local displayCount = math.max(1, #cands)
      local rowHeight = 46 + (displayCount * 20)

      local row = self:TrackFrame(CreateFrame("Frame", nil, content, "BackdropTemplate"))
      row:SetPoint("TOPLEFT", 2, -y)
      row:SetSize(contentWidth - 4, rowHeight)
      T:ApplyBackdrop(row, T.COLORS.bgCard, T.COLORS.border, 1)
      T:CreateAccentBar(row, T.COLORS.unlisted[1], T.COLORS.unlisted[2], T.COLORS.unlisted[3], 3)

      local iconBtn = CreateFrame("Frame", nil, row)
      iconBtn:SetSize(300, 32)
      iconBtn:SetPoint("TOPLEFT", 10, -6)
      AttachItemTooltip(iconBtn, item)

      local iconHolder = T:CreateCroppedIcon(iconBtn, item, 28)
      iconHolder:SetPoint("LEFT", 0, 0)

      local itemText = T:CreateFontString(iconBtn, 12, T.COLORS.textPrimary, "", "LEFT")
      itemText:SetPoint("LEFT", iconHolder, "RIGHT", 9, 0)
      itemText:SetWidth(260)
      itemText:SetText(item.link or item.name or "Item")

      -- Compact response tally
      local tally = T:CreateFontString(row, 10, T.COLORS.textMuted, "", "LEFT")
      tally:SetPoint("LEFT", itemText, "RIGHT", 12, 0)
      tally:SetText(string.format("%d/%d responded  (%d Upg · %d Cond · %d OS · %d Pass)",
        d.totalResp or 0, d.groupSize or 1,
        d.upgCount or 0, d.condCount or 0, d.osCount or 0, d.passCount or 0))

      if #cands == 0 then
        local passCount = d.passCount or 0
        local waiting = T:CreateFontString(row, 11, passCount > 0 and T.COLORS.tied or T.COLORS.textDim, "", "LEFT")
        waiting:SetPoint("TOPLEFT", 48, -40)
        if passCount > 0 then
          local pendingCount = math.max(0, (d.groupSize or 1) - (d.totalResp or passCount))
          if pendingCount > 0 then
            waiting:SetText(string.format("No bids yet · %d passed · %d pending", passCount, pendingCount))
          else
            waiting:SetText(string.format("All %d bidder(s) passed — ready to disenchant.", passCount))
          end
        else
          waiting:SetText("Waiting for raiders to select Upgrade / Conditional / Offspec / Pass...")
        end

        local deBtn = T:CreateFlatButton(row, "Disenchant", 106, 24, {
          border = { 0.68, 0.48, 0.96, 0.80 },
          textColor = { 0.82, 0.66, 1.0 },
        })
        deBtn:SetPoint("TOPRIGHT", -10, -8)
        deBtn:RegisterForClicks("AnyUp")
        deBtn:SetScript("OnClick", function(button, mouseButton)
          self:DisenchantItem(item, button, mouseButton == "RightButton")
        end)
        deBtn:SetTooltipHandlers(function(button)
          GameTooltip:SetOwner(button, "ANCHOR_TOP")
          GameTooltip:SetText("Assign to Disenchant", 1, 0.82, 0)
          GameTooltip:AddLine("Left-click: assign to your last picked enchanter (or open picker).", 1, 1, 1, true)
          GameTooltip:AddLine("Right-click: choose a different enchanter.", 0.8, 0.9, 1, true)
          GameTooltip:Show()
        end, function() GameTooltip:Hide() end)
      else
        local defaultWinner = self.selectedWinners[item.itemId] or cands[1].player
        for i, c in ipairs(cands) do
          local isPicked = RqLoot.Identity:IsSamePlayer(defaultWinner, c.player)
          local lineBtn = CreateFrame("Button", nil, row, "BackdropTemplate")
          lineBtn:SetSize(contentWidth - 280, 18)
          lineBtn:SetPoint("TOPLEFT", 44, -(38 + (i - 1) * 20))
          if isPicked then
            T:ApplyBackdrop(lineBtn, T.COLORS.winnerRowBg, { 0.20, 0.86, 0.45, 0.35 }, 1)
          end
          lineBtn:SetAlpha(isPicked and 1 or 0.72)
          lineBtn:SetScript("OnClick", function()
            self.selectedWinners[item.itemId] = c.player
            self:Refresh()
          end)

          local cIcon = T:CreateClassIcon(lineBtn, GetPlayerClassFile(c.player), 12)
          cIcon:SetPoint("LEFT", 6, 0)

          local lt = T:CreateFontString(lineBtn, 11, T.COLORS.textPrimary, "", "LEFT")
          lt:SetPoint("LEFT", cIcon, "RIGHT", 6, 0)
          lt:SetText(string.format("%s %s", PlayerRankTag(c.player), ClassColoredName(c.player)))

          local tierCol = T:CreateFontString(lineBtn, 10, T.COLORS.textMuted, "", "RIGHT")
          tierCol:SetPoint("RIGHT", -56, 0)
          tierCol:SetText(c.label)

          local rollCol = T:CreateFontString(lineBtn, 11, c.roll and T.COLORS.accent or T.COLORS.textDim, isPicked and "OUTLINE" or "", "RIGHT")
          rollCol:SetPoint("RIGHT", -8, 0)
          rollCol:SetText(c.roll and tostring(c.roll) or "--")
        end

        local awardBtn = T:CreateFlatButton(row, "Award & Announce", 136, 24, {
          bg = { 0.08, 0.24, 0.14, 0.96 },
          bgHover = { 0.12, 0.34, 0.20, 0.98 },
          border = { 0.22, 0.78, 0.42, 0.85 },
          textColor = T.COLORS.unique,
        })
        awardBtn:SetPoint("TOPRIGHT", -10, -8)
        awardBtn:SetFrameLevel(row:GetFrameLevel() + 5)
        awardBtn:SetScript("OnClick", function(button)
          if item:GetWinner() then return end
          local topSort = cands[1] and cands[1].sort
          local manualPick = self.selectedWinners[item.itemId]
          local winCand = nil
          if manualPick then
            for _, c in ipairs(cands) do
              if RqLoot.Identity:IsSamePlayer(manualPick, c.player) then
                winCand = c
                break
              end
            end
            if not winCand then
              self.selectedWinners[item.itemId] = nil
            end
          end
          if not winCand then
            local autoPick = self.autoRollWinners and self.autoRollWinners[item.itemId]
            if autoPick then
              for _, c in ipairs(cands) do
                if c.sort == topSort and RqLoot.Identity:IsSamePlayer(autoPick, c.player) then
                  winCand = c
                  break
                end
              end
              if not winCand and self.autoRollWinners then
                self.autoRollWinners[item.itemId] = nil
              end
            end
          end
          if not winCand then
            local topTier = {}
            local allRolled = true
            for _, c in ipairs(cands) do
              if c.sort == topSort then
                topTier[#topTier + 1] = c
                if c.roll == nil then allRolled = false end
              end
            end
            if #topTier >= 2 and not allRolled then
              RqLoot:Info("Click Roll Item, wait for all rolls, or click a player's name to award manually.")
              return
            end
            winCand = cands[1]
          end
          if not winCand then return end
          button:Disable()
          local winnerName = winCand.player
          local others = {}
          for _, c in ipairs(cands) do
            if not RqLoot.Identity:IsSamePlayer(winnerName, c.player) then
              others[#others + 1] = string.format("%s %s (%s%s)",
                DisplayName(c.player),
                c.roll and tostring(c.roll) or "no roll",
                c.isAlt and "Alt " or "",
                c.label)
            end
          end
          local tag = string.format("%s%s%s",
            winCand.isAlt and "Alt " or "",
            winCand.label,
            winCand.roll and (", Roll: " .. winCand.roll) or "")
          local otherStr = #others > 0 and table.concat(others, ", ") or nil
          local isOS = (winCand.label == "Offspec")
          self:AwardAndAnnounce(item, winnerName, tag, otherStr, false, isOS)
        end)

        if #cands >= 2 then
          local s3Rolled, s3Total = self:GetActiveRollProgress(item.itemId)
          local topSort = cands[1].sort
          local s3TopCount, s3Missing = 0, false
          for _, c in ipairs(cands) do
            if c.sort == topSort then
              s3TopCount = s3TopCount + 1
              if c.roll == nil then s3Missing = true end
            end
          end
          if s3TopCount >= 2 then
            local s3BtnText = (s3Rolled and string.format("Cancel %d/%d", s3Rolled, s3Total)) or (s3Missing and "Roll Item") or "Reroll Tie"
            local rerollBtn = T:CreateFlatButton(row, s3BtnText, 92, 24, {
              border = s3Rolled and { 0.90, 0.35, 0.35, 0.80 } or { 0.98, 0.78, 0.22, 0.70 },
              textColor = s3Rolled and { 1.0, 0.55, 0.55, 1.0 } or T.COLORS.tied,
            })
            rerollBtn:SetPoint("RIGHT", awardBtn, "LEFT", -6, 0)
            rerollBtn:SetFrameLevel(row:GetFrameLevel() + 5)
            rerollBtn:SetScript("OnClick", function()
              if self.activePublicRoll and self.activePublicRoll.itemId == item.itemId then
                self:CancelActivePublicRoll()
              else
                self:RerollUnlistedTie(item, cands)
              end
            end)
            rerollBtn:SetTooltipHandlers(function(button)
              GameTooltip:SetOwner(button, "ANCHOR_TOP")
              GameTooltip:SetText("Public /roll for Top Bidders", 1, 0.82, 0)
              GameTooltip:AddLine("Announces the top-tier bidders in raid/party chat and triggers a server-side /roll (1-100) for each player.", 1, 1, 1, true)
              GameTooltip:Show()
            end, function() GameTooltip:Hide() end)
          end
        end
      end

      y = y + rowHeight + 6
    end
  end

  -- 4. Assigned (optional — combines live session awards with Loot Log so traded items stay visible)
  if self.showAssigned then
    local displayAssigned = {}
    local seenAssigned = {}
    for _, rec in ipairs(assignedList) do
      local item = rec.item
      local w = rec.data and rec.data.winner or "?"
      local plainName = PlainItemName(item.name or item.link)
      local dedupKey = tostring(item.blizzardItemId or plainName):lower() .. "::" .. DisplayName(w):lower()
      seenAssigned[dedupKey] = true
      displayAssigned[#displayAssigned + 1] = { item = item, winner = w, tag = nil }
    end
    local logEntries = db.sessionLootLog or {}
    for i = #logEntries, 1, -1 do
      local e = logEntries[i]
      local plainName = PlainItemName(e.item)
      local dedupKey = tostring(e.itemId or plainName):lower() .. "::" .. DisplayName(e.winner or "?"):lower()
      if not seenAssigned[dedupKey] then
        seenAssigned[dedupKey] = true
        displayAssigned[#displayAssigned + 1] = { item = nil, itemName = e.item or "Item", winner = e.winner or "?", tag = e.tag }
      end
    end

    y = y + 10
    local hdr4
    hdr4, y = CreateSectionHeader(content, y, "Assigned Items", "Completed awards", #displayAssigned,
      T.COLORS.assigned[1], T.COLORS.assigned[2], T.COLORS.assigned[3])
    self:TrackFrame(hdr4)

    if #displayAssigned == 0 then
      local none = self:TrackFrame(CreateFrame("Frame", nil, content))
      none:SetPoint("TOPLEFT", 10, -y)
      none:SetSize(contentWidth - 20, 20)
      local nt = T:CreateFontString(none, 10, T.COLORS.textDim, "", "LEFT")
      nt:SetPoint("LEFT", 0, 0)
      nt:SetText("No assigned items yet.")
      y = y + 24
    else
      for _, rec in ipairs(displayAssigned) do
        local row = self:TrackFrame(CreateFrame("Frame", nil, content, "BackdropTemplate"))
        row:SetPoint("TOPLEFT", 2, -y)
        row:SetSize(contentWidth - 4, 34)
        T:ApplyBackdrop(row, { 0.055, 0.064, 0.085, 0.78 }, T.COLORS.border, 1)
        T:CreateAccentBar(row, T.COLORS.assigned[1], T.COLORS.assigned[2], T.COLORS.assigned[3], 3)

        if rec.item then
          local iconBtn = CreateFrame("Frame", nil, row)
          iconBtn:SetSize(300, 26)
          iconBtn:SetPoint("TOPLEFT", 10, -4)
          AttachItemTooltip(iconBtn, rec.item)
          local iconHolder = T:CreateCroppedIcon(iconBtn, rec.item, 22)
          iconHolder:SetPoint("LEFT", 0, 0)
          local itemText = T:CreateFontString(iconBtn, 11, T.COLORS.textMuted, "", "LEFT")
          itemText:SetPoint("LEFT", iconHolder, "RIGHT", 8, 0)
          itemText:SetText(rec.item.link or rec.item.name or "Item")
        else
          local itemText = T:CreateFontString(row, 11, T.COLORS.textMuted, "", "LEFT")
          itemText:SetPoint("LEFT", 14, 0)
          itemText:SetText(rec.itemName or "Item")
        end

        local rightAnchor = row
        local rightOffset = -12
        if rec.item then
          local undoBtn = T:CreateFlatButton(row, "Undo Award", 84, 22, {
            bg = { 0.19, 0.10, 0.08, 0.95 },
            bgHover = { 0.28, 0.14, 0.10, 0.98 },
            border = { 0.72, 0.36, 0.22, 0.80 },
            textColor = T.COLORS.danger,
          })
          undoBtn:SetPoint("RIGHT", row, "RIGHT", -10, 0)
          undoBtn:SetFrameLevel(row:GetFrameLevel() + 5)
          local targetItem = rec.item
          local prevWinner = rec.winner
          undoBtn:SetScript("OnClick", function()
            local session = RqLoot.master and RqLoot.master.ownSession
            if not session or not targetItem then return end
            session:ReopenItem(targetItem)
            self:OnItemReopened(targetItem, prevWinner)
            self:ScheduleRefresh()
          end)
          undoBtn:SetTooltipHandlers(function(button)
            GameTooltip:SetOwner(button, "ANCHOR_TOP")
            GameTooltip:SetText("Undo Award", 1, 0.82, 0)
            GameTooltip:AddLine("Reopens this item and removes its Loot Log entry so you can pick a different winner.", 1, 1, 1, true)
            GameTooltip:Show()
          end, function() GameTooltip:Hide() end)
          rightAnchor = undoBtn
          rightOffset = -10
        end

        local winText = T:CreateFontString(row, 11, T.COLORS.textMuted, "", "RIGHT")
        if rightAnchor == row then
          winText:SetPoint("RIGHT", row, "RIGHT", rightOffset, 0)
        else
          winText:SetPoint("RIGHT", rightAnchor, "LEFT", rightOffset, 0)
        end
        local tagSuffix = (rec.tag and rec.tag ~= "") and ("  |cff88929e(" .. rec.tag .. ")|r") or ""
        winText:SetText("Awarded to " .. ClassColoredName(rec.winner) .. tagSuffix)

        y = y + 38
      end
    end
  end

  content:SetHeight(math.max(120, y + 14))
end

function RollPanel:Show()
  if not RqLoot:CanAccessLootMaster() then
    RqLoot:Info("Only the Raid Leader, Raid Assistants, or Master Looter can open /aqpanel.")
    return
  end
  local f = self:CreateWindow()
  f:Show()
  self:Refresh()
end

function RollPanel:Hide()
  if self.window then self.window:Hide() end
end

function RollPanel:Toggle()
  if not RqLoot:CanAccessLootMaster() then
    RqLoot:Info("Only the Raid Leader, Raid Assistants, or Master Looter can open /aqpanel.")
    return
  end
  if self.window and self.window:IsShown() then
    self:Hide()
  else
    self:Show()
  end
end
