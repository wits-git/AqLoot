local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")

local History = {}
RqLoot.History = History

-- Lua APIs
local type, tostring, string = type, tostring, string

-- WoW APIs
local UnitName, GetServerTime, time, ReloadUI = UnitName, GetServerTime, time, ReloadUI
local CreateFrame, C_Item = CreateFrame, C_Item
local GetItemInfo = C_Item.GetItemInfo
local GetItemInfoInstant = C_Item.GetItemInfoInstant
local select = select

local function Now()
  return GetServerTime()
end

-- How long a sighting stays valid waiting for its award. A looted item is
-- only tradeable for 2h, so its award lands inside that window in practice;
-- the extra hour is slack for a long post-raid cleanup.
local SIGHTING_MAX_AGE = 3 * 3600

-- AntiquityLoot_History/History.lua hands its data off via a plain global
-- (AntiquityLoot_HistoryPayload), same reasoning as AntiquityLoot_AutobidData/
-- AutobidData.lua -- LibStub only keeps one shared instance per library
-- name account-wide, with no guarantee of identity, so a plain global
-- sidesteps that ambiguity entirely.
local function BridgePayload()
  if AntiquityLoot_HistoryPayload and AntiquityLoot_HistoryPayload.RecordAward then
    History.payload = AntiquityLoot_HistoryPayload
  end
  return History.payload ~= nil
end

-- Unlike Autobid (Core/Autobid.lua), which only loads AntiquityLoot_AutobidData
-- once the player opts into using Autobid (loading ~2,990 unused BiS
-- entries otherwise would be a real, avoidable cost), History has no such
-- gate to hang on: a missed award can never be recorded after the fact, so
-- it has to be live from the very first raid a character ever loot-masters.
-- This loads unconditionally, with no enable-prompt.
local loadWarned = false

function History:EnsureLoaded()
  if BridgePayload() then return true end

  C_AddOns.EnableAddOn("AntiquityLoot_History", UnitGUID("player"))

  local loaded, reason = C_AddOns.LoadAddOn("AntiquityLoot_History")

  if BridgePayload() then
    -- Same client quirk Core/Autobid.lua documents: a bare EnableAddOn call
    -- needs an immediate same-session reload to durably persist the enabled
    -- flag, or it visibly decays back to disabled across later logins. Fire
    -- that reload silently, at most ONCE EVER per character (tracked in
    -- AntiquityLootCharDB, the same per-character SavedVariables Recovery.lua
    -- already guards) -- not a popup, not repeated every login, since
    -- there's no user decision being deferred here (unlike Autobid's
    -- opt-in prompt).
    if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = {} end
    if not AntiquityLootCharDB.historyAddonReloadDone then
      AntiquityLootCharDB.historyAddonReloadDone = true
      RqLoot:Debug("History: AntiquityLoot_History enabled successfully -- reloading UI once to lock the state in.")
      ReloadUI()
    end
    -- Sweep stale rows at login even if this character never loot-masters
    -- again this session -- retention is otherwise only enforced
    -- opportunistically on the next award (AntiquityLoot_History/History.lua's
    -- RecordAward), which could be a long time coming.
    self.payload:Prune(Now())
    if self.payload.PruneSightings then
      self.payload:PruneSightings(Now(), SIGHTING_MAX_AGE)
    end
    return true
  end

  if not loadWarned then
    loadWarned = true
    RqLoot:Error(string.format(
      "History: couldn't load the AntiquityLoot_History addon (reason=%s) -- loot awards won't be recorded to persistent history this session. Check it's enabled in your AddOns list, then /reload.",
      tostring(reason)
    ))
  end
  return false
end

-- Sightings: this client noticing loot drop while inside a raid instance.
-- Any of the game's own loot notifications counts -- the loot window
-- opening, a Need/Greed roll window, or any loot chat line carrying an item
-- link ("X receives loot", roll results, ...). Seeing one is the proof this
-- player was there, and the zone they're standing in at that moment is the
-- zone the drop belongs to (History:RecordAward reads both back). Purely
-- local game events -- nothing is sent or received for this.

-- mapID (GetInstanceInfo's 8th return -- stable per zone, unlike the
-- per-lockout 9th instanceID) of the raid instance this client is in, or
-- nil outside one. 5-man and open-world loot is never sighted at all.
local function CurrentRaidMapID()
  local _, instanceType, _, _, _, _, _, mapID = GetInstanceInfo()
  if instanceType == "raid" then return mapID end
  return nil
end
History.CurrentRaidMapID = CurrentRaidMapID

-- RQLH tracks gear and tokens only -- a raid drops plenty of other loot
-- (gems, reagents, patterns, trash consumables) that must never become a
-- sighting, let alone a row. Classified from GetItemInfoInstant, which is
-- synchronous and never waits on the item cache, so a sighting can't be
-- missed just because the item wasn't cached yet.
--
-- Equippable: any real equip slot, minus slots that aren't gear.
local NON_GEAR_EQUIP_LOCS = {
  INVTYPE_NON_EQUIP = true, INVTYPE_NON_EQUIP_IGNORE = true,
  INVTYPE_BAG = true, INVTYPE_QUIVER = true, INVTYPE_AMMO = true,
  INVTYPE_BODY = true, INVTYPE_TABARD = true,
}
-- Tokens: tier tokens are epic Miscellaneous/Junk (class 15, subclass 0);
-- quest-starter tokens (Magtheridon's Head, Verdant Sphere) are epic Quest
-- items (class 12). The epic floor keeps ordinary quest drops and grey
-- junk out.
local ITEM_CLASS_QUEST, ITEM_CLASS_MISC, ITEM_SUBCLASS_JUNK = 12, 15, 0
local EPIC_QUALITY = 4

-- Cache first; failing that, the link's own quality color (every loot link
-- carries one -- "|cffa335ee" is epic), so an uncached token still counts.
local QUALITY_BY_LINK_COLOR = { ["ffa335ee"] = 4, ["ffff8000"] = 5 }

local function LinkQuality(link)
  local quality = select(3, GetItemInfo(link))
  if not quality then
    quality = C_Item.GetItemQualityByID(link)
  end
  if not quality then
    -- Forever link colors name the quality directly: "|cnIQ4:" is epic.
    quality = tonumber(link:match("|cnIQ(%d+):"))
  end
  if not quality then
    local color = link:match("|c(%x%x%x%x%x%x%x%x)")
    quality = color and QUALITY_BY_LINK_COLOR[color:lower()]
  end
  return quality
end

function History.IsTrackedLoot(link)
  if not link then return false end
  local _, _, _, equipLoc, _, classID, subclassID = GetItemInfoInstant(link)
  if equipLoc and equipLoc ~= "" and not NON_GEAR_EQUIP_LOCS[equipLoc] then
    return true
  end
  if classID == ITEM_CLASS_QUEST or (classID == ITEM_CLASS_MISC and subclassID == ITEM_SUBCLASS_JUNK) then
    local quality = LinkQuality(link)
    return quality ~= nil and quality >= EPIC_QUALITY
  end
  return false
end

function History:RecordSighting(link)
  if not self.payload or not self.payload.RecordSighting or not link then return end
  if not History.IsTrackedLoot(link) then return end
  local mapID = CurrentRaidMapID()
  if not mapID then return end
  local itemId = RqLoot.Protocol:ExtractItemId(link)
  if itemId then
    self.payload:RecordSighting(itemId, mapID, Now())
  end
end

-- A loot chat line can carry more than one link; every one is a sighting.
function History:RecordSightingsFromText(text)
  if type(text) ~= "string" then return end
  -- Keep each link's leading "|cAARRGGBB" color code -- IsTrackedLoot falls
  -- back to it for quality when the item isn't cached yet.
  for start, link in text:gmatch("()(|Hitem:[^|]+|h)") do
    local color = text:sub(math.max(1, start - 10), start - 1):match("|c[%w:]+$")
    self:RecordSighting((color or "") .. link)
  end
end

-- Private frame, not RqLoot:RegisterEvent -- AceEvent allows one handler
-- per event per object, and Master already owns RqLoot's CHAT_MSG_LOOT
-- (auto-add). Same reasoning as TradeTimers' own event frame.
local sightingFrame = CreateFrame("Frame")
sightingFrame:RegisterEvent("CHAT_MSG_LOOT")
sightingFrame:RegisterEvent("START_LOOT_ROLL")
sightingFrame:RegisterEvent("LOOT_OPENED")
sightingFrame:SetScript("OnEvent", function(_, event, arg1)
  if event == "CHAT_MSG_LOOT" then
    History:RecordSightingsFromText(arg1)
  elseif event == "START_LOOT_ROLL" then
    History:RecordSighting(GetLootRollItemLink(arg1))
  elseif event == "LOOT_OPENED" then
    for slot = 1, GetNumLootItems() do
      History:RecordSighting(GetLootSlotLink(slot))
    end
  end
end)
History.sightingFrame = sightingFrame

-- Real WoW class IDs (matches Core/Master.lua's local CLASS_ID_BY_FILE --
-- duplicated rather than shared, same as Master's own CLASS_ID_BY_FILE/
-- CLASS_FILE_BY_ID pair is already duplicated there rather than exposed;
-- these are small enough that independent copies cost nothing and avoid
-- coupling History to Master's load order). Only the 9 real TBC classes
-- are reachable; the gaps (6/10/12/13) are Blizzard's own numbering for
-- classes that don't exist yet in this expansion.
local CLASS_ID_BY_FILE = {
  WARRIOR = 1, PALADIN = 2, HUNTER = 3, ROGUE = 4, PRIEST = 5,
  SHAMAN = 7, MAGE = 8, WARLOCK = 9, DRUID = 11,
}

-- The real session ID (Identity:CreateSessionId, Core/Identity.lua:326-334)
-- is "<ownerGuid>#<epochTime>-<counter>" -- long and string-typed, which is
-- exactly why a full sessionId field was cut from the schema earlier. The
-- catch-up/sync protocol still needs SOME session-scoped value to group
-- and count by, so this pulls out just the numeric epoch already embedded
-- in the generation half of that string -- one more cheap number, same
-- cost class as `t`, no new identifier scheme invented.
local function ExtractSessionEpoch(sessionId)
  local _, generation = RqLoot.Identity:ParseSessionId(sessionId)
  local epoch = generation and generation:match("^(%d+)")
  return epoch and tonumber(epoch)
end

-- item/winner/reason/sessionId are exactly what Session:AssignItem
-- (owner's own award) and Client:ApplyAssignItemEntry (every other
-- raider's client, observing the same award over the wire) already have
-- in hand -- this flattens them into primitives before handing off to the
-- sub-addon payload, so AntiquityLoot_History/History.lua stays testable with
-- zero Core/*.lua dependencies (see tests/history_persist_smoke.py).
--
-- Deliberately minimal: every field here is something the history browser
-- actually renders/filters on, or (s) something the sync protocol needs to
-- group by. No bid (tracks who won, not why), no suffixId (raid loot never
-- has random suffixes), no instanceID/difficultyID (unused, re-derivable
-- from the item if ever needed).
--
-- Degrades to a silent no-op if the sub-addon never loaded -- never blocks
-- or errors the award flow over a missing/failed history addon.
function History:RecordAward(item, winner, reason, sessionId)
  if not self.payload or not item then return end

  -- Resolved against the live raid/guild roster cache at award time (see
  -- Identity:Resolve) -- nil if the winner isn't currently resolvable
  -- (already left the raid, cross-realm/pug not in the guild cache). The
  -- history browser falls back to a plain icon-less row for those.
  local identityEntry = RqLoot.Identity and RqLoot.Identity:Resolve(winner)
  local classFile = identityEntry and identityEntry.classFile
  local classId = classFile and CLASS_ID_BY_FILE[classFile]

  -- Forever: the stored name is the full two-part "First Last" name.
  local shortWinner = RqLoot.Identity:GetFullName(winner) or winner
  local disenchanted = reason == RqLoot.Protocol.ASSIGNMENT.DISENCHANT

  -- One row per dropped item per session: s (session) + k (the item's slot
  -- in that session, unique even for two identical tokens). A reassignment,
  -- or a re-award after a reopen, updates that row in place -- RQLH shows
  -- who ended up with it, not every click along the way. The row already
  -- existing is the proof this client saw the drop, so no sighting check.
  local s = ExtractSessionEpoch(sessionId)
  local k = item.itemId
  if self.payload.UpdateAward and self.payload:UpdateAward(s, k, shortWinner, classId, disenchanted) then
    return
  end

  -- Only loot THIS client saw drop becomes a row (see the sightings section
  -- below) -- RQLH shows a player what dropped in raids they were in, so an
  -- award for anything they didn't see is none of their history. The zone
  -- is whatever raid they were standing in when they saw it, so an award
  -- handed out later from Shattrath still files under the right raid. Built
  -- entirely from this client's own observations plus the award
  -- notification it already receives -- nothing history-specific is sent
  -- by the ML or anyone else.
  local itemId = RqLoot.Protocol:ExtractItemId(item.link)
  local sighting = self.payload.GetSighting and self.payload:GetSighting(itemId, Now(), SIGHTING_MAX_AGE)
  if not sighting then return end

  self.payload:RecordAward({
    t = Now(),
    i = itemId,
    w = shortWinner,
    c = classId,
    d = disenchanted,
    s = s,
    z = sighting.z,
    k = k,
  })
end

-- Reopen (Session:ReopenItem on the owner, Session:ApplyReopen on everyone
-- else): clear the winner on this drop's row but keep the row, so a later
-- re-award fills it back in even after the sighting has expired. RQLH hides
-- rows with no winner, which is the right answer if nobody ever gets it.
function History:RecordReopen(item, sessionId)
  if not self.payload or not self.payload.ClearAward or not item then return end
  self.payload:ClearAward(ExtractSessionEpoch(sessionId), item.itemId)
end

-- Manual backfill (GUI.lua's history "Add Entry" dialog) for an award that
-- never went through RqLoot's real assign flow -- missed while the addon
-- glitched, distributed entirely outside the addon, that kind of thing.
-- Deliberately separate from RecordAward rather than a flag on it: there's
-- no session, no zone (see GUI.lua's entry.manual bypass of the raid-only
-- filter -- a human vouching for the award is enough, no z needed), and the
-- input is a raw pasted item link rather than a live Item object.
function History:RecordManualAward(itemLink, winner, reason)
  if not self.payload or not itemLink or not winner then return end

  local identityEntry = RqLoot.Identity and RqLoot.Identity:Resolve(winner)
  local classFile = identityEntry and identityEntry.classFile
  local classId = classFile and CLASS_ID_BY_FILE[classFile]
  local shortWinner = RqLoot.Identity:GetFullName(winner) or winner

  local addedBy = (RqLoot.Identity and RqLoot.Identity:GetLocalFullName()) or RqLoot.player
  local shortAddedBy = addedBy

  self.payload:RecordAward({
    t = Now(),
    i = RqLoot.Protocol:ExtractItemId(itemLink),
    w = shortWinner,
    c = classId,
    d = reason == RqLoot.Protocol.ASSIGNMENT.DISENCHANT,
    m = true,
    mb = shortAddedBy,
  })
end

function History:GetEntries()
  if not self.payload then return {} end
  return self.payload:GetEntries()
end

function History:Clear()
  if not self.payload then return end
  self.payload:Clear()
end

-- days is clamped to [60, 120] by the sub-addon itself -- this passes the
-- current time through so the new (possibly narrower) window is applied
-- immediately rather than waiting for the next award. Used by the
-- Options slider (Core/Options.lua).
function History:SetRetentionDays(days)
  if not self.payload then return end
  return self.payload:SetRetentionDays(days, Now())
end

function History:GetRetentionDays()
  if not self.payload then return nil end
  return self.payload:GetRetentionDays()
end

-- Sync/catch-up protocol -- manual (button-triggered) only, never automatic
-- or realtime. Recovers awards a raider missed for one session (disconnect,
-- late join) without a raid-wide broadcast of the actual data:
--   1. Requester broadcasts "I have N for session S" (HISTORY_SYNC_QUERY).
--   2. Anyone with more than N whispers a bare "I do" ack (HISTORY_SYNC_HAVE).
--   3. Requester whispers the FIRST "I do" it processed (FIFO -- the
--      requester is the sole decision-maker over its own inbound messages,
--      no coordination protocol needed), asking for the rows
--      (HISTORY_SYNC_DELTA_REQUEST).
--   4. That peer whispers back its rows for the session
--      (HISTORY_SYNC_DELTA_REPLY). No reply in time -> fall back to the
--      next "I do" received, in order.
--
-- Pragmatic scope note: this exchanges a peer's whole bucket of rows for
-- the requested session, not a precise per-award diff -- a precise diff
-- would need a 7th row field (an ordinal within the session) that was never
-- agreed to; the persisted schema stays at 6 fields. The requester merges
-- additively and skips exact-duplicate rows already present. Correct and
-- simple given one session's award count is small (tens, not thousands)
-- and this path is explicitly not realtime.
local COMMAND = RqLoot.Protocol.COMMAND
local SYNC_DELTA_TIMEOUT_SECONDS = 5

-- [sessionEpoch] = { haveList = {sender, ...}, tryIndex = 1, needed = N, resolved = bool }
local pendingSyncRequests = {}

local function CountForSession(sessionEpoch)
  local count = 0
  for _, e in ipairs(History:GetEntries()) do
    if e.s == sessionEpoch and e.w ~= nil then count = count + 1 end
  end
  return count
end

local function RowsForSession(sessionEpoch)
  local rows = {}
  for _, e in ipairs(History:GetEntries()) do
    -- A row with no winner (reopened, not re-awarded) isn't an award.
    if e.s == sessionEpoch and e.w ~= nil then
      rows[#rows + 1] = { t = e.t, i = e.i, w = e.w, c = e.c, d = e.d, k = e.k }
    end
  end
  return rows
end

function History:AskPeerForDelta(sessionEpoch)
  local pending = pendingSyncRequests[sessionEpoch]
  if not pending or pending.resolved then return end

  local target = pending.haveList[pending.tryIndex]
  if not target then
    pending.resolved = true
    RqLoot:Info("History sync: nobody responded with the missing awards for that session.")
    return
  end

  RqLoot:WhisperProtocol(COMMAND.HISTORY_SYNC_DELTA_REQUEST, nil, nil, nil, { s = sessionEpoch }, target)

  C_Timer.NewTimer(SYNC_DELTA_TIMEOUT_SECONDS, function()
    if pending.resolved then return end
    pending.tryIndex = pending.tryIndex + 1
    History:AskPeerForDelta(sessionEpoch)
  end)
end

-- Entry point for the browser's "Sync History" button, called with
-- whichever session the date-picker menu selects (Core/GUI.lua).
function History:RequestSync(sessionEpoch)
  if not sessionEpoch then return end
  pendingSyncRequests[sessionEpoch] = { haveList = {}, tryIndex = 1, needed = CountForSession(sessionEpoch) }
  RqLoot:BroadcastProtocol(COMMAND.HISTORY_SYNC_QUERY, nil, nil, nil, {
    s = sessionEpoch,
    n = pendingSyncRequests[sessionEpoch].needed,
  })
  RqLoot:Info("History sync: checking who has more...")
end

-- Every distinct session key on record locally, newest first -- feeds the
-- date-picker menu (Core/GUI.lua), each entry labeled by formatting the
-- session epoch itself as a date (it already IS a timestamp, no separate
-- date field needed).
function History:GetSyncableSessions()
  local seen = {}
  local sessions = {}
  for _, e in ipairs(self:GetEntries()) do
    if e.s and not seen[e.s] then
      seen[e.s] = true
      sessions[#sessions + 1] = e.s
    end
  end
  table.sort(sessions, function(a, b) return a > b end)
  return sessions
end

local function MergeRows(sessionEpoch, rows)
  if not History.payload or type(rows) ~= "table" then return end
  local existing = History.payload:GetEntries()
  local merged = 0
  for _, newRow in ipairs(rows) do
    local isDuplicate = false
    for _, e in ipairs(existing) do
      -- Same drop (s + k) is a duplicate even if the winner differs --
      -- this client's own row for it is already authoritative. Rows
      -- without k (older versions) keep the old exact-match check.
      local sameDrop = newRow.k ~= nil and e.k == newRow.k and e.s == sessionEpoch
      local exactRow = e.t == newRow.t and e.i == newRow.i and e.w == newRow.w and e.s == sessionEpoch
      if sameDrop or exactRow then
        isDuplicate = true
        break
      end
    end
    if not isDuplicate then
      newRow.s = sessionEpoch
      History.payload:RecordAward(newRow)
      merged = merged + 1
    end
  end
  RqLoot:Info(string.format("History sync: merged %d missing award(s).", merged))
  -- Refresh the browser window if it's currently open (Core/GUI.lua).
  local window = _G["RqLootHistory"]
  if window and window.frame and window.frame:IsShown() and RqLoot.GUI and RqLoot.GUI.RefreshHistoryWindow then
    RqLoot.GUI:RefreshHistoryWindow(window)
  end
end

-- 1. Someone else is asking "does anyone have more than N for session S".
RqLoot:AddCommandHandler(COMMAND.HISTORY_SYNC_QUERY, function(sender, envelope)
  local payload = envelope.payload or {}
  if RqLoot.Identity:IsSamePlayer(sender, RqLoot.player) then return end
  if CountForSession(payload.s) > (payload.n or 0) then
    RqLoot:WhisperProtocol(COMMAND.HISTORY_SYNC_HAVE, nil, nil, nil, { s = payload.s }, sender)
  end
end)

-- 2. An "I do" ack arrived -- only the first one (per session) triggers
-- anything; later ones are just recorded as fallback candidates.
RqLoot:AddCommandHandler(COMMAND.HISTORY_SYNC_HAVE, function(sender, envelope)
  local payload = envelope.payload or {}
  local pending = pendingSyncRequests[payload.s]
  if not pending or pending.resolved then return end
  pending.haveList[#pending.haveList + 1] = sender
  if #pending.haveList == 1 then
    History:AskPeerForDelta(payload.s)
  end
end)

-- 3. Someone whispered asking for this client's rows for session S.
RqLoot:AddCommandHandler(COMMAND.HISTORY_SYNC_DELTA_REQUEST, function(sender, envelope)
  local payload = envelope.payload or {}
  RqLoot:WhisperProtocol(COMMAND.HISTORY_SYNC_DELTA_REPLY, nil, nil, nil, {
    s = payload.s,
    rows = RowsForSession(payload.s),
  }, sender)
end)

-- 4. The actual delta came back.
RqLoot:AddCommandHandler(COMMAND.HISTORY_SYNC_DELTA_REPLY, function(sender, envelope)
  local payload = envelope.payload or {}
  local pending = pendingSyncRequests[payload.s]
  if not pending or pending.resolved then return end
  pending.resolved = true
  MergeRows(payload.s, payload.rows)
end)
