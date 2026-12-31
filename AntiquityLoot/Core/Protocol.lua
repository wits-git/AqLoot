local LibSerialize = LibStub("LibSerialize")
local LibDeflate = LibStub("LibDeflate")
local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")

local Protocol = {}
AQLoot.Protocol = Protocol
local COMPRESS_OPTIONS = { level = 3 }

-- Lua APIs
local pairs, type, tostring = pairs, type, tostring
local table = table
local strtrim = strtrim or function(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

Protocol.VERSION = 2
Protocol.PREFIX_MAIN = "AQL1"
Protocol.PREFIX_VERSION = "AQL1v"
Protocol.CAPABILITIES = {
  sessions = true,
  revisions = true,
  semanticBids = true,
  snapshots = true,
  professions = true,
}

Protocol.COMMAND = {
  SESSION_START = "SESSION_START",
  SESSION_END = "SESSION_END",
  SESSION_SNAPSHOT = "SESSION_SNAPSHOT",
  SESSION_PRELOAD_BEGIN = "SESSION_PRELOAD_BEGIN",
  -- Lean probe: sessionId+revision only. Holdouts ACK or pull a full snapshot.
  SESSION_INVITE = "SESSION_INVITE",
  -- RCLC-style lootAck: equipped g1/g2 per item before any bid response.
  LOOT_ACK = "LOOT_ACK",
  ITEM_ADDED = "ITEM_ADDED",
  -- Multiple items added to the same published session in quick succession
  -- (e.g. Master:AddAllTradeableItems bag-scanning several lootable items
  -- from one boss) folded into one envelope -- { items = { {itemId, index,
  -- revision, item}, ... } }, see Master:QueueItemAdded/FlushItemAddedBatch.
  -- Cuts message count for a burst; a single add still goes out as a plain
  -- ITEM_ADDED, unchanged from before.
  ITEM_ADDED_BATCH = "ITEM_ADDED_BATCH",
  ITEM_REMOVED = "ITEM_REMOVED",
  ASSIGN_ITEM = "ASSIGN_ITEM",
  -- Multiple awards on the same published session in quick succession
  -- (a master working through several drops back-to-back) folded into one
  -- envelope -- { entries = { {itemId, revision, payload}, ... } }, see
  -- Master:QueueAssignBroadcast/FlushAssignBatch. Cuts message count for a
  -- burst; a single award still goes out as a plain ASSIGN_ITEM, unchanged.
  ASSIGN_ITEM_BATCH = "ASSIGN_ITEM_BATCH",
  REOPEN_ITEM = "REOPEN_ITEM",
  -- RAID broadcast, not a whisper to the master -- every raid member
  -- applies a bid straight off this broadcast the instant they observe it
  -- (Client:OnProtocolRemoteBidRequest/Session:ApplyBidApplied), the same
  -- way the bidder's own client already applied it locally at send time.
  -- The master's own Master object ALSO independently applies it via its
  -- own separate registration on this same command
  -- (Master:OnProtocolBidRequest) -- that's the sole authoritative apply;
  -- everyone else's is advisory display state. No confirmation broadcast
  -- exists anymore (BID_APPLIED/BID_APPLIED_BATCH removed) -- there's
  -- nothing left to confirm once the raw bid is already public. Bid
  -- privacy was an explicit product decision to drop, not an oversight --
  -- WoW addon broadcast traffic was never actually private in a security
  -- sense regardless.
  BID_REQUEST = "BID_REQUEST",
  -- Multiple bids from the same player accumulated client-side (see
  -- Client:QueueBatchedBid/FlushBidBatch) and sent as one envelope --
  -- { items = { {itemId=, payload=}, ... } }. Master applies each through
  -- the same Master:ApplyBidRequest path as a lone BID_REQUEST -- a
  -- rejection (malformed request only) is silent, logged locally on the
  -- master's own machine, never replied. Unknown to older clients; a
  -- straggler running an unpatched build just never receives this from a
  -- patched bidder -- no different than any other new command being unknown.
  BID_REQUEST_BATCH = "BID_REQUEST_BATCH",
  PUBLIC_ROLL_REQUEST = "PUBLIC_ROLL_REQUEST",
  LIST_STATUS_SYNC = "LIST_STATUS_SYNC",
  -- Officer voting (advisory only -- never touches bids/ACL/authority).
  -- Read-only officer viewers whisper VOTE_REQUEST to the session owner, who
  -- applies it to their own session state and rebroadcasts VOTE_APPLIED like
  -- any other session mutation.
  VOTE_REQUEST = "VOTE_REQUEST",
  VOTE_APPLIED = "VOTE_APPLIED",
  -- Multiple VOTE_APPLIED entries for the same session folded into one
  -- envelope (see Master:QueueVoteConfirmation/FlushVoteBatch) -- exists
  -- purely to cut message count when several votes land in the same short
  -- flush window, never changes what's applied.
  VOTE_APPLIED_BATCH = "VOTE_APPLIED_BATCH",
  -- Whispered owner -> one confirmed-officer-chat-capable trusted officer
  -- when the owner's own rank can't send to OFFICER (Master:CanUseOfficerChat
  -- false) -- asks that officer to re-post the enclosed VOTE_APPLIED_BATCH
  -- entries to OFFICER on the owner's behalf, replacing what used to be an
  -- individual whisper to every trusted officer. See
  -- Master:FindVoteRelayOfficer/OnProtocolVoteRelayRequest.
  VOTE_RELAY_REQUEST = "VOTE_RELAY_REQUEST",
  SYNC_REQUEST = "SYNC_REQUEST",
  VIEW_REQUEST = "VIEW_REQUEST",
  OPEN_CLIENT = "OPEN_CLIENT",
  HELLO = "HELLO",
  -- Version check: one broadcast carrying the sender's own version. A peer
  -- on a DIFFERENT version replies with the full HELLO (version + capability
  -- data, worth the extra bytes since it's the rare, actionable case). A
  -- peer on the SAME version replies with VACK instead (below) -- bare,
  -- payload-free, just enough to prove presence -- so true silence
  -- afterward means "no addon", not an ambiguous "maybe fine, maybe absent".
  VERSION_CHECK = "VERSION_CHECK",
  -- Bare presence ack for VERSION_CHECK's matching-version case: no
  -- sessionId/revision/itemId/payload at all, just the envelope itself.
  -- Deliberately short command name -- LibDeflate can't meaningfully
  -- compress a single short unique string, so the wire size is dominated by
  -- the command name's own character count at this size, not by anything
  -- compression can help with.
  VACK = "VACK",
  -- One broadcast at publish, asking "does anyone qualify as an enchanter"
  -- (Master:PublishOwnedSessionStart). No payload needed -- the check is
  -- purely local (Capabilities:GetLocalEnchantingInfo). A non-enchanter
  -- does nothing at all: silent, no reply, no wasted traffic. A qualifying
  -- enchanter whispers back a normal HELLO (Capabilities:BuildHelloPayload
  -- already carries enchanter/enchantingLevel) -- reuses the master's
  -- existing HELLO handler/RecordHello wholesale, no new receive-side path
  -- needed. Replaces the old SESSION_ACK-piggybacked RecordEnchanterAck,
  -- which required every client to ack routinely just to carry this one
  -- occasionally-relevant fact for the small subset who actually have it.
  ENCHANTER_REQUEST = "ENCHANTER_REQUEST",
  -- Reply to a SESSION_START/SESSION_SNAPSHOT payload carrying needsRelay =
  -- true (Master:PublishOwnedSessionStart) -- asking "will a trusted
  -- officer relay OFFICER-channel traffic for me," riding that SAME
  -- broadcast instead of a dedicated request message. Only sent when the
  -- owner's own rank can't send to OFFICER AND the live raid roster already
  -- shows another trusted officer present (Master:GetTrustedOfficerGuids,
  -- deterministic -- no point asking into a raid with no possible
  -- volunteer). Qualifying = IsTrustedOfficer(AQLoot.player), the exact
  -- same check CanUseOfficerChat itself makes. A non-officer, or a normal
  -- SESSION_START without the flag, does nothing: silent, no reply. Bare
  -- ack, same shape as VACK -- no payload, just proof one qualifying
  -- officer answered. The owner caches whoever replies first as the
  -- confirmed relay for the rest of the session (Master:
  -- FindVoteRelayOfficer), replacing any passive/guessed capability lookup
  -- with a real, one-time confirmation exactly when it's needed.
  RELAY_VOLUNTEER_ACK = "RELAY_VOLUNTEER_ACK",

  -- Manual (button-triggered), not automatic/realtime -- loot-history
  -- catch-up for a raider who missed one or more awards for a given
  -- session (disconnect, late join). See Core/History.lua's sync-request
  -- flow. Deliberately NOT a broadcast-the-actual-data design (that's
  -- RCLootCouncil's synced/duplicated model this addon's history feature
  -- was built to avoid) -- the raid-wide broadcast only ever carries a
  -- count/ack, real data moves exactly once, point-to-point.
  --
  -- 1. Requester broadcasts "I have N for session S".
  HISTORY_SYNC_QUERY = "HISTORY_SYNC_QUERY",
  -- 2. Anyone with more than N whispers back this bare ack (no payload
  -- beyond the session key) -- cheap even if many peers reply.
  HISTORY_SYNC_HAVE = "HISTORY_SYNC_HAVE",
  -- 3. Requester whispers exactly the FIRST "I do" it processed (FIFO --
  -- trivially well-defined since the requester is the sole decision-maker
  -- processing its own inbound messages sequentially), asking for the
  -- actual rows.
  HISTORY_SYNC_DELTA_REQUEST = "HISTORY_SYNC_DELTA_REQUEST",
  -- 4. That peer whispers back its rows for session S. If no reply lands
  -- in time, the requester falls back to the next "I do" it received, in
  -- order (Core/History.lua's AskPeerForDelta).
  HISTORY_SYNC_DELTA_REPLY = "HISTORY_SYNC_DELTA_REPLY",

  -- Manual, raid-leader/assistant/ML-only broadcast (Options.lua's "Broadcast
  -- to Raid" button, gated by the same AQLoot:CanPublishSession authority
  -- check as starting a session) -- a raid-wide rule per item quality for
  -- Blizzard's own Group Loot Need/Greed/Pass popup, entirely independent of
  -- AQLoot sessions/bids. No payload schema needed (small, infrequent,
  -- plain keyed table rides LibSerialize as-is). See Core/LootRoll.lua.
  LOOT_ROLL_POLICY = "LOOT_ROLL_POLICY",
}

Protocol.PRIORITY = {
  ALERT = "ALERT",
  NORMAL = "NORMAL",
  BULK = "BULK",
}

local COMMAND_PRIORITY = {
  -- Match RCLC/Gargul discipline: almost everything is NORMAL so
  -- ChatThrottleLib fairness isn't collapsed by loot chatter. ALERT is
  -- reserved for session lifecycle that must beat a queue stampede.
  [Protocol.COMMAND.SESSION_END] = Protocol.PRIORITY.ALERT,
  [Protocol.COMMAND.SESSION_START] = Protocol.PRIORITY.ALERT,
  -- Small shell so raiders can accept paced ITEM_ADDED before Open Client.
  [Protocol.COMMAND.SESSION_PRELOAD_BEGIN] = Protocol.PRIORITY.ALERT,
  -- Tiny unacked probe; must stay ahead of HELLO chatter.
  [Protocol.COMMAND.SESSION_INVITE] = Protocol.PRIORITY.NORMAL,
  [Protocol.COMMAND.LOOT_ACK] = Protocol.PRIORITY.NORMAL,
  -- Bumped to ALERT: a raid-log review found awards sharing the NORMAL tier
  -- with bulk SESSION_SNAPSHOT resyncs, which starved them out for minutes
  -- at a time under a revision-gap resync storm -- raiders saw awards
  -- trickle in one every few seconds, well after the loot master had moved
  -- on. Same queue-stampede failure class as BID_REQUEST_BATCH below.
  [Protocol.COMMAND.ASSIGN_ITEM] = Protocol.PRIORITY.ALERT,
  [Protocol.COMMAND.ASSIGN_ITEM_BATCH] = Protocol.PRIORITY.ALERT,
  [Protocol.COMMAND.REOPEN_ITEM] = Protocol.PRIORITY.NORMAL,
  -- Demoted from ALERT: a bidder's own outbound queue essentially never has
  -- anything else competing in it (ITEM_ADDED/ITEM_REMOVED/OPEN_CLIENT are
  -- master-only sends; LOOT_ACK is rare/structural, not per-bid) -- CTL
  -- priority only arbitrates within one sender's own queue, so ALERT bought
  -- ordinary bidders nothing. Bid feedback is already local/instant
  -- (applied at send time, see BID_REQUEST's own comment) and loot
  -- decisions run on a multi-minute human timescale regardless.
  [Protocol.COMMAND.BID_REQUEST] = Protocol.PRIORITY.NORMAL,
  -- Matches BID_REQUEST above -- same logical action (a bid), shouldn't get
  -- different treatment just because it happened to batch.
  [Protocol.COMMAND.BID_REQUEST_BATCH] = Protocol.PRIORITY.NORMAL,
  [Protocol.COMMAND.PUBLIC_ROLL_REQUEST] = Protocol.PRIORITY.ALERT,
  [Protocol.COMMAND.LIST_STATUS_SYNC] = Protocol.PRIORITY.NORMAL,
  -- Matches BID_REQUEST above -- same logical action (an officer's vote
  -- click), shouldn't sit behind ordinary NORMAL-tier traffic in the
  -- coalesced app-level queue (up to messageInterval per drain tick, and
  -- Titan Reforged realms widen that to 2s -- see AQLoot:OnEnable) just
  -- because votes happen to be lower-volume than bids.
  [Protocol.COMMAND.VOTE_REQUEST] = Protocol.PRIORITY.ALERT,
  [Protocol.COMMAND.VOTE_APPLIED] = Protocol.PRIORITY.NORMAL,
  [Protocol.COMMAND.VOTE_APPLIED_BATCH] = Protocol.PRIORITY.NORMAL,
  -- Matches VOTE_APPLIED_BATCH above -- it's the same data taking one extra
  -- hop, not a different class of traffic.
  [Protocol.COMMAND.VOTE_RELAY_REQUEST] = Protocol.PRIORITY.NORMAL,
  -- Bumped to ALERT: covers both the interactive viewer-grant snapshot and
  -- bulk preload/resync snapshots -- the grant path's own per-call ALERT
  -- override (Master:AllowViewRequest) is now redundant with the registered
  -- default, kept as-is since it's harmless and self-documenting. Bulk
  -- resyncs are still meant to be rare (SYNC_REQUEST is a break-glass path,
  -- not routine), so this trades "SESSION_SNAPSHOT can now compete with
  -- SESSION_START/SESSION_END/ASSIGN_ITEM at the top tier" for "a resync
  -- reply is never stuck behind ordinary NORMAL traffic."
  [Protocol.COMMAND.SESSION_SNAPSHOT] = Protocol.PRIORITY.ALERT,
  [Protocol.COMMAND.ITEM_ADDED] = Protocol.PRIORITY.NORMAL,
  [Protocol.COMMAND.ITEM_ADDED_BATCH] = Protocol.PRIORITY.NORMAL,
  [Protocol.COMMAND.OPEN_CLIENT] = Protocol.PRIORITY.NORMAL,
  [Protocol.COMMAND.ITEM_REMOVED] = Protocol.PRIORITY.NORMAL,
  -- Bumped to ALERT: the officer's own view request is a tiny whisper that
  -- should not sit queued behind their client's other NORMAL traffic.
  [Protocol.COMMAND.VIEW_REQUEST] = Protocol.PRIORITY.ALERT,
  [Protocol.COMMAND.SYNC_REQUEST] = Protocol.PRIORITY.NORMAL,
  -- Once per publish, not time-critical -- BULK is fine.
  [Protocol.COMMAND.ENCHANTER_REQUEST] = Protocol.PRIORITY.BULK,
  -- Same reasoning as ENCHANTER_REQUEST -- once per publish, not time-critical.
  [Protocol.COMMAND.RELAY_VOLUNTEER_ACK] = Protocol.PRIORITY.BULK,
  [Protocol.COMMAND.HELLO] = Protocol.PRIORITY.BULK,
  [Protocol.COMMAND.VERSION_CHECK] = Protocol.PRIORITY.BULK,
  [Protocol.COMMAND.VACK] = Protocol.PRIORITY.BULK,
}

Protocol.BID = {
  MAIN_BIS = "MAIN_BIS",
  MAIN_UPGRADE = "MAIN_UPGRADE",
  ALT_BIS = "ALT_BIS",
  ALT_UPGRADE = "ALT_UPGRADE",
  MAIN_CONDITIONAL = "MAIN_CONDITIONAL",
  ALT_CONDITIONAL = "ALT_CONDITIONAL",
  MAIN_OFFSPEC = "MAIN_OFFSPEC",
  ALT_OFFSPEC = "ALT_OFFSPEC",
  MAIN_PVP = "MAIN_PVP",
  ALT_PVP = "ALT_PVP",
  PASS = "PASS",
  AUTOPASS = "AUTOPASS", -- unusable for this class; looks like Pass, overridable
}

-- Offspec is tree-specific rather than a single generic value -- each of
-- TBC's 24 unique talent trees gets its own MAIN_OFFSPEC_<TREE>/
-- ALT_OFFSPEC_<TREE> pair (e.g. MAIN_OFFSPEC_ENHANCEMENT), so Master can
-- display "Main Offspec - Enhancement" directly via BID_TEXT like every
-- other bid, and the client's tier buttons highlight correctly via a plain
-- displayBid == tierBid check -- no separate metadata channel needed to
-- carry "which tree" alongside the bid. Protection/Holy/Restoration are
-- shared by two classes each but only need one enum value apiece.
-- Client.lua's TALENT_ABBREV -> enum-key mapping must stay in sync with
-- this list if trees are ever added/renamed (they won't be -- TBC content
-- is frozen).
Protocol.OFFSPEC_TREES = {
  { key = "ARMS", name = "Arms" },
  { key = "FURY", name = "Fury" },
  { key = "PROTECTION", name = "Protection" },
  { key = "HOLY", name = "Holy" },
  { key = "RETRIBUTION", name = "Retribution" },
  { key = "BEASTMASTERY", name = "Beast Mastery" },
  { key = "MARKSMANSHIP", name = "Marksmanship" },
  { key = "SURVIVAL", name = "Survival" },
  { key = "ASSASSINATION", name = "Assassination" },
  { key = "COMBAT", name = "Combat" },
  { key = "SUBTLETY", name = "Subtlety" },
  { key = "DISCIPLINE", name = "Discipline" },
  { key = "SHADOW", name = "Shadow" },
  { key = "ELEMENTAL", name = "Elemental" },
  { key = "ENHANCEMENT", name = "Enhancement" },
  { key = "RESTORATION", name = "Restoration" },
  { key = "ARCANE", name = "Arcane" },
  { key = "FIRE", name = "Fire" },
  { key = "FROST", name = "Frost" },
  { key = "AFFLICTION", name = "Affliction" },
  { key = "DEMONOLOGY", name = "Demonology" },
  { key = "DESTRUCTION", name = "Destruction" },
  { key = "BALANCE", name = "Balance" },
  { key = "FERALCOMBAT", name = "Feral Combat" },
}

Protocol.BID_ORDER = {
  Protocol.BID.MAIN_BIS,
  Protocol.BID.MAIN_UPGRADE,
  Protocol.BID.MAIN_CONDITIONAL,
  Protocol.BID.MAIN_OFFSPEC,
  Protocol.BID.ALT_BIS,
  Protocol.BID.ALT_UPGRADE,
  Protocol.BID.ALT_CONDITIONAL,
  Protocol.BID.MAIN_PVP,
  Protocol.BID.ALT_PVP,
}
for _, tree in ipairs(Protocol.OFFSPEC_TREES) do
  local mainKey, altKey = "MAIN_OFFSPEC_"..tree.key, "ALT_OFFSPEC_"..tree.key
  Protocol.BID[mainKey] = mainKey
  Protocol.BID[altKey] = altKey
end
-- All Main Offspecs rank above every Alt Offspec (two passes over the tree
-- list), rather than interleaving Main/Alt per tree.
for _, tree in ipairs(Protocol.OFFSPEC_TREES) do
  Protocol.BID_ORDER[#Protocol.BID_ORDER + 1] = "MAIN_OFFSPEC_"..tree.key
end
for _, tree in ipairs(Protocol.OFFSPEC_TREES) do
  Protocol.BID_ORDER[#Protocol.BID_ORDER + 1] = "ALT_OFFSPEC_"..tree.key
end
Protocol.BID_ORDER[#Protocol.BID_ORDER + 1] = Protocol.BID.PASS
Protocol.BID_ORDER[#Protocol.BID_ORDER + 1] = Protocol.BID.AUTOPASS

Protocol.BID_TEXT = {
  [Protocol.BID.MAIN_BIS] = "Main BiS",
  [Protocol.BID.MAIN_UPGRADE] = "Main Upgrade",
  [Protocol.BID.ALT_BIS] = "Alt/Clone BiS",
  [Protocol.BID.ALT_UPGRADE] = "Alt/Clone Upgrade",
  [Protocol.BID.MAIN_CONDITIONAL] = "Conditional",
  [Protocol.BID.ALT_CONDITIONAL] = "Alt Conditional",
  [Protocol.BID.MAIN_OFFSPEC] = "Offspec",
  [Protocol.BID.ALT_OFFSPEC] = "Alt Offspec",
  [Protocol.BID.MAIN_PVP] = "Main PvP",
  [Protocol.BID.ALT_PVP] = "Alt/Clone PvP",
  [Protocol.BID.PASS] = "Pass",
  [Protocol.BID.AUTOPASS] = "Autopass",
}
for _, tree in ipairs(Protocol.OFFSPEC_TREES) do
  Protocol.BID_TEXT["MAIN_OFFSPEC_"..tree.key] = "Main Offspec - "..tree.name
  Protocol.BID_TEXT["ALT_OFFSPEC_"..tree.key] = "Alt/Clone Offspec - "..tree.name
end

Protocol.ASSIGNMENT = {
  STANDARD = "STANDARD",
  DISENCHANT = "DISENCHANT",
}

-- Local UI only, computed fresh from the live raid roster every time it's
-- displayed -- never pushed, synced, or acknowledged by anyone (PRESENCE_SYNC
-- was removed entirely). Own session: Master:SeedSessionPresence/
-- ReconcilePresenceRoster seed READY for everyone the instant they're seen;
-- a remote session an officer is viewing derives the same thing purely
-- locally too (Master:GetSortedCandidates), since the viewer is independently
-- in the same raid roster as the owner. AWAITING/OFFLINE are legacy states
-- nothing sets automatically anymore -- AWAITING only appears via the manual
-- Retry Offline flow, OFFLINE is never set at all in practice. No wire
-- traffic backs any of this.
Protocol.PRESENCE = {
  AWAITING = "AWAITING",
  READY = "READY",       -- assumed the instant someone's seen in the raid roster
  OFFLINE = "OFFLINE",
}

Protocol.PRESENCE_TEXT = {
  [Protocol.PRESENCE.AWAITING] = "Loot announced, waiting for answer",
  [Protocol.PRESENCE.READY] = "Candidate is selecting response, please wait",
  [Protocol.PRESENCE.OFFLINE] = "Offline or AntiquityLoot not installed",
}

Protocol.PRESENCE_COLOR = {
  [Protocol.PRESENCE.AWAITING] = { 1, 0, 1 },
  [Protocol.PRESENCE.READY] = { 1, 1, 0 },
  [Protocol.PRESENCE.OFFLINE] = { 0.5, 0.5, 0.5 },
}

Protocol.NOTE_MAX_LENGTH = 64

function Protocol:SanitizeNote(note)
  if type(note) ~= "string" then return nil end
  note = strtrim(note)
  if note == "" then return nil end
  if #note > Protocol.NOTE_MAX_LENGTH then
    note = note:sub(1, Protocol.NOTE_MAX_LENGTH)
  end
  return note
end

-- Legacy numeric bid values map into semantic IDs for local migration only.
-- The legacy protocol never had a Main/Alt split for PvP/Offspec, so both
-- directions collapse onto "Main" as the reasonable default -- this is a
-- detect-only path (see AQLoot:OnInitialize), not a live mutation channel,
-- so the imprecision here doesn't affect real bidding.
-- The legacy flat "Offspec"(6) code has no tree concept -- map it to an
-- arbitrary representative tree value (detect-only path, see above).
Protocol.LEGACY_BID_TO_SEMANTIC = {
  [1] = Protocol.BID.MAIN_BIS,
  [2] = Protocol.BID.MAIN_UPGRADE,
  [3] = Protocol.BID.ALT_BIS,
  [4] = Protocol.BID.ALT_UPGRADE,
  [5] = Protocol.BID.MAIN_PVP,
  [6] = Protocol.BID["MAIN_OFFSPEC_"..Protocol.OFFSPEC_TREES[1].key],
  [7] = Protocol.BID.PASS,
}

Protocol.SEMANTIC_BID_TO_LEGACY = {
  [Protocol.BID.MAIN_BIS] = 1,
  [Protocol.BID.MAIN_UPGRADE] = 2,
  [Protocol.BID.ALT_BIS] = 3,
  [Protocol.BID.ALT_UPGRADE] = 4,
  [Protocol.BID.MAIN_CONDITIONAL] = 2,
  [Protocol.BID.ALT_CONDITIONAL] = 4,
  [Protocol.BID.MAIN_OFFSPEC] = 6,
  [Protocol.BID.ALT_OFFSPEC] = 6,
  [Protocol.BID.MAIN_PVP] = 5,
  [Protocol.BID.ALT_PVP] = 5,
  [Protocol.BID.PASS] = 7,
  [Protocol.BID.AUTOPASS] = 7,
}
-- Every tree-specific offspec value collapses to the same legacy code 6 --
-- the old flat protocol never distinguished which tree.
for _, tree in ipairs(Protocol.OFFSPEC_TREES) do
  Protocol.SEMANTIC_BID_TO_LEGACY["MAIN_OFFSPEC_"..tree.key] = 6
  Protocol.SEMANTIC_BID_TO_LEGACY["ALT_OFFSPEC_"..tree.key] = 6
end

function Protocol:IsPassLike(bid)
  local semantic = self:NormalizeBid(bid) or bid
  return semantic == self.BID.PASS or semantic == self.BID.AUTOPASS
end

function Protocol:GetBidSchema()
  local schema = {}
  for i = 1, #self.BID_ORDER do
    local bidId = self.BID_ORDER[i]
    schema[i] = {
      id = bidId,
      text = self.BID_TEXT[bidId],
      sort = i,
    }
  end
  return schema
end

function Protocol:NormalizeBid(bid)
  if type(bid) == "string" then
    if self.BID_TEXT[bid] then return bid end
    return nil
  end

  if type(bid) == "number" then
    return self.LEGACY_BID_TO_SEMANTIC[bid]
  end

  return nil
end

function Protocol:GetBidText(bid)
  local semantic = self:NormalizeBid(bid) or bid
  if type(semantic) == "string" and self.BID_TEXT[semantic] then
    return self.BID_TEXT[semantic]
  end
  if type(bid) == "number" and AQLoot.BID_TEXT[bid] then
    return AQLoot.BID_TEXT[bid]
  end
  return "Unknown Bid"
end

function Protocol:GetPriority(command)
  return COMMAND_PRIORITY[command] or self.PRIORITY.NORMAL
end

function Protocol:CreateEnvelope(command, sessionId, revision, itemId, payload)
  return {
    protocol = self.VERSION,
    command = command,
    sessionId = sessionId,
    revision = revision or 0,
    itemId = itemId,
    payload = payload or {},
  }
end

function Protocol:ValidateEnvelope(envelope)
  if type(envelope) ~= "table" then
    return false, "not_a_table"
  end

  if envelope.protocol ~= self.VERSION then
    return false, "incompatible_protocol"
  end

  if type(envelope.command) ~= "string" or envelope.command == "" then
    return false, "missing_command"
  end

  if not self.COMMAND[envelope.command] and not self:_IsKnownCommand(envelope.command) then
    return false, "unknown_command"
  end

  if envelope.revision ~= nil and type(envelope.revision) ~= "number" then
    return false, "bad_revision"
  end

  if envelope.sessionId ~= nil and type(envelope.sessionId) ~= "string" then
    return false, "bad_session_id"
  end

  if envelope.itemId ~= nil and type(envelope.itemId) ~= "number" then
    return false, "bad_item_id"
  end

  if envelope.payload ~= nil and type(envelope.payload) ~= "table" then
    return false, "bad_payload"
  end

  return true
end

function Protocol:_IsKnownCommand(command)
  for _, value in pairs(self.COMMAND) do
    if value == command then return true end
  end
  return false
end

-- Positional/array wire encoding for bid payloads -- unconditional whenever
-- a command has a schema below, no opt-in flag or wire marker needed. The
-- whole raid is required to run >=6.3.2 (the version that introduced this)
-- as an out-of-band policy, so there's no mixed-format transition period to
-- support; an earlier version gated this per-peer via HELLO capability
-- negotiation with a `usePositional` param threaded through Encode/Decode
-- and a `pf` envelope marker, but that machinery was pure deadweight once
-- the version policy made the answer always "yes" -- removed along with the
-- capability-check functions in Master.lua/Client.lua.
-- Keyed LibSerialize tables resend every field name as a literal string on
-- every message;
-- a positional array only needs the field ORDER, defined once here, so the
-- wire only carries values. Field lists are APPEND-ONLY -- never reorder or
-- remove an entry, since (unlike a keyed table) a position mismatch between
-- two peers silently shifts every later field's meaning instead of just
-- missing a key.
Protocol.BID_REQUEST_SCHEMA = {
  "requestId", "sequence", "clientEpoch", "bid", "gear1", "gear2",
  "classId", "note", "hasNote", "autobid", "roll",
}
-- `holder` MUST stay appended last -- this is a positional wire schema
-- (EncodeFields/DecodeFields walk it by index), so an older client reading
-- a newer sender's array just ignores the extra trailing slot, and a newer
-- client reading an older sender's shorter array gets nil (decodes as
-- "holder unknown", the same as never having sent it). Inserting a field
-- anywhere but the end would instead shift every later field's index for
-- whichever side is on the other schema version, silently corrupting them
-- (e.g. `reason` landing in `isByRandom`'s slot).
Protocol.ASSIGN_ITEM_SCHEMA = { "winner", "isByRandom", "reason", "holder" }
-- Matches Protocol:EncodeItem's fields exactly (minus `guid`, which is
-- opt-in owner-local-persistence-only and never actually sent over the
-- wire for ITEM_ADDED -- see EncodeItem's own comment). `raidMapID` is a
-- RESERVED, always-nil slot: 6.8.7-6.8.8 sent the ML's loot zone here for
-- raiders' History rows, which violated RQLH's no-communication design
-- (each client derives its own zone -- see Core/History.lua's sightings).
-- Never sent now, but the slot can't be reused: a 6.8.7/6.8.8 client would
-- read whatever lands in position 6 as a zone. Append new fields after it.
Protocol.ITEM_SCHEMA = { "itemId", "blizzardItemId", "suffixId", "status", "winner", "raidMapID" }

Protocol.PAYLOAD_SCHEMAS = {
  [Protocol.COMMAND.BID_REQUEST] = Protocol.BID_REQUEST_SCHEMA,
  [Protocol.COMMAND.ASSIGN_ITEM] = Protocol.ASSIGN_ITEM_SCHEMA,
}
-- Only the nested `payload` field per batch entry is schema-converted --
-- the {itemId, payload} / {itemId, revision, payload} wrapper keys stay
-- keyed (that's 2-3 field names per ENTRY, not per message; not worth it).
Protocol.BATCH_SCHEMAS = {
  [Protocol.COMMAND.BID_REQUEST_BATCH] = { listKey = "items", innerSchema = Protocol.BID_REQUEST_SCHEMA },
  [Protocol.COMMAND.ASSIGN_ITEM_BATCH] = { listKey = "entries", innerSchema = Protocol.ASSIGN_ITEM_SCHEMA },
}
-- ITEM_ADDED's payload is {item=EncodeItem(item), index=} -- a wrapper
-- around a nested item table, not a flat one, so it can't use
-- PAYLOAD_SCHEMAS directly (that only schema-converts the WHOLE top-level
-- payload). ITEM_ADDED_BATCH's entries are {itemId=, index=, revision=,
-- item=EncodeItem(item)} -- the nested item lives directly on the entry,
-- not under entry.payload like BID_REQUEST_BATCH/ASSIGN_ITEM_BATCH
-- entries do, so it doesn't fit BATCH_SCHEMAS either. This table schema-
-- converts just ONE named nested field, leaving every sibling key
-- (index, itemId, revision -- all already small) keyed as-is.
Protocol.NESTED_FIELD_SCHEMAS = {
  [Protocol.COMMAND.ITEM_ADDED] = { field = "item", schema = Protocol.ITEM_SCHEMA },
  [Protocol.COMMAND.ITEM_ADDED_BATCH] = { listKey = "items", field = "item", schema = Protocol.ITEM_SCHEMA },
}

-- Unique empty-table sentinel for an absent optional field (gear1/gear2/
-- note/classId are frequently nil, and none of them are the last field in
-- schema order) -- LibSerialize's array writer walks the table with ipairs,
-- which stops dead at the first real nil, silently truncating everything
-- after it. Compared by IDENTITY on encode (same Lua VM, cheap) but by
-- STRUCTURE on decode (type(v)=="table" and next(v)==nil) -- a real
-- serialize/deserialize round-trip fabricates a brand-new table object on
-- the far side, so an identity check there would never match and would
-- silently corrupt every absent field back into `{}` instead of nil. Safe
-- structurally because none of these payload fields are ever legitimately
-- a table themselves (note is always a string).
Protocol.NIL_MARKER = {}

function Protocol:EncodeFields(schema, payload)
  if not schema or not payload then return payload end
  local out = {}
  for i, field in ipairs(schema) do
    local v = payload[field]
    out[i] = (v == nil) and self.NIL_MARKER or v
  end
  return out
end

function Protocol:DecodeFields(schema, array)
  if not schema or type(array) ~= "table" then return array end
  local out = {}
  for i, field in ipairs(schema) do
    local v = array[i]
    if not (type(v) == "table" and next(v) == nil) then
      out[field] = v
    end
  end
  return out
end

-- Converts envelope.payload (single-item commands) or each entry's nested
-- payload (batch commands) between keyed and positional form. `direction`
-- is "encode" (keyed -> positional) or "decode" (positional -> keyed).
function Protocol:ConvertPayloadFormat(envelope, direction)
  local schema = self.PAYLOAD_SCHEMAS[envelope.command]
  local convert = (direction == "encode") and self.EncodeFields or self.DecodeFields
  if schema then
    envelope.payload = convert(self, schema, envelope.payload)
    return
  end

  local batchSchema = self.BATCH_SCHEMAS[envelope.command]
  if batchSchema and type(envelope.payload) == "table" then
    local list = envelope.payload[batchSchema.listKey]
    if type(list) == "table" then
      for _, entry in ipairs(list) do
        if type(entry) == "table" then
          entry.payload = convert(self, batchSchema.innerSchema, entry.payload)
        end
      end
    end
    return
  end

  -- One named nested field, sibling keys left keyed -- see
  -- NESTED_FIELD_SCHEMAS' own comment for why ITEM_ADDED(_BATCH) need
  -- this instead of PAYLOAD_SCHEMAS/BATCH_SCHEMAS.
  local nested = self.NESTED_FIELD_SCHEMAS[envelope.command]
  if nested and type(envelope.payload) == "table" then
    if nested.listKey then
      local list = envelope.payload[nested.listKey]
      if type(list) == "table" then
        for _, entry in ipairs(list) do
          if type(entry) == "table" then
            entry[nested.field] = convert(self, nested.schema, entry[nested.field])
          end
        end
      end
    else
      envelope.payload[nested.field] = convert(self, nested.schema, envelope.payload[nested.field])
    end
  end
end

function Protocol:Encode(envelope)
  local ok, err = self:ValidateEnvelope(envelope)
  if not ok then
    return nil, err
  end

  if self.PAYLOAD_SCHEMAS[envelope.command] or self.BATCH_SCHEMAS[envelope.command]
    or self.NESTED_FIELD_SCHEMAS[envelope.command]
  then
    self:ConvertPayloadFormat(envelope, "encode")
  end

  local serialized = LibSerialize:Serialize(envelope)
  -- RCLC uses level 3 as well: substantially less CPU for multipart raid
  -- state with negligible wire-size cost versus the default level.
  local compressed = LibDeflate:CompressDeflate(serialized, COMPRESS_OPTIONS)
  return LibDeflate:EncodeForWoWAddonChannel(compressed)
end

function Protocol:Decode(encodedPayload)
  local decoded = LibDeflate:DecodeForWoWAddonChannel(encodedPayload)
  if not decoded then return nil, "decode_failed" end

  local decompressed = LibDeflate:DecompressDeflate(decoded)
  if not decompressed then return nil, "decompress_failed" end

  local success, envelope = LibSerialize:Deserialize(decompressed)
  if not success then return nil, "deserialize_failed" end

  local ok, err = self:ValidateEnvelope(envelope)
  if not ok then return nil, err end

  if self.PAYLOAD_SCHEMAS[envelope.command] or self.BATCH_SCHEMAS[envelope.command]
    or self.NESTED_FIELD_SCHEMAS[envelope.command]
  then
    self:ConvertPayloadFormat(envelope, "decode")
  end

  return envelope
end

function Protocol:ExtractItemId(link)
  if not link then return nil end
  local itemId = link:match("item:(%d+)")
  return itemId and tonumber(itemId)
end

-- Classic/TBC item link fields: item:itemID:enchantID:gem1:gem2:gem3:
-- suffixID:uniqueID:linkLevel. suffixID (a random "of the X" roll) is the
-- one field GetItemInfo(itemId) alone can't re-derive -- see
-- Item:CreateForId's comment for why everything else (bonus/gem/enchant
-- IDs on the drop itself) doesn't apply in TBC and needn't travel at all.
-- Not anchored to "^" so it matches past the |cffXXXXXX|H color prefix.
function Protocol:ExtractSuffixId(link)
  if not link then return nil end
  local suffix = link:match("item:%d+:%-?%d*:%-?%d*:%-?%d*:%-?%d*:(%-?%d+):")
  suffix = suffix and tonumber(suffix)
  if suffix and suffix ~= 0 then return suffix end
  return nil
end

-- item.itemId is NOT a real WoW item ID -- it's this SESSION's own
-- sequential slot counter (Session.lua's self.nextItemId, starts at 1),
-- used purely as the local table key for self.items/self.bids/etc. The
-- real Blizzard item ID lives in item.link (extracted here as
-- blizzardItemId) -- conflating the two used to send the slot number
-- (e.g. 1, 2, 3...) as if it were a real itemId, so a receiving client's
-- Item:CreateForId asked Blizzard's API to resolve real item #1 ("Bent
-- Staff", an internal debug item) instead of whatever actually dropped --
-- confirmed live, reproduced identically on the first item of every
-- session (always wire itemId 1).
-- guid (a full item-location string, e.g. "Item-1-4372-000012345678-00021245",
-- ~35 bytes) is only ever matched against the SESSION OWNER's own bag
-- contents (Session:Contains, Recovery:ValidateSnapshotItems, TradeQueue.lua,
-- TradeTimers.lua -- every consumer calls real bag/ItemLocation APIs a
-- non-owner client has no equivalent data for). Every broadcast recipient
-- (raid members, officer viewers) is a non-owner, so it costs real bytes on
-- every item for zero use on the receiving end -- opt-in only, for the
-- owner's own local reload-recovery persistence (Recovery:PersistOwnedSession,
-- the only caller that actually needs it back).
function Protocol:EncodeItem(item, includeGuid)
  if not item then return nil end

  return {
    itemId = item.itemId,
    blizzardItemId = self:ExtractItemId(item.link),
    suffixId = self:ExtractSuffixId(item.link),
    status = item.info and item.info.status or nil,
    winner = item.info and item.info.winner or nil,
    guid = includeGuid and item.guid or nil,
  }
end

function Protocol:DecodeItem(encoded)
  if type(encoded) ~= "table" or not encoded.itemId or not encoded.blizzardItemId then return nil end

  local item = AQLoot.Item:CreateForId(encoded.blizzardItemId, encoded.suffixId)
  if not item then return nil end

  item.itemId = encoded.itemId
  item.guid = encoded.guid
  item.info = {
    status = encoded.status,
    winner = encoded.winner,
  }

  return item
end
