local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")

local Session = {}
Session.__index = Session
RqLoot.Session = Session

-- Lua APIs
local pairs, next, math, setmetatable, type, wipe = pairs, next, math, setmetatable, type, wipe
local string, table, tonumber = string, table, tonumber

local function NewSessionState(owner, options)
  options = options or {}
  local identity = RqLoot.Identity
  local ownerGuid = options.ownerGuid or (owner and identity:GetGuid(owner)) or identity:GetLocalGuid()
  local ownerName = options.ownerName or (owner and identity:GetFullName(owner)) or identity:GetLocalFullName()
  local sessionId = options.sessionId or identity:CreateSessionId(ownerGuid)

  return {
    sessionId = sessionId,
    owner = owner or ownerName,
    ownerGuid = ownerGuid,
    ownerName = ownerName,
    itemRevision = options.itemRevision or 0,
    bidRevision = options.bidRevision or 0,
    nextItemId = options.nextItemId or 1,
    items = {}, -- itemId -> item
    itemOrder = {}, -- display order of itemIds
    removedItemIds = {}, -- tombstoned itemIds
    -- Keyed by itemId (not item-object identity) so bid/vote/assignment data
    -- can be recorded the instant it arrives, independent of whether the
    -- item-pool axis has materialized the corresponding Item object locally
    -- yet -- see Client:ApplyBidRequestEntry and BidOnItem's design intent
    -- (items and bids travel on independent channels; bid data must not
    -- depend on item-pool delivery order).
    bids = {}, -- itemId -> { player -> bid }
    bidderGear = {},
    bidderNotes = {}, -- itemId -> { player -> note string }
    bidderAutobid = {}, -- itemId -> { player -> true if that bid was auto-placed }
    bidderRolls = {},   -- itemId -> { player -> locked 1..100 roll }
    -- Officer voting (advisory only -- see Master:CastVote). itemVotes is the
    -- tally: itemId -> { candidatePlayer -> { voterGuid -> voterName } }.
    -- itemVoterChoice is the reverse index (itemId -> voterGuid -> candidatePlayer)
    -- so a voter's prior pick can be found and retracted when they vote again.
    itemVotes = {},
    itemVoterChoice = {},
    assignments = {},
    assignmentReasons = {},
    assignmentHolders = {},
    readOnly = options.readOnly or false,
    ended = false,
    policy = options.policy or {
      bidSchema = RqLoot.Protocol:GetBidSchema(),
      officerViewOnly = true,
    },
  }
end

function Session:Create(owner, options)
  local session = NewSessionState(owner, options)
  setmetatable(session, Session)
  RqLoot:AddMessageSystem(session)
  return session
end

function Session:CreateOwned(options)
  options = options or {}
  options.ownerGuid = RqLoot.Identity:GetLocalGuid()
  options.ownerName = RqLoot.Identity:GetLocalFullName()
  options.readOnly = false

  local existing = RqLoot.SessionRegistry:GetOwnedSession()
  if existing and not existing.ended then
    return existing
  end

  local session = self:Create(options.ownerName, options)
  local ok, err = RqLoot.SessionRegistry:Register(session)
  if not ok then
    RqLoot:Debug("CreateOwned register failed", err)
    local owned = RqLoot.SessionRegistry:GetOwnedSession()
    if owned then return owned end
  end
  return session
end

function Session:IsOwnedBy(player)
  return RqLoot.Identity:IsSamePlayer(player, self.ownerGuid or self.ownerName or self.owner)
end

function Session:IsLocallyOwned()
  -- Ownership is by GUID/name only. readOnly must not strip local ownership
  -- (ApplySnapshot used to flip readOnly and break ML add/clear).
  return self:IsOwnedBy(RqLoot.Identity:GetLocalGuid())
end

function Session:IsMasterOwnSession()
  local master = RqLoot.master
  return master ~= nil and self == master.ownSession
end

function Session:EnableLog()
  if not self.log then
    self.log = RqLoot.SessionLog:Create()
  end
end

function Session:IsWritable()
  -- Live ML ownSession is always mutable. Snapshot echoes / SESSION_END races used
  -- to leave it ended+readOnly while the UI still showed "Your Session".
  if self:IsMasterOwnSession() then
    self.ended = false
    self.readOnly = false
    return true
  end
  if self.ended then return false end
  return not self.readOnly
end

-- itemRevision (add/remove/clear) and bidRevision (award/reopen) are
-- independent axes -- see Master:OnProtocolSyncRequest's two-axis scoping.
function Session:BumpItemRevision()
  self.itemRevision = (self.itemRevision or 0) + 1
  return self.itemRevision
end

function Session:BumpBidRevision()
  self.bidRevision = (self.bidRevision or 0) + 1
  return self.bidRevision
end

function Session:GetNextItemId()
  local itemId = self.nextItemId or 1
  self.nextItemId = itemId + 1
  return itemId
end

function Session:Contains(item)
  if not item then return false end

  if item.itemId and self.items[item.itemId] then
    return true
  end

  if item.guid then
    for _, it in pairs(self.items) do
      if it.guid == item.guid then return true end
    end
  end

  return false
end

function Session:GetItemById(itemId)
  return itemId and self.items[itemId] or nil
end

function Session:GetIndexOfItemId(itemId)
  if not itemId then return nil end
  for index, id in ipairs(self.itemOrder) do
    if id == itemId then return index end
  end
  return nil
end

function Session:GetIndexOfItem(item)
  if not item then return nil end
  if item.itemId then
    return self:GetIndexOfItemId(item.itemId)
  end

  for index, itemId in ipairs(self.itemOrder) do
    if self.items[itemId] == item then return index end
  end
  return nil
end

function Session:GetItemCount()
  return #self.itemOrder
end

function Session:AddItem(item, index, skipLog, allowSoulbound)
  if not item then return false end
  if not self:IsWritable() then
    if not skipLog then
      RqLoot:Error("Remote sessions are read-only")
    end
    return false
  end

  -- Disallow soulbound items, unless the caller has already confirmed this
  -- one explicitly (Master:ContainerFrameItemButton_OnModifiedClick's
  -- soulbound confirmation popup) -- a permanently-untradeable item can't
  -- actually be handed to whoever "wins" it, so this stays opt-in per item,
  -- never a blanket allowance.
  if item.isBound and not item:IsTradeable() and not allowSoulbound then
    if not skipLog then
      RqLoot:Error("Soulbound items can't be added to the loot session")
    end
    return false
  end

  -- Disallow duplicate items (by guid) and never reuse removed itemIds.
  if self:Contains(item) then
    if not skipLog then
      RqLoot:Error("That item is already in the loot session!")
    end
    return false
  end

  local itemId = item.itemId
  if itemId then
    if self.items[itemId] or self.removedItemIds[itemId] then
      if not skipLog then
        RqLoot:Error("Item ID is already used or tombstoned")
      end
      return false
    end
    if itemId >= (self.nextItemId or 1) then
      self.nextItemId = itemId + 1
    end
  else
    itemId = self:GetNextItemId()
    item.itemId = itemId
  end

  self.items[itemId] = item

  -- `index` is display order only; item identity is immutable itemId.
  if index and index >= 1 and index <= (#self.itemOrder + 1) then
    table.insert(self.itemOrder, index, itemId)
  else
    table.insert(self.itemOrder, itemId)
  end

  if item:GetStatus() == RqLoot.STATUS.NONE then
    item:SetStatus(RqLoot.STATUS.BIDDING)
  end

  local revision = self:BumpItemRevision()
  local displayIndex = self:GetIndexOfItemId(itemId)
  RqLoot.Diagnostics:Log("SIDEBAR", "Session:AddItem firing",
    "masterCallbacksAttached="..tostring(self.masterCallbacksAttached),
    "sessionId="..tostring(self.sessionId))
  self:FireMessage(RqLoot.MESSAGE.ADD_ITEM, displayIndex, item, itemId, revision)
  self:FireMessage(RqLoot.MESSAGE.ON_CHANGE, displayIndex, itemId, revision)

  return true, itemId, revision
end

function Session:GetBidForPlayer(item, player)
  local itemBids = item and self.bids[item.itemId]
  if not itemBids or not player then return nil end
  if itemBids[player] ~= nil then return itemBids[player] end

  local fullName = RqLoot.Identity:GetFullName(player)
  if fullName and itemBids[fullName] ~= nil then return itemBids[fullName] end

  local guid = RqLoot.Identity:GetGuid(player)
  if guid and itemBids[guid] ~= nil then return itemBids[guid] end

  for name, bid in pairs(itemBids) do
    if RqLoot.Identity:IsSamePlayer(name, player) then
      return bid
    end
  end
  return nil
end

function Session:GetBidCountForItem(item, includePass)
  local itemBids = item and self.bids[item.itemId]
  if not itemBids then return 0 end

  local count = 0
  for _, bid in pairs(itemBids) do
    local isPass = RqLoot.Protocol:IsPassLike(bid)
      or bid == RqLoot.BID.PASS
    if not isPass or includePass then
      count = count + 1
    end
  end

  return count
end

function Session:GetBidderNote(item, player)
  return self:GetBidderNoteById(item and item.itemId, player)
end

function Session:GetBidderNoteById(itemId, player)
  local itemNotes = itemId and self.bidderNotes[itemId]
  if not itemNotes or not player then return nil end
  if itemNotes[player] ~= nil then return itemNotes[player] end

  local fullName = RqLoot.Identity:GetFullName(player)
  if fullName and itemNotes[fullName] ~= nil then return itemNotes[fullName] end

  local guid = RqLoot.Identity:GetGuid(player)
  if guid and itemNotes[guid] ~= nil then return itemNotes[guid] end

  for name, note in pairs(itemNotes) do
    if RqLoot.Identity:IsSamePlayer(name, player) then
      return note
    end
  end
  return nil
end

function Session:SetBidderNote(item, player, note)
  if not item or not player then return end
  local itemNotes = self.bidderNotes[item.itemId] or {}
  note = RqLoot.Protocol:SanitizeNote(note)
  if note then
    itemNotes[player] = note
  else
    itemNotes[player] = nil
  end
  self.bidderNotes[item.itemId] = itemNotes
end

-- Whether a player's CURRENT bid on an item was placed by Autobid rather
-- than a manual click -- purely a display hint for Master's candidate row
-- (see BID_COLORS/response text), never consulted for bid ranking/priority.
-- Returns false, or a string label (e.g. "Resto/T5" -- see Autobid:
-- GetActiveBisLabel) describing which spec+phase config produced the bid.
-- Explicitly overwritten (not just set-if-true) on every bid application, so
-- a manual re-bid over an autobid correctly clears the flag.
function Session:GetBidderAutobid(item, player)
  local itemFlags = item and self.bidderAutobid[item.itemId]
  if not itemFlags or not player then return false end
  if itemFlags[player] ~= nil then return itemFlags[player] end

  local fullName = RqLoot.Identity:GetFullName(player)
  if fullName and itemFlags[fullName] ~= nil then return itemFlags[fullName] end

  local guid = RqLoot.Identity:GetGuid(player)
  if guid and itemFlags[guid] ~= nil then return itemFlags[guid] end

  for name, flag in pairs(itemFlags) do
    if RqLoot.Identity:IsSamePlayer(name, player) then
      return flag
    end
  end
  return false
end

function Session:GetBidderRoll(item, player)
  if not item or not player then return nil end
  return self:GetBidderRollById(item.itemId, player)
end

function Session:GetBidderRollById(itemId, player)
  if not itemId or not player or not self.bidderRolls then return nil end
  local bucket = self.bidderRolls[itemId]
  if not bucket then return nil end
  if bucket[player] ~= nil then return bucket[player] end
  for name, val in pairs(bucket) do
    if RqLoot.Identity:IsSamePlayer(name, player) then
      return val
    end
  end
  return nil
end

function Session:SetBidderRoll(item, player, roll, force)
  if not item or not player then return nil end
  local num = tonumber(roll)
  if not num or num < 1 or num > 100 then return self:GetBidderRoll(item, player) end
  num = math.floor(num)
  self.bidderRolls = self.bidderRolls or {}
  local bucket = self.bidderRolls[item.itemId] or {}
  for name, val in pairs(bucket) do
    if RqLoot.Identity:IsSamePlayer(name, player) then
      if not force then return val end
      bucket[name] = nil
    end
  end
  bucket[player] = num
  self.bidderRolls[item.itemId] = bucket
  return num
end

function Session:SetBidderAutobid(item, player, isAutobid)
  if not item or not player then return end
  local itemFlags = self.bidderAutobid[item.itemId] or {}
  itemFlags[player] = isAutobid or false
  self.bidderAutobid[item.itemId] = itemFlags
end

-- Officer voting -- purely advisory (see Master:CastVote/ApplyVoteRequest).
-- Never read by ApplyOwnerBidAndGear/AssignItem or any award-authority path.
-- Returns the vote count and a sorted array of voter display names, for the
-- RQLM "Votes" column and its hover tooltip.
function Session:GetVotesForCandidate(item, candidatePlayer)
  local itemVotes = item and self.itemVotes[item.itemId]
  local voters = itemVotes and itemVotes[candidatePlayer]
  if not voters then return 0, nil end

  local names = {}
  for _, voterName in pairs(voters) do
    names[#names + 1] = voterName
  end
  table.sort(names)
  return #names, names
end

-- Which candidate (if any) this voter currently has their single vote on for
-- this item -- used both to toggle a repeat click off and to move a vote
-- when the same voter picks a different candidate.
function Session:GetVoterChoice(item, voterGuid)
  local choices = item and self.itemVoterChoice[item.itemId]
  return choices and choices[voterGuid]
end

-- One vote per officer per item. Voting for the candidate you already picked
-- retracts it; voting for someone else moves it. candidatePlayer == nil just
-- retracts whatever this voter had picked.
function Session:SetVote(item, voterGuid, voterName, candidatePlayer)
  if not item or not voterGuid then return end

  local choices = self.itemVoterChoice[item.itemId] or {}
  local prior = choices[voterGuid]
  local votes = self.itemVotes[item.itemId] or {}

  if prior then
    local priorVoters = votes[prior]
    if priorVoters then
      priorVoters[voterGuid] = nil
      if not next(priorVoters) then votes[prior] = nil end
    end
  end

  if candidatePlayer and candidatePlayer ~= prior then
    local candidateVoters = votes[candidatePlayer] or {}
    candidateVoters[voterGuid] = voterName
    votes[candidatePlayer] = candidateVoters
    choices[voterGuid] = candidatePlayer
  else
    choices[voterGuid] = nil
  end

  self.itemVotes[item.itemId] = votes
  self.itemVoterChoice[item.itemId] = choices
end

-- noteSpecified: when true, `note` replaces the stored note (nil clears).
-- isAutobid: true when this bid came from Client:AutobidBisItems rather than
-- a manual click -- purely a Master display hint (Session:GetBidderAutobid),
-- never mixed into bid/gear/note change detection below.
function Session:ApplyOwnerBidAndGear(player, item, bid, gear1, gear2, classId, note, noteSpecified, isAutobid, roll)
  if not player or not item then return false, "bad_args" end
  if not self:IsWritable() then
    return false, "read_only"
  end

  local semanticBid = RqLoot.Protocol:NormalizeBid(bid)
  if not semanticBid then
    return false, "unknown_bid"
  end

  local itemBids = self.bids[item.itemId] or {}
  local itemGear = self.bidderGear[item.itemId] or {}
  local currentGear = self:ResolveBidderGearEntry(itemGear, player)
  local bidChanged = itemBids[player] ~= semanticBid
  if not bidChanged then
    for name, existingBid in pairs(itemBids) do
      if name ~= player and RqLoot.Identity:IsSamePlayer(name, player) then
        bidChanged = existingBid ~= semanticBid
        break
      end
    end
  end
  -- Nil gear1/gear2 mean "keep prior" (LOOT_ACK / earlier bid). classId alone never wipes gear.
  local nextGear1 = gear1 ~= nil and gear1 or (currentGear and currentGear[1])
  local nextGear2 = gear2 ~= nil and gear2 or (currentGear and currentGear[2])
  local nextClassId = classId ~= nil and classId or (currentGear and currentGear.classId)
  local gearChanged = not currentGear
    or currentGear[1] ~= nextGear1
    or currentGear[2] ~= nextGear2
    or currentGear.classId ~= nextClassId

  local currentNote = self:GetBidderNote(item, player)
  local nextNote = currentNote
  local noteChanged = false
  if noteSpecified then
    nextNote = RqLoot.Protocol:SanitizeNote(note)
    noteChanged = currentNote ~= nextNote
  end

  if not bidChanged and not gearChanged and not noteChanged then
    return true, self.bidRevision, semanticBid, false
  end

  for name in pairs(itemBids) do
    if name ~= player and RqLoot.Identity:IsSamePlayer(name, player) then
      itemBids[name] = nil
    end
  end
  itemBids[player] = semanticBid
  self.bids[item.itemId] = itemBids
  self:WriteBidderGearEntry(item, player, nextGear1, nextGear2, nextClassId)
  if noteSpecified then
    self:SetBidderNote(item, player, nextNote)
  end
  self:SetBidderAutobid(item, player, isAutobid)
  if not RqLoot.Protocol:IsPassLike(semanticBid) then
    if roll and tonumber(roll) then
      self:SetBidderRoll(item, player, roll, false)
    elseif not self:GetBidderRoll(item, player) then
      self:SetBidderRoll(item, player, math.random(1, 100), false)
    end
  end

  -- Deliberately NOT bumping revision here. This used to fire on every
  -- individual bid; in a busy raid that meant revision climbing 200-300+
  -- within under two minutes from bidding alone -- confirmed against live
  -- log evidence and directly counterproductive to
  -- Master:AllowViewRequest's lean-delta check (which needs revision to
  -- plausibly still match what a client last saw). BID_REQUEST carries no
  -- real revision at all now (see Client:ApplyBidRequestEntry) -- bids
  -- never need to participate in the revision-ordering scheme, since
  -- there's no confirmation broadcast whose delivery order needs to be
  -- guaranteed relative to it. Safe per investigation: revision is used
  -- purely as an ordering/staleness signal everywhere (SessionRegistry
  -- :ShouldAcceptRevision), never as a per-bid unique identity or a count
  -- -- no BID_ITEM/BID_GEAR listener below reads this callback's revision
  -- argument at all.
  self:FireMessage(RqLoot.MESSAGE.BID_ITEM, item, semanticBid, player, self.bidRevision)
  self:FireMessage(RqLoot.MESSAGE.BID_GEAR, item, player)
  return true, self.bidRevision, semanticBid, true
end

function Session:ApplyBidApplied(player, item, bid, gear1, gear2, classId, revision, note, noteSpecified, isAutobid, roll)
  if not player or not item then return false, "bad_args" end

  local semanticBid = RqLoot.Protocol:NormalizeBid(bid)
  if not semanticBid then
    return false, "unknown_bid"
  end

  local itemBids = self.bids[item.itemId] or {}
  for name in pairs(itemBids) do
    if name ~= player and RqLoot.Identity:IsSamePlayer(name, player) then
      itemBids[name] = nil
    end
  end
  itemBids[player] = semanticBid
  self.bids[item.itemId] = itemBids

  local itemGear = self.bidderGear[item.itemId] or {}
  local prior = self:ResolveBidderGearEntry(itemGear, player)
  local nextGear1 = gear1 ~= nil and gear1 or (prior and prior[1])
  local nextGear2 = gear2 ~= nil and gear2 or (prior and prior[2])
  local nextClassId = classId ~= nil and classId or (prior and prior.classId)
  if nextGear1 ~= nil or nextGear2 ~= nil or nextClassId ~= nil or prior then
    self:WriteBidderGearEntry(item, player, nextGear1, nextGear2, nextClassId)
  end

  if noteSpecified then
    self:SetBidderNote(item, player, note)
  end
  self:SetBidderAutobid(item, player, isAutobid)
  if roll and tonumber(roll) and not RqLoot.Protocol:IsPassLike(semanticBid) then
    self:SetBidderRoll(item, player, roll, false)
  end

  if revision then
    RqLoot.SessionRegistry:ApplyBidRevision(self, revision)
  end

  self:FireMessage(RqLoot.MESSAGE.BID_ITEM, item, semanticBid, player, revision or self.bidRevision)
  self:FireMessage(RqLoot.MESSAGE.BID_GEAR, item, player)
  return true, semanticBid
end

-- Prefer an entry that actually carries gear links when aliases collide.
function Session:ResolveBidderGearEntry(itemGear, player)
  if not itemGear or not player then return nil, nil end

  local bestKey, bestGear
  local function consider(key, gear)
    if not key or not gear then return end
    if not bestGear then
      bestKey, bestGear = key, gear
      return
    end
    local bestHas = bestGear[1] or bestGear[2]
    local newHas = gear[1] or gear[2]
    if newHas and not bestHas then
      bestKey, bestGear = key, gear
    end
  end

  consider(player, itemGear[player])

  local fullName = RqLoot.Identity:GetFullName(player)
  if fullName then consider(fullName, itemGear[fullName]) end

  local guid = RqLoot.Identity:GetGuid(player)
  if guid then consider(guid, itemGear[guid]) end

  for name, gear in pairs(itemGear) do
    if RqLoot.Identity:IsSamePlayer(name, player) then
      consider(name, gear)
    end
  end
  return bestGear, bestKey
end

function Session:WriteBidderGearEntry(item, player, gear1, gear2, classId)
  if not item or not player then return end
  local itemGear = self.bidderGear[item.itemId] or {}
  for name in pairs(itemGear) do
    if name ~= player and RqLoot.Identity:IsSamePlayer(name, player) then
      itemGear[name] = nil
    end
  end
  itemGear[player] = { gear1, gear2, classId = classId }
  self.bidderGear[item.itemId] = itemGear
end

function Session:GetBidderGear(item, player)
  local itemGear = item and self.bidderGear[item.itemId]
  if not itemGear or not player then return nil end
  return (self:ResolveBidderGearEntry(itemGear, player))
end

-- Batch RCLC-style lootAck gear without N UI reloads.
function Session:ApplyLootAckGear(player, entries, classId)
  if not player or self.readOnly then return false end
  if type(entries) ~= "table" then return false end

  local changed = false
  for _, entry in ipairs(entries) do
    local itemId = entry and entry.itemId
    local item = itemId and self:GetItemById(itemId)
    if item then
      local gear1, gear2 = entry.gear1, entry.gear2
      local current = self:GetBidderGear(item, player)
      local nextGear1 = gear1 ~= nil and gear1 or (current and current[1])
      local nextGear2 = gear2 ~= nil and gear2 or (current and current[2])
      local nextClassId = classId ~= nil and classId or (current and current.classId)
      if not current
        or current[1] ~= nextGear1
        or current[2] ~= nextGear2
        or current.classId ~= nextClassId
      then
        self:WriteBidderGearEntry(item, player, nextGear1, nextGear2, nextClassId)
        changed = true
      end
    end
  end
  if changed then
    self:FireMessage(RqLoot.MESSAGE.ON_CHANGE)
  end
  return changed
end

function Session:AssignItem(item, winner, isByRandom, reason)
  reason = reason or RqLoot.Protocol.ASSIGNMENT.STANDARD
  if not item
    or (self.assignments[item.itemId] == winner and self.assignmentReasons[item.itemId] == reason)
  then
    return
  end
  if not self:IsWritable() then
    RqLoot:Error("Remote sessions are read-only")
    return
  end

  isByRandom = isByRandom or false

  -- Whoever physically holds the item -- normally the session owner, but a
  -- chat-link add (Master:ShowItemHolderMenu) can name a different raider.
  -- Falls back to the owner when unset, matching every other holder
  -- consumer (TradeQueue, ApplyAssignment) so a nil holder never means
  -- "nobody."
  local holder = (item.GetHolder and item:GetHolder()) or self.ownerName or self.owner

  -- Who had it before this call (nil for a first award) -- lets the ML's
  -- raid announcement say "Changed [item] from A to B" (Master:
  -- FlushAssignBatch). Local-only, never sent over the wire.
  local previousWinner = self.assignments[item.itemId]
  local previousReason = self.assignmentReasons[item.itemId]

  self.assignments[item.itemId] = winner
  self.assignmentReasons[item.itemId] = reason
  self.assignmentHolders[item.itemId] = holder
  item:SetWinner(winner)

  if self.log then
    local bid = self:GetBidForPlayer(item, winner)
    local legacyBid = RqLoot.Protocol.SEMANTIC_BID_TO_LEGACY[bid] or bid
    self.log:Write(item, legacyBid)
  end

  -- Persistent cross-session history (Core/History.lua) -- independent
  -- lifetime from self.log, which is a fresh in-memory object per session
  -- (see Session:EnableLog) and never survives a reload. Written here
  -- rather than threaded through SessionLog:Write so the two features'
  -- lifetimes stay uncoupled, same reasoning as DebugLog:Clear (Log.lua)
  -- never touching its own persisted copy. This is the owner/loot-master's
  -- own copy of the award; every OTHER raider records their own copy from
  -- the receiving side instead (Client:ApplyAssignItemEntry), since that's
  -- where their client actually observes the assignment.
  if RqLoot.History then
    RqLoot.History:RecordAward(item, winner, reason, self.sessionId)
  end

  local revision = self:BumpBidRevision()
  self:FireMessage(RqLoot.MESSAGE.ASSIGN_ITEM, item, winner, isByRandom, revision, reason, holder,
    previousWinner, previousReason)
end

-- Explicit reopen path rather than AssignItem(item, nil) -- a nil winner
-- would silently overload "assign" everywhere that reads winner/GetWinner
-- (the session log write being the concrete one this replaced: it wrote an
-- "awarded to nobody" entry). This keeps its own log/message semantics.
function Session:ReopenItem(item)
  if not item or not item:GetWinner() then return end
  if not self:IsWritable() then
    RqLoot:Error("Remote sessions are read-only")
    return
  end

  -- Who had it, for the ML's "was re-opened for bidding" announcement.
  local previousWinner = self.assignments[item.itemId]

  self.assignments[item.itemId] = nil
  self.assignmentReasons[item.itemId] = nil
  self.assignmentHolders[item.itemId] = nil
  item:SetWinner(nil)

  if self.log then
    self.log:Remove(item)
  end

  -- History keeps ONE row per dropped item per session: a reopen clears
  -- that row's winner (hidden in RQLH until re-awarded), and the next
  -- AssignItem fills the same row back in. See History:RecordReopen.
  if RqLoot.History then
    RqLoot.History:RecordReopen(item, self.sessionId)
  end

  local revision = self:BumpBidRevision()
  self:FireMessage(RqLoot.MESSAGE.REOPEN_ITEM, item, revision, previousWinner)
end

function Session:GetAssignmentReason(item)
  return (item and self.assignmentReasons[item.itemId]) or RqLoot.Protocol.ASSIGNMENT.STANDARD
end

-- Who to trade this item's winner with -- may be a different raider than
-- the session owner (see Item:GetHolder). Falls back to the owner for any
-- assignment recorded before this field existed.
function Session:GetAssignmentHolder(item)
  return (item and self.assignmentHolders[item.itemId]) or self.ownerName or self.owner
end

function Session:GetItemsAssignedToPlayer(player)
  local items = {}
  if not player then return items end

  for itemId, winner in pairs(self.assignments) do
    -- Trade partners often resolve as short names; winners are stored full-name.
    if winner == player or RqLoot.Identity:IsSamePlayer(winner, player) then
      local item = self.items[itemId]
      if item then table.insert(items, item) end
    end
  end

  return items
end

function Session:RemoveItem(item)
  local itemId = item and item.itemId or nil
  if not itemId then
    local index = self:GetIndexOfItem(item)
    if not index then return end
    itemId = self.itemOrder[index]
  end
  self:RemoveItemById(itemId)
end

function Session:RemoveItemAtIndex(index)
  local itemId = self.itemOrder[index]
  if not itemId then return end
  self:RemoveItemById(itemId)
end

function Session:RemoveItemById(itemId)
  if not itemId or not self.items[itemId] then return end
  if not self:IsWritable() then
    RqLoot:Error("Remote sessions are read-only")
    return
  end

  return self:_RemoveItemByIdInternal(itemId, true)
end

function Session:_RemoveItemByIdInternal(itemId, bumpRevision, revision)
  local item = self.items[itemId]
  if not item then return end

  local index = self:GetIndexOfItemId(itemId)

  self.items[itemId] = nil
  self.removedItemIds[itemId] = true
  self.bids[itemId] = nil
  self.bidderGear[itemId] = nil
  self.bidderNotes[itemId] = nil
  self.itemVotes[itemId] = nil
  self.itemVoterChoice[itemId] = nil
  self.assignments[itemId] = nil
  self.assignmentReasons[itemId] = nil

  if index then
    table.remove(self.itemOrder, index)
  end

  if bumpRevision then
    revision = self:BumpItemRevision()
  elseif revision then
    RqLoot.SessionRegistry:ApplyItemRevision(self, revision)
  end

  self:FireMessage(RqLoot.MESSAGE.DELETE_ITEM, index, item, itemId, revision or self.itemRevision)
  self:FireMessage(RqLoot.MESSAGE.ON_CHANGE, index, itemId, revision or self.itemRevision)
  return true, itemId, revision or self.itemRevision, index
end

function Session:ApplyItemAdded(encodedItem, index, revision)
  -- pcall-wrapped for the same reason as the _ImportSnapshotData loop --
  -- an uncached item's DecodeItem can throw inside Blizzard's ObjectAPI.
  local ok, item = pcall(RqLoot.Protocol.DecodeItem, RqLoot.Protocol, encodedItem)
  if not ok then
    RqLoot:Error("DecodeItem failed", encodedItem and encodedItem.itemId, item)
    return false
  end
  if not item or not item.itemId then return false end
  if self.items[item.itemId] or self.removedItemIds[item.itemId] then return false end

  self.items[item.itemId] = item
  if item.itemId >= (self.nextItemId or 1) then
    self.nextItemId = item.itemId + 1
  end

  if index and index >= 1 and index <= (#self.itemOrder + 1) then
    table.insert(self.itemOrder, index, item.itemId)
  else
    table.insert(self.itemOrder, item.itemId)
  end

  if revision then
    RqLoot.SessionRegistry:ApplyItemRevision(self, revision)
  end

  local displayIndex = self:GetIndexOfItemId(item.itemId)
  self:FireMessage(RqLoot.MESSAGE.ADD_ITEM, displayIndex, item, item.itemId, revision or self.itemRevision)
  self:FireMessage(RqLoot.MESSAGE.ON_CHANGE, displayIndex, item.itemId, revision or self.itemRevision)
  return true, item, displayIndex
end

function Session:ApplyItemRemoved(itemId, revision)
  if not itemId or not self.items[itemId] then return false end
  return self:_RemoveItemByIdInternal(itemId, false, revision)
end

function Session:ApplyAssignment(itemId, winner, isByRandom, revision, reason, holder)
  local item = self.items[itemId]
  if not item or not winner then return false end

  self.assignments[itemId] = winner
  self.assignmentReasons[itemId] = reason or RqLoot.Protocol.ASSIGNMENT.STANDARD
  -- A pre-holder sender (old version, or ASSIGN_ITEM_BATCH's shared inner
  -- schema before this field existed) sends nil here -- default to the
  -- owner, the only holder that ever existed before this field did.
  self.assignmentHolders[itemId] = holder or self.ownerName or self.owner
  item:SetWinner(winner)

  if revision then
    RqLoot.SessionRegistry:ApplyBidRevision(self, revision)
  end

  self:FireMessage(
    RqLoot.MESSAGE.ASSIGN_ITEM,
    item,
    winner,
    isByRandom,
    revision or self.bidRevision,
    self.assignmentReasons[itemId],
    self.assignmentHolders[itemId]
  )
  return true
end

function Session:ApplyReopen(itemId, revision)
  local item = self.items[itemId]
  if not item then return false end

  self.assignments[itemId] = nil
  self.assignmentReasons[itemId] = nil
  self.assignmentHolders[itemId] = nil
  item:SetWinner(nil)

  -- Every other raider's own history row for this drop -- same as the
  -- owner's Session:ReopenItem.
  if RqLoot.History then
    RqLoot.History:RecordReopen(item, self.sessionId)
  end

  if revision then
    RqLoot.SessionRegistry:ApplyBidRevision(self, revision)
  end

  self:FireMessage(RqLoot.MESSAGE.REOPEN_ITEM, item, revision or self.bidRevision)
  return true
end

function Session:RemoveItemsWithoutLocation()
  if not self:IsWritable() then return end

  local removals = {}

  for _, item in pairs(self.items) do
    if item then item:UpdateLocation() end
    if not item or not item.location then
      table.insert(removals, item)
    end
  end

  for i = 1, #removals do
    self:RemoveItem(removals[i])
  end
end

function Session:Clear()
  if not self:IsWritable() then
    RqLoot:Error("Remote sessions are read-only")
    return
  end

  self.items = {}
  self.itemOrder = {}
  -- Keep removedItemIds so IDs remain non-reusable for this session generation.
  self.bids = {}
  self.bidderGear = {}
  self.bidderNotes = {}
  self.bidderAutobid = {}
  self.bidderRolls = {}
  self.itemVotes = {}
  self.itemVoterChoice = {}
  self.assignments = {}
  self.assignmentReasons = {}
  self.assignmentHolders = {}

  -- Wipes items AND bids/assignments -- a drastic, rare, whole-session
  -- reset, so bump BOTH axes rather than picking one; a client mid-flight
  -- on either should treat this as equally authoritative.
  self:BumpItemRevision()
  local revision = self:BumpBidRevision()
  self:FireMessage(RqLoot.MESSAGE.DELETE_ALL_ITEMS, revision)
  self:FireMessage(RqLoot.MESSAGE.ON_CHANGE, nil, nil, revision)
end

-- gear (LOOT_ACK) and votes (VOTE_APPLIED) no longer travel on this at all
-- -- both ride their own direct broadcasts now (RAID and OFFICER
-- respectively), captured continuously by every client's own local session
-- mirror regardless of viewing state, so there's nothing officer-exclusive
-- left for a snapshot to carry. See Master:ApplyLootAck/OnProtocolVoteApplied.
function Session:BuildSnapshot(options)
  options = options or {}
  -- Opt-in, not opt-out -- see Protocol:EncodeItem's comment. Only
  -- Recovery:PersistOwnedSession (the owner's own local reload-recovery
  -- blob, never sent over the wire) passes includeGuid = true.
  local includeGuid = options.includeGuid == true

  local items = {}
  for _, itemId in ipairs(self.itemOrder) do
    local item = self.items[itemId]
    if item then
      items[#items + 1] = RqLoot.Protocol:EncodeItem(item, includeGuid)
    end
  end

  local bids = {}
  for itemId, itemBids in pairs(self.bids) do
    local encoded = { itemId = itemId, entries = {} }
    for player, bid in pairs(itemBids) do
      encoded.entries[#encoded.entries + 1] = {
        player = player,
        bid = RqLoot.Protocol:NormalizeBid(bid) or bid,
        note = self:GetBidderNoteById(itemId, player),
      }
    end
    bids[#bids + 1] = encoded
  end

  local assignments = {}
  for itemId, winner in pairs(self.assignments) do
    assignments[#assignments + 1] = {
      itemId = itemId,
      winner = winner,
      reason = self.assignmentReasons[itemId] or RqLoot.Protocol.ASSIGNMENT.STANDARD,
      holder = self.assignmentHolders[itemId] or self.ownerName or self.owner,
    }
  end

  -- policy (bidSchema: EVERY bid tier's {id, text, sort} -- 54 entries
  -- once offspec trees are counted, not the 7 base ones it looks like at a
  -- glance) is STATIC addon-schema data, not session state -- every client
  -- already has Protocol.BID_ORDER/BID_TEXT/OFFSPEC_TREES compiled into
  -- its own copy of the addon, identical for every session forever. No
  -- session ever passes a custom options.policy (CreateOwned() is always
  -- called with zero args) -- there's no real per-session override
  -- feature depending on this today. Measured at ~1KB of a ~1.4KB
  -- SESSION_START -- never sent, full stop, not even on a full snapshot.
  return {
    sessionId = self.sessionId,
    ownerGuid = self.ownerGuid,
    ownerName = self.ownerName,
    -- A snapshot spans both remaining axes at once (it's the one command
    -- that isn't scoped to a single mutation type), so it carries both
    -- revisions explicitly rather than picking one for the envelope's own
    -- `revision` field -- see Master:OnProtocolSyncRequest's two-axis
    -- scoping.
    itemRevision = self.itemRevision,
    bidRevision = self.bidRevision,
    nextItemId = self.nextItemId,
    removedItemIds = self.removedItemIds,
    items = items,
    bids = bids,
    assignments = assignments,
  }
end

function Session:BuildPublicSnapshot()
  -- Same shape as BuildSnapshot now -- gear/votes never appear on either
  -- one anymore. Viewer authorization isn't session state at all (see the
  -- removed viewerAcl machinery) -- trust is a fresh local guild-rank check
  -- on each client, nothing to include here.
  local snap = self:BuildSnapshot()
  -- Drop empty fat fields so RAID/whisper encodes stay small.
  if type(snap.removedItemIds) == "table" and not next(snap.removedItemIds) then
    snap.removedItemIds = nil
  end
  if type(snap.bids) == "table" and #snap.bids == 0 then
    snap.bids = nil
  end
  if type(snap.assignments) == "table" and #snap.assignments == 0 then
    snap.assignments = nil
  end
  return snap
end

-- Scoped resync replies for Master:OnProtocolSyncRequest's two-axis
-- scoping -- a requester behind on only ONE axis doesn't need the other
-- pool re-sent. Genuinely minimal, single-purpose payloads.
--
-- Item pool: items + removedItemIds (tombstones) + nextItemId. No bids
-- (bids never gate a resync -- see Client:ApplyBidRequestEntry, they
-- apply unconditionally off their own broadcast, no staleness concept).
function Session:BuildItemPoolSnapshot()
  local items = {}
  for _, itemId in ipairs(self.itemOrder) do
    local item = self.items[itemId]
    if item then
      items[#items + 1] = RqLoot.Protocol:EncodeItem(item)
    end
  end
  return {
    sessionId = self.sessionId,
    ownerGuid = self.ownerGuid,
    ownerName = self.ownerName,
    itemRevision = self.itemRevision,
    nextItemId = self.nextItemId,
    removedItemIds = self.removedItemIds,
    items = items,
    scope = "item",
  }
end

-- Bid pool -- awards only. bidRevision only ever bumps on AssignItem/Reopen-
-- Item (see Session:BumpBidRevision's call sites), so falling behind on this
-- axis specifically means "I missed an award/reopen," never "I missed a
-- bid" -- BID_REQUEST is a live RAID broadcast every raid member observes
-- directly, and there is no server-side authority over who-bid-what to
-- reconstruct from here. The raw bids roster used to ride along too, on the
-- theory that a dropped BID_REQUEST was otherwise unrecoverable, but that
-- both inflated this payload for no real benefit (other players' bids are
-- pure observation, never guaranteed-recoverable state) and could clobber a
-- live BID_REQUEST landing between this snapshot's build and its delivery
-- (self.bids[itemId] was a wholesale per-item replace). A client's own bid
-- choice is instead recovered locally, from AntiquityLootCharDB (see
-- Client:RestoreLocalBids) -- the one thing actually worth surviving a
-- reload, since nothing else can ever redeliver it.
function Session:BuildBidPoolSnapshot()
  local assignments = {}
  for itemId, winner in pairs(self.assignments) do
    assignments[#assignments + 1] = {
      itemId = itemId,
      winner = winner,
      reason = self.assignmentReasons[itemId] or RqLoot.Protocol.ASSIGNMENT.STANDARD,
      holder = self.assignmentHolders[itemId] or self.ownerName or self.owner,
    }
  end
  return {
    sessionId = self.sessionId,
    bidRevision = self.bidRevision,
    assignments = assignments,
    scope = "bid",
  }
end

function Session:_ImportSnapshotData(snapshot, options)
  options = options or {}

  self.sessionId = snapshot.sessionId or self.sessionId
  self.ownerGuid = snapshot.ownerGuid or self.ownerGuid
  self.ownerName = snapshot.ownerName or self.ownerName
  self.owner = self.ownerName
  -- max, not blind overwrite -- ApplySnapshot's gate above only requires
  -- ONE axis to advance, so the other axis here could legitimately be
  -- behind what's already known; never regress it.
  self.itemRevision = math.max(snapshot.itemRevision or 0, self.itemRevision or 0)
  self.bidRevision = math.max(snapshot.bidRevision or 0, self.bidRevision or 0)
  self.nextItemId = snapshot.nextItemId or self.nextItemId
  self.removedItemIds = snapshot.removedItemIds or {}
  self.policy = snapshot.policy or self.policy
  self.ended = false

  if options.readOnly ~= nil then
    self.readOnly = options.readOnly and true or false
  else
    self.readOnly = true
  end

  self.items = {}
  self.itemOrder = {}
  self.bids = {}
  -- bidderGear/itemVotes/itemVoterChoice are deliberately NOT reset here --
  -- neither one ever travels on a snapshot anymore (gear rides LOOT_ACK's
  -- own RAID broadcast, votes ride VOTE_APPLIED's own OFFICER broadcast,
  -- both applied directly and continuously regardless of viewing state --
  -- see Master:ApplyLootAck/OnProtocolVoteApplied), so a full snapshot
  -- re-import must never wipe out what those already independently
  -- accumulated.
  self.bidderNotes = {}
  self.bidderAutobid = {}
  self.assignments = {}
  self.assignmentReasons = {}
  self.assignmentHolders = {}

  -- pcall-wrapped: one item throwing (bad wire data, an unresolved
  -- CreateForId edge case, etc.) used to abort this entire import silently
  -- -- OnProtocolSessionStart's Ack sits after ApplySnapshot, so the sender
  -- got no error and no Ack, just silence until an unrelated catch-up
  -- mechanism eventually resynced. Isolating the loop keeps every OTHER
  -- item importing normally and guarantees the Ack below still fires.
  for _, encodedItem in ipairs(snapshot.items or {}) do
    local ok, item = pcall(RqLoot.Protocol.DecodeItem, RqLoot.Protocol, encodedItem)
    if not ok then
      RqLoot:Error("DecodeItem failed", encodedItem and encodedItem.itemId, item)
    elseif item and item.itemId then
      self.items[item.itemId] = item
      self.itemOrder[#self.itemOrder + 1] = item.itemId
      if item.guid then
        item:UpdateLocation()
      end
    end
  end

  for _, encodedBids in ipairs(snapshot.bids or {}) do
    local itemId = encodedBids.itemId
    if itemId then
      local itemBids = {}
      local itemNotes = {}
      for _, entry in ipairs(encodedBids.entries or {}) do
        itemBids[entry.player] = entry.bid
        local note = RqLoot.Protocol:SanitizeNote(entry.note)
        if note then itemNotes[entry.player] = note end
      end
      self.bids[itemId] = itemBids
      if next(itemNotes) then self.bidderNotes[itemId] = itemNotes end
    end
  end

  for _, encodedAssign in ipairs(snapshot.assignments or {}) do
    local itemId = encodedAssign.itemId
    local item = self.items[itemId]
    if itemId then
      self.assignments[itemId] = encodedAssign.winner
      self.assignmentReasons[itemId] = encodedAssign.reason or RqLoot.Protocol.ASSIGNMENT.STANDARD
      self.assignmentHolders[itemId] = encodedAssign.holder or self.ownerName or self.owner
      if item and encodedAssign.winner then
        item:SetWinner(encodedAssign.winner)
      end
    end
  end

end

-- Shared shape for "is this incoming axis revision behind what we already
-- have" -- nil incoming (axis absent from a scoped payload) never counts as
-- stale, only a present-and-lower value does.
local function IsAxisStale(incoming, current)
  return incoming ~= nil and incoming < (current or 0)
end

function Session:ApplySnapshot(snapshot)
  if type(snapshot) ~= "table" then return false end
  if snapshot.sessionId and self.sessionId and snapshot.sessionId ~= self.sessionId then
    return false
  end

  -- A full snapshot's apply (_ImportSnapshotData below) is atomic across
  -- BOTH axes at once -- it wholesale-replaces items AND bids/assignments
  -- together, unlike the scoped ApplyItemPoolSnapshot/ApplyBidPoolSnapshot
  -- which only ever touch one. So unlike those (or SessionRegistry:
  -- ShouldAcceptSnapshot's pre-flight check, which only decides whether a
  -- resync is worth REQUESTING at all), accepting this apply requires
  -- EVERY axis present to be non-regressive -- a snapshot behind on items
  -- but merely equal on bids (bids rarely move bidRevision at all) would
  -- otherwise silently regress items back to stale data while looking
  -- "not stale" on the bid axis alone. Equal still counts as acceptable
  -- (matches the original single-counter semantics: duplicates applied
  -- fine, just redundant).
  if IsAxisStale(snapshot.itemRevision, self.itemRevision) or IsAxisStale(snapshot.bidRevision, self.bidRevision) then
    return false, "stale_snapshot"
  end

  -- Never demote the live ML ownSession to read-only (solo self-whisper /
  -- echoed SESSION_SNAPSHOT used to lock add/clear). Other session objects,
  -- even with the same ownerGuid, stay read-only remote views.
  local keepWritable = self:IsMasterOwnSession()
  self:_ImportSnapshotData(snapshot, { readOnly = not keepWritable })
  self:FireMessage(RqLoot.MESSAGE.ON_CHANGE)
  return true
end

-- Applies a Session:BuildItemPoolSnapshot() reply -- items/removedItemIds/
-- nextItemId only, does not carry bids/assignments/gear/votes/ACL data
-- itself (those travel on the bid-pool/officer snapshots). self.bids/
-- bidderGear/itemVotes/assignments/assignmentReasons are all keyed by
-- itemId (not item-object identity, see NewSessionState's comment), so
-- replacing an item's object wholesale here no longer orphans any of that
-- data -- it's still found under the same itemId regardless of which Item
-- object represents it. Mirrors ApplyItemAdded's per-item DecodeItem
-- pcall-isolation (one bad item must not abort the whole pool).
function Session:ApplyItemPoolSnapshot(snapshot)
  if type(snapshot) ~= "table" then return false end
  if snapshot.sessionId and self.sessionId and snapshot.sessionId ~= self.sessionId then
    return false
  end
  if IsAxisStale(snapshot.itemRevision, self.itemRevision) then
    return false, "stale_snapshot"
  end

  self.items = {}
  self.itemOrder = {}
  self.removedItemIds = snapshot.removedItemIds or self.removedItemIds or {}
  self.nextItemId = snapshot.nextItemId or self.nextItemId

  for _, encodedItem in ipairs(snapshot.items or {}) do
    local ok, item = pcall(RqLoot.Protocol.DecodeItem, RqLoot.Protocol, encodedItem)
    if not ok then
      RqLoot:Error("DecodeItem failed", encodedItem and encodedItem.itemId, item)
    elseif item and item.itemId then
      self.items[item.itemId] = item
      self.itemOrder[#self.itemOrder + 1] = item.itemId
      if item.guid then
        item:UpdateLocation()
      end
    end
  end

  self.itemRevision = math.max(snapshot.itemRevision or 0, self.itemRevision or 0)
  self:FireMessage(RqLoot.MESSAGE.ON_CHANGE)
  return true
end

-- Applies a Session:BuildBidPoolSnapshot() reply -- assignments only (see
-- BuildBidPoolSnapshot's comment for why the bids roster no longer rides
-- along). Recorded by itemId regardless of whether the corresponding item
-- has arrived locally yet -- the bid axis must not depend on item-pool
-- delivery order (see NewSessionState's comment); item:SetWinner still
-- needs the actual object, so that call alone waits for it.
function Session:ApplyBidPoolSnapshot(snapshot)
  if type(snapshot) ~= "table" then return false end
  if snapshot.sessionId and self.sessionId and snapshot.sessionId ~= self.sessionId then
    return false
  end
  if IsAxisStale(snapshot.bidRevision, self.bidRevision) then
    return false, "stale_snapshot"
  end

  for _, encodedAssign in ipairs(snapshot.assignments or {}) do
    local itemId = encodedAssign.itemId
    if itemId then
      self.assignments[itemId] = encodedAssign.winner
      self.assignmentReasons[itemId] = encodedAssign.reason or RqLoot.Protocol.ASSIGNMENT.STANDARD
      self.assignmentHolders[itemId] = encodedAssign.holder or self.ownerName or self.owner
      local item = self.items[itemId]
      if item and encodedAssign.winner then
        item:SetWinner(encodedAssign.winner)
      end
    end
  end

  self.bidRevision = math.max(snapshot.bidRevision or 0, self.bidRevision or 0)
  self:FireMessage(RqLoot.MESSAGE.ON_CHANGE)
  return true
end

function Session:RestoreOwnedSnapshot(snapshot)
  if type(snapshot) ~= "table" then return false end
  if snapshot.sessionId and self.sessionId and snapshot.sessionId ~= self.sessionId then
    return false
  end

  self:_ImportSnapshotData(snapshot, { readOnly = false })
  self:FireMessage(RqLoot.MESSAGE.ON_CHANGE)
  return true
end

