local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")

-- LibDataBroker publish: works with or without a display addon present
-- (Titan, ChocolateBar, a minimap-button addon via LibDBIcon, etc). No
-- Titan-specific code lives here at all -- see BugSack's ldb.lua for the
-- same pattern. No-ops entirely if the lib isn't embedded/available.
local ldb = LibStub("LibDataBroker-1.1", true)
if not ldb then return end

local Broker = {}
RqLoot.Broker = Broker

local pairs, ipairs, table, string = pairs, ipairs, table, string
local C_Timer = C_Timer

local REFRESH_INTERVAL = 2

local dataobj = ldb:NewDataObject("AntiquityLoot", {
  type = "data source",
  text = "AntiquityLoot",
  icon = "Interface\\AddOns\\AntiquityLoot\\Assets\\Icon",
})

-- Scoped to every active (non-ended) session the client currently knows
-- about, including one you own as ML -- not lifetime History. Matches the
-- other three counts being live/in-progress state, not a persistent total.
local function ComputeCounts()
  local rollsWaiting, waitingDecisions, wonCount = 0, 0, 0
  local wonItems = {}

  local client = RqLoot.client
  local localName = RqLoot.Identity and (RqLoot.Identity:GetLocalFullName() or RqLoot.player)
  if not client or not client.sessionsById or not localName then
    return rollsWaiting, waitingDecisions, wonCount, wonItems
  end

  for _, session in pairs(client.sessionsById) do
    if session and not session.ended then
      for _, itemId in ipairs(session.itemOrder or {}) do
        local item = session.items[itemId]
        if item then
          local winner = item.GetWinner and item:GetWinner()
          if winner then
            if RqLoot.Identity:IsSamePlayer(winner, localName) then
              wonCount = wonCount + 1
              wonItems[#wonItems + 1] = item
            end
          else
            -- No entry at all (nil) means never bid/rolled -- distinct from
            -- an explicit pass, which still counts as "waiting on a decision"
            -- since the player already responded.
            local bid = session:GetBidForPlayer(item, localName)
            if bid == nil then
              rollsWaiting = rollsWaiting + 1
            else
              waitingDecisions = waitingDecisions + 1
            end
          end
        end
      end
    end
  end

  return rollsWaiting, waitingDecisions, wonCount, wonItems
end

-- /run LibStub("AceAddon-3.0"):GetAddon("RqLoot").Broker:Test(3, 2, 1) --
-- fakes counts for `seconds` (default 30) so the broker text/tooltip can be
-- eyeballed in a display addon without a live session. Expires back to real
-- ComputeCounts() automatically.
function Broker:Test(rolls, decisions, won, seconds)
  self.testOverride = { rolls = rolls or 0, decisions = decisions or 0, won = won or 0 }
  self.testOverrideExpires = GetTime() + (seconds or 30)
  self:Refresh()
end

function Broker:Refresh()
  local rollsWaiting, waitingDecisions, wonCount, wonItems
  if self.testOverride and self.testOverrideExpires and GetTime() < self.testOverrideExpires then
    rollsWaiting, waitingDecisions, wonCount, wonItems = self.testOverride.rolls, self.testOverride.decisions, self.testOverride.won, {}
  else
    self.testOverride = nil
    rollsWaiting, waitingDecisions, wonCount, wonItems = ComputeCounts()
  end
  self.rollsWaiting = rollsWaiting
  self.waitingDecisions = waitingDecisions
  self.wonCount = wonCount
  self.wonItems = wonItems

  local parts = {}
  if rollsWaiting > 0 then
    parts[#parts + 1] = string.format("%d roll%s waiting", rollsWaiting, rollsWaiting == 1 and "" or "s")
  end
  if waitingDecisions > 0 then
    parts[#parts + 1] = string.format("%d decision%s waiting", waitingDecisions, waitingDecisions == 1 and "" or "s")
  end
  if wonCount > 0 then
    parts[#parts + 1] = string.format("|cff40ff40Trade ML!|r (%d)", wonCount)
  end

  dataobj.text = (#parts > 0) and table.concat(parts, "  ") or "No pending loot"
end

function dataobj.OnTooltipShow(tt)
  tt:AddLine("AntiquityLoot")
  tt:AddLine(" ")
  tt:AddLine(string.format("Rolls waiting: %d", Broker.rollsWaiting or 0), 1, 1, 1)
  tt:AddLine(string.format("Loot decisions waiting: %d", Broker.waitingDecisions or 0), 1, 1, 1)
  tt:AddLine(string.format("Items won: %d", Broker.wonCount or 0), 1, 1, 1)

  if Broker.wonItems and #Broker.wonItems > 0 then
    tt:AddLine(" ")
    tt:AddLine("Trade these to your loot master:", 0.4, 1, 0.4)
    for _, item in ipairs(Broker.wonItems) do
      tt:AddLine("  "..(item.link or "Unknown item"))
    end
  end
end

function dataobj.OnClick()
  if RqLoot.client and RqLoot.client.Show then
    RqLoot.client:Show()
  end
end

Broker:Refresh()
C_Timer.NewTicker(REFRESH_INTERVAL, function() Broker:Refresh() end)
