--[[-----------------------------------------------------------------------------
Adapted from AceGUI-3.0 widget template
-------------------------------------------------------------------------------]]
local Type, Version = "RqLootItemRow", 11
local AceGUI = LibStub and LibStub("AceGUI-3.0", true)
local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")

-- Lua APIs
local math, pairs = math, pairs

-- WoW APIs
local CreateFrame, GameTooltip, UIParent = CreateFrame, GameTooltip, UIParent
local UIDropDownMenu_EnableDropDown, UIDropDownMenu_DisableDropDown = UIDropDownMenu_EnableDropDown, UIDropDownMenu_DisableDropDown
local UIDropDownMenu_SetText = UIDropDownMenu_SetText

local NOTE_ICON_UP = "Interface\\Buttons\\UI-GuildButton-PublicNote-Up"
local NOTE_ICON_DISABLED = "Interface\\Buttons\\UI-GuildButton-PublicNote-Disabled"
local NOTE_MAX = (RqLoot.Protocol and RqLoot.Protocol.NOTE_MAX_LENGTH) or 64

-- Fixed number of tier-button slots. Client.lua owns what each slot actually
-- means (icon/label/semantic bid) via row.tierButtons[i]:SetIconTexture/
-- SetLabelText -- this widget only knows "5 numbered buttons exist" (BiS,
-- Upgrade, PvP, Offspec A, Offspec B).
local TIER_BUTTON_COUNT = 3
-- 42 (icon) + 2 (icon-label gap) + ~12 (label) + 4 (top margin) leaves a real
-- 8px of clearance before the row's bottom edge (ROW_HEIGHT, OnAcquire) --
-- the previous 36/58 combination left ~0px slack, which spilled the label
-- text past the row's black background in practice.
local TIER_BUTTON_SIZE = 42
local TIER_BUTTON_GAP = 24
local ROW_HEIGHT = 68

-- Everything in the row is fixed-size now -- only POSITION tracks the
-- window's width (via anchors), never size. Dynamic per-window scaling was
-- tried for both the actions cluster and the icon/name and rejected both
-- times (blur, overflow, and -- for the icon/name -- just not looking good
-- in general); a flat, modest size bump reads better than anything dynamic.
local ACTIONS_RIGHT_MARGIN = 4
local DELETE_BUTTON_WIDTH = 28
-- Matches TIER_BUTTON_SIZE (was 28) so Pass/Note's labels land on the same
-- row as the tier buttons' labels -- both anchor their label the same
-- distance below their own icon's bottom edge, so mismatched icon heights
-- meant mismatched label rows even with all icons sharing one center.
local PASS_BUTTON_WIDTH = TIER_BUTTON_SIZE
local PASS_NOTE_GAP = 10
local NOTE_BUTTON_WIDTH = TIER_BUTTON_SIZE
local NOTE_TIER_GAP = 22
local NO_ACTIONS_GAP = 4

-- Icon/name/assigned bumped ~25%, matching the tier buttons' 28->36 bump.
local FONT_SCALE = 1.25
local ICON_MARGIN = 8
local ICON_SIZE = 40 -- was 32
-- Item names are truncated for display (Client.lua's FormatTruncatedItemName)
-- -- the cap grows from NAME_MIN_CHARS to NAME_MAX_CHARS as the window widens
-- beyond its minimum, and linkText's width grows to match (LayoutRightControls),
-- so the actions cluster (docked to linkText's right edge) tracks it live.
-- All rows in the same window share the same width/cap at any given moment,
-- so buttons still line up across rows -- they just move together as the
-- window resizes, rather than being fixed forever.
local NAME_MIN_CHARS = 20
local NAME_MAX_CHARS = 45
-- 150 = 128 (measured real-text width of a 20-char+"..." string at this
-- font) + a small buffer. 270 is EXTRAPOLATED (not separately measured) by
-- linearly scaling that same measurement up to 45+"..." chars -- sanity
-- check this live if the name column looks off at a wide window size.
local NAME_MIN_WIDTH = 150
local NAME_MAX_WIDTH = 270
local COLUMN_GAP = 8

-- Unscaled footprint (frame's right edge to the leftmost tier button's left
-- edge) at the cluster's base (1x) size, given current visibility state.
local function ComputeActionsFootprint(self)
  local footprint = ACTIONS_RIGHT_MARGIN
  if self.deleteButton:IsShown() then
    footprint = footprint + DELETE_BUTTON_WIDTH
  end
  if self.clientActionsVisible then
    footprint = footprint + PASS_BUTTON_WIDTH + PASS_NOTE_GAP + NOTE_BUTTON_WIDTH + NOTE_TIER_GAP
  else
    footprint = footprint + NO_ACTIONS_GAP
  end
  local tierCount = #self.tierButtons
  footprint = footprint + tierCount * TIER_BUTTON_SIZE + math.max(0, tierCount - 1) * TIER_BUTTON_GAP
  return footprint
end

--[[-----------------------------------------------------------------------------
Methods
-------------------------------------------------------------------------------]]
local methods = {

  -- Lifecycle

  ["OnAcquire"] = function(self)
    self:SetFullWidth(true)
    self:SetHeight(ROW_HEIGHT)

    self.image:SetTexture(nil)
    self.image:SetDesaturated(false)
    self.linkText:SetText(nil)
    self:SetBidTextVisible(false)
    -- Default to the new tier-button UI; Master's assignment rows explicitly
    -- switch to the legacy dropdown instead (see SetDropdownVisible).
    self:SetTierButtonsVisible(true)
    self:SetTierButtonsEnabled(true)
    for i = 1, #self.tierButtons do
      self.tierButtons[i]:SetBorderColor("white")
    end
    self:SetDropdownVisible(false)
    self:SetDropDownEnabled(true)
    self:SetDropdownText(nil, nil)
    self:SetDeleteButtonVisible(false)
    self:SetClientActionsVisible(false)
    self:SetNote(nil)
    self.noteEditbox:Hide()
    self.noteEditbox:SetText("")
    self.onPassClick = nil
    self.onNoteChanged = nil
    self.onTierClick = nil
    self.onNameBudgetChanged = nil
  end,

  ["OnRelease"] = function(self)
    self.dropdownConfig = nil
    self.onPassClick = nil
    self.onNoteChanged = nil
    self.onTierClick = nil
    self.onNameBudgetChanged = nil
    self:UnregisterAllCallbacks()
  end,

  ["OnWidthSet"] = function(self, width)
    local content = self.content
    local contentwidth = math.max(0, width)
    content:SetWidth(contentwidth)
    content.width = contentwidth
    -- Live window resizing changes available width, so re-run the name
    -- column / actions cluster layout, not just on visibility toggles.
    self:LayoutRightControls()
  end,

  ["OnHeightSet"] = function(self, height)
    local content = self.content
    local contentheight = max(0, height)
    content:SetHeight(contentheight)
    content.height = contentheight
  end,

  -- Utility

  ["GetCurrentItem"] = function(self)
    return self:GetUserDataTable().data
  end,

  -- Actions

  ["ShowTooltip"] = function(self)
    local item = self:GetCurrentItem()
    if not item or not item.link then return end

    -- ANCHOR_CURSOR previously here breaks Blizzard's item-compare shopping
    -- tooltips -- they anchor relative to GameTooltip's OWN frame position,
    -- which a cursor-tracking tooltip never holds still long enough for.
    -- ANCHOR_RIGHT gives GameTooltip a fixed position so ShoppingTooltip1/2
    -- can dock beside it normally.
    GameTooltip:SetOwner(self.image, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink(item.link)
    -- Belt-and-suspenders: the compare tooltip is normally driven
    -- automatically by GameTooltip's own OnTooltipSetItem hook, but that
    -- hook doesn't reliably fire for every SetHyperlink call in this
    -- client -- call it directly instead. Whether this actually shows a
    -- comparison (and whether Shift is needed to see it) is entirely up to
    -- the player's own "compare items" tooltip setting, same as everywhere
    -- else in the default UI -- nothing here forces or requires Shift.
    GameTooltip_ShowCompareItem(GameTooltip)
    GameTooltip:Show()
  end,

  ["HideTooltip"] = function(self)
    GameTooltip:Hide()
  end,

  ["SetTextSize"] = function(self, size)
    size = math.max(9, math.min(18, math.floor((tonumber(size) or 12) + 0.5)))
    local smallSize = math.max(8, size - 2)
    if self.linkText and self.linkText.GetFont then
      local p, _, fl = self.linkText:GetFont()
      if p then self.linkText:SetFont(p, size, fl) end
    end
    if self.bidText and self.bidText.GetFont then
      local p, _, fl = self.bidText:GetFont()
      if p then self.bidText:SetFont(p, smallSize, fl) end
    end
    if self.ilvlText and self.ilvlText.GetFont then
      local p, _, fl = self.ilvlText:GetFont()
      if p then self.ilvlText:SetFont(p, math.max(8, smallSize - 1), fl) end
    end
    if self.passLabel and self.passLabel.GetFont then
      local p, _, fl = self.passLabel:GetFont()
      if p then self.passLabel:SetFont(p, smallSize, fl) end
    end
    for i = 1, #(self.tierButtons or {}) do
      local lbl = self.tierButtons[i] and self.tierButtons[i].label
      if lbl and lbl.GetFont then
        local p, _, fl = lbl:GetFont()
        if p then lbl:SetFont(p, smallSize, fl) end
      end
    end
  end,

  ["SetTierButtonsEnabled"] = function(self, enabled)
    for i = 1, #self.tierButtons do
      local btn = self.tierButtons[i]
      btn:EnableMouse(enabled)
      btn:SetAlpha(enabled and 1 or 0.4)
    end
  end,

  -- Tier buttons (new bidding UI) and the legacy dropdown (still used by
  -- Master's assignment rows, see Master.lua) are mutually exclusive on a
  -- given row -- exactly one of these should be true at a time.
  ["SetTierButtonsVisible"] = function(self, visible)
    for i = 1, #self.tierButtons do
      self.tierButtons[i]:SetShown(visible)
    end
    self:LayoutRightControls()
  end,

  ["SetDropdownVisible"] = function(self, visible)
    self.dropdown:SetShown(visible)
    self.dropdownLabel:SetShown(visible)
    self:LayoutRightControls()
  end,

  ["SetDropDownEnabled"] = function(self, enabled)
    if enabled then
      UIDropDownMenu_EnableDropDown(self.dropdown)
    else
      UIDropDownMenu_DisableDropDown(self.dropdown)
    end
  end,

  ["SetDropdownText"] = function(self, text, label)
    UIDropDownMenu_SetText(self.dropdown, text)
    self.dropdownLabel:SetText(label)
  end,

  -- bidText overlays the icon rather than occupying its own column (see
  -- Constructor) -- fade the icon when assigned so the overlaid name reads
  -- clearly against arbitrary item art, independent of SetPassed's
  -- desaturation (both can apply at once, e.g. an item you passed on that
  -- someone else won).
  ["SetBidTextVisible"] = function(self, visible)
    if visible then
      self.bidText:Show()
      self.image:SetAlpha(0.35)
    else
      self.bidText:Hide()
      self.image:SetAlpha(1)
    end
  end,

  ["SetPassed"] = function(self, passed)
    self.image:SetDesaturated(passed and true or false)
    if self.passButton then
      self.passButton:SetAlpha(passed and 0.55 or 1)
    end
  end,

  -- Swaps ilvlText for the Disenchant spell icon in the same spot when the
  -- item has been assigned for Disenchanting.
  ["SetDisenchanted"] = function(self, disenchanted)
    self.ilvlText:SetShown(not disenchanted)
    self.deIcon:SetShown(disenchanted)
  end,

  -- Current character budget for the truncated name display, linearly
  -- interpolated from linkText's current (width-driven) size between
  -- NAME_MIN_WIDTH/CHARS and NAME_MAX_WIDTH/CHARS. Client.lua uses this to
  -- decide how much of the item name to actually show.
  ["GetNameCharBudget"] = function(self)
    local width = self.linkText:GetWidth() or NAME_MIN_WIDTH
    local t = (width - NAME_MIN_WIDTH) / (NAME_MAX_WIDTH - NAME_MIN_WIDTH)
    t = math.max(0, math.min(t, 1))
    return math.floor(NAME_MIN_CHARS + t * (NAME_MAX_CHARS - NAME_MIN_CHARS))
  end,

  ["SetNote"] = function(self, note)
    note = RqLoot.Protocol:SanitizeNote(note)
    self.note = note
    if self.noteEditbox and not self.noteEditbox:IsShown() then
      self.noteEditbox:SetText(note or "")
    end
    if note then
      self.noteButton:SetNormalTexture(NOTE_ICON_UP)
    else
      self.noteButton:SetNormalTexture(NOTE_ICON_DISABLED)
    end
  end,

  ["GetNote"] = function(self)
    if self.noteEditbox and self.noteEditbox:IsShown() then
      return RqLoot.Protocol:SanitizeNote(self.noteEditbox:GetText())
    end
    return self.note
  end,

  ["CommitNoteEditbox"] = function(self)
    local note = RqLoot.Protocol:SanitizeNote(self.noteEditbox:GetText())
    self.noteEditbox:Hide()
    self:SetNote(note)
    if self.onNoteChanged then
      self.onNoteChanged(note)
    end
  end,

  -- Positions delete/pass/note/tier buttons (all children of actionsCluster,
  -- see Constructor). Everything is fixed-size; only position tracks the
  -- window's right edge via the anchor chain below. The legacy dropdown
  -- (Master's assignment rows, currently dead code -- see
  -- Master:ConfigureItemRow) stays a direct child of self.frame.
  ["LayoutRightControls"] = function(self)
    -- actionsCluster only has TOPRIGHT+BOTTOMRIGHT anchors (see Constructor)
    -- -- without an explicit size, its own named points (RIGHT etc.) never
    -- resolve, which breaks any child's shorthand SetPoint(point, offsetX,
    -- offsetY) call (those anchor to "same point on own parent"). Footprint
    -- depends only on visibility flags, not resolved positions, so it's safe
    -- to compute and apply before positioning anything below.
    local footprint = ComputeActionsFootprint(self)
    self.actionsCluster:SetSize(footprint, self.frame:GetHeight() or ROW_HEIGHT)

    -- Name column grows with the window (between NAME_MIN_WIDTH/MAX_WIDTH) --
    -- actionsCluster is already anchored to linkText's right edge (see
    -- Constructor), so it tracks this automatically. Grows only with width
    -- BEYOND minContainerWidth (the actual window floor, set by Client.lua --
    -- driven by the top row, not this row) -- using "frame width minus fixed
    -- elements" directly would double-count whatever slack already exists
    -- between the window's real floor and this row's own bare minimum,
    -- inflating the name column even at the window's smallest size.
    local nonNameWidth = ICON_MARGIN + ICON_SIZE + COLUMN_GAP + COLUMN_GAP
    local minContainerWidth = self.minContainerWidth or (nonNameWidth + footprint + NAME_MIN_WIDTH)
    local excess = math.max(0, (self.frame:GetWidth() or 0) - minContainerWidth)
    local nameWidth = math.min(NAME_MIN_WIDTH + excess, NAME_MAX_WIDTH)
    self.linkText:SetWidth(nameWidth)
    if self.onNameBudgetChanged then
      self.onNameBudgetChanged(self:GetNameCharBudget())
    end

    -- Row-centered chain (RIGHT/LEFT points throughout) -- every icon here
    -- (delete/pass/note and the tier buttons) sits on the row's true
    -- vertical center (offset 0), same as the item icon itself, regardless
    -- of whether it carries a label underneath.
    local right = -4
    if self.deleteButton:IsShown() then
      self.deleteButton:ClearAllPoints()
      self.deleteButton:SetPoint("RIGHT", right, 0)
      right = right - 28
    end

    local anchor, anchorPoint, offsetX, offsetY
    if self.clientActionsVisible then
      self.passButton:ClearAllPoints()
      self.passButton:SetPoint("RIGHT", right, 0)
      right = right - PASS_BUTTON_WIDTH - 2

      self.noteButton:Hide()
      self.noteEditbox:Hide()
      anchor, anchorPoint, offsetX, offsetY = self.passButton, "LEFT", -10, 0
    else
      anchor, anchorPoint, offsetX, offsetY = self.actionsCluster, "RIGHT", right - 4, 0
    end

    if self.dropdown:IsShown() then
      self.dropdown:ClearAllPoints()
      self.dropdown:SetPoint("RIGHT", anchor, anchorPoint, offsetX, offsetY)
      return
    end

    -- Tier buttons pack right-to-left within actionsCluster's own (fixed,
    -- unscaled) coordinate space -- position tracks the window's right edge
    -- automatically via the anchor chain, but size never changes. Icons are
    -- row-centered on their own icon height (offset 0), same as delete/pass/
    -- note and the item icon itself -- not shifted up to visually balance
    -- the icon+label block as a whole, which read as misaligned against the
    -- item icon's own true center.
    offsetY = 0
    for i = #self.tierButtons, 1, -1 do
      local btn = self.tierButtons[i]
      btn:ClearAllPoints()
      btn:SetPoint("RIGHT", anchor, anchorPoint, offsetX, offsetY)
      anchor, anchorPoint, offsetX, offsetY = btn, "LEFT", -6, 0
    end
  end,

  ["SetClientActionsVisible"] = function(self, visible)
    self.clientActionsVisible = visible and true or false
    self.noteButton:Hide()
    self.passButton:SetShown(self.clientActionsVisible)
    if not self.clientActionsVisible then
      self.noteEditbox:Hide()
    end
    self:LayoutRightControls()
  end,

  ["SetDeleteButtonVisible"] = function(self, visible)
    if visible then
      self.deleteButton:Show()
    else
      self.deleteButton:Hide()
    end
    self:LayoutRightControls()
  end,

  ["OnTooltipClicked"] = function(self, button)
    -- An unmodified click would open the default item tooltip frame
    -- This seems unnecessary, so is disabled for now
    if not IsModifiedClick() then return end

    local item = self:GetCurrentItem()
    if not item or not item.link then return end

    -- Handles pasting link to chat frame, dressup, etc.
    SetItemRef(item.link, item.link, button)
  end,

  ["OnDeletePressed"] = function(self)
    self:FireMessage(RqLoot.MESSAGE.DELETE_ITEM)
  end,

  ["OnPassPressed"] = function(self)
    if self.onPassClick then
      self.onPassClick()
    end
  end,

  ["OnNotePressed"] = function(self)
    if self.noteEditbox:IsShown() then
      self:CommitNoteEditbox()
    else
      self.noteEditbox:SetText(self.note or "")
      self.noteEditbox:Show()
      self.noteEditbox:SetFocus()
    end
  end,
}

local backdrop = {
  bgFile = "Interface\\ChatFrame\\ChatFrameBackground",
  tile = true, tileSize = 16,
}

--[[-----------------------------------------------------------------------------
Constructor
-------------------------------------------------------------------------------]]
local function Constructor()
  local frame = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
  frame:SetBackdrop(backdrop)
  frame:SetBackdropColor(0, 0, 0, 0.9)

  -- lTR layout

  local image = frame:CreateTexture(nil, "OVERLAY")
  image:SetPoint("LEFT", 8, 0)
  image:SetSize(ICON_SIZE, ICON_SIZE)

  local ilvlText = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  do
    local path, size, flags = ilvlText:GetFont()
    if path then ilvlText:SetFont(path, size * FONT_SCALE, flags) end
  end
  ilvlText:SetTextColor(1, 1, 1)
  ilvlText:SetPoint("BOTTOMLEFT", image, 1, 1)
  ilvlText:SetPoint("BOTTOMRIGHT", image, -1, 1)
  ilvlText:SetJustifyH("CENTER")

  -- Replaces ilvlText (same spot, same small footprint) when the item has
  -- been assigned for Disenchanting -- see SetDisenchanted. Spell 13262 is
  -- Disenchant itself, so its icon is unambiguous regardless of locale.
  local deIcon = frame:CreateTexture(nil, "OVERLAY")
  deIcon:SetSize(14, 14)
  -- Nudged up from ilvlText's exact center (which sits right at the icon's
  -- bottom edge) so the icon reads as vertically centered in the gap between
  -- bidText's area above and the icon's bottom edge, not glued to the bottom.
  deIcon:SetPoint("CENTER", ilvlText, "CENTER", 0, 4)
  local deIconTexture = C_Spell.GetSpellTexture(13262)
  if deIconTexture then
    deIcon:SetTexture(deIconTexture)
  end
  deIcon:Hide()

  -- Width is set dynamically by LayoutRightControls (grows with the window,
  -- between NAME_MIN_WIDTH and NAME_MAX_WIDTH) -- initial SetWidth here is
  -- just a safe starting value before the first LayoutRightControls call.
  local linkText = frame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  do
    local path, size, flags = linkText:GetFont()
    if path then linkText:SetFont(path, size * FONT_SCALE, flags) end
  end
  linkText:SetPoint("TOPLEFT", image, "TOPRIGHT", 8, 0)
  linkText:SetPoint("BOTTOMLEFT", image, "BOTTOMRIGHT", 8, 0)
  linkText:SetWidth(NAME_MIN_WIDTH)
  linkText:SetJustifyH("LEFT")

  local tooltipRegion = CreateFrame("Button", nil, frame)
  tooltipRegion:SetPoint("TOPLEFT", image)
  tooltipRegion:SetPoint("BOTTOMRIGHT", linkText)

  -- actionsCluster hosts delete/pass/note/tier buttons and docks immediately
  -- after linkText (not the window's right edge) -- buttons sit right next
  -- to the name regardless of window width, so any extra width the window
  -- has beyond the row's natural content size shows up as trailing margin
  -- after the buttons, not as a gap in the middle of the row. A SINGLE
  -- "LEFT" anchor (not a TOPLEFT+BOTTOMLEFT pair) is deliberate -- linkText
  -- is only 40px tall (locked to image's height, vertically centered in the
  -- row), so anchoring both top and bottom to it would clamp actionsCluster
  -- to that same 40px instead of the full row height, no matter what
  -- LayoutRightControls' explicit SetSize says (two vertical anchor points
  -- already fully determine height, silently overriding SetSize -- this was
  -- the actual cause of the tier-button labels clipping past the row). A
  -- single point only pins X + Y-center, leaving SetSize's height in effect.
  local actionsCluster = CreateFrame("Frame", nil, frame)
  actionsCluster:SetPoint("LEFT", linkText, "RIGHT", COLUMN_GAP, 0)

  -- RTL layout: pass | note | tier buttons | (optional delete)

  local deleteButton = CreateFrame("Button", nil, actionsCluster, "UIPanelCloseButtonNoScripts")
  deleteButton:SetPoint("RIGHT", -4, 0)
  deleteButton:SetSize(28, 28)
  deleteButton:Hide()

  local passButton = CreateFrame("Button", nil, actionsCluster)
  passButton:SetSize(PASS_BUTTON_WIDTH, PASS_BUTTON_WIDTH)
  passButton:SetNormalTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Up")
  passButton:SetHighlightTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Highlight")
  passButton:SetPushedTexture("Interface\\Buttons\\UI-GroupLoot-Pass-Down")
  passButton:Hide()

  -- Labeled the same way as the tier buttons (GUI.lua's CreateIconBordered
  -- withLabel option) so all the row's action icons read consistently.
  local passLabel = passButton:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  passLabel:SetPoint("TOP", passButton, "BOTTOM", 0, -2)
  passLabel:SetWidth(PASS_BUTTON_WIDTH + 14)
  passLabel:SetJustifyH("CENTER")
  passLabel:SetText("Pass")

  -- Sized to match passButton and the tier buttons (was 24x24, then 28x28)
  -- so every icon's bottom edge -- and therefore every label, all anchored
  -- icon-bottom minus 2px -- lines up on the same row.
  local noteButton = CreateFrame("Button", nil, actionsCluster)
  noteButton:SetSize(NOTE_BUTTON_WIDTH, NOTE_BUTTON_WIDTH)
  -- Square highlight (matches the tier buttons' GUI.lua highlight) instead
  -- of the round minimap-zoom-button one, which reads as a mismatched blue
  -- circle next to the tier buttons' square frames.
  noteButton:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square")
  do
    local noteHighlight = noteButton:GetHighlightTexture()
    if noteHighlight then noteHighlight:SetBlendMode("ADD") end
  end
  noteButton:SetNormalTexture(NOTE_ICON_DISABLED)
  noteButton:Hide()

  local noteLabel = noteButton:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  noteLabel:SetPoint("TOP", noteButton, "BOTTOM", 0, -2)
  noteLabel:SetWidth(NOTE_BUTTON_WIDTH + 20)
  noteLabel:SetJustifyH("CENTER")
  noteLabel:SetText("Note")

  local noteEditbox = CreateFrame("EditBox", nil, actionsCluster, "BackdropTemplate")
  -- Anchored via "RIGHT" (see LayoutRightControls), so widening it extends
  -- leftward over the tier-button area without needing an anchor change.
  noteEditbox:SetSize(240, 24)
  noteEditbox:SetAutoFocus(false)
  noteEditbox:SetMaxLetters(NOTE_MAX)
  noteEditbox:SetFontObject(ChatFontNormal)
  noteEditbox:SetTextInsets(5, 5, 0, 0)
  -- Solid WHITE8X8 fill/edge (not the stock tooltip textures) -- the tooltip
  -- background has partial alpha baked into the image itself (looks washed-
  -- out/see-through even at BackdropColor alpha 0.95), and the tooltip
  -- border's rounded corners are baked in too. This is flat opaque and
  -- square, matching GUI.lua's ApplyRclcBackdrop reasoning for the same fix.
  noteEditbox:SetBackdrop({
    bgFile = "Interface\\Buttons\\WHITE8X8",
    edgeFile = "Interface\\Buttons\\WHITE8X8",
    edgeSize = 2,
    insets = { left = 2, right = 2, top = 2, bottom = 2 },
  })
  noteEditbox:SetBackdropColor(0.05, 0.08, 0.12, 1)
  noteEditbox:SetBackdropBorderColor(0.62, 0.86, 0.87, 1)
  -- Opens overlapping the tier-button area (see LayoutRightControls) rather
  -- than pushing them aside -- with no explicit frame level, same-level
  -- siblings draw in creation order, and the tier buttons are created AFTER
  -- this, so they rendered on top of the editbox's own opaque background
  -- instead of being hidden behind it. Force it above them explicitly.
  noteEditbox:SetFrameLevel(actionsCluster:GetFrameLevel() + 10)
  noteEditbox:Hide()

  -- Tier buttons (BiS/Upgrade/PvP/Offspec, per Client.lua's TIER_BUTTONS) are
  -- the new bidding UI -- plain buttons have no "currently open" state for a
  -- row rebuild to silently destroy, unlike UIDropDownMenu. The dropdown is
  -- kept alongside as a legacy control still used by Master's assignment
  -- rows (Master.lua) -- the two are mutually exclusive per-row, see
  -- SetTierButtonsVisible/SetDropdownVisible.
  local tierButtons = {}
  for i = 1, TIER_BUTTON_COUNT do
    local btn = RqLoot.GUI:CreateIconBordered(
      actionsCluster, "RqLootItemRowTier"..i.."_"..AceGUI:GetNextWidgetNum(Type),
      nil, TIER_BUTTON_SIZE, true
    )
    tierButtons[i] = btn
  end

  local dropdown = CreateFrame("Frame", "RqLootItemRowDropdown"..AceGUI:GetNextWidgetNum(Type), frame, "UIDropDownMenuTemplate")
  UIDropDownMenu_SetWidth(dropdown, 160)
  dropdown:Hide()

  local dropdownLabel = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  dropdownLabel:SetPoint("BOTTOMLEFT", dropdown, "TOPLEFT", 16, 0)
  dropdownLabel:SetPoint("BOTTOMRIGHT", dropdown, "TOPRIGHT", - 16, 0)
  dropdownLabel:SetJustifyH("LEFT")
  dropdownLabel:SetHeight(14)
  dropdownLabel:Hide()

  -- Overlaid on the icon (not a separate column) -- shows who's currently
  -- assigned/winning this item, with the icon faded to indicate it's spoken
  -- for (see SetBidTextVisible). Small font + outline for legibility against
  -- arbitrary item art; occupies the icon's upper portion so it doesn't
  -- collide with ilvlText along the bottom edge.
  local bidText = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  do
    local path, size, flags = bidText:GetFont()
    if path then bidText:SetFont(path, size, "OUTLINE") end
  end
  bidText:SetPoint("TOPLEFT", image, "TOPLEFT", 1, -1)
  bidText:SetPoint("TOPRIGHT", image, "TOPRIGHT", -1, -1)
  -- Bottom anchored to ilvlText's own top edge (not a fixed height) so the
  -- available box is the icon's full height minus the reserved ilvl band --
  -- centering within that box lands on the icon's true visual center instead
  -- of a fixed fraction from the top.
  bidText:SetPoint("BOTTOM", ilvlText, "TOP", 0, 0)
  bidText:SetJustifyH("CENTER")
  bidText:SetJustifyV("MIDDLE")
  bidText:SetWordWrap(true)

  -- Container Support
  local content = CreateFrame("Frame", nil, frame)
  content:SetPoint("TOPLEFT")
  content:SetPoint("BOTTOMRIGHT")

  local widget = {
    frame = frame,
    content = content,
    image = image,
    ilvlText = ilvlText,
    deIcon = deIcon,
    linkText = linkText,
    bidText = bidText,
    tierButtons = tierButtons,
    actionsCluster = actionsCluster,
    dropdown = dropdown,
    dropdownLabel = dropdownLabel,
    deleteButton = deleteButton,
    noteButton = noteButton,
    noteEditbox = noteEditbox,
    passButton = passButton,
    passLabel = passLabel,
    clientActionsVisible = false,
    type = Type,
  }

  -- Methods and events
  for method, func in pairs(methods) do
    widget[method] = func
  end

  for i = 1, TIER_BUTTON_COUNT do
    tierButtons[i]:SetScript("OnClick", function()
      if widget.onTierClick then widget.onTierClick(i) end
    end)
  end

  -- Alternative to UIDropDownMenu_Initialize to not invoke the function immediately
  dropdown.initialize = function(dropdownFrame, level, menuList)
    if widget.dropdownConfig then
      widget.dropdownConfig(dropdownFrame, level, menuList)
    end
  end

  tooltipRegion:HookScript("OnEnter", function() widget:ShowTooltip() end)
  tooltipRegion:HookScript("OnLeave", function() widget:HideTooltip() end)
  tooltipRegion:HookScript("OnClick", function(_, button) widget:OnTooltipClicked(button) end)
  deleteButton:HookScript("OnClick", function() widget:OnDeletePressed() end)
  passButton:SetScript("OnClick", function() widget:OnPassPressed() end)
  passButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    GameTooltip:SetText(PASS or "Pass", 1, 1, 1)
    GameTooltip:Show()
  end)
  passButton:SetScript("OnLeave", function() GameTooltip:Hide() end)

  noteButton:SetScript("OnClick", function() widget:OnNotePressed() end)
  noteButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    if widget.note then
      GameTooltip:SetText("Your note:", 1, 0.82, 0)
      GameTooltip:AddLine(widget.note, 1, 1, 1, true)
      GameTooltip:AddLine(" ")
      GameTooltip:AddLine("Click to change your note.", 0.6, 0.8, 1, true)
    else
      GameTooltip:SetText("Add Note", 1, 0.82, 0)
      GameTooltip:AddLine("Click to add note to send to the council.", 1, 1, 1, true)
    end
    GameTooltip:Show()
  end)
  noteButton:SetScript("OnLeave", function() GameTooltip:Hide() end)

  noteEditbox:SetScript("OnEnterPressed", function()
    widget:CommitNoteEditbox()
  end)
  noteEditbox:SetScript("OnEscapePressed", function(editbox)
    editbox:SetText(widget.note or "")
    editbox:Hide()
  end)
  noteEditbox:SetScript("OnTextChanged", function(editbox)
    local note = RqLoot.Protocol:SanitizeNote(editbox:GetText())
    widget.note = note
    if note then
      noteButton:SetNormalTexture(NOTE_ICON_UP)
    else
      noteButton:SetNormalTexture(NOTE_ICON_DISABLED)
    end
  end)
  noteEditbox:SetScript("OnEditFocusLost", function(editbox)
    if editbox:IsShown() then
      widget:CommitNoteEditbox()
    end
  end)

  RqLoot:AddMessageSystem(widget)
  widget:LayoutRightControls()

  return AceGUI:RegisterAsContainer(widget)
end

AceGUI:RegisterWidgetType(Type, Constructor, Version)
