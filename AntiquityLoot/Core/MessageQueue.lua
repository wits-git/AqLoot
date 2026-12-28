local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")

local MessageQueue = {}
MessageQueue.__index = MessageQueue
RqLoot.MessageQueue = MessageQueue

-- Lua APIs
local setmetatable, type, table, pairs, tostring = setmetatable, type, table, pairs, tostring
local wipe = wipe
if not wipe then
  wipe = function(t)
    for k in pairs(t) do t[k] = nil end
    return t
  end
end

-- WoW APIs
local CreateObjectPool = CreateObjectPool

-- Raised from 200 -- at raid scale the queue can plausibly approach the old
-- cap purely from concurrent SESSION_SNAPSHOT resyncs (bids are ALERT
-- priority and bypass this queue entirely, see RqLoot:SendProtocol). This
-- buys more room before the oldest-message eviction below kicks in -- it
-- does NOT raise the drain rate (still capped at 3 sends per
-- messageInterval tick, see RqLoot.lua), so a queue that's genuinely
-- overloaded for a sustained period still
-- eventually backs up and evicts; this only delays that failure mode and
-- trades it for higher worst-case latency instead. See BACKLOG_WARN_THRESHOLD
-- below for the visibility that trade needs.
local MAX_QUEUE = 500
-- Once the queue holds this many pending messages (~5s+ of drain time at
-- the 20/sec app-level cap), something is genuinely falling behind, not
-- just briefly bursty. Warn once per crossing so a growing backlog is
-- diagnosable instead of invisible -- raising MAX_QUEUE above means drops
-- (the previous only signal) get rarer without the underlying throughput
-- problem going away.
local BACKLOG_WARN_THRESHOLD = 100
local PRIO_RANK = {
  ALERT = 3,
  NORMAL = 2,
  BULK = 1,
}

function MessageQueue:Create()
  local queue = {
    head = 0,
    tail = -1,
    dropped = 0,
    coalesced = 0,
    keys = {},
    messagePool = CreateObjectPool(function() return {} end),
  }
  setmetatable(queue, MessageQueue)
  return queue
end

function MessageQueue:IsEmpty()
  return self.head > self.tail
end

function MessageQueue:Size()
  if self:IsEmpty() then return 0 end
  return self.tail - self.head + 1
end

local function PayloadKey(payload, channel, target)
  if type(payload) ~= "table" then return nil end
  local command = payload.command
  if not command then return nil end

  if command == "ASSIGN_ITEM" then
    return table.concat({ command, payload.sessionId or "", tostring(payload.itemId or ""), channel or "", target or "" }, "|")
  end

  if command == "VOTE_APPLIED" then
    -- Keyed by item AND voter: the payload only
    -- reports the resolved tally for whichever single candidate THIS voter
    -- just chose (see Master:ApplyVoteRequest), not the full item state --
    -- keying by item alone let a second voter's confirmation for the same
    -- item silently overwrite an earlier, different voter's still-queued
    -- one. A rapid re-vote from the SAME voter on the same item still
    -- correctly replaces their own stale entry via this key.
    local voter = payload.payload and payload.payload.voterGuid or ""
    return table.concat({ command, payload.sessionId or "", tostring(payload.itemId or ""), voter, channel or "", target or "" }, "|")
  end

  if command == "SESSION_START" or command == "SESSION_END"
    or command == "SESSION_PRELOAD_BEGIN" or command == "SESSION_INVITE"
    or command == "SESSION_SNAPSHOT"
  then
    -- SESSION_SNAPSHOT no longer has a "fat vs lean" distinction to protect
    -- (gear/votes ride their own direct broadcasts now, never a snapshot --
    -- see Session:BuildSnapshot) -- every snapshot to the same target is
    -- interchangeable, so a newer one correctly superseding an older
    -- still-queued one is the right behavior, same as SESSION_START.
    return table.concat({ command, payload.sessionId or "", channel or "", target or "" }, "|")
  end

  if command == "SYNC_REQUEST" then
    return table.concat({ command, payload.sessionId or "*", channel or "", target or "" }, "|")
  end

  if command == "HELLO" then
    local guid = payload.payload and payload.payload.guid or ""
    return table.concat({ command, guid, channel or "", target or "" }, "|")
  end

  return nil
end

function MessageQueue:_WipeMessage(value)
  if not value then return end
  value.payload = nil
  value.channel = nil
  value.target = nil
  value.prefix = nil
  value.prio = nil
  value.key = nil
end

function MessageQueue:_ReleaseIndex(index)
  local value = self[index]
  if value then
    local key = value.key
    if key and self.keys and self.keys[key] == index then
      self.keys[key] = nil
    end
    self:_WipeMessage(value)
    self.messagePool:Release(value)
  end
  self[index] = nil
end

function MessageQueue:_RebuildKeys()
  local keys = self.keys
  wipe(keys)
  for i = self.head, self.tail do
    local msg = self[i]
    if msg and msg.key then
      keys[msg.key] = i
    end
  end
end

function MessageQueue:_Compact()
  if self:IsEmpty() then
    self.head, self.tail = 0, -1
    wipe(self.keys)
    return
  end

  local newHead, newTail = 0, -1
  local packed = {}
  for i = self.head, self.tail do
    if self[i] then
      newTail = newTail + 1
      packed[newTail] = self[i]
      self[i] = nil
    end
  end
  for i = 0, newTail do
    self[i] = packed[i]
  end
  self.head, self.tail = newHead, newTail
  self:_RebuildKeys()
end

-- Warn once per crossing above BACKLOG_WARN_THRESHOLD, and reset so a later
-- rebuild (e.g. a second busy item batch) warns again -- not a one-shot for
-- the whole session, since a queue that recovers and backs up again later
-- is just as worth knowing about.
function MessageQueue:_CheckBacklog()
  local size = self:Size()
  if size >= BACKLOG_WARN_THRESHOLD then
    if not self._backlogWarned then
      self._backlogWarned = true
      RqLoot:Debug(
        "MessageQueue backlog building", size,
        "dropped="..tostring(self.dropped or 0),
        "coalesced="..tostring(self.coalesced or 0)
      )
    end
  else
    self._backlogWarned = false
  end
end

function MessageQueue:Enqueue(payload, channel, target, prefix, prio)
  prio = prio or "NORMAL"
  local keys = self.keys

  local key = PayloadKey(payload, channel, target)
  if key then
    local existingIndex = keys[key]
    local msg = existingIndex and self[existingIndex]
    if msg then
      msg.payload = payload
      msg.channel = channel
      msg.target = target
      msg.prefix = prefix
      msg.prio = prio
      msg.key = key
      self.coalesced = (self.coalesced or 0) + 1
      if RqLoot.EnsureMessageDrain then
        RqLoot:EnsureMessageDrain()
      end
      return
    end
  end

  while self:Size() >= MAX_QUEUE do
    local dropIndex
    local dropRank = 4
    for i = self.head, self.tail do
      local msg = self[i]
      if msg then
        local rank = PRIO_RANK[msg.prio] or 2
        if rank < dropRank then
          dropRank = rank
          dropIndex = i
          if rank == 1 then break end
        end
      end
    end
    if not dropIndex then
      dropIndex = self.head
    end
    self:_ReleaseIndex(dropIndex)
    self.dropped = (self.dropped or 0) + 1
    if dropIndex == self.head then
      self.head = self.head + 1
    end
    RqLoot:Debug("MessageQueue dropped oldest low-priority message", self:Size())
  end

  self.tail = self.tail + 1
  local message = self.messagePool:Acquire()
  message.payload = payload
  message.channel = channel
  message.target = target
  message.prefix = prefix
  message.prio = prio
  message.key = key
  self[self.tail] = message
  if key then
    keys[key] = self.tail
  end

  self:_CheckBacklog()

  if RqLoot.EnsureMessageDrain then
    RqLoot:EnsureMessageDrain()
  end
end

function MessageQueue:Peek()
  if self:IsEmpty() then return end

  local bestIndex, bestRank
  for i = self.head, self.tail do
    local msg = self[i]
    if msg then
      local rank = PRIO_RANK[msg.prio] or 2
      if not bestRank or rank > bestRank then
        bestRank = rank
        bestIndex = i
        if rank == 3 then break end
      end
    end
  end

  if not bestIndex then return end
  local value = self[bestIndex]
  return value.payload, value.channel, value.target, value.prefix, value.prio, bestIndex
end

function MessageQueue:Dequeue()
  local payload, channel, target, prefix, prio, index = self:Peek()
  if not index then return end

  local value = self[index]
  local key = value and value.key
  self[index] = nil
  if key and self.keys and self.keys[key] == index then
    self.keys[key] = nil
  end
  if index == self.head then
    self.head = self.head + 1
  end

  if self:IsEmpty() then
    self.head, self.tail = 0, -1
    wipe(self.keys)
  elseif self.head > self.tail then
    self:_Compact()
  end

  if value then
    self:_WipeMessage(value)
    self.messagePool:Release(value)
  end

  self:_CheckBacklog()

  return payload, channel, target, prefix, prio
end

function MessageQueue:Clear()
  local head, tail = self.head, self.tail
  for i = head, tail do
    if self[i] then
      self:_WipeMessage(self[i])
      self.messagePool:Release(self[i])
    end
    self[i] = nil
  end
  self.head, self.tail = 0, -1
  wipe(self.keys)
end

function MessageQueue:PurgeSession(sessionId, keepCommands)
  if not sessionId then return end
  keepCommands = keepCommands or {}

  for i = self.head, self.tail do
    local msg = self[i]
    if msg and type(msg.payload) == "table" and msg.payload.sessionId == sessionId then
      local command = msg.payload.command
      if not (command and keepCommands[command]) then
        self:_ReleaseIndex(i)
      end
    end
  end
  self:_Compact()
end

function MessageQueue:PurgeCommand(sessionId, command)
  if not sessionId or not command then return end

  for i = self.head, self.tail do
    local msg = self[i]
    if msg and type(msg.payload) == "table"
      and msg.payload.sessionId == sessionId
      and msg.payload.command == command then
      -- Only purge broadcast-queued copies (nil target, or the solo
      -- self-whisper GetGroupChannel() falls back to) -- a fresh RAID
      -- immediate genuinely supersedes those. A whisper aimed at a SPECIFIC
      -- other player (e.g. AllowViewRequest's fat officer-viewer grant
      -- snapshot, carrying gear/votes/ACL a lean RAID snapshot doesn't
      -- carry) is not superseded by it and must survive. Without this,
      -- any public snapshot firing while that grant whisper was still
      -- queued silently deleted it -- the viewer's rejoin then had nothing
      -- to restore votes from.
      local isBroadcastLike = not msg.target
        or (RqLoot.Identity and RqLoot.Identity:IsSamePlayer(msg.target, RqLoot.player))
      if isBroadcastLike then
        self:_ReleaseIndex(i)
      end
    end
  end
  self:_Compact()
end

RqLoot.messageQueue = MessageQueue:Create()
