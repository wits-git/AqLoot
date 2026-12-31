local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")

-- Lua APIs
local _G, pairs, ipairs, setmetatable, table, tonumber, string, pcall =
  _G, pairs, ipairs, setmetatable, table, tonumber, string, pcall
local bit = bit or bit32
local math = math

-- WoW APIs
local C_Item, BItem, ItemLocation = C_Item, Item, ItemLocation
local GetItemInfo = C_Item.GetItemInfo
local GetContainerItemLink = C_Container.GetContainerItemLink
local GetContainerNumSlots = C_Container.GetContainerNumSlots
local BIND_TRADE_TIME_REMAINING, NUM_BAG_SLOTS = BIND_TRADE_TIME_REMAINING, NUM_BAG_SLOTS
local ITEM_CLASSES_ALLOWED = ITEM_CLASSES_ALLOWED
local LOCALIZED_CLASS_NAMES_MALE, LOCALIZED_CLASS_NAMES_FEMALE =
  LOCALIZED_CLASS_NAMES_MALE, LOCALIZED_CLASS_NAMES_FEMALE
local LIST_DELIMITER, PLAYER_LIST_DELIMITER = LIST_DELIMITER, PLAYER_LIST_DELIMITER
local INT_SPELL_DURATION_HOURS, INT_SPELL_DURATION_MIN, INT_SPELL_DURATION_SEC =
  INT_SPELL_DURATION_HOURS, INT_SPELL_DURATION_MIN, INT_SPELL_DURATION_SEC
local CreateFrame, WorldFrame, UIParent = CreateFrame, WorldFrame, UIParent

local Item = {}
Item.__index = Item
AQLoot.Item = Item

-- Separate tooltips: class scans must not Hide()/SetHyperlink the trade-timer
-- tooltip or Add All / IsTradeable loses BIND_TRADE_TIME_REMAINING lines.
-- https://wowpedia.fandom.com/wiki/UIOBJECT_GameTooltip
local Tooltip = CreateFrame("GameTooltip", "AQLootItemTooltip", nil, "GameTooltipTemplate")
Tooltip:SetOwner(WorldFrame, "ANCHOR_NONE")

local ClassTooltip = CreateFrame("GameTooltip", "AQLootClassTooltip", nil, "GameTooltipTemplate")
ClassTooltip:SetOwner(WorldFrame, "ANCHOR_NONE")

-- Localized duration patterns -> seconds (same approach as Gargul)
local DurationPatterns = {}
do
  local formats = {
    [INT_SPELL_DURATION_HOURS] = 3600,
    [INT_SPELL_DURATION_MIN] = 60,
    [INT_SPELL_DURATION_SEC] = 1,
  }
  for patternKey, coefficient in pairs(formats) do
    local prefix = ""
    local pattern = patternKey:gsub("%%d(%s?)", function(s)
      prefix = "(%d+)" .. s
      return ""
    end)
    pattern = pattern:gsub("|4", ""):gsub("[:;]", " ")
    for word in pattern:gmatch("(%S+)") do
      DurationPatterns[prefix .. word] = coefficient
    end
  end
end

-- Exact pattern conversion used by Gargul.
local function CreatePattern(pattern, maximize)
  local converted = pattern:gsub("[%(%)%-%+%[%]]", "%%%1")
  converted = converted:gsub("%%c", "%+")
  converted = converted:gsub("%%s", maximize and "(.+)" or "(.-)")
  converted = converted:gsub("%%d", "(%%d-)")
  converted = converted:gsub("%%%d%$s", maximize and "(.+)" or "(.-)")
  return converted:gsub("%%%d$d", "(%%d-)")
end

local BindTradeTimeNeedle = CreatePattern(BIND_TRADE_TIME_REMAINING):gsub("%%s", ".*")

-- RCLC-style: no Classes: line means usable by every class.
local ALL_CLASSES_MASK = 0xffffffff
local CLASS_FILE_TO_ID = {
  WARRIOR = 1,
  PALADIN = 2,
  HUNTER = 3,
  ROGUE = 4,
  PRIEST = 5,
  DEATHKNIGHT = 6,
  SHAMAN = 7,
  MAGE = 8,
  WARLOCK = 9,
  MONK = 10,
  DRUID = 11,
  DEMONHUNTER = 12,
  EVOKER = 13,
}

local classDisplayNameToId
local function ClassDisplayNameToId()
  if classDisplayNameToId then return classDisplayNameToId end
  classDisplayNameToId = {}
  for classFile, classId in pairs(CLASS_FILE_TO_ID) do
    local male = LOCALIZED_CLASS_NAMES_MALE and LOCALIZED_CLASS_NAMES_MALE[classFile]
    local female = LOCALIZED_CLASS_NAMES_FEMALE and LOCALIZED_CLASS_NAMES_FEMALE[classFile]
    if male then classDisplayNameToId[male] = classId end
    if female then classDisplayNameToId[female] = classId end
  end
  return classDisplayNameToId
end

local function ClassFlag(classId)
  if not classId or classId < 1 then return 0 end
  if bit and bit.lshift then
    return bit.lshift(1, classId - 1)
  end
  return 2 ^ (classId - 1)
end

local function MaskHasClass(mask, classId)
  if type(mask) ~= "number" or not classId then return false end
  local flag = ClassFlag(classId)
  if bit and bit.band then
    return bit.band(mask, flag) ~= 0
  end
  return math.floor(mask / flag) % 2 >= 1
end

-- Pure parser for tests / tooltip line body after "Classes: ".
function Item.ParseClassesAllowedText(classesText)
  if type(classesText) ~= "string" or classesText == "" then return nil end

  local delimiter = ", "
  if LIST_DELIMITER and LIST_DELIMITER ~= "" and classesText:find(LIST_DELIMITER:gsub("%%s", ""), 1, true) then
    delimiter = LIST_DELIMITER:gsub("%%s", "")
  elseif PLAYER_LIST_DELIMITER and PLAYER_LIST_DELIMITER ~= "" and classesText:find(PLAYER_LIST_DELIMITER, 1, true) then
    delimiter = PLAYER_LIST_DELIMITER
  end

  -- Blizzard joins a 3+ item list as "A, B, and C" -- splitting purely on
  -- ", " leaves "and C" as the final segment, which never matches a plain
  -- class name in nameToId and silently drops that class from the mask
  -- entirely. Every tier token restricts to exactly 3 classes, so this hit
  -- every token, every time, for whichever class happened to be last in
  -- Blizzard's ordering for that particular token -- explains reports of
  -- "autobid works for normal items, just not tokens" for specific
  -- classes: the two classes NOT last in that token's list were unaffected.
  -- PLAYER_LIST_DELIMITER (already consulted above for the delimiter
  -- itself) is also the source of the conjunction word when available;
  -- "and" is the correct fallback for this addon's English-only scope.
  local conjunction = (PLAYER_LIST_DELIMITER and PLAYER_LIST_DELIMITER:match("(%a+)")) or "and"
  local conjunctionPattern = "^" .. conjunction .. "%s+"

  local nameToId = ClassDisplayNameToId()
  local result = 0
  local found = false
  for className in string.gmatch(classesText .. delimiter, "(.-)" .. delimiter) do
    local trimmed = className:match("^%s*(.-)%s*$") or className
    trimmed = trimmed:gsub(conjunctionPattern, "")
    local classId = nameToId[trimmed]
    if classId then
      result = result + ClassFlag(classId)
      found = true
    end
  end
  return found and result or nil
end

-- Returns a class bitmask, ALL_CLASSES_MASK when unrestricted, or nil if the
-- tooltip is not ready yet (do not cache nil — retry on the next filter pass).
function Item.ScanClassesAllowedMask(link)
  if not link then return nil end

  ClassTooltip:SetOwner(UIParent or WorldFrame, "ANCHOR_NONE")
  ClassTooltip:ClearLines()
  local ok = pcall(ClassTooltip.SetHyperlink, ClassTooltip, link)
  if not ok then
    ClassTooltip:Hide()
    return nil
  end

  local lineCount = ClassTooltip:NumLines() or 0
  if lineCount == 0 then
    ClassTooltip:Hide()
    return nil
  end

  local pattern = ITEM_CLASSES_ALLOWED and ITEM_CLASSES_ALLOWED:gsub("%%s", "(.+)")
  if not pattern then
    ClassTooltip:Hide()
    return ALL_CLASSES_MASK
  end

  for i = 1, lineCount do
    local fontString = _G["AQLootClassTooltipTextLeft"..i]
    local text = fontString and fontString:GetText() or ""
    local classesText = text:match(pattern)
    if classesText then
      ClassTooltip:Hide()
      return Item.ParseClassesAllowedText(classesText) or ALL_CLASSES_MASK
    end
  end

  ClassTooltip:Hide()
  return ALL_CLASSES_MASK
end

function Item:GetClassesAllowedMask()
  if self.classesAllowedMask ~= nil then return self.classesAllowedMask end
  local mask = Item.ScanClassesAllowedMask(self.link)
  if mask ~= nil then
    self.classesAllowedMask = mask
  end
  return mask
end

function Item:IsAllowedForClass(classId)
  local mask = self:GetClassesAllowedMask()
  if mask == nil then return nil end
  return MaskHasClass(mask, classId)
end

function Item:CreateForLink(itemLink)
  local itemId, itemName = itemLink:match("|Hitem:(%d+).+|h%[(.+)%]|h")
  if not itemId then return nil end

  itemId = tonumber(itemId)

  local item = {
    id = itemId,
    isBound = false,
  }
  setmetatable(item, Item)

  AQLoot:AddMessageSystem(item)

  -- GetItemInfo returns nil if the item has not yet been cached. Checked
  -- via GetItemInfo itself, not C_Item.IsItemDataCachedByID -- Autobid's
  -- bulk item-resolution (Autobid.lua, the same async-load pattern) has
  -- used the GetItemInfo check reliably for a long time; IsItemDataCachedByID
  -- can read false in cases where GetItemInfo already succeeds, and
  -- unnecessarily routing through Item:CreateFromItemID for those hits a
  -- real Classic client bug ("table index is nil" inside
  -- Blizzard_ObjectAPI/Classic/Item.lua) -- confirmed live, reproduced on
  -- the very first item resolved in a fresh login.
  if GetItemInfo(itemId) then
    item:PopulateStaticProperties(itemLink, itemName)
  else
    BItem:CreateFromItemID(itemId):ContinueOnItemLoad(function()
      item:PopulateStaticProperties(itemLink, itemName)
    end)
  end

  return item
end

-- Wire-format counterpart to CreateForLink: builds an item from a bare
-- itemId (+ optional suffixId for a random "of the X" roll) instead of a
-- full decorative link string. TBC items are fully static from itemId
-- alone -- no bonus/gem/enchant IDs exist on drops (that's a retail
-- concept) -- so GetItemInfo(itemId) alone already resolves everything
-- (name/quality/ilvl/icon/equipLoc) locally, same as CreateForLink already
-- does via PopulateStaticProperties -- the color code and bracketed name
-- in a transmitted link were always discarded and re-derived here anyway.
-- suffixId is the one genuine exception: GetItemInfo(itemId) alone always
-- returns the UNSUFFIXED base name/link, so a suffixed item resolves via
-- a minimal constructed item string instead.
function Item:CreateForId(itemId, suffixId)
  if not itemId then return nil end

  -- CreateForLink's transmitted link always gave name/link a real value
  -- synchronously (extracted via regex before GetItemInfo ever ran), even
  -- for an item this client had never cached -- callers (row/tooltip/filter
  -- rendering) rely on these fields never being nil right after creation.
  -- With no link to extract from, an uncached item now resolves purely
  -- async (PopulateStaticProperties only runs once ContinueOnItemLoad
  -- fires) -- these placeholders close that gap for EVERY field
  -- PopulateStaticProperties would otherwise leave nil in the meantime
  -- (not just name/link -- ClassFilter reads .classId/.subclassId/
  -- .equipLoc, ItemRow reads .texture/.ilvl), so no synchronous reader
  -- can observe a half-built item. PopulateStaticProperties overwrites all
  -- of these with real values and fires ON_CHANGE the moment they land.
  local item = {
    id = itemId,
    isBound = false,
    name = RETRIEVING_ITEM_INFO or "Retrieving item information",
    link = "item:"..itemId,
    quality = 1,
    ilvl = 0,
    minLevel = 0,
    equipLoc = "",
    texture = 134400, -- INV_MISC_QUESTIONMARK
    classId = nil,
    subclassId = nil,
  }
  setmetatable(item, Item)

  AQLoot:AddMessageSystem(item)

  local lookupKey = itemId
  if suffixId and suffixId ~= 0 then
    lookupKey = string.format("item:%d:0:0:0:0:%d", itemId, suffixId)
  end

  -- GetItemInfo check, not C_Item.IsItemDataCachedByID -- see CreateForLink's
  -- comment for why.
  if GetItemInfo(lookupKey) then
    item:PopulateStaticProperties(nil, nil, lookupKey)
  else
    BItem:CreateFromItemID(itemId):ContinueOnItemLoad(function()
      item:PopulateStaticProperties(nil, nil, lookupKey)
    end)
  end

  return item
end

function Item:CreateFromContainer(bag, slot)
  local link = GetContainerItemLink(bag, slot)
  if not link then return nil end

  local item = Item:CreateForLink(link)
  item.location = ItemLocation:CreateFromBagAndSlot(bag, slot)
  item.guid = C_Item.GetItemGUID(item.location)
  item.isBound = C_Item.IsBound(item.location)

  return item
end

function Item:CreateFromLocation(location)
  if not location.bagID or not location.slotIndex then return nil end
  return Item:CreateFromContainer(location.bagID, location.slotIndex)
end

function Item:PopulateStaticProperties(link, name, lookupKey)
  self.name, self.link, self.quality, self.ilvl, self.minLevel, _, _, _, self.equipLoc, self.texture, _, self.classId, self.subclassId = GetItemInfo(lookupKey or self.id)
  if not self.name then
    AQLoot:Error("Invalid itemId", self.id)
  end

  -- To handle items with variable suffixes, if is passed directly from the container item,
  -- instead of loaded from GetItemInfo, which returns only the link without suffixes
  if link then self.link = link end
  if name then self.name = name end

  -- Classes: mask is scanned lazily via GetClassesAllowedMask so bag sweeps
  -- (Add All) never stomp the trade-timer tooltip.
  self.classesAllowedMask = nil

  self:FireMessage(AQLoot.MESSAGE.ON_CHANGE)
end

local function ParseDurationSeconds(text)
  if not text then return 0 end
  local seconds = 0
  for pattern, coefficient in pairs(DurationPatterns) do
    local value = text:match(pattern)
    if value then
      seconds = seconds + (tonumber(value) or 0) * coefficient
    end
  end
  if seconds > 0 then return seconds end

  -- Locale / abbreviation fallback: "2 min", "2 Mins", "1 hour", etc.
  local amount, unit = text:lower():match("(%d+)%s*([%a]+)")
  amount = tonumber(amount)
  if not amount or not unit then return 0 end
  if unit:find("hour", 1, true) or unit == "h" or unit == "hr" or unit == "hrs" then
    return amount * 3600
  end
  if unit:find("min", 1, true) or unit == "m" then
    return amount * 60
  end
  if unit:find("sec", 1, true) or unit == "s" then
    return amount
  end
  return 0
end

-- Returns Gargul's values: remaining seconds, 0 for expired bound items,
-- or 18000 for items that are not bound.
function Item.GetContainerTradeTimeRemaining(bag, slot)
  -- Prefer Gargul when present — same source TradeTimers uses.
  local gargul = _G.Gargul
  if gargul and type(gargul.inventoryItemTradeTimeRemaining) == "function" then
    local remaining = gargul:inventoryItemTradeTimeRemaining(bag, slot)
    if type(remaining) == "number" then
      return remaining
    end
  end

  -- Re-own every scan; other tooltip users can leave this frame hidden/unowned.
  Tooltip:SetOwner(WorldFrame, "ANCHOR_NONE")
  Tooltip:ClearLines()
  Tooltip:SetBagItem(bag, slot)

  local lineCount = Tooltip:NumLines()
  if not lineCount or lineCount == 0 then
    Tooltip:Hide()
    return 0
  end

  local timeRemainingLine
  local itemIsSoulBound = false
  for i = 1, lineCount do
    local fontString = _G["AQLootItemTooltipTextLeft"..i]
    local text = fontString and fontString:GetText() or ""

    if text == ITEM_SOULBOUND then
      itemIsSoulBound = true
    end

    if BindTradeTimeNeedle and text:find(BindTradeTimeNeedle) then
      timeRemainingLine = text
      break
    end
  end

  if timeRemainingLine then
    local seconds = ParseDurationSeconds(timeRemainingLine)
    -- Line is present even if duration tokens failed to parse — still tradable.
    if seconds <= 0 then seconds = 60 end
    Tooltip:Hide()
    return seconds
  end

  Tooltip:Hide()
  return itemIsSoulBound and 0 or 18000
end

function Item:GetTradeTimeRemaining()
  if not self.location then return 0 end
  local bag, slot = self.location:GetBagAndSlot()
  if not bag or not slot then return 0 end
  return Item.GetContainerTradeTimeRemaining(bag, slot)
end

function Item:IsTradeable()
  local remaining = self:GetTradeTimeRemaining()
  return type(remaining) == "number" and remaining > 0 and remaining < 18000
end

function Item:GetStatus()
  return self.info and self.info.status or AQLoot.STATUS.NONE
end

function Item:SetStatus(status)
  local info = self.info or {}
  if status ~= info.status then
    info.status = status
    self.info = info
    self:FireMessage(AQLoot.MESSAGE.ON_CHANGE)
  end
end

function Item:GetWinner()
  return self.info and self.info.winner or nil
end

-- Who physically holds this item right now -- normally the session owner
-- (set automatically for a bag-added item), but can be a different raider
-- for a chat-link add (Master:SetItemRef/ShowItemHolderMenu) when someone
-- else looted it. Nil means "not yet decided," never "the session owner" --
-- callers that need a concrete identity fall back to the session owner
-- themselves (see TradeQueue:OnItemAssigned).
function Item:GetHolder()
  return self.info and self.info.holder or nil
end

function Item:SetHolder(holder)
  local info = self.info or {}
  info.holder = holder
  self.info = info
end

-- True once an item has been awarded then explicitly re-opened, until it's
-- either awarded again (SetWinner with a real winner clears it) or removed.
-- Distinct from a plain never-awarded item -- only set when status was
-- actually ASSIGNED at the moment the winner got cleared.
function Item:WasReopened()
  return self.info and self.info.reopened == true or false
end

function Item:SetWinner(winner)
  local info = self.info or {}
  if winner ~= info.winner then
    info.winner = winner

    if winner then
      info.status = AQLoot.STATUS.ASSIGNED
      info.reopened = false
    elseif info.status == AQLoot.STATUS.ASSIGNED then
      -- Re-open for bidding: clearing the winner should un-award it too.
      info.status = AQLoot.STATUS.BIDDING
      info.reopened = true
    end

    self.info = info
    self:FireMessage(AQLoot.MESSAGE.ON_CHANGE)
  end
end

function Item:UpdateLocation()
  if not self.guid then return end

  -- C_Item:GetItemLocation(guid) doesn't seem to be available yet...
  -- So implementing the lookup manually
  local loc = self.location

  -- Check if location hasn't changed (no update needed)
  if loc and C_Item.DoesItemExist(loc) and C_Item.GetItemGUID(loc) == self.guid then
    return
  end

  -- Prefer a one-shot bag GUID index when many items refresh together
  -- (AutoRemove / inventory sweeps).
  local index = Item._bagGuidIndex
  if index then
    local entry = index[self.guid]
    if entry then
      loc = self.location or ItemLocation:CreateEmpty()
      loc:SetBagAndSlot(entry.bag, entry.slot)
      self.location = loc
    else
      self.location = nil
    end
    return
  end

  -- Find the new location somewhere in our inventory
  self.location = self:LocationInInventory(function(loc)
    return C_Item.GetItemGUID(loc) == self.guid
  end)
end

function Item:InvalidateBagGuidIndex()
  Item._bagGuidIndex = nil
end

-- Build once per inventory sweep so N session items share one bag walk.
function Item:EnsureBagGuidIndex()
  if Item._bagGuidIndex then return Item._bagGuidIndex end
  local index = {}
  local loc = ItemLocation:CreateEmpty()
  for bag = Enum.BagIndex.Backpack, Enum.BagIndex.ReagentBag do
    for slot = 1, GetContainerNumSlots(bag) do
      loc:SetBagAndSlot(bag, slot)
      if C_Item.DoesItemExist(loc) then
        local guid = C_Item.GetItemGUID(loc)
        if guid then
          index[guid] = { bag = bag, slot = slot }
        end
      end
    end
  end
  Item._bagGuidIndex = index
  return index
end

function Item:LocationInInventory(filter)
  local loc = self.location or ItemLocation:CreateEmpty()

  -- Iterate over inventory to find a location matching the filter
  for bag = Enum.BagIndex.Backpack, Enum.BagIndex.ReagentBag do
    for slot = 1, GetContainerNumSlots(bag) do
      loc:SetBagAndSlot(bag, slot)
      if C_Item.DoesItemExist(loc) and filter(loc) then
        return loc
      end
    end
  end

  -- Item not found in inventory
  return nil
end

function Item:Encode()
  return table.concat({ self.link, self.info.status, self.info.winner }, AQLoot.SEPARATOR.ELEMENT)
end

function Item:Decode(encodedStr)
  local elements = AQLoot:Split(encodedStr, AQLoot.SEPARATOR.ELEMENT)

  local item = self:CreateForLink(elements[1])
  item.info = { status = tonumber(elements[2]), winner = elements[3] }

  return item
end
