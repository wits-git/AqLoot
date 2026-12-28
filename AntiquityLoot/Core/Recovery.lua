local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")

local Recovery = {}
RqLoot.Recovery = Recovery

-- Lua APIs
local ipairs, type, time, tostring = ipairs, type, time, tostring

-- WoW APIs
local IsInGroup, IsInRaid, GetNumGroupMembers = IsInGroup, IsInRaid, GetNumGroupMembers
local GetInstanceInfo, C_Item = GetInstanceInfo, C_Item

local TTL_SECONDS = 900 -- 15 minutes
local SCHEMA_VERSION = 1

local function Now()
  return GetServerTime()
end

local function EnsureCharDB()
  if type(AntiquityLootCharDB) ~= "table" then
    AntiquityLootCharDB = {}
  end
  if type(AntiquityLootCharDB.schemaVersion) ~= "number" then
    AntiquityLootCharDB.schemaVersion = SCHEMA_VERSION
  end
  return AntiquityLootCharDB
end

function Recovery:GetGroupContext()
  local _, instanceType, difficultyID, _, _, _, _, instanceID = GetInstanceInfo()
  return {
    inGroup = IsInGroup() and true or false,
    inRaid = IsInRaid() and true or false,
    members = GetNumGroupMembers() or 0,
    instanceType = instanceType,
    instanceID = instanceID,
    difficultyID = difficultyID,
  }
end

function Recovery:Clear()
  local db = EnsureCharDB()
  db.recovery = nil
end

function Recovery:PersistOwnedSession(session)
  if not session or not session:IsLocallyOwned() or not session.published then
    self:Clear()
    return
  end
  if session:GetItemCount() == 0 then
    self:Clear()
    return
  end

  local db = EnsureCharDB()
  local now = Now()
  db.recovery = {
    schemaVersion = SCHEMA_VERSION,
    savedAt = now,
    expiresAt = now + TTL_SECONDS,
    group = self:GetGroupContext(),
    -- includeGuid: this blob is purely local (reload-recovery, never sent
    -- over the wire) and ValidateSnapshotItems needs guid to confirm the
    -- item is still physically in this character's bags -- see
    -- Protocol:EncodeItem's comment for why every other caller omits it.
    snapshot = session:BuildSnapshot({ includeGuid = true }),
  }
end

function Recovery:LoadValidBlob()
  local db = EnsureCharDB()
  local blob = db.recovery
  if type(blob) ~= "table" or type(blob.snapshot) ~= "table" then
    return nil
  end

  if blob.schemaVersion and blob.schemaVersion > SCHEMA_VERSION then
    return nil
  end

  local now = Now()
  if blob.expiresAt and now > blob.expiresAt then
    self:Clear()
    return nil
  end

  if not IsInGroup() then
    return nil
  end

  return blob
end

local function ItemGuidStillPresent(guid)
  if not guid then return false end

  local found = false
  RqLoot.Item:LocationInInventory(function(loc)
    if C_Item.DoesItemExist(loc) and C_Item.GetItemGUID(loc) == guid then
      found = true
      return true
    end
    return false
  end)
  return found
end

function Recovery:ValidateSnapshotItems(snapshot)
  if type(snapshot) ~= "table" or type(snapshot.items) ~= "table" then
    return false, "bad_snapshot"
  end

  for _, encoded in ipairs(snapshot.items) do
    if encoded.guid and not ItemGuidStillPresent(encoded.guid) then
      return false, "missing_item_guid"
    end
  end

  return true
end

function Recovery:TryRestore(master)
  if not master then return false end

  local blob = self:LoadValidBlob()
  if not blob then
    return false
  end

  local snapshot = blob.snapshot
  local ok, err = self:ValidateSnapshotItems(snapshot)
  if not ok then
    RqLoot:Info("Discarded stale loot session recovery ("..tostring(err)..").")
    if snapshot.sessionId then
      RqLoot.SessionRegistry:EndSession(snapshot.sessionId, snapshot.itemRevision or 0, "recovery_failed",
        snapshot.bidRevision or 0)
    end
    self:Clear()
    return false
  end

  -- Replace the empty owned session with the recovered generation.
  local previous = master.ownSession
  if previous and previous.sessionId then
    RqLoot.SessionRegistry:Unregister(previous.sessionId)
  end
  -- Unindex the pre-recovery empty owned session so the client dropdown does
  -- not keep a ghost "owned" entry with 0 items (hides "Your Session").
  if RqLoot.client and previous then
    RqLoot.client:UnindexSession(previous)
  end

  local session = RqLoot.Session:CreateOwned({
    sessionId = snapshot.sessionId,
    itemRevision = 0,
    bidRevision = 0,
    nextItemId = snapshot.nextItemId,
  })
  session:EnableLog()
  master:AttachSessionCallbacks(session)
  if not session:RestoreOwnedSnapshot(snapshot) then
    RqLoot.SessionRegistry:EndSession(snapshot.sessionId, snapshot.itemRevision or 0, "recovery_failed",
      snapshot.bidRevision or 0)
    self:Clear()
    return false
  end

  session.published = true
  master.ownSession = session
  if master.session == previous or not master.session then
    master.session = session
  end
  RqLoot.client:BindOwnedSession(session)
  -- BindOwnedSession's auto-switch is conditional (won't steal a pinned
  -- remote session) and can leave self.activeSession pointing at the stale
  -- pre-restore session object, silently breaking every identity check
  -- (session == self.activeSession) that gates the open /rql window's
  -- refresh. This is unconditionally the player's own restored session, so
  -- force it.
  RqLoot.client:SetActiveSession(session)

  -- Immediate lean RAID snapshot so remotes recover without waiting on the queue.
  master:InvalidatePublicSnapshotCache()
  master:SeedSessionPresence()
  local snapshot = master:ClonePublicSnapshot({ autoOpen = true })
  RqLoot:BroadcastProtocolImmediate(
    RqLoot.Protocol.COMMAND.SESSION_SNAPSHOT,
    session.sessionId,
    session.itemRevision,
    nil,
    snapshot
  )

  RqLoot:Info("Restored your active loot session after reload.")
  self:PersistOwnedSession(session)
  return true
end
