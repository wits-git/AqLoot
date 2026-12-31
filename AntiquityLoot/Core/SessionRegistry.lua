local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")

local SessionRegistry = {}
AQLoot.SessionRegistry = SessionRegistry

-- Lua APIs
local pairs, type, wipe, time, select = pairs, type, wipe, time, select

local sessionsById = {}
local ownerToSessionId = {}
local tombstones = {}

local TOMBSTONE_TTL = 900 -- 15 minutes

function SessionRegistry:Reset()
  wipe(sessionsById)
  wipe(ownerToSessionId)
  wipe(tombstones)
end

-- Clears live sessions but keeps tombstones so delayed traffic stays rejected.
function SessionRegistry:ResetRuntime()
  wipe(sessionsById)
  wipe(ownerToSessionId)
  self:PurgeExpiredTombstones()
end

function SessionRegistry:Get(sessionId)
  if not sessionId then return nil end
  return sessionsById[sessionId]
end

function SessionRegistry:GetByOwnerGuid(ownerGuid)
  if not ownerGuid then return nil end
  local sessionId = ownerToSessionId[ownerGuid]
  return sessionId and sessionsById[sessionId] or nil
end

function SessionRegistry:GetOwnedSession()
  return self:GetByOwnerGuid(AQLoot.Identity:GetLocalGuid())
end

function SessionRegistry:IsTombstoned(sessionId)
  local tombstone = sessionId and tombstones[sessionId]
  if not tombstone then return false end

  local now = GetServerTime()
  if tombstone.expiresAt and now > tombstone.expiresAt then
    tombstones[sessionId] = nil
    return false
  end

  return true, tombstone
end

function SessionRegistry:Register(session)
  if not session or not session.sessionId then return false end

  local existing = sessionsById[session.sessionId]
  if existing and existing ~= session then
    return false, "session_id_taken"
  end

  if session.ownerGuid then
    local ownedId = ownerToSessionId[session.ownerGuid]
    if ownedId and ownedId ~= session.sessionId and sessionsById[ownedId] then
      return false, "owner_already_has_session"
    end
    ownerToSessionId[session.ownerGuid] = session.sessionId
  end

  sessionsById[session.sessionId] = session
  tombstones[session.sessionId] = nil
  return true
end

function SessionRegistry:Unregister(sessionId)
  local session = sessionsById[sessionId]
  if not session then return end

  sessionsById[sessionId] = nil
  if session.ownerGuid and ownerToSessionId[session.ownerGuid] == sessionId then
    ownerToSessionId[session.ownerGuid] = nil
  end
end

-- Tombstone captures both remaining axes at end-of-session -- a stale
-- message for either one arriving after the session ended should still be
-- recognized as "already gone", not just an item-revision match.
function SessionRegistry:EndSession(sessionId, itemRevision, reason, bidRevision)
  local session = sessionsById[sessionId]
  local now = GetServerTime()

  tombstones[sessionId] = {
    sessionId = sessionId,
    itemRevision = itemRevision or (session and session.itemRevision) or 0,
    bidRevision = bidRevision or (session and session.bidRevision) or 0,
    reason = reason or "ended",
    expiresAt = now + TOMBSTONE_TTL,
    ownerGuid = session and session.ownerGuid or select(1, AQLoot.Identity:ParseSessionId(sessionId)),
  }

  if session then
    session.ended = true
    session.readOnly = true
  end

  self:Unregister(sessionId)
  return tombstones[sessionId]
end

-- allowForwardJump: for message types that are self-describing (carry full
-- item/winner state, not an incremental delta -- ITEM_ADDED, ITEM_REMOVED,
-- ASSIGN_ITEM, REOPEN_ITEM), a revision arriving more than +1 ahead isn't
-- actually a gap needing a resync -- it just means other mutations this
-- client was never sent happened in between. Applying it out of strict
-- order is safe as long as that self-describing invariant holds; if a
-- future change ever made one of these message types a true incremental
-- diff instead, this allowance would need revisiting. Mirrors the same
-- "atomic snapshots may jump ahead" allowance ShouldAcceptSnapshot already
-- grants SESSION_SNAPSHOT below. Genuine staleness (revision < current) and
-- exact duplicates are still rejected either way.
--
-- Three near-identical predicates (item/bid/acl) rather than one
-- parameterized by axis name -- matches this codebase's existing pattern
-- of separate named predicates (e.g. ShouldAcceptRevision vs
-- ShouldAcceptSnapshot were already separate) over a stringly-typed `kind`
-- threaded through every call site.
local function ShouldAcceptAxisRevision(sessionId, revision, allowForwardJump, axisField, tombstoneField)
  if SessionRegistry:IsTombstoned(sessionId) then
    local _, tombstone = SessionRegistry:IsTombstoned(sessionId)
    if revision and tombstone[tombstoneField] and revision <= tombstone[tombstoneField] then
      return false, "tombstoned"
    end
    -- Newer revision after tombstone is rejected; session must restart with a new ID.
    return false, "tombstoned"
  end

  local session = sessionsById[sessionId]
  if not session then
    return true, "unknown_session"
  end

  revision = revision or 0
  local current = session[axisField] or 0
  if revision < current then
    return false, "stale_revision"
  end

  if revision == current then
    return false, "duplicate_revision"
  end

  if not allowForwardJump and revision > current + 1 then
    return false, "revision_gap"
  end

  return true, "ok"
end

function SessionRegistry:ShouldAcceptItemRevision(sessionId, revision, allowForwardJump)
  return ShouldAcceptAxisRevision(sessionId, revision, allowForwardJump, "itemRevision", "itemRevision")
end

function SessionRegistry:ShouldAcceptBidRevision(sessionId, revision, allowForwardJump)
  return ShouldAcceptAxisRevision(sessionId, revision, allowForwardJump, "bidRevision", "bidRevision")
end

-- Atomic snapshots span both item and bid axes at once and may jump ahead
-- on EITHER to close a gap -- accepted as long as at least one axis
-- advances (or is equal to) what's already known; see the identical
-- reasoning in Session:ApplySnapshot's own gate, which this mirrors for
-- the pre-flight "is it even worth fetching this" check.
function SessionRegistry:ShouldAcceptSnapshot(sessionId, itemRevision, bidRevision)
  if self:IsTombstoned(sessionId) then
    return false, "tombstoned"
  end

  local session = sessionsById[sessionId]
  if not session then
    return true, "unknown_session"
  end

  -- Matches Session:ApplySnapshot's own gate exactly (see its comment) --
  -- a full snapshot's apply is atomic across BOTH axes at once, so this
  -- pre-flight check must require both to be non-regressive too, not just
  -- one -- otherwise this says "accepted" for a case ApplySnapshot itself
  -- will then silently reject, and the caller (Client:OnProtocolSessionStart)
  -- never checks ApplySnapshot's own return value.
  itemRevision = itemRevision or 0
  bidRevision = bidRevision or 0
  if itemRevision < (session.itemRevision or 0) or bidRevision < (session.bidRevision or 0) then
    return false, "stale_revision"
  end

  if itemRevision == (session.itemRevision or 0) and bidRevision == (session.bidRevision or 0) then
    return true, "duplicate_revision"
  end

  return true, "ok"
end

local function ApplyAxisRevision(session, revision, axisField)
  if not session or type(revision) ~= "number" then return false end
  if revision <= (session[axisField] or 0) then return false end
  session[axisField] = revision
  return true
end

function SessionRegistry:ApplyItemRevision(session, revision)
  return ApplyAxisRevision(session, revision, "itemRevision")
end

function SessionRegistry:ApplyBidRevision(session, revision)
  return ApplyAxisRevision(session, revision, "bidRevision")
end

function SessionRegistry:PurgeExpiredTombstones()
  local now = GetServerTime()
  for sessionId, tombstone in pairs(tombstones) do
    if tombstone.expiresAt and now > tombstone.expiresAt then
      tombstones[sessionId] = nil
    end
  end
end
