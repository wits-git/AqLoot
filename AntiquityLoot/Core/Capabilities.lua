local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")

local Capabilities = {}
AQLoot.Capabilities = Capabilities

-- Lua APIs
local pairs, type, wipe, time = pairs, type, wipe, time
local string, table = string, table

local roster = {} -- guid -> entry

-- Below this Enchanting skill, a reply to ENCHANTER_REQUEST isn't worth the
-- whisper -- too low to usefully disenchant anything a loot session would
-- actually be distributing.
Capabilities.ENCHANTER_SKILL_THRESHOLD = 300

local STATUS = {
  COMPATIBLE = "compatible",
  SOFT = "soft",
  INCOMPATIBLE = "incompatible",
  UNKNOWN = "unknown",
  LEGACY = "legacy",
  MISSING = "missing",
}

Capabilities.STATUS = STATUS

local STATUS_META = {
  [STATUS.MISSING] = { label = "No addon", order = 1, r = 0.85, g = 0.35, b = 0.35 },
  [STATUS.LEGACY] = { label = "Legacy build", order = 2, r = 1.0, g = 0.5, b = 0.2 },
  [STATUS.INCOMPATIBLE] = { label = "Incompatible", order = 3, r = 1.0, g = 0.3, b = 0.3 },
  [STATUS.SOFT] = { label = "Update needed", order = 4, r = 1.0, g = 0.78, b = 0.2 },
  [STATUS.UNKNOWN] = { label = "Unknown", order = 5, r = 0.75, g = 0.75, b = 0.75 },
  [STATUS.COMPATIBLE] = { label = "Current", order = 6, r = 0.25, g = 0.9, b = 0.45 },
}

Capabilities.STATUS_META = STATUS_META

function Capabilities:Reset()
  wipe(roster)
  self.probeUntil = nil
end

function Capabilities:NotifyChanged()
  if AQLoot.GUI and AQLoot.GUI.ScheduleVersionsRefresh then
    AQLoot.GUI:ScheduleVersionsRefresh()
  end
end

-- Only ever compared for equality (Evaluate below, "did this client's tier
-- list drift from mine") -- never inspected for its actual content, so the
-- full concatenated BID_ORDER list (54 tiers, ~1.1KB) doesn't need to
-- travel on every HELLO just to answer "same or different". A cheap DJB2
-- hash of the same content answers that identically, at ~10 bytes instead
-- of ~1100 -- confirmed via a real decoded HELLO payload this was still
-- being sent in full despite the identical policy/bidSchema field already
-- being removed from SESSION_START for the same reason.
function Capabilities:GetBidSchemaFingerprint()
  local hash = 5381
  for i = 1, #AQLoot.Protocol.BID_ORDER do
    local tier = AQLoot.Protocol.BID_ORDER[i]
    for c = 1, #tier do
      hash = (hash * 33 + tier:byte(c)) % 2147483647
    end
    hash = (hash * 33 + 44) % 2147483647 -- ',' between entries, so tier order matters too
  end
  return tostring(hash)
end

-- Forever: the Skills-tab API (GetNumSkillLines/GetSkillLineInfo) is gone.
-- Read the two primary profession slots and match on the Enchanting skill
-- line ID, which is the same in every locale.
local ENCHANTING_SKILL_LINE = 333

function Capabilities:GetLocalEnchantingInfo()
  local first, second = GetProfessions()
  for slot = 1, 2 do
    local index = slot == 1 and first or second
    if index then
      local _, _, rank, _, _, _, skillLine = GetProfessionInfo(index)
      if skillLine == ENCHANTING_SKILL_LINE then
        return true, tonumber(rank) or 0
      end
    end
  end

  return false, 0
end

function Capabilities:BuildHelloPayload()
  local enchanter, enchantingLevel = self:GetLocalEnchantingInfo()
  return {
    version = AQLoot.version,
    protocol = AQLoot.Protocol.VERSION,
    capabilities = AQLoot.Protocol.CAPABILITIES,
    bidSchema = self:GetBidSchemaFingerprint(),
    guid = AQLoot.Identity:GetLocalGuid(),
    name = AQLoot.Identity:GetLocalFullName(),
    enchanter = enchanter,
    enchantingLevel = enchantingLevel,
  }
end

function Capabilities:RecordHello(sender, payload, silent)
  payload = payload or {}
  local guid = payload.guid or AQLoot.Identity:GetGuid(sender)
  if not guid then return end

  roster[guid] = {
    guid = guid,
    name = payload.name or AQLoot.Identity:GetFullName(sender) or sender,
    version = payload.version,
    capabilities = payload.capabilities or {},
    bidSchema = payload.bidSchema,
    protocol = payload.protocol or AQLoot.Protocol.VERSION,
    enchanter = payload.enchanter == true,
    enchantingLevel = tonumber(payload.enchantingLevel) or 0,
    lastSeen = GetServerTime(),
    legacy = false,
  }
  if not silent then
    self:NotifyChanged()
  end
  return roster[guid]
end

-- Bare VACK reply to VERSION_CHECK's matching-version case -- confirms
-- presence plus a version match (that's the only reason VACK ever gets
-- sent) with zero payload data to work with. Merges into whatever roster
-- entry already exists rather than fully replacing it, same reasoning as
-- RecordEnchanterAck below: a fuller HELLO for this guid (join-announce, or
-- a mismatch reply from a moment that no longer applies) may arrive in
-- either order and must not be clobbered wholesale by this bare ack -- but
-- `version`/`protocol` DO get set unconditionally, since a fresh VACK is a
-- more current, authoritative confirmation of "matches me right now" than
-- whatever stale version a prior HELLO may have recorded.
function Capabilities:RecordPresenceAck(sender)
  local guid = AQLoot.Identity:GetGuid(sender)
  if not guid then return end

  local entry = roster[guid]
  if not entry then
    entry = {
      guid = guid,
      name = AQLoot.Identity:GetFullName(sender) or sender,
      capabilities = {},
      enchanter = false,
      enchantingLevel = 0,
      legacy = false,
    }
    roster[guid] = entry
  end
  entry.version = AQLoot.version
  entry.protocol = entry.protocol or AQLoot.Protocol.VERSION
  entry.lastSeen = GetServerTime()

  self:NotifyChanged()
end

function Capabilities:ListEnchanters()
  self:RecordHello(AQLoot.Identity:GetLocalFullName() or AQLoot.player, self:BuildHelloPayload(), true)

  local list = {}
  for _, entry in pairs(roster) do
    if entry.enchanter
      and (AQLoot.Identity:IsInRoster(entry.guid) or AQLoot.Identity:IsInRoster(entry.name))
    then
      list[#list + 1] = {
        guid = entry.guid,
        name = entry.name,
        level = entry.enchantingLevel or 0,
      }
    end
  end
  table.sort(list, function(a, b)
    if a.level ~= b.level then return a.level > b.level end
    return (a.name or "") < (b.name or "")
  end)
  return list
end

function Capabilities:RecordLegacy(sender)
  local guid = AQLoot.Identity:GetGuid(sender) or sender
  local entry = roster[guid] or {
    guid = guid,
    name = AQLoot.Identity:GetFullName(sender) or sender,
  }
  entry.legacy = true
  entry.lastSeen = GetServerTime()
  roster[guid] = entry
  self:NotifyChanged()
  return entry
end

function Capabilities:GetEntry(player)
  local guid = AQLoot.Identity:GetGuid(player)
  if guid and roster[guid] then return roster[guid] end
  for _, entry in pairs(roster) do
    if AQLoot.Identity:IsSamePlayer(entry.guid, player) or AQLoot.Identity:IsSamePlayer(entry.name, player) then
      return entry
    end
  end
  return nil
end

function Capabilities:Evaluate(entry)
  if not entry then return STATUS.UNKNOWN end
  if entry.legacy then return STATUS.LEGACY end

  local caps = entry.capabilities or {}
  if entry.protocol and entry.protocol ~= AQLoot.Protocol.VERSION then
    return STATUS.INCOMPATIBLE
  end
  if caps.sessions == false or caps.revisions == false or caps.semanticBids == false then
    return STATUS.INCOMPATIBLE
  end

  local localSchema = self:GetBidSchemaFingerprint()
  if entry.bidSchema and entry.bidSchema ~= localSchema then
    return STATUS.INCOMPATIBLE
  end

  if entry.version and AQLoot.CompareVersion and AQLoot:CompareVersion(entry.version) ~= 0 then
    return STATUS.SOFT
  end

  return STATUS.COMPATIBLE
end

function Capabilities:GetStatus(player)
  return self:Evaluate(self:GetEntry(player))
end

function Capabilities:CountByStatus()
  local counts = {
    [STATUS.COMPATIBLE] = 0,
    [STATUS.SOFT] = 0,
    [STATUS.INCOMPATIBLE] = 0,
    [STATUS.UNKNOWN] = 0,
    [STATUS.LEGACY] = 0,
    [STATUS.MISSING] = 0,
  }
  for _, entry in pairs(roster) do
    local status = self:Evaluate(entry)
    counts[status] = (counts[status] or 0) + 1
  end
  return counts
end

-- Merge the current group roster with HELLO reports so missing players are visible.
function Capabilities:BuildRaidReport()
  AQLoot.Identity:RefreshRoster()
  self:PruneMissing()

  -- Always include yourself with the local build.
  self:RecordHello(AQLoot.Identity:GetLocalFullName() or AQLoot.player, self:BuildHelloPayload(), true)

  local report = {}
  local seen = {}

  AQLoot.Identity:ForEachRoster(function(guid, entry)
    seen[guid] = true
    local cap = roster[guid] or self:GetEntry(entry.fullName or entry.shortName)
    if cap and cap.guid then
      seen[cap.guid] = true
    end
    local status = cap and self:Evaluate(cap) or STATUS.MISSING
    local meta = STATUS_META[status] or STATUS_META[STATUS.UNKNOWN]
    report[#report + 1] = {
      guid = (cap and cap.guid) or guid,
      name = (entry and (entry.fullName or entry.shortName)) or (cap and cap.name) or guid,
      version = cap and cap.version or nil,
      classFile = entry and entry.classFile,
      subgroup = entry and entry.subgroup,
      rosterIndex = entry and entry.rosterIndex,
      status = status,
      statusLabel = meta.label,
      order = meta.order,
      r = meta.r,
      g = meta.g,
      b = meta.b,
      hasAddon = cap ~= nil,
    }
  end)

  -- Keep any HELLO reports that Identity hasn't indexed yet (rare race).
  for guid, cap in pairs(roster) do
    if not seen[guid] then
      local status = self:Evaluate(cap)
      local meta = STATUS_META[status] or STATUS_META[STATUS.UNKNOWN]
      report[#report + 1] = {
        guid = guid,
        name = cap.name or guid,
        version = cap.version,
        classFile = nil,
        subgroup = nil,
        rosterIndex = nil,
        status = status,
        statusLabel = meta.label,
        order = meta.order,
        r = meta.r,
        g = meta.g,
        b = meta.b,
        hasAddon = true,
      }
    end
  end

  table.sort(report, function(a, b)
    if a.order ~= b.order then
      return a.order < b.order
    end
    return (a.name or "") < (b.name or "")
  end)

  local summary = {
    total = #report,
    ready = 0,
    mismatch = 0,
    problem = 0,
    missing = 0,
    reporting = 0,
  }
  for i = 1, #report do
    local status = report[i].status
    if report[i].hasAddon then
      summary.reporting = summary.reporting + 1
    end
    if status == STATUS.COMPATIBLE then
      summary.ready = summary.ready + 1
    elseif status == STATUS.SOFT then
      summary.mismatch = summary.mismatch + 1
    elseif status == STATUS.MISSING or status == STATUS.UNKNOWN then
      summary.missing = summary.missing + 1
    else
      summary.problem = summary.problem + 1
    end
  end

  return report, summary
end

-- One-way announcement only -- no request/reply round trip. Fired once per
-- join (AQLoot:GROUP_JOINED) and again if SKILL_LINES_CHANGED catches a
-- late-loading Enchanting skill within the short window right after (see
-- IsProbeActive/MarkProbeWindow below). A peer only ever learns about
-- players who announce (on their own join, or a correction shortly after)
-- while THEY are already in the group to hear it -- there is deliberately
-- no mechanism for a joiner to ask existing members to reply, since nothing
-- left depends on complete/instant roster knowledge (CanStartSession's
-- incompatibility gate and the positionalBidPayload capability check were
-- the two things that needed that guarantee, and both were removed as
-- redundant with the enforced minimum-version policy). What's left --
-- version-nag, the Raid Versions display, the DE enchanter list -- is
-- informational only, so trading completeness for zero reply traffic is
-- the right call.
function Capabilities:AnnounceSelf()
  if not IsInGroup() then return end
  self:RecordHello(AQLoot.Identity:GetLocalFullName() or AQLoot.player, self:BuildHelloPayload(), true)
  local channel, target = "RAID", nil
  if AQLoot.GetGroupChannel then
    channel, target = AQLoot:GetGroupChannel()
  end
  AQLoot:SendProtocol(
    AQLoot.Protocol.COMMAND.HELLO,
    nil,
    0,
    nil,
    self:BuildHelloPayload(),
    channel,
    target
  )
end

-- Bounds how long after a join-announce a late-settling Enchanting skill
-- scan (GetSkillLineInfo can lag right after login) is still worth
-- correcting with a second announce -- not related to any reply/request.
function Capabilities:IsProbeActive()
  local now = GetTime()
  return self.probeUntil and now < self.probeUntil
end

function Capabilities:MarkProbeWindow(seconds)
  local now = GetTime()
  self.probeUntil = now + (seconds or 5)
end

-- "Silent success" version check -- see Protocol.COMMAND.VERSION_CHECK's
-- comment. One broadcast; peers on a different version reply (via HELLO,
-- see the CAPABILITIES.VERSION_CHECK handler in Master.lua), everyone else
-- stays silent. This is what the "Raid Versions" buttons trigger now,
-- on-demand -- it is not tied to group join or any polling.
function Capabilities:CheckRaidVersions()
  if not IsInGroup() then return end
  if not AQLoot.BroadcastProtocolImmediate then return end
  AQLoot:BroadcastProtocolImmediate(
    AQLoot.Protocol.COMMAND.VERSION_CHECK,
    nil,
    0,
    nil,
    { version = AQLoot.version }
  )
end

function Capabilities:ShowRoster()
  self:CheckRaidVersions()
  AQLoot.GUI:ShowVersionsWindow()
end

function Capabilities:PrintRoster()
  local report = self:BuildRaidReport()
  if #report == 0 then
    AQLoot:Info("Not in a group. Join a raid/party to see addon versions.")
    return
  end

  AQLoot:Info("Raid capability status:")
  for i = 1, #report do
    local row = report[i]
    AQLoot:Info(string.format(
      "  %s  %s  %s",
      row.name or "?",
      row.version or "-",
      row.statusLabel or row.status or "?"
    ))
  end
end

function Capabilities:PruneMissing()
  -- Roster APIs are briefly incomplete while zoning. Never prune good HELLO
  -- records against a partial roster.
  if AQLoot.Identity.IsRosterComplete and not AQLoot.Identity:IsRosterComplete() then
    return
  end

  local localGuid = AQLoot.Identity:GetLocalGuid()
  for guid, entry in pairs(roster) do
    local presentByGuid = AQLoot.Identity:IsInRoster(guid)
    local presentByName = entry.name and AQLoot.Identity:IsInRoster(entry.name)
    if guid ~= localGuid and not presentByGuid and not presentByName then
      roster[guid] = nil
    end
  end
end
