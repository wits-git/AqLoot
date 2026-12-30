local AddonName = "RqLoot"
local RqLoot = LibStub("AceAddon-3.0"):GetAddon(AddonName)

local AutoML = {}
RqLoot.AutoML = AutoML

local QUALITY_LABELS = {
  [2] = "Uncommon+",
  [3] = "Rare+",
  [4] = "Epic+",
  [5] = "Legendary",
}

local function StripRealm(name)
  if not name or name == "" then return "" end
  local short = name:match("^([^%-]+)")
  return short or name
end

function AutoML:IsEnabled()
  return RqLoot:GetPref("AutoML", false) and true or false
end

function AutoML:SetEnabled(val)
  val = val and true or false
  RqLoot:SetPref("AutoML", val)
  if RqLoot.RollPanel and RqLoot.RollPanel.frame and RqLoot.RollPanel.frame.autoMlPill then
    RqLoot.RollPanel.frame.autoMlPill:SetChecked(val)
  end
end

function AutoML:GetMinQuality()
  return tonumber(RqLoot:GetPref("AutoMLQuality", 4)) or 4
end

function AutoML:IsMasterLooterPlayer()
  if C_PartyInfo and C_PartyInfo.GetLootMethod then
    local method, partyId, raidId = C_PartyInfo.GetLootMethod()
    if Enum and Enum.LootMethod and method ~= Enum.LootMethod.Masterlooter then
      return false
    end
    local unit
    if raidId then
      unit = "raid" .. raidId
    elseif partyId then
      unit = partyId == 0 and "player" or ("party" .. partyId)
    end
    return unit ~= nil and UnitIsUnit(unit, "player")
  elseif GetLootMethod then
    local method, partyId, raidId = GetLootMethod()
    if method ~= "master" then return false end
    local unit
    if raidId then
      unit = "raid" .. raidId
    elseif partyId then
      unit = partyId == 0 and "player" or ("party" .. partyId)
    end
    return unit ~= nil and UnitIsUnit(unit, "player")
  end
  return false
end

local function FindSelfCandidateIndex(slot)
  if not GetMasterLootCandidate then return nil end
  local fullName = (RqLoot.Identity and RqLoot.Identity.GetLocalFullName and RqLoot.Identity:GetLocalFullName()) or ""
  local myFull = StripRealm(fullName):lower()
  local myShort = StripRealm(UnitName("player") or ""):lower()
  if myFull == "" and myShort == "" then return nil end
  for i = 1, 40 do
    local candidate = GetMasterLootCandidate(slot, i)
    if candidate then
      local c = StripRealm(candidate):lower()
      if (myFull ~= "" and c == myFull) or (myShort ~= "" and c == myShort) then
        return i
      end
    end
  end
  return nil
end

local function GetItemInfoSafe(link)
  if not link then return nil end
  if C_Item and C_Item.GetItemInfo then
    return C_Item.GetItemInfo(link)
  elseif GetItemInfo then
    return GetItemInfo(link)
  end
  return nil
end

local function IsItemSlot(slot)
  if not GetLootSlotType then return true end
  local slotType = GetLootSlotType(slot)
  if Enum and Enum.LootSlotType and Enum.LootSlotType.Item ~= nil then
    return slotType == Enum.LootSlotType.Item
  end
  return slotType == (LOOT_SLOT_ITEM or 1)
end

local function PrintMsg(msg)
  if not RqLoot:GetPref("AutoMLAnnounce", true) then return end
  DEFAULT_CHAT_FRAME:AddMessage("|cff9edbdd[AntiquityLoot]|r " .. msg)
end

local pendingConfirmUntil = 0
local pendingSlots = {}

function AutoML:ShouldAutoMLSlot(slot)
  if not IsItemSlot(slot) then return false, "not_item" end

  local icon, name, quantity, currencyID, quality, locked, isQuestItem = GetLootSlotInfo(slot)
  if locked then return false, "locked" end

  local link = GetLootSlotLink and GetLootSlotLink(slot) or nil
  if not link then return false, "no_link" end

  local skipQuest = RqLoot:GetPref("AutoMLSkipQuest", true)
  local skipLegendary = RqLoot:GetPref("AutoMLSkipLegendary", true)
  local skipBoE = RqLoot:GetPref("AutoMLSkipBoE", false)
  local minQuality = self:GetMinQuality()

  local itemName, _, itemQuality, _, _, itemType, _, _, _, _, _, _, _, bindType = GetItemInfoSafe(link)
  quality = tonumber(quality) or tonumber(itemQuality) or 0

  if skipQuest and (isQuestItem or itemType == "Quest") then
    return false, "quest"
  end

  if skipLegendary and quality == 5 then
    return false, "legendary", link
  end

  if quality < minQuality then
    return false, "quality"
  end

  -- LE_ITEM_BIND_ON_EQUIP is 2 in WoW API
  local boeBindType = (Enum and Enum.ItemBind and Enum.ItemBind.OnEquip) or LE_ITEM_BIND_ON_EQUIP or 2
  if skipBoE and bindType == boeBindType then
    return false, "boe"
  end

  return true, link, (name or itemName or link), quality
end

function AutoML:ProcessLootWindow()
  if not self:IsEnabled() then return end
  if not self:IsMasterLooterPlayer() then return end
  if not GetNumLootItems or not GiveMasterLoot then return end

  local numItems = GetNumLootItems() or 0
  if numItems <= 0 then return end

  local now = GetTime and GetTime() or 0
  pendingConfirmUntil = now + 1.5

  for slot = 1, numItems do
    local ok, linkOrReason, skippedLink = self:ShouldAutoMLSlot(slot)
    if ok then
      local selfIdx = FindSelfCandidateIndex(slot)
      if selfIdx then
        pendingSlots[slot] = true
        local gave = pcall(GiveMasterLoot, slot, selfIdx)
        if gave then
          PrintMsg("Auto-ML'd " .. tostring(linkOrReason) .. " to you.")
        end
      end
    elseif linkOrReason == "legendary" and skippedLink then
      PrintMsg("Left legendary " .. tostring(skippedLink) .. " on boss for manual assignment.")
    end
  end
end

local eventFrame = CreateFrame("Frame", "AntiquityLootAutoMLFrame")
eventFrame:RegisterEvent("LOOT_OPENED")
eventFrame:RegisterEvent("LOOT_CLOSED")
eventFrame:RegisterEvent("LOOT_BIND_CONFIRM")

eventFrame:SetScript("OnEvent", function(_, event, arg1)
  if event == "LOOT_OPENED" then
    AutoML:ProcessLootWindow()
  elseif event == "LOOT_CLOSED" then
    wipe(pendingSlots)
    pendingConfirmUntil = 0
  elseif event == "LOOT_BIND_CONFIRM" then
    local slot = arg1
    local now = GetTime and GetTime() or 0
    if slot and pendingSlots[slot] and now <= pendingConfirmUntil and ConfirmLootSlot then
      pendingSlots[slot] = nil
      pcall(ConfirmLootSlot, slot)
    end
  end
end)

function AutoML:GetStatusText()
  if not self:IsEnabled() then
    return "Off"
  end
  local q = self:GetMinQuality()
  return "On (" .. (QUALITY_LABELS[q] or ("Q" .. tostring(q) .. "+")) .. ")"
end
