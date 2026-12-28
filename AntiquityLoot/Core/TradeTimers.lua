local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")
local CandyBar = LibStub("LibCandyBar-3.0")

local TradeTimers = {}
TradeTimers.__index = TradeTimers
RqLoot.TradeTimers = TradeTimers

-- Lua APIs
local pairs, ipairs, table, math, string, setmetatable, wipe, type, tostring =
  pairs, ipairs, table, math, string, setmetatable, wipe, type, tostring

-- WoW APIs
local C_Item, C_Timer, CreateFrame, UIParent = C_Item, C_Timer, CreateFrame, UIParent
local InCombatLockdown = InCombatLockdown
local GetItemInfo = C_Item.GetItemInfo
local ITEM_QUALITY_COLORS = ITEM_QUALITY_COLORS
local GameTooltip, GetServerTime, GetTime, IsAltKeyDown = GameTooltip, GetServerTime, GetTime, IsAltKeyDown
local IsControlKeyDown, IsShiftKeyDown = IsControlKeyDown, IsShiftKeyDown
local ItemLocation, NUM_BAG_SLOTS = ItemLocation, NUM_BAG_SLOTS
local HandleModifiedItemClick = HandleModifiedItemClick
local GetContainerNumSlots = C_Container.GetContainerNumSlots
local GetContainerItemLink = C_Container.GetContainerItemLink
local FIRST_BAG = Enum.BagIndex.Backpack
local LAST_BAG = Enum.BagIndex.ReagentBag

local WINDOW_NAME = "RqLootTradeTimers"
local BAR_TEXTURE = "Interface/AddOns/AntiquityLoot/Assets/Textures/timer-bar"
local HEADER_HEIGHT = 20
local ROW_HEIGHT = 16
local MAX_TRADE_SECONDS = 7200
-- Rows are top-anchored and stack downward, so without this the LAST row
-- sits flush against the window's bottom edge -- exactly where the
-- bottom-right resize grip lives, making its permanently-visible hide
-- button overlap the grip. This reserves empty space below the last row
-- (added to window height only, row positions are unchanged) so the grip
-- always has clear room beneath the bottommost row.
local BOTTOM_MARGIN = 14
-- One row's worth of headroom below the header (plus BOTTOM_MARGIN) --
-- enough that the resize grip never overlaps the top-right cogwheel button
-- either. Matches the existing SetResizeBounds/SetMinResize floor below,
-- but that floor only constrains interactive drag-resizing --
-- SetWindowHeight's own programmatic SetHeight calls bypass it entirely,
-- which is how the window could shrink itself down to just HEADER_HEIGHT
-- whenever there were few/no rows to show.
local MIN_WINDOW_HEIGHT = HEADER_HEIGHT + ROW_HEIGHT + BOTTOM_MARGIN

-- Item names are truncated for display, same idea as Client.lua's
-- FormatTruncatedItemName/ItemRow.lua's NAME_MIN_CHARS..NAME_MAX_CHARS: the
-- cap grows from NAME_MIN_CHARS to NAME_MAX_CHARS as the window widens from
-- its default width toward the resize ceiling (EnsureWindow's
-- SetResizeBounds/SetMaxResize), so a long name only ever gets more room by
-- the user actively dragging the window wider.
local NAME_MIN_CHARS = 26
local NAME_MAX_CHARS = 60
local NAME_MIN_WIDTH = 250  -- default TradeTimersWidth pref
local NAME_MAX_WIDTH = 1600 -- matches EnsureWindow's resize width ceiling

-- Conservative estimate of the widest the countdown digits ever render.
-- MAX_TRADE_SECONDS caps at 2h, so "1:59:59" is the longest string CandyBar
-- ever shows here -- it only ever shrinks from there, so a fixed estimate
-- made once (not re-measured every tick as the digits change) stays valid
-- for a row's whole lifetime.
local DURATION_COLUMN_WIDTH = 50
local ROW_GAP = 4
-- Icon is a self.height square (BuildItemRow's CandyBar:New(..., ROW_HEIGHT))
-- and LibCandyBar's own label/duration frames inset 2px from its edge.
local ICON_COLUMN_WIDTH = ROW_HEIGHT + 2
-- Existing clearance for the permanently-visible hide button.
local HIDE_BUTTON_MARGIN = 18

local function GetTimerNameCharBudget(barWidth)
  local width = barWidth or NAME_MIN_WIDTH
  local t = (width - NAME_MIN_WIDTH) / (NAME_MAX_WIDTH - NAME_MIN_WIDTH)
  t = math.max(0, math.min(t, 1))
  return math.floor(NAME_MIN_CHARS + t * (NAME_MAX_CHARS - NAME_MIN_CHARS))
end

-- Mirrors Client.lua's FormatTruncatedItemName -- the row's click/tooltip
-- handling reads details.itemLink directly, so this display string is
-- purely cosmetic and safe to shorten. Built from GetItemInfo rather than
-- truncating details.itemLink's raw hyperlink string, since a real
-- hyperlink's |H...|h escape codes would break if cut mid-string.
local function FormatTruncatedItemName(details, maxChars)
  local name, _, quality = GetItemInfo(details.itemLink or details.itemID)
  name = name or (details.itemLink or "")
  if #name > maxChars then
    name = name:sub(1, maxChars) .. "..."
  end
  local color = quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality]
  if color then
    return string.format("|cff%02x%02x%02x%s|r", color.r * 255, color.g * 255, color.b * 255, name)
  end
  return name
end

-- Correlates a bag item's GUID against the local player's own loot-master
-- session -- the only session an item can be "awarded" against from here
-- (see the CTL note: only the master's own outbound state matters). An
-- item created from a bag location carries the same GUID scheme Process()
-- uses to key self.state, so this is a direct match, not a heuristic.
-- O(items in the session) per row layout, which only runs on row
-- build/resize/award, never per tick.
local function FindWinnerName(itemGUID)
  local session = RqLoot.master and RqLoot.master.ownSession
  if not session or not itemGUID then return nil end
  for _, item in pairs(session.items) do
    if item.guid == itemGUID then
      return item:GetWinner()
    end
  end
  return nil
end

function TradeTimers:Create()
  local module = {
    state = {},
    itemRows = {},
    scanGeneration = 0,
    colorTicker = nil,
    ready = true,
    rowsShown = 0,
    maxVisibleRows = math.max(1, math.floor(RqLoot:GetPref("TradeTimersMaxRows", 5))),
    resizing = false,
    userHidden = RqLoot:GetPref("TradeTimersHidden", true) and true or false,
    minimized = RqLoot:GetPref("TradeTimersMinimized", false) and true or false,
  }
  setmetatable(module, TradeTimers)

  -- Private frame so we never overwrite RqLoot AceEvent handlers
  local eventFrame = CreateFrame("Frame")
  eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
  eventFrame:RegisterEvent("BAG_UPDATE")
  if eventFrame.RegisterEvent then
    -- Prefer delayed bag event when available (Gargul does the same)
    pcall(eventFrame.RegisterEvent, eventFrame, "BAG_UPDATE_DELAYED")
  end
  -- Scans skipped in combat (see ScheduleScan) catch up here.
  eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
  eventFrame:SetScript("OnEvent", function(_, event)
    if event == "PLAYER_REGEN_ENABLED" then
      if module.scanAfterCombat then
        module.scanAfterCombat = false
        module:ScheduleScan(1)
      end
    else
      module:ScheduleScan(1)
    end
  end)
  module.eventFrame = eventFrame

  CandyBar.RegisterCallback(module, "LibCandyBar_Stop", function(_, bar)
    if not bar or not bar.Get then return end
    if bar:Get("type") ~= "NOTALOT_TRADE_TIME" or bar:Get("stopping") then return end
    local itemGUID = bar:Get("itemGUID")
    if type(itemGUID) == "string" and itemGUID ~= "" then
      module.state[itemGUID] = nil
      module:Refresh()
    end
  end)

  -- An award in RqLoot Master doesn't touch bags, so it never trips
  -- Process()'s BAG_UPDATE-driven rescan -- without this, an already-visible
  -- row's winner name would only ever catch up the next time something else
  -- happens to shuffle the master's bags. Relayout (not a full Refresh) is
  -- enough: the set of tradeable items hasn't changed, only who a row's
  -- FindWinnerName lookup now resolves to.
  if RqLoot.master and RqLoot.master.ownSession then
    RqLoot.master.ownSession:RegisterCallback(RqLoot.MESSAGE.ON_CHANGE, function()
      module:RelayoutRowNames()
    end)
  end

  -- Do not rely solely on PLAYER_ENTERING_WORLD; it may already have fired
  -- if RqLoot is enabled or reloaded after login.
  module:ScheduleScan(2)
  C_Timer.After(5, function()
    module:Process()
  end)

  return module
end

-- No bag scans in combat: bags change constantly mid-fight (ammo, potions,
-- shards), and each scan can build a hidden tooltip per bound item. Loot
-- trade windows run for hours, so one catch-up scan when combat ends
-- (PLAYER_REGEN_ENABLED, see Create) loses nothing.
function TradeTimers:ScheduleScan(delay)
  if not self.ready then return end
  if InCombatLockdown() then
    self.scanAfterCombat = true
    return
  end
  self.scanGeneration = self.scanGeneration + 1
  local generation = self.scanGeneration
  C_Timer.After(delay or 1, function()
    if generation ~= self.scanGeneration then return end
    self:Process()
  end)
end

-- Gargul TradeTime:process — scan bags for items with trade timers
function TradeTimers:Process()
  if not self.ready then return end
  -- A scan scheduled just before the pull can land after it started.
  if InCombatLockdown() then
    self.scanAfterCombat = true
    return
  end

  local details = {}
  local somethingChanged = false
  local loc = ItemLocation:CreateEmpty()
  local gargul = _G.Gargul
  local gargulTradeTime = gargul and gargul.TradeTime
  local gargulState = gargulTradeTime and gargulTradeTime.getState
    and gargulTradeTime:getState()

  -- Gargul already owns a proven, event-driven state table on this client.
  -- Consume it directly when populated: no duplicate tooltip scan and no
  -- opportunity for RqLoot's parser to disagree with Gargul.
  if type(gargulState) == "table" and next(gargulState) then
    local now = GetServerTime()
    for itemGUID, source in pairs(gargulState) do
      local elapsed = source.measuredAt and math.max(0, now - source.measuredAt) or 0
      local remaining = math.max(0, (source.secondsRemaining or 0) - elapsed)
      if remaining > 0 then
        local bag, slot
        if gargul.getBagAndSlotByGUID then
          bag, slot = gargul:getBagAndSlotByGUID(itemGUID)
        end
        details[itemGUID] = {
          itemIcon = source.itemIcon,
          itemID = source.itemID,
          itemGUID = itemGUID,
          itemLink = source.itemLink,
          bag = bag,
          slot = slot,
          secondsRemaining = remaining,
          measuredAt = now,
        }
      end
    end
  else
    for bag = FIRST_BAG, LAST_BAG do
      local numSlots = GetContainerNumSlots(bag) or 0
      for slot = 1, numSlots do
        loc:SetBagAndSlot(bag, slot)
        -- Only soulbound items can carry a loot trade timer. Unbound ones
        -- (ammo, potions, reagents, BoE gear) read as "no timer" (18000)
        -- anyway, so skip their tooltip scan.
        if C_Item.DoesItemExist(loc) and C_Item.IsBound(loc) then
          local timeRemaining
          if gargul and type(gargul.inventoryItemTradeTimeRemaining) == "function" then
            timeRemaining = gargul:inventoryItemTradeTimeRemaining(bag, slot)
          else
            timeRemaining = RqLoot.Item.GetContainerTradeTimeRemaining(bag, slot)
          end

          if timeRemaining and timeRemaining > 0 and timeRemaining ~= 18000 then
            local itemGUID = C_Item.GetItemGUID(loc)
            if itemGUID then
              details[itemGUID] = {
                itemIcon = C_Item.GetItemIcon(loc),
                itemID = C_Item.GetItemID(loc),
                itemGUID = itemGUID,
                itemLink = C_Item.GetItemLink(loc) or GetContainerItemLink(bag, slot),
                bag = bag,
                slot = slot,
                secondsRemaining = timeRemaining,
                measuredAt = GetServerTime(),
              }
            end
          end
        end
      end
    end
  end

  -- Self-cleaning: a per-drop hide is keyed by itemGUID, which stops
  -- existing once the trade timer expires (bags stop reporting it), so
  -- prune here rather than letting the pref grow unbounded.
  local hiddenGUIDs = RqLoot:GetPref("TradeTimersHiddenGUIDs")
  if type(hiddenGUIDs) == "table" then
    local prunedAny = false
    for itemGUID in pairs(hiddenGUIDs) do
      if not details[itemGUID] then
        hiddenGUIDs[itemGUID] = nil
        prunedAny = true
      end
    end
    if prunedAny then
      RqLoot:SetPref("TradeTimersHiddenGUIDs", hiddenGUIDs)
    end
  end

  for itemGUID in pairs(details) do
    if not self.state[itemGUID] then
      somethingChanged = true
      break
    end
  end

  if not somethingChanged then
    for itemGUID in pairs(self.state) do
      if not details[itemGUID] then
        somethingChanged = true
        break
      end
    end
  end

  if not somethingChanged then
    self.state = details
    if next(details) and (not self.window or not self.window:IsShown()) then
      self:Refresh()
    end
    return
  end

  self.state = details
  self:Refresh()
end

function TradeTimers:EnsureWindow()
  if _G[WINDOW_NAME] then
    return _G[WINDOW_NAME]
  end

  local window = CreateFrame("Frame", WINDOW_NAME, UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  window:SetSize(RqLoot:GetPref("TradeTimersWidth", 250), HEADER_HEIGHT + (self.maxVisibleRows * ROW_HEIGHT) + BOTTOM_MARGIN)
  window:SetFrameStrata("MEDIUM")
  window:SetClampedToScreen(true)
  window:SetMovable(true)
  window:SetResizable(true)
  if window.SetResizeBounds then
    window:SetResizeBounds(206, MIN_WINDOW_HEIGHT, 1600, HEADER_HEIGHT + (40 * ROW_HEIGHT) + BOTTOM_MARGIN)
  else
    window:SetMinResize(206, MIN_WINDOW_HEIGHT)
    if window.SetMaxResize then
      window:SetMaxResize(1600, HEADER_HEIGHT + (40 * ROW_HEIGHT) + BOTTOM_MARGIN)
    end
  end
  window:EnableMouse(true)
  window:RegisterForDrag("LeftButton")
  window:SetScript("OnDragStart", window.StartMoving)
  window:SetScript("OnDragStop", function(frame)
    frame:StopMovingOrSizing()
    -- GetLeft/GetBottom are NOT already scale-invariant -- per LibWindow-1.1
    -- (bundled with RCLootCouncil, the standard fix for this exact bug),
    -- multiply by the frame's own current scale to get a true absolute
    -- pixel value safe to store and later divide back out on restore.
    local scale = frame:GetScale() or 1
    RqLoot:SetPref("TradeTimersX", math.floor(frame:GetLeft() * scale + 0.5))
    RqLoot:SetPref("TradeTimersY", math.floor(frame:GetBottom() * scale + 0.5))
  end)
  window:SetScript("OnSizeChanged", function(frame)
    if not self.resizing then return end

    local requestedRows = math.floor(((frame:GetHeight() - HEADER_HEIGHT - BOTTOM_MARGIN) / ROW_HEIGHT) + 0.5)
    requestedRows = math.max(1, math.min(40, requestedRows))
    if requestedRows ~= self.maxVisibleRows then
      self.maxVisibleRows = requestedRows
      self:LayoutRows(true)
    end
    -- Width (not just row count) can change from this same drag -- keep the
    -- name-truncation budget and timer/name split live as the user resizes,
    -- not just once they let go.
    self:RelayoutRowNames()
  end)

  local bg = window:CreateTexture(nil, "BACKGROUND")
  if bg.SetColorTexture then
    bg:SetColorTexture(0, 0, 0, 0.6)
  else
    bg:SetTexture(0, 0, 0, 0.6)
  end
  bg:SetAllPoints(window)
  window.texture = bg

  -- Top-left close: hide until toggled via /rql timers.
  local closeButton = CreateFrame("Button", WINDOW_NAME .. "CloseButton", window)
  closeButton:SetPoint("TOPLEFT", window, "TOPLEFT", 2, -2)
  closeButton:SetSize(16, 16)
  closeButton:SetFrameLevel(500)
  closeButton:EnableMouse(true)

  local closeText = closeButton:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  closeText:SetAllPoints(closeButton)
  closeText:SetJustifyH("CENTER")
  closeText:SetJustifyV("MIDDLE")
  closeText:SetText("×")
  closeText:SetTextColor(0.9, 0.9, 0.9, 1)
  closeButton.text = closeText

  local closeHighlight = closeButton:CreateTexture(nil, "HIGHLIGHT")
  if closeHighlight.SetColorTexture then
    closeHighlight:SetColorTexture(1, 1, 1, 0.15)
  else
    closeHighlight:SetTexture(1, 1, 1, 0.15)
  end
  closeHighlight:SetAllPoints(closeButton)
  closeButton:SetHighlightTexture(closeHighlight)

  closeButton:SetScript("OnEnter", function(button)
    if button.text then button.text:SetTextColor(1, 0.3, 0.3, 1) end
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    GameTooltip:SetText("Hide loot timers")
    GameTooltip:AddLine("/aql timers to show again", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  closeButton:SetScript("OnLeave", function(button)
    if button.text then button.text:SetTextColor(0.9, 0.9, 0.9, 1) end
    GameTooltip:Hide()
  end)
  closeButton:SetScript("OnClick", function()
    self:Hide()
  end)
  window.CloseButton = closeButton

  -- Gargul-style top-right cogwheel that toggles the master loot window.
  local masterButton = CreateFrame("Button", WINDOW_NAME .. "MasterButton", window)
  masterButton:SetPoint("TOPRIGHT", window, "TOPRIGHT", -2, -2)
  masterButton:SetSize(16, 16)
  masterButton:SetFrameLevel(500)
  masterButton:EnableMouse(true)

  local masterNormal = masterButton:CreateTexture(nil, "BACKGROUND")
  masterNormal:SetTexture("Interface/AddOns/AntiquityLoot/Assets/Buttons/award")
  masterNormal:SetAllPoints(masterButton)
  masterButton:SetNormalTexture(masterNormal)

  local masterPushed = masterButton:CreateTexture(nil, "BACKGROUND")
  masterPushed:SetTexture("Interface/AddOns/AntiquityLoot/Assets/Buttons/award")
  masterPushed:SetAllPoints(masterButton)
  masterPushed:SetVertexColor(0.75, 0.75, 0.75, 1)
  masterButton:SetPushedTexture(masterPushed)

  local masterHighlight = masterButton:CreateTexture(nil, "HIGHLIGHT")
  masterHighlight:SetTexture("Interface/AddOns/AntiquityLoot/Assets/Buttons/award")
  masterHighlight:SetAllPoints(masterButton)
  masterHighlight:SetBlendMode("ADD")
  masterButton:SetHighlightTexture(masterHighlight)
  masterButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_LEFT")
    GameTooltip:SetText("Toggle AntiquityLoot Master")
    GameTooltip:AddLine("/aqlm", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  masterButton:SetScript("OnLeave", function()
    GameTooltip:Hide()
  end)
  masterButton:SetScript("OnClick", function()
    if RqLoot.master then
      RqLoot.master:Toggle()
    end
  end)
  window.MasterButton = masterButton

  local title = window:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  title:SetPoint("TOPLEFT", closeButton, "TOPRIGHT", 4, -2)
  title:SetPoint("TOPRIGHT", masterButton, "TOPLEFT", -4, -2)
  title:SetJustifyH("LEFT")
  title:SetText("Alt-click to add to AntiquityLoot Master")
  title:SetTextColor(1, 1, 1, 1)
  window.title = title

  -- Invisible hit area over the title text: the window itself already owns
  -- drag (OnDragStart/OnDragStop above), so forward those through here
  -- rather than losing header-dragging now that this frame sits on top and
  -- would otherwise swallow the mouse. Double-click toggles minimize.
  local headerHit = CreateFrame("Button", WINDOW_NAME .. "HeaderHit", window)
  headerHit:SetPoint("TOPLEFT", closeButton, "TOPRIGHT", 4, -2)
  headerHit:SetPoint("BOTTOMRIGHT", masterButton, "BOTTOMLEFT", -4, 0)
  headerHit:SetFrameLevel(400)
  headerHit:EnableMouse(true)
  headerHit:RegisterForDrag("LeftButton")
  headerHit:SetScript("OnDragStart", function() window:StartMoving() end)
  headerHit:SetScript("OnDragStop", function() window:StopMovingOrSizing() end)

  local lastHeaderClick = 0
  headerHit:SetScript("OnMouseUp", function(_, mouseButton)
    if mouseButton ~= "LeftButton" then return end
    local now = GetTime()
    if now - lastHeaderClick < 0.4 then
      lastHeaderClick = 0
      self:ToggleMinimized()
    else
      lastHeaderClick = now
    end
  end)
  window.HeaderHit = headerHit

  -- Same bottom-right resize affordance used by Gargul.
  local resize = CreateFrame("Button", WINDOW_NAME .. "Resize", window)
  resize:SetPoint("BOTTOMRIGHT", window, "BOTTOMRIGHT", -3, 2)
  resize:SetSize(10, 10)
  resize:SetFrameLevel(500)

  local normalTexture = resize:CreateTexture()
  normalTexture:SetTexture("Interface/ChatFrame/UI-ChatIM-SizeGrabber-Up")
  normalTexture:SetAllPoints(resize)
  resize:SetNormalTexture(normalTexture)

  local highlightTexture = resize:CreateTexture()
  highlightTexture:SetTexture("Interface/ChatFrame/UI-ChatIM-SizeGrabber-Highlight")
  highlightTexture:SetAllPoints(resize)
  resize:SetHighlightTexture(highlightTexture)

  local pushedTexture = resize:CreateTexture()
  pushedTexture:SetTexture("Interface/ChatFrame/UI-ChatIM-SizeGrabber-Pushed")
  pushedTexture:SetAllPoints(resize)
  resize:SetPushedTexture(pushedTexture)

  resize:SetHitRectInsets(-6, -6, -6, -6)
  resize:SetScript("OnMouseDown", function(_, button)
    if button ~= "LeftButton" then return end
    self.resizing = true
    self.resizeStartWidth = window:GetWidth()
    self.resizeStartHeight = window:GetHeight()
    window:StartSizing("BOTTOMRIGHT")
  end)
  resize:SetScript("OnMouseUp", function()
    window:StopMovingOrSizing()
    self.resizing = false

    -- Safety net, not a root-cause fix: StartSizing/StopMovingOrSizing has
    -- been observed (specifically after a minimize/maximize cycle, on a
    -- non-1 effective-UI-scale setup) to produce a wildly wrong delta --
    -- jumping straight to the resize bounds from a single click, not a
    -- real drag. The exact mechanism isn't confirmed, so rather than guess
    -- further, clamp the actual per-interaction change to something no
    -- genuine single drag would exceed.
    local MAX_DELTA = 500
    local startWidth = self.resizeStartWidth or window:GetWidth()
    local startHeight = self.resizeStartHeight or window:GetHeight()
    local newWidth, newHeight = window:GetWidth(), window:GetHeight()
    if math.abs(newWidth - startWidth) > MAX_DELTA then
      newWidth = startWidth + (newWidth > startWidth and MAX_DELTA or -MAX_DELTA)
      window:SetWidth(newWidth)
    end
    if math.abs(newHeight - startHeight) > MAX_DELTA then
      newHeight = startHeight + (newHeight > startHeight and MAX_DELTA or -MAX_DELTA)
      window:SetHeight(newHeight)
    end

    local requestedRows = math.floor(((window:GetHeight() - HEADER_HEIGHT - BOTTOM_MARGIN) / ROW_HEIGHT) + 0.5)
    self.maxVisibleRows = math.max(1, math.min(40, requestedRows))
    RqLoot:SetPref("TradeTimersMaxRows", self.maxVisibleRows)
    -- GetWidth is a logical (unscaled) size, unaffected by SetScale the way
    -- GetLeft/GetBottom are -- only the position needs the scale multiply.
    local scale = window:GetScale() or 1
    RqLoot:SetPref("TradeTimersWidth", math.floor(window:GetWidth() + 0.5))
    RqLoot:SetPref("TradeTimersX", math.floor(window:GetLeft() * scale + 0.5))
    RqLoot:SetPref("TradeTimersY", math.floor(window:GetBottom() * scale + 0.5))
    -- LayoutRows, not RefreshNow -- RefreshNow's "nothing tracked -> Close()"
    -- guard would hide the window entirely just because you resized it while
    -- it happened to be empty. LayoutRows only re-applies the new
    -- maxVisibleRows to the existing rows (a no-op when there are none) and
    -- doesn't carry that side effect.
    self:LayoutRows()
    self:RelayoutRowNames()
  end)
  window.Resize = resize
  if self.minimized then
    resize:Hide()
  end

  -- Ctrl+scroll rescales the whole window (bars, icons, text) via SetScale --
  -- a frame with mouse wheel enabled swallows ALL wheel events over it, not
  -- just ctrl-held ones (camera zoom stops working while hovering), but this
  -- window is small enough that the trade-off is worth the feature.
  -- Ctrl+0 resets back to 1.0, same convention as a browser's zoom reset.
  local function ApplyScale(newScale)
    local oldScale = window:GetScale() or 1
    newScale = math.max(0.6, math.min(1.6, newScale))
    if newScale == oldScale then return end

    -- GetLeft/GetBottom are NOT already scale-invariant -- per LibWindow-1.1
    -- (bundled with RCLootCouncil, the standard fix for this exact bug),
    -- multiply by the OLD scale to get a true absolute pixel value, then
    -- divide by the NEW scale to convert back into SetPoint's offset units.
    -- Skipping the multiply (as this used to) is only correct when oldScale
    -- happens to be 1 -- otherwise position drifts further every tick, and
    -- (per live testing) that drift was also throwing off the resize grip's
    -- own cursor-to-frame math, making a plain click jump the window bigger.
    local left, bottom = window:GetLeft(), window:GetBottom()
    if left then left = left * oldScale end
    if bottom then bottom = bottom * oldScale end

    window:SetScale(newScale)
    RqLoot:SetPref("TradeTimersScale", newScale)
    if left and bottom then
      window:ClearAllPoints()
      window:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", left / newScale, bottom / newScale)
    end
  end

  window:EnableMouseWheel(true)
  window:SetScript("OnMouseWheel", function(_, delta)
    if not IsControlKeyDown() then return end
    ApplyScale(window:GetScale() + delta * 0.05)
  end)

  -- Keyboard capture toggled on Enter/Leave rather than left on for the
  -- window's whole visible lifetime -- see the matching comment in
  -- GUI:AttachScaleHandler for why (EnableKeyboard(true) held open-endedly
  -- made this an always-on keyboard-focus frame, eating ordinary gameplay
  -- keystrokes any time the trade-timer window was simply on screen).
  RqLoot.GUI:SetPropagateKeyboardInputSafe(window, true)
  local previousOnKeyDown = window:GetScript("OnKeyDown")
  window:SetScript("OnKeyDown", function(_, key)
    if key == "0" and IsControlKeyDown() and window:IsMouseOver() then
      ApplyScale(1)
      return
    end
    if previousOnKeyDown then previousOnKeyDown(window, key) end
  end)

  local previousOnEnter = window:GetScript("OnEnter")
  window:SetScript("OnEnter", function(f, ...)
    if not RqLoot.GUI:IsKeyboardPropagationPending(f) then f:EnableKeyboard(true) end
    if previousOnEnter then previousOnEnter(f, ...) end
  end)

  local previousOnLeave = window:GetScript("OnLeave")
  window:SetScript("OnLeave", function(f, ...)
    f:EnableKeyboard(false)
    if previousOnLeave then previousOnLeave(f, ...) end
  end)

  -- Scale must be restored BEFORE position, for the same reason -- restoring
  -- x/y first and changing scale afterward would shift the window away from
  -- its saved spot by the scale factor on every reload.
  local savedScale = RqLoot:GetPref("TradeTimersScale")
  if savedScale then
    window:SetScale(math.max(0.6, math.min(1.6, savedScale)))
  end
  local currentScale = window:GetScale() or 1

  -- x/y were saved as true absolute screen pixels (see OnDragStop/the
  -- resize grip's OnMouseUp above), so divide by the current scale before
  -- handing them to SetPoint.
  local x = RqLoot:GetPref("TradeTimersX")
  local y = RqLoot:GetPref("TradeTimersY")
  if x and y then
    window:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", x / currentScale, y / currentScale)
  else
    window:SetPoint("CENTER", UIParent, "CENTER", 300, 100)
  end

  window:Hide()
  self.window = window
  return window
end

function TradeTimers:SetWindowHeight()
  local window = self:EnsureWindow()
  if self.minimized then
    window:SetHeight(HEADER_HEIGHT)
    return
  end
  window:SetHeight(math.max(MIN_WINDOW_HEIGHT, HEADER_HEIGHT + (self.rowsShown * ROW_HEIGHT) + BOTTOM_MARGIN))
end

function TradeTimers:LayoutRows(keepCurrentHeight)
  local window = self:EnsureWindow()
  local rowsShown = 0

  -- rowsShown reflects "how many rows would be laid out if expanded" --
  -- used for the empty-state Close() check and the expanded height calc --
  -- so it must stay meaningful even while minimized; actual on-screen
  -- visibility is gated separately below.
  for _, row in pairs(self.itemRows) do
    row:ClearAllPoints()
    local shouldLayout = row.order ~= nil and row.order <= self.maxVisibleRows
    if shouldLayout then
      row:SetPoint("TOP", window, "TOP", 0, (row.order - 1) * -ROW_HEIGHT - HEADER_HEIGHT)
      row:SetPoint("LEFT", window, "LEFT", 0, 0)
      row:SetPoint("RIGHT", window, "RIGHT", 0, 0)
      rowsShown = rowsShown + 1
    end
    row:SetShown(shouldLayout and not self.minimized)
  end

  self.rowsShown = rowsShown
  if not keepCurrentHeight and rowsShown > 0 then
    self:SetWindowHeight()
  end
end

-- Minimize: collapse to the HEADER_HEIGHT strip, hiding rows and the resize
-- grip. Distinct from userHidden (the X button / /rql timers) -- this keeps
-- the window visible and tracking, just visually tiny.
function TradeTimers:SetMinimized(minimized)
  minimized = minimized and true or false
  if minimized == self.minimized then return end
  self.minimized = minimized
  RqLoot:SetPref("TradeTimersMinimized", minimized)

  local window = self:EnsureWindow()
  if window.Resize then
    window.Resize:SetShown(not minimized)
  end
  self:LayoutRows(true)
  self:SetWindowHeight()
  self:UpdateHeaderTitle()
end

function TradeTimers:ToggleMinimized()
  self:SetMinimized(not self.minimized)
end

function TradeTimers:UpdateHeaderTitle()
  local window = self.window
  if not window or not window.title then return end
  if self.minimized then
    window.title:SetText(string.format("Loot timers (%d)", self.rowsShown or 0))
  else
    window.title:SetText("Alt-click to add to AntiquityLoot Master")
  end
end

function TradeTimers:Open()
  local window = self:EnsureWindow()
  self.userHidden = false
  RqLoot:SetPref("TradeTimersHidden", false)
  self:SetWindowHeight()
  window:Show()
  if self.rowsShown and self.rowsShown > 0 then
    self:StartColorTicker()
  end
  return window
end

-- User dismiss (X / command): keep tracking items, just hide the frame.
function TradeTimers:Hide()
  self.userHidden = true
  RqLoot:SetPref("TradeTimersHidden", true)
  self:StopColorTicker()
  if _G[WINDOW_NAME] then
    _G[WINDOW_NAME]:Hide()
  end
end

function TradeTimers:IsShown()
  local window = _G[WINDOW_NAME]
  return window and window:IsShown() and true or false
end

function TradeTimers:Toggle()
  -- /rql timers always restores to fully-shown -- a minimized window is
  -- still "shown" (IsShown() is true), so without this check the branch
  -- below would hide it instead of expanding it back out.
  if self.minimized then
    self:SetMinimized(false)
    RqLoot:Info("Loot timers shown.")
    return
  end

  if self:IsShown() then
    self:Hide()
    RqLoot:Info("Loot timers hidden. /aql timers to show again.")
    return
  end

  self.userHidden = false
  RqLoot:SetPref("TradeTimersHidden", false)
  if self.state and next(self.state) then
    self:RefreshNow()
    RqLoot:Info("Loot timers shown.")
  else
    local window = self:EnsureWindow()
    self:SetWindowHeight()
    window:Show()
    RqLoot:Info("Loot timers shown (no tradable loot timers right now).")
  end
end

function TradeTimers:Close()
  for key, row in pairs(self.itemRows) do
    self:ReleaseItemRow(row)
    self.itemRows[key] = nil
  end
  self:StopColorTicker()
  if _G[WINDOW_NAME] then
    _G[WINDOW_NAME]:Hide()
  end
end

function TradeTimers:StartColorTicker()
  if self.colorTicker then return end
  -- 1s is enough for threshold colors; CandyBar already animates remaining time.
  self.colorTicker = C_Timer.NewTicker(1, function()
    for _, row in pairs(self.itemRows) do
      local bar = row.CountDownBar
      if bar and bar.running and bar.remaining then
        self:UpdateBarColor(row)
      end
    end
  end)
end

function TradeTimers:StopColorTicker()
  if self.colorTicker then
    self.colorTicker:Cancel()
    self.colorTicker = nil
  end
end

-- Per-item hide: click a row's hide button to drop that one occurrence
-- (keyed by itemGUID, self-pruning -- see Process()); shift-click to hide
-- every future drop of that itemID permanently (e.g. recipes/tomes a player
-- never wants to see). Both are plain account-wide prefs.
function TradeTimers:IsHidden(details)
  if not details then return false end

  local hiddenGUIDs = RqLoot:GetPref("TradeTimersHiddenGUIDs")
  if type(hiddenGUIDs) == "table" and details.itemGUID and hiddenGUIDs[details.itemGUID] then
    return true
  end

  local hiddenItemIDs = RqLoot:GetPref("TradeTimersHiddenItemIDs")
  if type(hiddenItemIDs) == "table" and details.itemID and hiddenItemIDs[details.itemID] then
    return true
  end

  return false
end

function TradeTimers:HideDrop(itemGUID)
  if not itemGUID then return end
  local hidden = RqLoot:GetPref("TradeTimersHiddenGUIDs")
  if type(hidden) ~= "table" then hidden = {} end
  hidden[itemGUID] = true
  RqLoot:SetPref("TradeTimersHiddenGUIDs", hidden)
  self:Refresh()
end

function TradeTimers:HideItemID(itemID)
  if not itemID then return end
  local hidden = RqLoot:GetPref("TradeTimersHiddenItemIDs")
  if type(hidden) ~= "table" then hidden = {} end
  hidden[itemID] = true
  RqLoot:SetPref("TradeTimersHiddenItemIDs", hidden)
  self:Refresh()
end

-- Escape hatch (/rql timers reset, Options button) -- without this, a
-- mis-click permanently loses an item from the window with no way back.
function TradeTimers:ResetHidden()
  RqLoot:SetPref("TradeTimersHiddenGUIDs", {})
  RqLoot:SetPref("TradeTimersHiddenItemIDs", {})
  RqLoot:Info("Loot timer hidden-item list cleared.")
  self:Refresh()
end

function TradeTimers:Refresh()
  -- Coalesce like Gargul Overview:refresh
  if self.refreshPending then return end
  self.refreshPending = true
  C_Timer.After(0, function()
    self.refreshPending = false
    self:RefreshNow()
  end)
end

function TradeTimers:RefreshNow()
  local state = self.state or {}

  if not next(state) then
    return self:Close()
  end

  local window = self:EnsureWindow()

  for itemGUID, row in pairs(self.itemRows) do
    if not state[itemGUID] or self:IsHidden(state[itemGUID]) then
      self:ReleaseItemRow(row)
      self.itemRows[itemGUID] = nil
    end
  end

  for itemGUID, details in pairs(state) do
    if not self.itemRows[itemGUID] and not self:IsHidden(details) then
      self.itemRows[itemGUID] = self:BuildItemRow(details, window)
    end
  end

  local values = {}
  for _, details in pairs(state) do
    if not self:IsHidden(details) then
      table.insert(values, details)
    end
  end

  table.sort(values, function(a, b)
    local sa = tonumber(a.secondsRemaining) or math.huge
    local sb = tonumber(b.secondsRemaining) or math.huge
    if sa ~= sb then return sa < sb end
    return tostring(a.itemGUID) < tostring(b.itemGUID)
  end)

  local order = 1
  for _, details in ipairs(values) do
    local row = self.itemRows[details.itemGUID]
    if row then
      row.order = order
      order = order + 1
      row:Hide()
    end
  end

  self:LayoutRows()
  self:UpdateHeaderTitle()
  if self.rowsShown <= 0 then
    return self:Close()
  end

  -- Respect explicit hide from the X button / /rql timers.
  if self.userHidden then
    if window:IsShown() then
      window:Hide()
    end
    self:StopColorTicker()
    return
  end

  self:Open()
  self:StartColorTicker()
end

function TradeTimers:BuildItemRow(details, window)
  local itemRow = CreateFrame("Frame", nil, window)
  itemRow:SetHeight(ROW_HEIGHT)
  itemRow:SetPoint("LEFT", window, "LEFT", 0, 0)
  itemRow:SetPoint("RIGHT", window, "RIGHT", 0, 0)

  local countDownBar = CandyBar:New(BAR_TEXTURE, 240, ROW_HEIGHT)
  countDownBar:Set("type", "NOTALOT_TRADE_TIME")
  countDownBar:Set("itemGUID", details.itemGUID)
  countDownBar:SetParent(itemRow)
  countDownBar:SetDuration(details.secondsRemaining)
  countDownBar:SetColor(0, 1, 0, 0.3)
  countDownBar:SetIcon(details.itemIcon)
  countDownBar:SetAllPoints(itemRow)
  countDownBar:SetTimeVisibility(true)

  -- LibCandyBar recycles bar objects (see barCache in LibCandyBar-3.0.lua),
  -- so CandyBar:New() can hand back the same underlying frame across
  -- multiple drops -- guard creation the same way the library guards its
  -- own candyBarLabel/candyBarDuration, or a recycled bar would grow a new
  -- overlapping FontString every time a row gets rebuilt.
  if not countDownBar.candyBarWinner then
    local winnerText = countDownBar.candyBarBar:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmallOutline")
    winnerText:SetJustifyH("LEFT")
    winnerText:SetJustifyV("MIDDLE")
    countDownBar.candyBarWinner = winnerText
  end
  countDownBar.candyBarWinner:SetTextColor(1, 0.82, 0, 1)

  countDownBar:SetScript("OnMouseUp", function(_, mouseButtonPressed)
    if mouseButtonPressed == "LeftButton" and IsAltKeyDown() then
      self:AddItemToMaster(details)
      return
    end
    HandleModifiedItemClick(details.itemLink, mouseButtonPressed)
  end)

  -- Permanently-visible hide button, anchored to the row's right edge (not
  -- mouseover-only -- easy to miss/misclick a fade-in button this small).
  -- Plain click hides just this drop (self-pruning, see Process());
  -- shift-click hides every future drop of this itemID permanently.
  local hideButton = CreateFrame("Button", nil, itemRow)
  hideButton:SetPoint("RIGHT", itemRow, "RIGHT", -2, 0)
  hideButton:SetSize(14, 14)
  hideButton:SetFrameLevel((itemRow:GetFrameLevel() or 1) + 10)
  hideButton:EnableMouse(true)
  hideButton:RegisterForClicks("AnyUp")

  local hideText = hideButton:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  hideText:SetAllPoints(hideButton)
  hideText:SetJustifyH("CENTER")
  hideText:SetJustifyV("MIDDLE")
  hideText:SetText("×")
  hideText:SetTextColor(0.9, 0.9, 0.9, 1)
  hideButton.text = hideText

  local hideHighlight = hideButton:CreateTexture(nil, "HIGHLIGHT")
  if hideHighlight.SetColorTexture then
    hideHighlight:SetColorTexture(1, 1, 1, 0.2)
  else
    hideHighlight:SetTexture(1, 1, 1, 0.2)
  end
  hideHighlight:SetAllPoints(hideButton)
  hideButton:SetHighlightTexture(hideHighlight)

  hideButton:SetScript("OnEnter", function(button)
    if button.text then button.text:SetTextColor(1, 0.3, 0.3, 1) end
    GameTooltip:SetOwner(button, "ANCHOR_LEFT")
    GameTooltip:SetText("Hide this drop")
    GameTooltip:AddLine("Shift-click to always hide this item", 1, 1, 1, true)
    GameTooltip:AddLine("/aql timers reset to restore all hidden items", 0.7, 0.7, 0.7, true)
    GameTooltip:Show()
  end)
  hideButton:SetScript("OnLeave", function(button)
    if button.text then button.text:SetTextColor(0.9, 0.9, 0.9, 1) end
    GameTooltip:Hide()
  end)
  hideButton:SetScript("OnClick", function(_, mouseButtonPressed)
    if mouseButtonPressed ~= "LeftButton" then return end
    if IsShiftKeyDown() then
      self:HideItemID(details.itemID)
    else
      self:HideDrop(details.itemGUID)
    end
  end)
  itemRow.HideButton = hideButton

  countDownBar:SetScript("OnLeave", function()
    GameTooltip:Hide()
  end)

  countDownBar:SetScript("OnEnter", function()
    GameTooltip:SetOwner(itemRow, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink(details.itemLink)
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Alt-click to add to AntiquityLoot Master", 0.6, 0.8, 1)
    GameTooltip:Show()
  end)

  countDownBar:Start(MAX_TRADE_SECONDS)
  itemRow.CountDownBar = countDownBar
  itemRow.Details = details
  self:LayoutTimerAndName(itemRow)
  self:UpdateBarColor(itemRow)

  return itemRow
end

-- LibCandyBar anchors the name label flush-left and the countdown digits
-- flush-right against the bar's own edges by default -- neither knows about
-- the other, so a long item name can run straight underneath wherever the
-- digits land. Name stays flush-left and digits stay centered for every
-- row, always -- GetTimerNameCharBudget's char-count guess is only an
-- upper bound (a rough estimate, not a true fit for this specific string's
-- rendered width), so shrink it further, one character at a time, measuring
-- the label's actual GetStringWidth() after each truncation, until the name
-- provably clears the centered digit column instead of running under it.
function TradeTimers:LayoutTimerAndName(row)
  local bar = row and row.CountDownBar
  local details = row and row.Details
  if not bar or not details then return end

  local barWidth = row:GetWidth() or NAME_MIN_WIDTH
  local maxChars = GetTimerNameCharBudget(barWidth)

  local innerLeft = ICON_COLUMN_WIDTH
  local innerRight = barWidth - HIDE_BUTTON_MARGIN
  local innerWidth = math.max(0, innerRight - innerLeft)
  local centerX = innerLeft + innerWidth / 2
  local nameLimitX = centerX - DURATION_COLUMN_WIDTH / 2 - ROW_GAP
  local winnerStartX = centerX + DURATION_COLUMN_WIDTH / 2 + ROW_GAP

  bar.candyBarLabel:ClearAllPoints()
  bar.candyBarDuration:ClearAllPoints()
  if bar.candyBarWinner then bar.candyBarWinner:ClearAllPoints() end

  bar:SetLabel(" " .. FormatTruncatedItemName(details, maxChars))
  while maxChars > 1 and innerLeft + (bar.candyBarLabel:GetStringWidth() or 0) > nameLimitX do
    maxChars = maxChars - 1
    bar:SetLabel(" " .. FormatTruncatedItemName(details, maxChars))
  end

  bar.candyBarLabel:SetPoint("TOPLEFT", row, "TOPLEFT", innerLeft, 0)
  bar.candyBarLabel:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", -HIDE_BUTTON_MARGIN, 0)
  bar.candyBarLabel:SetJustifyH("LEFT")

  bar.candyBarDuration:SetPoint("TOPLEFT", row, "TOPLEFT", innerLeft, 0)
  bar.candyBarDuration:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", -HIDE_BUTTON_MARGIN, 0)
  bar.candyBarDuration:SetJustifyH("CENTER")

  -- Winner name, right of the centered timer -- only ever populated once
  -- RqLoot Master has an actual winner on file for this GUID (see
  -- FindWinnerName); most rows are pre-award and just leave this blank.
  if bar.candyBarWinner then
    local winner = winnerStartX < innerRight and FindWinnerName(details.itemGUID) or nil
    if winner then
      bar.candyBarWinner:SetPoint("TOPLEFT", row, "TOPLEFT", winnerStartX, 0)
      bar.candyBarWinner:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", -HIDE_BUTTON_MARGIN, 0)
      bar.candyBarWinner:SetText(RqLoot.Identity:GetShortName(winner) or winner)
      bar.candyBarWinner:Show()
    else
      bar.candyBarWinner:Hide()
    end
  end
end

function TradeTimers:RelayoutRowNames()
  for _, row in pairs(self.itemRows) do
    self:LayoutTimerAndName(row)
  end
end

function TradeTimers:UpdateBarColor(row)
  local countDownBar = row.CountDownBar
  if not countDownBar or not countDownBar.remaining then return end

  local percentageLeft = (countDownBar.remaining / MAX_TRADE_SECONDS) * 100
  local colorKey
  if percentageLeft >= 60 then
    colorKey = "green"
  elseif percentageLeft >= 30 then
    colorKey = "yellow"
  else
    colorKey = "red"
  end

  if row.colorKey == colorKey then return end
  row.colorKey = colorKey

  if colorKey == "green" then
    countDownBar:SetColor(0, 1, 0, 0.3)
  elseif colorKey == "yellow" then
    countDownBar:SetColor(1, 1, 0, 0.3)
  else
    countDownBar:SetColor(1, 0, 0, 0.3)
  end
end

function TradeTimers:ReleaseItemRow(itemRow)
  if type(itemRow) ~= "table" then return end

  local countDownBar = itemRow.CountDownBar
  if type(countDownBar) == "table" and countDownBar.Get
      and countDownBar:Get("type") == "NOTALOT_TRADE_TIME"
      and not countDownBar:Get("stopping") then
    countDownBar:SetParent(UIParent)
    countDownBar:Set("stopping", true)
    if countDownBar.running then
      countDownBar:Stop()
    end
  end

  itemRow:Hide()
  itemRow:SetParent(nil)
end

function TradeTimers:FindBagSlotByGUID(guid)
  local details = self.state[guid]
  if details and type(details.bag) == "number" and type(details.slot) == "number" then
    local loc = ItemLocation:CreateFromBagAndSlot(details.bag, details.slot)
    if C_Item.DoesItemExist(loc) and C_Item.GetItemGUID(loc) == guid then
      return details.bag, details.slot
    end
  end

  local loc = ItemLocation:CreateEmpty()
  for bag = FIRST_BAG, LAST_BAG do
    for slot = 1, GetContainerNumSlots(bag) or 0 do
      loc:SetBagAndSlot(bag, slot)
      if C_Item.DoesItemExist(loc) and C_Item.GetItemGUID(loc) == guid then
        return bag, slot
      end
    end
  end
end

function TradeTimers:AddItemToMaster(details)
  if not details then return end

  local master = RqLoot.master
  if not master then return end

  local bag, slot = self:FindBagSlotByGUID(details.itemGUID or details.guid)
  if not bag then
    RqLoot:Info("That item is no longer in your bags.")
    self:ScheduleScan(0.1)
    return
  end

  local item = RqLoot.Item:CreateFromContainer(bag, slot)
  if not item then return end

  -- Add in the background; do not yank ML off a remote session view.
  if master.ownSession:AddItem(item) then
    RqLoot:Info("Added", item.link, "to the loot session")
    if master.window and master.window:IsShown() then
      master:UpdateSessionDropdown()
      master:UpdateStatusText()
      if not master:IsViewingRemote() then
        master:ReloadTable()
      end
    else
      master:Show()
    end
  end
end
