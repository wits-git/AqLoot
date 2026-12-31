local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")

-- Lua APIs
local setmetatable, string, table = setmetatable, string, table

-- WoW APIs
local date, GetServerTime = date, GetServerTime

-- Abstract class

local Log = {}

function Log:_Create(t)
  t = t or {}
  setmetatable(t, self)
  self.__index = self
  return t
end

function Log:Write(...)
end

function Log:Dump()
end

function Log:Clear()
end

-- DebugLog

local DebugLog = Log:_Create()
AQLoot.DebugLog = DebugLog

local DEBUG_LOG_MAX = 500

-- Persisted (SavedVariablesPerCharacter) copy, separate from the in-memory
-- 500-line ring buffer above -- for raid-length "deep analysis" sessions
-- that would blow through that cap in minutes. AntiquityLootDebugLogDB is declared
-- in the .toc but deliberately never initialized anywhere except inside
-- PersistLine below, which itself is only ever reached via DebugLog:Write --
-- and DebugLog:Write is only ever called from AQLoot:Log's existing
-- `if self:GetPref("DebugLog") then` gate (AQLoot.lua). So the file is
-- never generated at all unless the player has actually turned on
-- Options > Developer > "Enable debug log" -- which is itself off by
-- default (GetPref("DebugLog") with no default arg returns nil/false).
--
-- Deliberately uncapped -- appends forever across every session/reload
-- rather than trimming old lines, so nothing is ever silently lost. The
-- cost is the SavedVariables file grows without bound, which can add a
-- noticeable hitch to the login/reload loading screen as it gets large
-- (it's parsed as Lua at startup) -- there is currently no in-game way to
-- shrink it back down short of disabling debug logging or editing/deleting
-- the SavedVariables file by hand.
local function PersistLine(line)
  if type(AntiquityLootDebugLogDB) ~= "table" then
    AntiquityLootDebugLogDB = { schemaVersion = 1, lines = {} }
  end
  local lines = AntiquityLootDebugLogDB.lines
  if type(lines) ~= "table" then
    lines = {}
    AntiquityLootDebugLogDB.lines = lines
  end

  lines[#lines + 1] = line
end

function DebugLog:Create()
  return DebugLog:_Create({
    name = "Debug Log",
    lines = {},
    maxLines = DEBUG_LOG_MAX,
  })
end

function DebugLog:Write(...)
  -- Logging must never be able to break the caller: tolerate nil holes in the
  -- argument list (e.g. a whisper target that's legitimately nil for group
  -- broadcasts) instead of letting table.concat throw on them.
  local n = select("#", ...)
  local parts = {}
  for i = 1, n do
    local v = select(i, ...)
    parts[i] = tostring(v)
  end
  local line = string.format("%s %s", date("%H:%M:%S"), table.concat(parts, " "))
  table.insert(self.lines, line)
  local maxLines = self.maxLines or DEBUG_LOG_MAX
  while #self.lines > maxLines do
    table.remove(self.lines, 1)
  end

  PersistLine(line)
end

function DebugLog:Dump()
  local header = "AntiquityLoot "..AQLoot.version.."\n"
  return header..table.concat(self.lines, "\n")
end

function DebugLog:Clear()
  -- Only the in-memory ring buffer (in-game /rql dlog view). The persisted
  -- AntiquityLootDebugLogDB copy is deliberately independent -- clearing the
  -- in-game view must not lose raid data already written to disk.
  self.lines = {}
end

-- SessionLog

local SessionLog = Log:_Create()
AQLoot.SessionLog = SessionLog

function SessionLog:Create()
  return SessionLog:_Create({
    name = "Session Log",
    assignments = {}, -- { date, itemID, itemName, player, note }
    indexes = {}, -- { item: index }
  })
end

function SessionLog:Write(item, bid)
  if not item then return end

  if self.indexes[item] then
    table.remove(self.assignments, self.indexes[item])
  end

  local assignment = {
    date("%d-%m-%Y"),
    item.id or 0,
    item.name or "",
    item:GetWinner() or "",
    AQLoot.Protocol:GetBidText(bid),
  }

  table.insert(self.assignments, assignment)
  self.indexes[item] = #self.assignments
end

-- Re-open: the item no longer has an assignment worth recording, so drop
-- its row rather than writing a new one through Write (which would log an
-- "awarded to nobody" entry -- there's no new assignment to describe here).
function SessionLog:Remove(item)
  if not item or not self.indexes[item] then return end

  table.remove(self.assignments, self.indexes[item])
  self.indexes[item] = nil
end

function SessionLog:Dump()
  local assignmentCount = #self.assignments
  if assignmentCount == 0 then return "" end

  local header = "date;itemID;itemName;player;note"
  local lines = { header }

  for i = 1, assignmentCount do
    table.insert(lines, table.concat(self.assignments[i], ";"))
  end

  return table.concat(lines, "\n")
end

function SessionLog:Clear()
  self.assignments = {}
  self.indexes = {}
end
