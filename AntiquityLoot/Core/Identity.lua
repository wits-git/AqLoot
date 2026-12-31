local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")

local Identity = {}
AQLoot.Identity = Identity

-- Lua APIs
local pairs, select, type, wipe, time, math = pairs, select, type, wipe, time, math
local string = string

-- WoW APIs
local GetNumGroupMembers, GetRaidRosterInfo = GetNumGroupMembers, GetRaidRosterInfo
local GetNumGuildMembers, GetGuildRosterInfo = GetNumGuildMembers, GetGuildRosterInfo
local IsInGuild, IsInRaid, UnitClass, UnitGUID, UnitName, UnitFullName =
  IsInGuild, IsInRaid, UnitClass, UnitGUID, UnitName, UnitFullName
local C_GuildInfo = C_GuildInfo

local rosterByGuid = {}
local rosterByName = {}
local guildOfficerByGuid = {}
-- Guild name/guid lookup for officer checks only — NEVER fed to ForEachRoster.
local guildByGuid = {}
local guildByName = {}
local sessionGenerationCounter = 0

-- Forever names: a character is "First Last" (space-joined, no realm --
-- GetRealmName() is ""). UnitName/UnitFullName return the second part in the
-- slot other clients use for the realm; chat/addon-message senders and the
-- guild roster already arrive space-joined. So the full name IS the display
-- name, there is no "-Realm" to add or strip, and Ambiguate is not used.
local function NormalizeName(name)
  if type(name) ~= "string" then return nil end
  name = name:gsub("^%s+", ""):gsub("%s+$", "")
  if name == "" then return nil end
  return name
end

local function ShortName(name)
  return NormalizeName(name)
end

local function JoinName(first, second)
  if not first or first == "" then return nil end
  if second and second ~= "" then return first.." "..second end
  return first
end

-- Join a UnitName/UnitFullName result pair into the canonical full name.
function Identity:JoinName(first, second)
  return JoinName(first, second)
end

function Identity:GetUnitFullName(unit)
  return JoinName(_G.UnitFullName(unit))
end

function Identity:GetLocalGuid()
  return UnitGUID("player")
end

function Identity:GetLocalFullName()
  return self:GetUnitFullName("player")
end

local function StoreEntry(guid, fullName, classFile, subgroup, rosterIndex)
  if not fullName then return end
  fullName = NormalizeName(fullName)
  -- UnitGUID can be briefly nil while a roster is settling. Keep the player
  -- visible by name and replace this key on the next complete refresh.
  guid = guid or ("name:"..fullName)
  local entry = {
    guid = guid,
    fullName = fullName,
    shortName = ShortName(fullName),
    classFile = classFile,
    subgroup = subgroup,
    rosterIndex = rosterIndex,
  }
  rosterByGuid[guid] = entry
  rosterByName[fullName] = entry
  rosterByName[entry.shortName] = entry
end

function Identity:RefreshRoster()
  wipe(rosterByGuid)
  wipe(rosterByName)

  local getRaidRosterInfo, unitClass, unitGuid = _G.GetRaidRosterInfo, _G.UnitClass, _G.UnitGUID

  local localClass = select(2, unitClass("player"))
  StoreEntry(self:GetLocalGuid(), self:GetLocalFullName(), localClass, 1, 1)

  local count = _G.GetNumGroupMembers()
  if count == 0 then
    return
  end

  local inRaid = _G.IsInRaid()

  if inRaid then
    for i = 1, count do
      local rosterName, _, subgroup, _, _, classFile
      if getRaidRosterInfo then
        rosterName, _, subgroup, _, _, classFile = getRaidRosterInfo(i)
      end
      local unit = "raid"..i
      -- The name always comes from the unit's two-part name, never from
      -- GetRaidRosterInfo's name field.
      local name = self:GetUnitFullName(unit)
      if name then
        if not classFile and unitClass then
          classFile = select(2, unitClass(unit))
        end
        -- GetRaidRosterInfo's 12th return is combatRole on supported clients,
        -- not a GUID. Using it collapsed the raid into TANK/HEALER/DAMAGER.
        StoreEntry(unitGuid and unitGuid(unit), name, classFile, subgroup or 1, i)
      end
    end
  else
    StoreEntry(unitGuid and unitGuid("player"), self:GetLocalFullName(), localClass, 1, 1)
    for i = 1, math.max(4, count - 1) do
      local unit = "party"..i
      local fullName = self:GetUnitFullName(unit)
      local guid = unitGuid and unitGuid(unit)
      if fullName then
        local classFile
        if unitClass then
          classFile = select(2, unitClass(unit))
        end
        StoreEntry(guid, fullName, classFile, 1, i + 1)
      end
    end
  end
end

function Identity:RefreshGuildOfficers()
  wipe(guildOfficerByGuid)
  wipe(guildByGuid)
  wipe(guildByName)
  if not IsInGuild() then return end

  for i = 1, GetNumGuildMembers() do
    local name, rankName, rankIndex, _, _, _, _, _, _, _, _, _, _, _, _, _, guid = GetGuildRosterInfo(i)
    if guid and rankIndex ~= nil then
      -- GetGuildRosterInfo rankIndex is 0-based; GuildControlGetRankFlags is 1-based.
      local rankFlags = C_GuildInfo.GuildControlGetRankFlags(rankIndex + 1)
      guildOfficerByGuid[guid] = rankFlags and rankFlags[4] and true or false
      -- Keep guild lookups separate from the raid/party roster so ML candidates
      -- never expand to the entire guild.
      if name then
        local fullName = NormalizeName(name)
        local entry = {
          guid = guid,
          fullName = fullName,
          shortName = ShortName(fullName),
          rankName = (type(rankName) == "string" and rankName ~= "") and rankName or nil,
        }
        guildByGuid[guid] = entry
        if fullName then guildByName[fullName] = entry end
        if entry.shortName then guildByName[entry.shortName] = entry end
      end
    end
  end
end

function Identity:GetGuildRankName(player)
  if not player or not IsInGuild() then return nil end
  local entry
  if type(player) == "table" and player.guid then
    entry = guildByGuid[player.guid]
  elseif type(player) == "string" then
    entry = guildByGuid[player]
    if not entry then
      local normalized = NormalizeName(player)
      if normalized then entry = guildByName[normalized] end
    end
    if not entry then
      local short = ShortName(player)
      if short then entry = guildByName[short] end
    end
  end
  if entry and entry.rankName and entry.rankName ~= "" then
    return entry.rankName
  end
  return nil
end

function Identity:Resolve(player)
  if not player then return nil end

  if type(player) == "table" and player.guid then
    return rosterByGuid[player.guid] or guildByGuid[player.guid] or player
  end

  if type(player) == "string" then
    if rosterByGuid[player] then
      return rosterByGuid[player]
    end
    if guildByGuid[player] then
      return guildByGuid[player]
    end

    local normalized = NormalizeName(player)
    if rosterByName[normalized] then
      return rosterByName[normalized]
    end
    if guildByName[normalized] then
      return guildByName[normalized]
    end

    local short = ShortName(player)
    if rosterByName[short] then
      return rosterByName[short]
    end
    if guildByName[short] then
      return guildByName[short]
    end
  end

  return nil
end

function Identity:GetGuid(player)
  local entry = self:Resolve(player)
  if entry then return entry.guid end

  if type(player) == "string" and player:find("Player%-") then
    return player
  end

  return nil
end

function Identity:GetFullName(player)
  local entry = self:Resolve(player)
  if entry then return entry.fullName end
  if type(player) == "string" then return NormalizeName(player) end
  return nil
end

-- Display name. On Forever this is the full "First Last" name (no realm).
function Identity:GetShortName(player)
  local fullName = self:GetFullName(player) or player
  return ShortName(fullName)
end

function Identity:IsGuildOfficer(player)
  if not IsInGuild() then return false end

  local guid = self:GetGuid(player)
  if guid and guildOfficerByGuid[guid] ~= nil then
    return guildOfficerByGuid[guid]
  end

  -- Fallback scan if caches are cold.
  self:RefreshGuildOfficers()
  guid = self:GetGuid(player)
  if guid and guildOfficerByGuid[guid] ~= nil then
    return guildOfficerByGuid[guid]
  end

  return false
end

function Identity:IsSamePlayer(a, b)
  local guidA = self:GetGuid(a)
  local guidB = self:GetGuid(b)
  if guidA and guidB then
    return guidA == guidB
  end

  local nameA = self:GetFullName(a)
  local nameB = self:GetFullName(b)
  if nameA and nameB then
    if NormalizeName(nameA) == NormalizeName(nameB) then
      return true
    end

    -- No realm-suffix or bare-name fallbacks on Forever: full names carry no
    -- realm, and matching on a leading fragment would merge different players.
  end

  return false
end

function Identity:IsInRoster(player)
  if not player then return false end
  if rosterByGuid[player] then return true end
  -- Group roster only — guild cache must not count as "in the raid".
  if type(player) == "string" then
    local normalized = NormalizeName(player)
    if normalized and rosterByName[normalized] then return true end
    local short = ShortName(player)
    if short and rosterByName[short] then return true end
  end
  return false
end

function Identity:GetRosterCount()
  local count = 0
  for _ in pairs(rosterByGuid) do
    count = count + 1
  end
  return count
end

function Identity:IsRosterComplete()
  local expected = GetNumGroupMembers() or 0
  if expected == 0 then
    return self:GetRosterCount() <= 1
  end
  return self:GetRosterCount() >= expected
end

function Identity:ForEachRoster(callback)
  for guid, entry in pairs(rosterByGuid) do
    callback(guid, entry)
  end
end

function Identity:CreateSessionId(ownerGuid, generation)
  ownerGuid = ownerGuid or self:GetLocalGuid()
  if not generation then
    sessionGenerationCounter = sessionGenerationCounter + 1
    local now = GetServerTime()
    generation = string.format("%s-%d", tostring(now), sessionGenerationCounter)
  end
  return string.format("%s#%s", ownerGuid or "unknown", tostring(generation))
end

function Identity:ParseSessionId(sessionId)
  if type(sessionId) ~= "string" then return nil, nil end
  local guid, generation = sessionId:match("^(Player%-%d+%-%x+)#(.+)$")
  if not guid then
    guid, generation = sessionId:match("^([^#]+)#(.+)$")
  end
  return guid, generation
end
