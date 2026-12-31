-- Deliberately NOT LibStub("AceAddon-3.0"):GetAddon("AQLoot") here -- LibStub
-- keeps only ONE shared instance per library name (highest version wins,
-- across every addon that embeds it), and this addon has no guarantee that
-- instance is the exact one the main AQLoot addon registered itself against
-- (see AntiquityLoot_AutobidData/AutobidData.lua's identical comment). A plain
-- global sidesteps this entirely -- Core/History.lua's bridge picks this up
-- directly, no addon-registry lookup involved.
local History = {}
AntiquityLoot_HistoryPayload = History

-- Lua APIs
local type, table, pairs = type, table, pairs

-- Bumped 1 -> 2: the row shape changed (t/i/w/c/d/s short keys, numeric
-- classId, boolean disenchanted, no bid/suffixId/instanceID/difficultyID)
-- -- old-shape data under schemaVersion 1 is incompatible, not migratable,
-- so EnsureDB's reject-and-reset below correctly wipes it rather than
-- leaving stale wrong-field-name rows mixed into `entries`.
local SCHEMA_VERSION = 2

-- Unlike AntiquityLootDebugLogDB (Core/Log.lua), which is allowed to grow unbounded
-- because it's opt-in and off by default, History is on by default for
-- every loot master -- so an explicit retention bound is mandatory here,
-- not optional. Age-based (not a row-count cap): a row older than
-- retentionDays is stale and gets dropped regardless of how many other rows
-- exist, so a quiet guild's history doesn't get truncated early just
-- because a busy one would hit some arbitrary count first.
local SECONDS_PER_DAY = 86400
local DEFAULT_RETENTION_DAYS = 60
local MIN_RETENTION_DAYS = 60
local MAX_RETENTION_DAYS = 120

local function ClampRetentionDays(days)
  days = tonumber(days) or DEFAULT_RETENTION_DAYS
  if days < MIN_RETENTION_DAYS then return MIN_RETENTION_DAYS end
  if days > MAX_RETENTION_DAYS then return MAX_RETENTION_DAYS end
  return days
end

-- Same init-guard idiom as Core/Recovery.lua's EnsureCharDB/LoadValidBlob,
-- but reject on ANY mismatch (~=), not just newer-than-known (>). Recovery
-- only ever needs the forward-incompatible case (a newer client's blob read
-- by an older one). History has already had a real backward-incompatible
-- row-shape change (v1's itemId/winner/... vs v2's t/i/w/...) -- v1 data is
-- just as unreadable by v2 code as a hypothetical v3 would be, so both
-- directions reset rather than leaving old-shaped rows silently mixed in
-- (which would look present but render broken, since v2 code reads fields
-- v1 rows don't have). No migration code either direction, same as
-- Recovery -- the old SavedVariables text on disk is untouched, so
-- reverting the addon afterward recovers the old data intact.
local function EnsureDB()
  if type(AntiquityLootHistoryDB) ~= "table"
    or type(AntiquityLootHistoryDB.schemaVersion) ~= "number"
    or AntiquityLootHistoryDB.schemaVersion ~= SCHEMA_VERSION
  then
    AntiquityLootHistoryDB = { schemaVersion = SCHEMA_VERSION, entries = {}, entryCount = 0, retentionDays = DEFAULT_RETENTION_DAYS }
  end
  if type(AntiquityLootHistoryDB.entries) ~= "table" then
    AntiquityLootHistoryDB.entries = {}
  end
  if type(AntiquityLootHistoryDB.entryCount) ~= "number" then
    AntiquityLootHistoryDB.entryCount = #AntiquityLootHistoryDB.entries
  end
  AntiquityLootHistoryDB.retentionDays = ClampRetentionDays(AntiquityLootHistoryDB.retentionDays)
  return AntiquityLootHistoryDB
end

-- Entries are appended in chronological write order (RecordAward always
-- appends at the tail), so the oldest row is always index 1 -- dropping
-- from the head while it's stale is enough, no need to scan the whole
-- array. `now` is supplied by the caller (Core/History.lua's Now()) rather
-- than read here, keeping this file free of any WoW-API dependency.
local function PruneStale(db, now)
  if type(now) ~= "number" then return end
  local cutoffAge = db.retentionDays * SECONDS_PER_DAY
  local entries = db.entries
  while entries[1] and type(entries[1].t) == "number" and (now - entries[1].t) > cutoffAge do
    table.remove(entries, 1)
  end
end

-- `row` is an already-flattened plain table of primitives (t, i, w, c, d,
-- s -- see Core/History.lua's RecordAward for what each holds and why the
-- keys are this short) -- all AQLoot-object extraction (reading item.link,
-- resolving classId, deriving the session key) happens in Core/History.lua's
-- bridge before this is called, so this file stays testable with zero
-- Core/*.lua dependencies (see tests/history_persist_smoke.py).
--
-- Append-only, deliberately: unlike SessionLog:Write (Core/Log.lua), which
-- replaces a row in place when an item is reassigned (it shows "what does
-- this session look like right now"), History's job is "what happened,
-- ever" -- a reopened/reassigned award is still a fact worth keeping, so a
-- misclick-and-fix stays visible as two rows rather than being silently
-- erased. There is no RecordReopen -- reopening an item removes it from the
-- live SessionLog view but never touches History.
function History:RecordAward(row)
  if type(row) ~= "table" or row.i == nil or row.w == nil then return end

  local db = EnsureDB()
  local entries = db.entries
  entries[#entries + 1] = {
    t = row.t,
    i = row.i,
    w = row.w,
    c = row.c,
    d = row.d,
    s = row.s,
    -- Raid mapID (nil for non-raid awards) -- see Core/History.lua's
    -- RecordAward. Purely additive: a row from before this field existed
    -- just has z == nil, same as a non-raid award; no schema bump needed.
    z = row.z,
    -- Manually logged via the history window's Add Entry dialog (see
    -- Core/History.lua's RecordManualAward) rather than a real AQLoot
    -- award -- no session, no zone, so it deliberately bypasses the
    -- raid-only display filter entirely (GUI.lua) instead of needing a
    -- fake z. mb (who added it) is only meaningful when m is true.
    -- Purely additive, same as z.
    m = row.m,
    mb = row.mb,
    -- The item's slot number within its AQLoot session (the session-local
    -- itemId). s + k identifies one physical drop, even two identical
    -- tokens -- lets a reassignment/reopen update this row in place
    -- (FindAward/UpdateAward/ClearAward) instead of appending another.
    -- Purely additive: rows from before this field existed just have
    -- k == nil and keep the old append-only behavior.
    k = row.k,
  }
  db.entryCount = (db.entryCount or 0) + 1

  -- Opportunistic prune on every write (same idea as TradeTimers.lua's
  -- "prune during a natural refresh pass" rather than a scheduled sweep) --
  -- row.t IS "now" at the moment this was recorded, so no warn-threshold or
  -- extra API call is needed here.
  PruneStale(db, row.t)
end

-- Explicit prune entry point, for a caller wanting to sweep stale rows
-- without a new award happening first (e.g. Core/History.lua calling this
-- once at login, or right after SetRetentionDays narrows the window).
function History:Prune(now)
  PruneStale(EnsureDB(), now)
end

function History:GetEntries()
  return EnsureDB().entries
end

function History:GetEntryCount()
  return EnsureDB().entryCount
end

-- Clamped to [60, 120] days -- see MIN/MAX_RETENTION_DAYS. Returns the
-- clamped value actually stored, so a caller (the Options slider) can
-- reflect back what was really applied. `now`, if given, prunes
-- immediately under the new window rather than waiting for the next award.
function History:SetRetentionDays(days, now)
  local db = EnsureDB()
  db.retentionDays = ClampRetentionDays(days)
  if now then PruneStale(db, now) end
  return db.retentionDays
end

function History:GetRetentionDays()
  return EnsureDB().retentionDays
end

function History:Clear()
  local db = EnsureDB()
  db.entries = {}
  db.entryCount = 0
  db.seen = {}
end

-- One row per dropped item per session (s + k, see RecordAward's `k`).
-- Newest-first scan: the matching row is almost always from tonight.
function History:FindAward(s, k)
  if s == nil or k == nil then return nil end
  local entries = EnsureDB().entries
  for index = #entries, 1, -1 do
    local e = entries[index]
    if e.s == s and e.k == k then return e end
  end
  return nil
end

-- Reassignment: same drop, new winner. `t` is left alone -- it's the
-- row's place in the append-order PruneStale relies on.
function History:UpdateAward(s, k, w, c, d)
  local e = self:FindAward(s, k)
  if not e or w == nil then return false end
  e.w, e.c, e.d = w, c, d
  return true
end

-- Reopen: the drop happened, but nobody has it right now. The row stays
-- (RQLH hides rows with no winner) so a later re-award fills it back in.
function History:ClearAward(s, k)
  local e = self:FindAward(s, k)
  if not e then return false end
  e.w, e.c, e.d = nil, nil, nil
  return true
end

-- Sightings: this client's own record of loot it saw drop inside a raid
-- (Core/History.lua feeds these from loot-window/roll/loot-chat events) --
-- the proof a later award notification needs before it becomes a row
-- here, and where that row's zone comes from. [itemId] = { z = mapID,
-- t = last-seen time }. Keyed by item ID, not per drop: one drop fires
-- several notifications (loot window, roll, "receives loot"), and two
-- identical drops share a zone anyway. Transient -- only needs to outlive
-- the gap between drop and award, so the caller prunes by age. Purely
-- additive to the DB, no schema bump (same as z/m/mb).
local function SeenTable(db)
  if type(db.seen) ~= "table" then db.seen = {} end
  return db.seen
end

function History:RecordSighting(itemId, z, t)
  if itemId == nil or z == nil or type(t) ~= "number" then return end
  SeenTable(EnsureDB())[itemId] = { z = z, t = t }
end

-- Returns the sighting table ({ z, t }) or nil if never seen / older than
-- maxAge seconds.
function History:GetSighting(itemId, now, maxAge)
  if itemId == nil then return nil end
  local sighting = SeenTable(EnsureDB())[itemId]
  if type(sighting) ~= "table" or type(sighting.t) ~= "number" then return nil end
  if type(now) == "number" and type(maxAge) == "number" and now - sighting.t > maxAge then
    return nil
  end
  return sighting
end

function History:PruneSightings(now, maxAge)
  if type(now) ~= "number" or type(maxAge) ~= "number" then return end
  local seen = SeenTable(EnsureDB())
  for itemId, sighting in pairs(seen) do
    if type(sighting) ~= "table" or type(sighting.t) ~= "number" or now - sighting.t > maxAge then
      seen[itemId] = nil
    end
  end
end
