local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")

-- Reusable, always-in-codebase debug logging for spots that have already
-- needed live diagnosis more than once (e.g. the Master sidebar refresh
-- gap, the owned-session ON_CHANGE gap). Deliberately NOT stripped after
-- each fix -- unlike a one-off print added and removed during a single bug
-- hunt, these stay in place so the same channel can be re-enabled instantly
-- next time similar symptoms appear, instead of re-deriving where to add
-- prints from scratch.
--
-- Usage: RqLoot.Diagnostics:Log("SIDEBAR", "some", "values", 123)
-- Toggle a channel on/off for this session only: /run RQL_DEBUG_SIDEBAR = true
-- (matches the existing ad-hoc convention from earlier debugging sessions --
-- RQL_DEBUG_LAYOUT, RQL_DEBUG_ROWHEIGHT, RQL_DEBUG_SIDEBAR, etc.)
-- Toggle a channel so it SURVIVES /reload and relogs (needed whenever the bug
-- being chased is itself a reload/relog scenario, since a bare global gets
-- wiped along with everything else): /run RqLoot:SetPref("Debug_RESTORE", true)
-- -- backed by the real AntiquityLootPrefs SavedVariable, so it persists until
-- explicitly turned off the same way.
-- Output goes through RqLoot:Debug, so it's written to the debug log
-- (/rql dlog) rather than spamming chat, same as everywhere else.
local Diagnostics = {}
RqLoot.Diagnostics = Diagnostics

function Diagnostics:Log(channel, ...)
  if _G["RQL_DEBUG_"..channel] or RqLoot:GetPref("Debug_"..channel) then
    RqLoot:Debug(channel, ...)
  end
end

-- Reusable latency-tracing helper -- for measuring elapsed time across a
-- chain of checkpoints (e.g. button press -> wire send -> remote receipt)
-- without every call site hand-rolling GetTime()/subtraction. Marks are
-- per-channel (each channel gets its own running "previous" timestamp) so
-- unrelated investigations sharing this file don't clobber each other.
-- Usage: RqLoot.Diagnostics:Mark("PERF", "SendCommMessage call", "bytes="..n)
Diagnostics._marks = {}

-- AutobidData enable/load state -- added while chasing a real client-side
-- persistence bug (a bare EnableAddOn("AntiquityLoot_AutobidData", character) call
-- would take effect immediately, then visibly degrade -- enabled -> not
-- loaded -> disabled -- across repeated Game Menu opens, reverting even
-- across a /reload). Fixed by forcing a ReloadUI() immediately after a
-- successful enable+load, while the state is still freshly correct (see
-- Autobid.lua's TryEnableAndLoadAutobidData). Kept here in case the same
-- symptom resurfaces on a client update.
-- Usage: /run RQL_DEBUG_AUTOBID_DATA = true
function Diagnostics:Mark(channel, label, ...)
  if not (_G["RQL_DEBUG_"..channel] or RqLoot:GetPref("Debug_"..channel)) then return end

  -- GetTime() is per-client uptime, NOT synced across two separate WoW
  -- client processes -- only valid for deltas within the SAME client's own
  -- sequence of marks. GetServerTime() (server-synced Unix epoch, 1s
  -- resolution) is the only value here that's meaningfully comparable
  -- between ClientA's and ClientB's logs, for measuring actual cross-client
  -- transit time.
  local now = GetTime()
  local last = self._marks[channel]
  self._marks[channel] = now

  local delta = last and string.format("%.3f", now - last) or "n/a"
  local serverTime = GetServerTime()
  RqLoot:Debug(channel, label, "t="..string.format("%.3f", now), "deltaSincePrevMark="..delta, "serverTime="..tostring(serverTime), ...)
end
