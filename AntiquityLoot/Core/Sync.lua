local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")

local Sync = {}
AQLoot.Sync = Sync

-- Lua APIs
local pairs, wipe, string = pairs, wipe, string

-- WoW APIs
local C_Timer, GetTime = C_Timer, GetTime

local DEBOUNCE_SECONDS = 0.1
-- After a real SYNC_REQUEST goes out, suppress further requests for the same
-- session/target until either the awaited reply lands (the caller stops
-- calling Request once it's synced) or this cooldown elapses. Without this,
-- separate gap-detections spaced further apart than DEBOUNCE_SECONDS (e.g.
-- one bid update per second, each for a different unknown item) each land
-- after the previous debounce timer already fired and cleared `pending`, so
-- every single one fires its own fresh whisper -- confirmed live: 5 separate
-- SYNC_REQUESTs went out over ~4 seconds for what was really one ongoing
-- desync, before the eventual reply resolved it.
local IN_FLIGHT_COOLDOWN_SECONDS = 3
local pending = {} -- key -> { sessionId, target, reasons, handle }
local inFlightUntil = {} -- key -> GetTime() timestamp a fresh request is allowed again

local function IsGroupTarget(target)
  return not target
    or target == "RAID"
    or target == "PARTY"
    or target == "GROUP"
    or target == "INSTANCE_CHAT"
end

local function MakeKey(sessionId, target)
  return string.format("%s|%s", sessionId or "*", target or "GROUP")
end

function Sync:Reset()
  for _, entry in pairs(pending) do
    if entry.handle and entry.handle.Cancel then
      entry.handle:Cancel()
    end
  end
  wipe(pending)
  wipe(inFlightUntil)
end

function Sync:Request(sessionId, target, reason)
  reason = reason or "unspecified"
  local key = MakeKey(sessionId, target)

  local cooldownUntil = inFlightUntil[key]
  if cooldownUntil and not pending[key] and GetTime() < cooldownUntil then
    -- A request for this session/target already went out and hasn't had
    -- time to be answered yet -- don't pile on another one.
    return
  end

  local entry = pending[key]
  if not entry then
    entry = {
      sessionId = sessionId,
      target = target,
      reasons = {},
    }
    pending[key] = entry
  end
  entry.reasons[reason] = true

  if entry.handle and entry.handle.Cancel then
    entry.handle:Cancel()
  end

  entry.handle = C_Timer.NewTimer(DEBOUNCE_SECONDS, function()
    pending[key] = nil
    inFlightUntil[key] = GetTime() + IN_FLIGHT_COOLDOWN_SECONDS
    local reasons = {}
    for r in pairs(entry.reasons) do
      reasons[#reasons + 1] = r
    end

    -- Read at debounce-fire time (not Request() call time) so a session
    -- that kept advancing during the debounce window reports its actual
    -- current state -- lets Master:OnProtocolSyncRequest scope its reply
    -- to just the axis(es) genuinely behind instead of always the full
    -- snapshot. Absent (nil/0) for a session this client doesn't know
    -- about at all yet, which correctly falls through to "zero awareness".
    local knownSession = AQLoot.SessionRegistry:Get(entry.sessionId)
    local payload = {
      reason = reasons[1] or reason,
      reasons = reasons,
      knownItemRevision = knownSession and knownSession.itemRevision,
      knownBidRevision = knownSession and knownSession.bidRevision,
    }

    if IsGroupTarget(entry.target) then
      AQLoot:BroadcastProtocol(
        AQLoot.Protocol.COMMAND.SYNC_REQUEST,
        entry.sessionId,
        0,
        nil,
        payload
      )
    else
      AQLoot:WhisperProtocol(
        AQLoot.Protocol.COMMAND.SYNC_REQUEST,
        entry.sessionId,
        0,
        nil,
        payload,
        entry.target
      )
    end
  end)
end

-- Enchanting threshold: below this, reporting "I have some Enchanting skill"
-- isn't actually useful for DE assignment (can't touch most raid-relevant
-- items yet), so it's not worth even the few bytes of including the field.
-- SESSION_ACK is gone -- see Client.lua's "Protocol v2 events" comment.
-- Enchanter capability now travels via ENCHANTER_REQUEST -> HELLO
-- (AQLoot.lua's OnProtocolEnchanterRequest), which reuses this same
-- ENCHANTER_SKILL_THRESHOLD gate.
