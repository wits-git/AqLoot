local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")

local LootRoll = {}
LootRoll.__index = LootRoll
AQLoot.LootRoll = LootRoll

-- Lua APIs
local setmetatable = setmetatable

-- WoW APIs
local CreateFrame, C_Timer, GetServerTime, time = CreateFrame, C_Timer, GetServerTime, time
local GetLootRollItemInfo, RollOnLoot = GetLootRollItemInfo, RollOnLoot

-- This entire module is about Blizzard's OWN Group Loot Need/Greed/Pass
-- popup -- a completely different system from AQLoot's council bidding
-- (Session/Client/Master), which only ever runs under Master Loot. A raid
-- using Group Loot never touches any of that; this is the addon's only
-- code that reacts to it. Deliberately independent: no session, no bid, no
-- item-added tracking -- just "a roll started, decide a response, maybe
-- click it."
local QUALITY_KEY_BY_ID = {
  [2] = "green",     -- Uncommon
  [3] = "blue",      -- Rare
  [4] = "epic",      -- Epic
  [5] = "legendary", -- Legendary
}

-- Same jitter range as Client.lua's autopass (AUTO_TRIGGER_JITTER_MIN/MAX) --
-- duplicated rather than shared, since that constant is file-local there and
-- this module has no other reason to depend on Client.lua. Spreads out
-- everyone's auto-roll click instead of the whole raid hitting RollOnLoot on
-- the exact same frame the popup appears.
local JITTER_MIN, JITTER_MAX = 1.0, 5.0
local function RandomDelay()
  return JITTER_MIN + math.random() * (JITTER_MAX - JITTER_MIN)
end

-- Blizzard's FrameXML GroupLootFrame calls RollOnLoot with these literal
-- numbers (there's no LOOT_ROLL_TYPE_* global for Pass specifically) --
-- confirmed against known Classic/TBC API shape, not verified against a
-- live client from here. If auto-roll ever misfires in testing, this is the
-- first place to check.
local ROLL_TYPE_PASS = 0
local ROLL_TYPE_NEED = 1

local RESPONSE = {
  NONE = "NONE",
  PASS = "PASS",
  NEED = "NEED",
}

-- Personal-default pref key per quality tier -- must match Options.lua's
-- RollDefault* keys exactly.
local DEFAULT_PREF_KEY_BY_QUALITY = {
  green = "RollDefaultGreen",
  blue = "RollDefaultBlue",
  epic = "RollDefaultEpic",
  legendary = "RollDefaultLegendary",
}

local function CharDB()
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = {} end
  return AntiquityLootCharDB
end

function LootRoll:Create()
  local module = setmetatable({
    policy = nil, -- raid-wide rule, {green=,blue=,epic=,legendary=,setBy=,setAt=}, or nil
  }, LootRoll)

  -- Persisted across reload/disconnect (per-character SavedVariables), but
  -- only meaningful while still in the raid that set it -- AQLoot:GROUP_LEFT
  -- clears it via ClearPolicy, same "GROUP_LEFT clears X, rejoin needs Y"
  -- shape as the rest of this addon's raid-scoped ephemeral state.
  local saved = CharDB().lootRollPolicy
  if type(saved) == "table" then
    module.policy = saved
  end

  AQLoot:AddCommandHandler(AQLoot.Protocol.COMMAND.LOOT_ROLL_POLICY, function(sender, envelope)
    module:OnPolicyReceived(sender, envelope)
  end)

  local eventFrame = CreateFrame("Frame")
  eventFrame:RegisterEvent("START_LOOT_ROLL")
  eventFrame:SetScript("OnEvent", function(_, event, rollID)
    if event == "START_LOOT_ROLL" then
      module:OnStartLootRoll(rollID)
    end
  end)
  module.eventFrame = eventFrame

  return module
end

-- v1 is manual-only (Options.lua's "Broadcast to Raid" button) -- no
-- automatic rebroadcast on join/HELLO yet. A late joiner who wasn't present
-- for the click just doesn't have a raid policy until the ML clicks it
-- again; that's an accepted v1 limitation, not an oversight (see the
-- Options.lua comment on this button for why it's deliberately manual for
-- now). Gated the same way as starting a session -- CanPublishSession
-- already encodes "leader, assistant, or Master Looter, unless the raid's
-- leadership setup doesn't fit that model" and the opt-out pref for it.
function LootRoll:BroadcastPolicy(green, blue, epic, legendary)
  if not AQLoot:CanPublishSession() then
    AQLoot:Info("Only the raid leader, an assistant, or the Master Looter can set a raid loot-roll policy.")
    return false
  end

  local payload = { green = green, blue = blue, epic = epic, legendary = legendary }
  AQLoot:BroadcastProtocolImmediate(AQLoot.Protocol.COMMAND.LOOT_ROLL_POLICY, nil, nil, nil, payload)

  -- Apply to my own client immediately -- AceComm doesn't echo to self (same
  -- gap TradeTimers.lua's own comment documents for LOOT_ACK), so without
  -- this the ML's own rolls wouldn't follow the rule they just set.
  self:ApplyPolicy(AQLoot.Identity:GetLocalFullName() or AQLoot.player, payload)
  return true
end

-- v1 trusts any raid member's broadcast at face value (no sender-rank
-- re-verification on receive) -- same trust model most of this addon's
-- other raid-wide broadcasts already use. Worth hardening later if this
-- graduates past manual/testing, not a gap specific to this feature.
function LootRoll:OnPolicyReceived(sender, envelope)
  local payload = envelope and envelope.payload
  if type(payload) ~= "table" then return end
  self:ApplyPolicy(sender, payload)
  local who = AQLoot.Identity:GetShortName(sender) or sender or "someone"
  if self:IsIgnoringRaidPolicy() then
    AQLoot:Info("Raid loot-roll policy updated by "..who.." (ignored -- you're using your own Loot Rolls settings).")
  else
    AQLoot:Info("Raid loot-roll policy updated by "..who..".")
  end
end

-- Player opt-out (Loot Rolls tab). Checked at roll time rather than on
-- receive, so the received policy is still stored: ticking it ignores a rule
-- that already arrived, and unticking it follows the stored rule again
-- without needing a fresh broadcast.
function LootRoll:IsIgnoringRaidPolicy()
  return AQLoot:GetPref("RollIgnoreRaidPolicy", false) and true or false
end

function LootRoll:ApplyPolicy(sender, payload)
  local policy = {
    green = payload.green,
    blue = payload.blue,
    epic = payload.epic,
    legendary = payload.legendary,
    setBy = sender,
    setAt = GetServerTime(),
  }
  self.policy = policy
  CharDB().lootRollPolicy = policy
end

-- Called on AQLoot:GROUP_LEFT -- a raid-wide rule must not silently keep
-- applying to a completely different raid (or solo play) after you leave
-- the one it was set for.
function LootRoll:ClearPolicy()
  self.policy = nil
  CharDB().lootRollPolicy = nil
end

-- Raid policy (if set for this quality) wins over the player's own default,
-- unless the player has opted out (IsIgnoringRaidPolicy), in which case only
-- their own defaults apply. RESPONSE.NONE at either level means "leave it
-- alone," same as never having set anything.
function LootRoll:GetEffectiveResponse(qualityKey)
  local raidValue = not self:IsIgnoringRaidPolicy() and self.policy and self.policy[qualityKey]
  if raidValue and raidValue ~= RESPONSE.NONE then
    return raidValue
  end

  local prefKey = DEFAULT_PREF_KEY_BY_QUALITY[qualityKey]
  local personalValue = prefKey and AQLoot:GetPref(prefKey, RESPONSE.NONE)
  if personalValue and personalValue ~= RESPONSE.NONE then
    return personalValue
  end

  return nil
end

function LootRoll:OnStartLootRoll(rollID)
  if not rollID then return end

  local _, _, _, quality, _, canNeed = GetLootRollItemInfo(rollID)
  local qualityKey = quality and QUALITY_KEY_BY_ID[quality]
  if not qualityKey then return end

  local response = self:GetEffectiveResponse(qualityKey)
  if response ~= RESPONSE.PASS and response ~= RESPONSE.NEED then return end
  -- Can't Need on an item the client itself says isn't need-eligible for me
  -- (e.g. class/armor-type restricted) -- silently leave it for the human
  -- rather than erroring or falling back to a different roll type nobody
  -- asked for.
  if response == RESPONSE.NEED and not canNeed then return end

  C_Timer.After(RandomDelay(), function()
    -- The roll may have already been answered (by me manually, or it timed
    -- out) by the time this fires -- GetLootRollItemInfo stops returning
    -- data for a rollID that's no longer active, which is the signal to
    -- bail rather than call RollOnLoot on a dead roll.
    if not GetLootRollItemInfo(rollID) then return end
    if response == RESPONSE.PASS then
      RollOnLoot(rollID, ROLL_TYPE_PASS)
    else
      RollOnLoot(rollID, ROLL_TYPE_NEED)
    end
  end)
end
