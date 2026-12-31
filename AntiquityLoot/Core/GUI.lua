local AceGUI = LibStub("AceGUI-3.0")
local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")
local LCG = LibStub("LibCustomGlow-1.0")

local GUI = {}
GUI.__index = GUI
AQLoot.GUI = GUI

local Table = {}
Table.__index = Table
GUI.Table = Table

-- Lua APIs
local _G, getmetatable, setmetatable = _G, getmetatable, setmetatable
local math, pairs, string, table = math, pairs, string, table

-- WoW APIs
local ACCEPT, DECLINE = ACCEPT, DECLINE
local C_Timer, GameFontHighlight, GameFontNormalSmall =
  C_Timer, GameFontHighlight, GameFontNormalSmall
local GameTooltip, StaticPopupDialogs, StaticPopup_Show, StaticPopup_Hide =
  GameTooltip, StaticPopupDialogs, StaticPopup_Show, StaticPopup_Hide
local RAID_CLASS_COLORS, UIParent = RAID_CLASS_COLORS, UIParent
local CLASS_ICON_TCOORDS, unpack = CLASS_ICON_TCOORDS, unpack
local GetTime, IsControlKeyDown = GetTime, IsControlKeyDown
local InCombatLockdown = InCombatLockdown

-- Similar to default Fill, but with space at the top
AceGUI:RegisterLayout("AQLootWindow",
function(content, children)
  local width = content.width or content:GetWidth() or 0
  local offset = content.yOffset or 0

  if children[1] then
    local child = children[1]
    child:SetWidth(content:GetWidth() or 0)
    child:SetHeight(content:GetHeight() or 0)
    child.frame:ClearAllPoints()
    child.frame:SetPoint("TOPLEFT", content, 0, offset)
    child.frame:SetPoint("BOTTOMRIGHT", content)
    child.frame:Show()
  end

  if content.obj.LayoutFinished then
    content.obj:LayoutFinished(nil, nil)
  end
end
)

-- RCLC-inspired chrome (IconBordered + BFA skin from RCLootCouncil)

local BORDER_COLORS = {
  green = { 0, 1, 0, 1 },
  orange = { 1, 0.5, 0, 1 },
  yellow = { 1, 1, 0, 1 },
  grey = { 0.75, 0.75, 0.75, 1 },
  gray = { 0.75, 0.75, 0.75, 1 },
  red = { 1, 0, 0, 1 },
  purple = { 0.65, 0.4, 1, 1 },
  white = { 1, 1, 1, 1 },
}

function GUI:ApplyRclcBackdrop(frame, _)
  if not frame or not frame.SetBackdrop then return end
  if AQLoot.Theme and AQLoot.Theme.ApplyBackdrop then
    AQLoot.Theme:ApplyBackdrop(frame, AQLoot.Theme.COLORS.bgShell, AQLoot.Theme.COLORS.borderStrong, 1)
    return
  end
  frame:SetBackdrop({
    bgFile = "Interface\\Buttons\\WHITE8X8",
    edgeFile = "Interface\\Buttons\\WHITE8X8",
    tile = false,
    edgeSize = 1,
    insets = { left = 1, right = 1, top = 1, bottom = 1 },
  })
  frame:SetBackdropColor(0.043, 0.051, 0.071, 0.96)
  frame:SetBackdropBorderColor(0.62, 0.86, 0.87, 0.85)
end

-- Standalone version of the tier-button glow (see button:SetActionButtonGlow
-- below) usable on any frame, not just CreateIconBordered's icon buttons --
-- e.g. RQLA's "Enable Autobid" toggle reuses this exact call so it glows the
-- same way a selected RQL bid button does.
function GUI:ApplyActionButtonGlow(button, enabled, r, g, b)
  if enabled then
    local color = r and { r, g or 0, b or 0, 1 } or nil
    local w, h = button:GetSize()
    LCG.ProcGlow_Start(button, {
      color = color,
      startAnim = false,
      frameLevel = 0,
      -- Library pads the glow frame to 1.4x the icon by default; 1.05x sat
      -- inside the icon border and 1.2x still ate into the frame, so push
      -- out further to ~1.3x.
      xOffset = w * -0.05,
      yOffset = h * -0.05,
    })
    -- Setting alpha via options.color would force SetDesaturated(1), which
    -- washes out the native gold hue -- so scale the whole glow frame's
    -- alpha directly instead.
    if button._ProcGlow then
      button._ProcGlow:SetAlpha(0.75)
    end
  else
    LCG.ProcGlow_Stop(button)
  end
end

function GUI:CreateIconBordered(parent, name, texture, size, withLabel)
  size = size or 40
  local button = CreateFrame("Button", name, parent, "BackdropTemplate")
  button:SetSize(size, size)
  button:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square")
  local highlight = button:GetHighlightTexture()
  if highlight then highlight:SetBlendMode("ADD") end
  button:SetNormalTexture(texture or "Interface\\InventoryItems\\WoWUnknownItem01")
  local normal = button:GetNormalTexture()
  if normal then
    normal:SetDrawLayer("BACKGROUND")
    normal:SetVertexColor(1, 1, 1)
  end
  button:SetBackdrop({
    bgFile = "",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
    edgeSize = 18,
  })
  button:EnableMouse(true)
  button:RegisterForClicks("AnyUp")

  function button:SetBorderColor(color)
    local rgba = BORDER_COLORS[color] or BORDER_COLORS.white
    self:SetBackdropBorderColor(rgba[1], rgba[2], rgba[3], rgba[4])
    local tex = self:GetNormalTexture()
    if not tex then return end
    if color == "green" or color == "orange" then
      tex:SetVertexColor(0.8, 0.8, 0.8)
    elseif color == "yellow" then
      tex:SetVertexColor(1, 1, 1)
    elseif color == "white" then
      tex:SetVertexColor(0.5, 0.5, 0.5)
    else
      tex:SetVertexColor(1, 1, 1)
    end
  end

  function button:SetIconTexture(tex)
    self:SetNormalTexture(tex or "Interface\\InventoryItems\\WoWUnknownItem01")
    local normalTex = self:GetNormalTexture()
    if normalTex then normalTex:SetDrawLayer("BACKGROUND") end
  end

  -- LibCustomGlow-1.0's ProcGlow_Start/Stop -- the same library WeakAuras
  -- calls for its "Proc" glow type. startAnim=false skips the flipbook
  -- burst-in and goes straight to the steady looping glow, since our tier
  -- buttons toggle glow on/off frequently as selections change. Shared with
  -- any other button via GUI:ApplyActionButtonGlow (see below) -- this
  -- method is just that same call scoped to `self`.
  function button:SetActionButtonGlow(enabled, r, g, b)
    GUI:ApplyActionButtonGlow(self, enabled, r, g, b)
  end

  button:SetBorderColor("white")

  -- Optional underhang label (tier-button rows). Existing callers that don't
  -- pass withLabel are unaffected -- no FontString gets created for them.
  if withLabel then
    local label = button:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    label:SetPoint("TOP", button, "BOTTOM", 0, -2)
    label:SetWidth(size + 32)
    label:SetJustifyH("CENTER")
    label:SetWordWrap(false)
    button.label = label

    function button:SetLabelText(text)
      self.label:SetText(text or "")
    end

    -- Mirrors ItemRow's SetBidTextVisible (icon faded + name overlaid) for
    -- the "who won this" case -- same pattern here for "you passed on this",
    -- overlaid on each tier button rather than the item icon.
    local passOverlay = button:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    passOverlay:SetPoint("CENTER", button, "CENTER")
    passOverlay:SetWidth(size)
    passOverlay:SetJustifyH("CENTER")
    passOverlay:SetText("Pass")
    passOverlay:SetTextColor(1, 0.2, 0.2)
    passOverlay:Hide()
    button.passOverlay = passOverlay

    function button:SetPassOverlayVisible(visible)
      self.passOverlay:SetShown(visible)
      local normalTex = self:GetNormalTexture()
      if normalTex then
        normalTex:SetAlpha(visible and 0.35 or 1)
      end
    end

    -- Same overlay pattern as passOverlay, for "this item has been awarded"
    -- (any tier button, regardless of which one was actually picked) --
    -- takes priority over the Pass overlay in ConfigureItemRow since once an
    -- item is won, whatever was previously bid is no longer the relevant fact.
    local wonOverlay = button:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    wonOverlay:SetPoint("CENTER", button, "CENTER")
    wonOverlay:SetWidth(size)
    wonOverlay:SetJustifyH("CENTER")
    wonOverlay:SetText("Won!")
    wonOverlay:SetTextColor(0.2, 1, 0.2)
    wonOverlay:Hide()
    button.wonOverlay = wonOverlay

    function button:SetWonOverlayVisible(visible)
      self.wonOverlay:SetShown(visible)
      local normalTex = self:GetNormalTexture()
      if normalTex then
        normalTex:SetAlpha(visible and 0.35 or 1)
      end
    end

    -- Same overlay pattern again, for "item assigned for Disenchanting" --
    -- unlike wonOverlay (which only shows on the recipient's own client),
    -- this shows for every viewer, since it's item state rather than a
    -- personal outcome. Takes priority over wonOverlay in ConfigureItemRow
    -- (mutually exclusive: an item is either a standard award or a
    -- Disenchant assignment, never both).
    local disenchantOverlay = button:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    disenchantOverlay:SetPoint("CENTER", button, "CENTER")
    disenchantOverlay:SetWidth(size)
    disenchantOverlay:SetJustifyH("CENTER")
    disenchantOverlay:SetText("DE")
    disenchantOverlay:SetTextColor(1, 0.5, 0)
    disenchantOverlay:Hide()
    button.disenchantOverlay = disenchantOverlay

    function button:SetDisenchantOverlayVisible(visible)
      self.disenchantOverlay:SetShown(visible)
      local normalTex = self:GetNormalTexture()
      if normalTex then
        normalTex:SetAlpha(visible and 0.35 or 1)
      end
    end
  end

  return button
end

-- Plain UIPanelButtonTemplate button, created the same way AceGUI-3.0's own
-- Button widget creates its frame internally (AceGUIWidget-Button.lua) --
-- so it's discoverable/skinnable by any UI-skinning suite that hooks the
-- shared AceGUI-3.0 library's widget factory (e.g. ElvUI's AceGUI skin
-- module), the same passive, push-model way AceGUI's own Close button
-- already gets skinned. No per-suite registration in AQLoot's own code --
-- the suite reaches into the shared library once, not into each addon that
-- uses it.
--
-- Returns a genuine Frame (widget.frame), not an AceGUI widget wrapper --
-- every existing raw-frame call (SetPoint, SetSize, SetScript, Disable/
-- Enable, SetShown, Show/Hide, SetText) keeps working exactly as before.
-- The AceGUI widget wrapper itself is intentionally discarded after
-- extracting .frame -- this button is positioned/driven directly as a
-- frame, not through AceGUI's own layout/callback system.
function GUI:CreateSkinnableButton(parent, text)
  local widget = AceGUI:Create("Button")
  local button = widget.frame
  button:SetParent(parent)
  if text then button:SetText(text) end
  -- The Button widget's own constructor (AceGUIWidget-Button.lua) hides the
  -- frame right after creating it, and normally only :AddChild() (a
  -- container's layout pass) shows it again. Since this button is used
  -- directly as a frame rather than added to an AceGUI container, nothing
  -- else will ever call Show() -- do it here.
  if AQLoot.Theme and not button._aqlFlatSkinned then
    button._aqlFlatSkinned = true
    local regions = { button:GetRegions() }
    for _, r in ipairs(regions) do
      if r and r.GetObjectType and r:GetObjectType() == "Texture" then
        r:SetAlpha(0)
      end
    end
    if button.Left then button.Left:SetAlpha(0) end
    if button.Middle then button.Middle:SetAlpha(0) end
    if button.Right then button.Right:SetAlpha(0) end
    local bg = button:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.11, 0.14, 0.19, 0.96)
    local function makeEdge()
      local t = button:CreateTexture(nil, "BORDER")
      t:SetColorTexture(0.20, 0.25, 0.32, 0.90)
      return t
    end
    local eTop, eBot, eLeft, eRight = makeEdge(), makeEdge(), makeEdge(), makeEdge()
    eTop:SetHeight(1); eTop:SetPoint("TOPLEFT"); eTop:SetPoint("TOPRIGHT")
    eBot:SetHeight(1); eBot:SetPoint("BOTTOMLEFT"); eBot:SetPoint("BOTTOMRIGHT")
    eLeft:SetWidth(1); eLeft:SetPoint("TOPLEFT"); eLeft:SetPoint("BOTTOMLEFT")
    eRight:SetWidth(1); eRight:SetPoint("TOPRIGHT"); eRight:SetPoint("BOTTOMRIGHT")
    button._aqlEdges = { eTop, eBot, eLeft, eRight }
    button._aqlBg = bg
    local fs = button.GetFontString and button:GetFontString()
    if fs and fs.SetFont then
      pcall(fs.SetFont, fs, AQLoot.Theme:GetFontPath(), 11, "")
      fs:SetTextColor(0.93, 0.95, 0.97, 1)
    end
    if button.HookScript then
      button:HookScript("OnEnter", function(b)
        if b._aqlBg then b._aqlBg:SetColorTexture(0.16, 0.21, 0.28, 0.98) end
        if b._aqlEdges then for _, e in ipairs(b._aqlEdges) do e:SetColorTexture(0.62, 0.86, 0.87, 0.85) end end
      end)
      button:HookScript("OnLeave", function(b)
        if b._aqlBg then b._aqlBg:SetColorTexture(0.11, 0.14, 0.19, 0.96) end
        if b._aqlEdges then for _, e in ipairs(b._aqlEdges) do e:SetColorTexture(0.20, 0.25, 0.32, 0.90) end end
      end)
    end
  end
  button:Show()
  return button
end

-- Same passive-skinning approach as CreateSkinnableButton, for an EditBox
-- (AQLoot's search field, etc.) instead of a Button. AceGUI-3.0's own
-- EditBox widget (AceGUIWidget-EditBox.lua) builds its actual text-input
-- frame via CreateFrame(..., "InputBoxTemplate") and registers it with
-- AceGUI's shared widget system -- extracting just that piece (not the
-- outer label-container .frame) gets a stock-styled, AceGUI-recognizable
-- EditBox that a suite's shared-library skin hook can reach, instead of
-- guessing at a suite's colors by hand.
function GUI:CreateSkinnableEditBox(parent)
  local widget = AceGUI:Create("EditBox")
  local editbox = widget.editbox
  editbox:SetParent(parent)
  editbox:Show()
  return editbox
end

function GUI:CreateTitlePill(parent, title, width)
  local tf = CreateFrame("Frame", nil, parent, "BackdropTemplate")
  tf:SetHeight(22)
  tf:SetPoint("CENTER", parent, "TOP", 0, -1)
  tf:SetFrameLevel((parent:GetFrameLevel() or 1) + 2)
  self:ApplyRclcBackdrop(tf, false)
  local text = tf:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  text:SetPoint("CENTER")
  text:SetTextColor(1, 1, 1, 1)
  text:SetText(title or "")
  tf.text = text
  -- Explicit width still respected (Trade window passes a fixed 220) --
  -- callers that don't pass one (CreateWindow, below) get a width that
  -- actually fits the title text instead of a guessed constant. +80 (40px
  -- each side) rather than a tight +30 -- breathing room around the text.
  tf:SetWidth(width or ((text:GetStringWidth() or 0) + 80))
  return tf
end

-- Window

-- SetPropagateKeyboardInput is combat-restricted: calling it in combat
-- lockdown raises ADDON_ACTION_BLOCKED (blamed on whichever addon tainted the
-- path -- e.g. BigWigs via its shared LibCandyBar copy). AQLoot windows are
-- built lazily (first session, first award, first trade timer), which can land
-- mid-fight, so apply it now when allowed, otherwise once combat ends.
local pendingPropagation = {}
local propagationFrame

function GUI:SetPropagateKeyboardInputSafe(frame, propagate)
  if not InCombatLockdown() then
    pendingPropagation[frame] = nil
    frame:SetPropagateKeyboardInput(propagate)
    return
  end
  pendingPropagation[frame] = propagate
  if not propagationFrame then
    propagationFrame = CreateFrame("Frame")
    propagationFrame:SetScript("OnEvent", function(f)
      f:UnregisterEvent("PLAYER_REGEN_ENABLED")
      for pendingFrame, value in pairs(pendingPropagation) do
        pendingPropagation[pendingFrame] = nil
        pendingFrame:SetPropagateKeyboardInput(value)
      end
    end)
  end
  propagationFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
end

-- True while a frame's propagation is still waiting for combat to end. Until
-- then the frame must not take keyboard focus: with propagation off it would
-- swallow every key (movement, action bars) while hovered.
function GUI:IsKeyboardPropagationPending(frame)
  return pendingPropagation[frame] ~= nil
end

-- Wires up Ctrl+scroll-to-rescale (and Ctrl+0-to-reset) on any plain frame,
-- persisting the scale under scaleKey. Shared between AceGUI windows
-- (CreateWindow, below) and hand-built frames like the Trade UI that don't
-- go through AceGUI but should still feel like every other AQLoot window.
-- restoreInitial: apply the saved scale pref up front. Callers that need the
-- restored scale available before this call (e.g. to compute a saved
-- position in the new scale's coordinate space) should restore it
-- themselves first and pass false here to avoid doing it twice.
function GUI:AttachScaleHandler(frame, scaleKey, minScale, maxScale, scaleStep, restoreInitial)
  if restoreInitial ~= false then
    local savedScale = AQLoot:GetPref(scaleKey)
    if savedScale then
      frame:SetScale(math.max(minScale, math.min(maxScale, savedScale)))
    end
  end

  local function ApplyScale(newScale)
    newScale = math.max(minScale, math.min(maxScale, newScale))
    local oldScale = frame:GetScale() or 1
    if newScale == oldScale then return end

    -- GetLeft/GetBottom are NOT already scale-invariant -- per
    -- LibWindow-1.1's fix for this exact bug, multiply by the OLD scale
    -- to get a true absolute pixel value, then divide by the NEW scale
    -- to convert back into SetPoint's offset units. Skipping the
    -- multiply (i.e. dividing the raw value straight by newScale) is
    -- only correct when oldScale happens to be 1 -- otherwise it's off
    -- by exactly a factor of oldScale, which reads as the window
    -- "jumping diagonally" worse the further its scale already was from 1.
    local left, bottom = frame:GetLeft(), frame:GetBottom()
    if left then left = left * oldScale end
    if bottom then bottom = bottom * oldScale end

    frame:SetScale(newScale)
    AQLoot:SetPref(scaleKey, newScale)

    if left and bottom then
      frame:ClearAllPoints()
      frame:SetPoint("LEFT", left / newScale, 0)
      frame:SetPoint("BOTTOM", 0, bottom / newScale)
    end
  end

  frame:EnableMouseWheel(true)
  local previousOnMouseWheel = frame:GetScript("OnMouseWheel")
  frame:SetScript("OnMouseWheel", function(f, delta)
    if IsControlKeyDown() then
      ApplyScale(f:GetScale() + delta * scaleStep)
      return
    end
    if previousOnMouseWheel then previousOnMouseWheel(f, delta) end
  end)

  -- Scoped to whichever window the mouse is actually over, so this doesn't
  -- reset every open AQLoot window at once if more than one happens to be up.
  -- Keyboard capture itself must be scoped the same way, not just the
  -- reset action -- EnableKeyboard(true) left on for the frame's whole
  -- visible lifetime (as it was before) makes this frame the de facto
  -- keyboard-focused frame the entire time an AQLoot window is open, and
  -- SetPropagateKeyboardInput(true) doesn't reliably hand ordinary
  -- unmodified keys back to normal gameplay bindings (movement, action
  -- bars) once that happens -- confirmed live: players had keystrokes
  -- eaten while a window was simply open, nowhere near any edit box.
  -- Toggling EnableKeyboard on Enter/Leave means the frame only ever
  -- holds keyboard focus for the brief moment it actually needs to.
  GUI:SetPropagateKeyboardInputSafe(frame, true)
  local previousOnKeyDown = frame:GetScript("OnKeyDown")
  frame:SetScript("OnKeyDown", function(f, key)
    if key == "0" and IsControlKeyDown() and f:IsMouseOver() then
      ApplyScale(1)
      return
    end
    if previousOnKeyDown then previousOnKeyDown(f, key) end
  end)

  local previousOnEnter = frame:GetScript("OnEnter")
  frame:SetScript("OnEnter", function(f, ...)
    if not GUI:IsKeyboardPropagationPending(f) then f:EnableKeyboard(true) end
    if previousOnEnter then previousOnEnter(f, ...) end
  end)

  local previousOnLeave = frame:GetScript("OnLeave")
  frame:SetScript("OnLeave", function(f, ...)
    f:EnableKeyboard(false)
    if previousOnLeave then previousOnLeave(f, ...) end
  end)

  return ApplyScale
end

function GUI:CreateWindow(name, title, options)
  options = options or {}
  local window = _G[name] or AceGUI:Create("Frame")
  window:SetTitle(title)
  window:SetLayout("AQLootWindow")
  window:SetCallback("OnClose", function(w)
    if w.table then w.table:Clear() end
  end)
  window:SetCallback("OnEnterStatusBar", function(w)
    if window.statusTooltip then
      GameTooltip:SetOwner(w.frame, "ANCHOR_CURSOR")
      GameTooltip:SetText(window.statusTooltip)
    end
  end)
  window:SetCallback("OnLeaveStatusBar", function() GameTooltip:Hide() end)

  -- Size and position are persisted in SavedVariables
  -- This can't be done automatically via the layout cache because:
  -- 1) AceGUI creates anonymous frames
  -- 2) Our windows aren't created before PLAYER_LOGIN
  local xKey, yKey, widthKey, heightKey = name.."X", name.."Y", name.."Width", name.."Height"
  local minWidth = options.minWidth or 520
  local minHeight = options.minHeight or 300
  local width = AQLoot:GetPref(widthKey) or options.defaultWidth or 550
  local height = AQLoot:GetPref(heightKey) or options.defaultHeight or 500
  local screenWidth = UIParent:GetWidth()
  local screenHeight = UIParent:GetHeight()
  width = math.max(minWidth, math.min(width, screenWidth))
  height = math.max(minHeight, math.min(height, screenHeight))
  window:SetWidth(width)
  window:SetHeight(height)

  -- Scale must be restored BEFORE position -- SetPoint's offset numbers are
  -- interpreted in the frame's OWN scale, so restoring x/y first and then
  -- changing scale afterward (as a separate step below) would shift the
  -- window away from its saved spot by the scale factor on every reload.
  local scaleKey = name.."Scale"
  local MIN_SCALE, MAX_SCALE, SCALE_STEP = 0.6, 1.6, 0.05
  local savedScale = AQLoot:GetPref(scaleKey)
  if savedScale then
    window.frame:SetScale(math.max(MIN_SCALE, math.min(MAX_SCALE, savedScale)))
  end
  local currentScale = window.frame:GetScale() or 1

  -- Restore saved position, clamped to the current screen. x/y were saved
  -- as true absolute screen pixels (GetLeft/GetBottom * scale-at-save-time,
  -- see the PLAYER_LOGOUT hook below), so divide by the scale we just
  -- restored above to convert back into SetPoint's own offset units.
  local x = AQLoot:GetPref(xKey)
  local y = AQLoot:GetPref(yKey)
  if x then
    x = math.max(0, math.min(x, math.max(0, screenWidth - width)))
    window:SetPoint("LEFT", x / currentScale, 0)
  end
  if y then
    y = math.max(0, math.min(y, math.max(0, screenHeight - height)))
    window:SetPoint("BOTTOM", 0, y / currentScale)
  end

  if window.frame.SetClampedToScreen then
    window.frame:SetClampedToScreen(true)
  end
  if options.keepOnTop ~= false then
    window.frame:SetFrameStrata("DIALOG")
    window.frame:SetToplevel(true)
  end

  if window.frame.SetResizeBounds then -- WoW 10.0
    window.frame:SetResizeBounds(minWidth, minHeight, options.maxWidth, options.maxHeight)
  else
    -- No max-resize equivalent on this API -- min-only, silently no upper
    -- bound if options.maxWidth/maxHeight were requested.
    window.frame:SetMinResize(minWidth, minHeight)
  end

  -- Save prefs before a reload or logout. While minimized, the frame's real
  -- size is pinned to a small header strip (see SetMinimized below) -- persist
  -- the last expanded size instead, or a reload would come back permanently
  -- shrunk to whatever the min-resize bound clamps that tiny value up to.
  -- The minimized frame is also anchored by its TOP-CENTER (not the usual
  -- LEFT+BOTTOM pin), so its raw GetLeft()/GetBottom() describe the narrow
  -- strip, not the expanded window -- derive the equivalent expanded-window
  -- left/bottom from the strip's current top-center instead of using a
  -- stale pre-minimize snapshot, so a reload after dragging the minimized
  -- strip somewhere else still restores the expanded window in the right place.
  window.frame:RegisterEvent("PLAYER_LOGOUT")
  window.frame:HookScript("OnEvent", function(frame, event)
    -- if event ~= "PLAYER_LOGOUT" then return end
    -- GetLeft/GetTop/GetCenter are NOT already scale-invariant -- per
    -- LibWindow-1.1 (bundled with RCLootCouncil, the standard fix for this
    -- exact class of bug), they must be multiplied by the frame's own
    -- GetScale() to get a true absolute pixel value safe to store and later
    -- divide by whatever scale is active when restoring/reapplying it.
    local scale = frame:GetScale() or 1
    local x, y = frame:GetLeft() * scale, frame:GetBottom() * scale
    local width, height = frame:GetSize()
    if window.isMinimized then
      width = window.expandedWidth or width
      height = window.expandedHeight or height
      local centerX = frame:GetCenter()
      local top = frame:GetTop()
      if centerX and top then
        x = (centerX * scale) - (width * scale) / 2
        y = (top * scale) - (height * scale)
      end
    end
    AQLoot:SetPref(xKey, math.floor(x))
    AQLoot:SetPref(yKey, math.floor(y))
    AQLoot:SetPref(widthKey, math.floor(width))
    AQLoot:SetPref(heightKey, math.floor(height))
  end)

  -- Ctrl+scroll rescales the whole window (icons, text, buttons) via
  -- SetScale, distinct from the corner-drag resize (which changes logical
  -- width/height, i.e. how much content fits, not how big it renders).
  -- Ctrl+0 resets back to 1.0, same convention as a browser's zoom reset.
  -- Scale was already restored above (before position), so skip the
  -- initial-restore step here to avoid re-applying it a second time.
  GUI:AttachScaleHandler(window.frame, scaleKey, MIN_SCALE, MAX_SCALE, SCALE_STEP, false)

  if options.rclcSkin then
    GUI:ApplyRclcBackdrop(window.frame, true)

    -- Replace AceGUI's default title chrome (Blizzard's DialogBox-Header
    -- texture pieces -- titlebg/titlebg_l/titlebg_r in AceGUIContainer-
    -- Frame.lua; only titlebg is exposed by name, so enumerate regions by
    -- texture ID to catch all three) with the same custom title pill
    -- Trade's window already uses, so every rclcSkin window looks the same.
    for _, region in ipairs({ window.frame:GetRegions() }) do
      if region.GetTexture and region:GetTexture() == 131080 then
        region:Hide()
      end
    end
    if window.titletext then window.titletext:SetText("") end

    local titlePill = GUI:CreateTitlePill(window.frame, title)
    titlePill:EnableMouse(true)
    titlePill:RegisterForDrag("LeftButton")
    titlePill:SetScript("OnDragStart", function() window.frame:StartMoving() end)
    titlePill:SetScript("OnDragStop", function() window.frame:StopMovingOrSizing() end)
    titlePill:SetScript("OnEnter", function()
      GameTooltip:SetOwner(titlePill, "ANCHOR_TOP")
      GameTooltip:SetText(window.isMinimized and "Double-click to maximize" or "Double-click to minimize")
      GameTooltip:Show()
    end)
    titlePill:SetScript("OnLeave", function() GameTooltip:Hide() end)
    window.titlePill = titlePill

    -- Double-click the title pill to collapse the window to a thin header
    -- strip (content + status bar hidden, height pinned), and again to
    -- restore. A plain Frame has no native OnDoubleClick (that's a Button-
    -- only script), so detect it by hand off two OnMouseUp events landing
    -- inside DOUBLE_CLICK_SECONDS of each other.
    local MINIMIZED_HEIGHT = 26
    local MINIMIZED_WIDTH_PADDING = 20
    local DOUBLE_CLICK_SECONDS = 0.4
    local minimizedKey = name.."Minimized"
    local hiddenByMinimize = {}

    function window:SetMinimized(minimized)
      if minimized == window.isMinimized then return end
      window.isMinimized = minimized
      AQLoot:SetPref(minimizedKey, minimized)

      -- Collapse/restore pinned at the pill's own anchor point (the frame's
      -- TOP-CENTER), not the usual bottom-left -- SetSize alone keeps
      -- whatever anchor is already set, which shrank the window down and to
      -- the right into empty space instead of collapsing in around the pill.
      -- No scale conversion needed here (unlike ApplyScale/the save hook):
      -- this call never changes the frame's own scale, only its size, so
      -- the same "multiply by old scale, divide by new scale" correction
      -- would just cancel out to a no-op -- reapplying the raw GetCenter/
      -- GetTop values directly is already correct.
      local centerX = window.frame:GetCenter()
      local top = window.frame:GetTop()

      if minimized then
        window.expandedWidth = window.frame:GetWidth()
        window.expandedHeight = window.frame:GetHeight()
        -- Hide every direct child of the frame except the title pill --
        -- the AceGUI content area, status bar, native Close button, and any
        -- extra buttons a window parents straight to window.frame instead
        -- of window.content (e.g. Client's search field, Role, and Autobid
        -- buttons) all live here, so hiding window.content alone left them
        -- floating outside the collapsed strip. Only children that were
        -- actually shown get remembered/restored, so anything already
        -- conditionally hidden for its own reasons stays hidden after.
        for i = #hiddenByMinimize, 1, -1 do hiddenByMinimize[i] = nil end
        for _, child in ipairs({ window.frame:GetChildren() }) do
          if child ~= titlePill and child:IsShown() then
            child:Hide()
            table.insert(hiddenByMinimize, child)
          end
        end
        window:EnableResize(false)
        -- Shrink the width to fit the pill too -- otherwise the frame's own
        -- full-width backdrop was left behind as a long thin bar under it.
        window.frame:SetSize(titlePill:GetWidth() + MINIMIZED_WIDTH_PADDING, MINIMIZED_HEIGHT)
      else
        for _, child in ipairs(hiddenByMinimize) do
          child:Show()
        end
        for i = #hiddenByMinimize, 1, -1 do hiddenByMinimize[i] = nil end
        window:EnableResize(true)
        window.frame:SetSize(window.expandedWidth or width, window.expandedHeight or height)
      end

      if centerX and top then
        window.frame:ClearAllPoints()
        window.frame:SetPoint("TOP", UIParent, "BOTTOMLEFT", centerX, top)
      end
    end

    local lastPillClick = 0
    titlePill:SetScript("OnMouseUp", function(_, button)
      if button ~= "LeftButton" then return end
      local now = GetTime()
      if now - lastPillClick < DOUBLE_CLICK_SECONDS then
        lastPillClick = 0
        window:SetMinimized(not window.isMinimized)
      else
        lastPillClick = now
      end
    end)

    if AQLoot:GetPref(minimizedKey, false) then
      -- Deferred one tick: CreateWindow returns before callers like
      -- Client:CreateWindow finish parenting their own extra buttons
      -- (search field, Role, Autobid, ...) straight to window.frame, so
      -- applying this immediately would only see whatever children exist
      -- so far and miss everything the caller adds afterward -- exactly
      -- what left those buttons visible after a reload into a minimized
      -- window until a manual maximize/minimize re-ran the real hide pass.
      C_Timer.After(0, function()
        window:SetMinimized(true)
      end)
    end
  else
    local backdrop = {
      bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
      edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
      tile = true, tileSize = 32, edgeSize = 32,
      insets = { left = 8, right = 8, top = 8, bottom = 8 }
    }
    window.frame:SetBackdrop(backdrop)
    window.frame:SetBackdropColor(0, 0, 0, 1)
  end

  if options.withTable ~= false then
    local tableContainer = AceGUI:Create("SimpleGroup")
    tableContainer:SetLayout("Fill")
    window:AddChild(tableContainer)

    window.table = GUI:CreateTable()
    tableContainer:AddChild(window.table)

    -- The table's inner AceGUIContainer-ScrollFrame.lua scrollframe has its
    -- own OnMouseWheel script for scrolling the list, and (being a child
    -- covering most of the window) it wins over window.frame's own
    -- ctrl+scroll-to-rescale handler set up above whenever the cursor is
    -- over the list -- which, for a window whose content IS mostly a long
    -- item list (unlike Master/Autobid, which pass withTable=false and
    -- build their own non-scrolling layouts), is nearly always. Redirect
    -- ctrl+wheel here to the window's rescale handler instead of also
    -- scrolling the list underneath it; plain scroll still hits the
    -- original list-scroll behavior untouched.
    local scrollframe = window.table.scrollframe
    if scrollframe then
      local originalOnMouseWheel = scrollframe:GetScript("OnMouseWheel")
      scrollframe:SetScript("OnMouseWheel", function(frame, delta)
        if IsControlKeyDown() then
          local windowOnMouseWheel = window.frame:GetScript("OnMouseWheel")
          if windowOnMouseWheel then windowOnMouseWheel(window.frame, delta) end
          return
        end
        if originalOnMouseWheel then originalOnMouseWheel(frame, delta) end
      end)
    end
  end

  local statusBar = window.statustext:GetParent()
  if options.rclcSkin and statusBar and statusBar.SetBackdrop then
    statusBar:SetBackdrop({
      bgFile = "Interface\\Buttons\\WHITE8X8",
      edgeFile = "Interface\\Buttons\\WHITE8X8",
      edgeSize = 1,
      insets = { left = 0, right = 0, top = 0, bottom = 0 },
    })
    statusBar:SetBackdropColor(0.055, 0.068, 0.095, 0.94)
    statusBar:SetBackdropBorderColor(0.22, 0.28, 0.36, 0.90)
  end

  window.statustext:ClearAllPoints()
  window.statustext:SetPoint("LEFT", 12, 0)

  local statustext2 = window.statustext:GetParent():CreateFontString(nil, "OVERLAY", "GameFontNormal")
  statustext2:SetPoint("LEFT", window.statustext, "RIGHT", 5, 0)
  statustext2:SetTextColor(0.5, 0.5, 0.5, 1)
  window.statustext2 = statustext2

  local tipText2 = window.statustext:GetParent():CreateFontString(nil, "OVERLAY", "GameFontNormal")
  tipText2:SetPoint("RIGHT", -7, 0)
  tipText2:SetTextColor(0.5, 0.5, 0.5, 1)
  window.tipText2 = tipText2

  local tipText = window.statustext:GetParent():CreateFontString(nil, "OVERLAY", "GameFontNormal")
  tipText:SetPoint("RIGHT", tipText2, "LEFT", -5, 0)
  window.tipText = tipText

  -- Loot windows are intentionally not UISpecialFrames. Escape is commonly
  -- pressed during combat/CC and must not silently close an active session.
  if options.escapeCloses then
    table.insert(UISpecialFrames, name)
  end
  _G[name] = window

  return window
end

local VERSION_WINDOW_NAME = "AQLootVersions"
local VERSION_NAME_WIDTH = 300
local VERSION_NUMBER_WIDTH = 100
local VERSION_STATUS_WIDTH = 150

local function AddVersionCell(container, text, width, color, font, justify)
  local label = AceGUI:Create("Label")
  label:SetWidth(width)
  label:SetText(text or "")
  label:SetJustifyH(justify or "LEFT")
  label:SetJustifyV("MIDDLE")
  if font and label.SetFontObject then
    label:SetFontObject(font)
  end
  if color then
    label:SetColor(color.r, color.g, color.b)
  end
  container:AddChild(label)
  return label
end

local function CreateVersionColumns(isHeader, index)
  local row = AceGUI:Create("SimpleGroup")
  row:SetLayout("Flow")
  row:SetFullWidth(true)
  row:SetHeight(isHeader and 22 or 24)
  row.noAutoHeight = true

  local background = row.frame:CreateTexture(nil, "BACKGROUND")
  background:SetAllPoints(row.frame)
  local r, g, b, a
  if isHeader then
    r, g, b, a = 0.16, 0.16, 0.18, 0.95
  elseif index % 2 == 0 then
    r, g, b, a = 1, 1, 1, 0.045
  else
    r, g, b, a = 1, 1, 1, 0.015
  end
  if background.SetColorTexture then
    background:SetColorTexture(r, g, b, a)
  else
    background:SetTexture(r, g, b, a)
  end
  row.versionBackground = background
  return row
end

function GUI:ScheduleVersionsRefresh()
  local window = _G[VERSION_WINDOW_NAME]
  if not window or not window.frame or not window.frame:IsShown() then return end
  if window.liveRefreshHandle then return end
  window.liveRefreshHandle = C_Timer.NewTimer(0.1, function()
    window.liveRefreshHandle = nil
    if window.frame and window.frame:IsShown() then
      GUI:RefreshVersionsWindow(window)
    end
  end)
end


function GUI:ShowVersionsWindow()
  local window = _G[VERSION_WINDOW_NAME]
  if not window then
    window = AceGUI:Create("Frame")
    window:SetTitle("AntiquityLoot - Raid Addon Versions")
    window:SetLayout("List")
    window:SetWidth(620)
    window:SetHeight(610)
    if window.EnableResize then
      window:EnableResize(false)
    end
    if window.frame.SetClampedToScreen then
      window.frame:SetClampedToScreen(true)
    end
    window:SetCallback("OnClose", function(w)
      if w.liveRefreshHandle and w.liveRefreshHandle.Cancel then
        w.liveRefreshHandle:Cancel()
      end
      w.liveRefreshHandle = nil
    end)

    local summary = AceGUI:Create("Label")
    summary:SetFullWidth(true)
    summary:SetFontObject(GameFontHighlight)
    window:AddChild(summary)
    window.summaryLabel = summary

    local controls = AceGUI:Create("SimpleGroup")
    controls:SetFullWidth(true)
    controls:SetLayout("Flow")
    window:AddChild(controls)

    -- Populated once per join (AQLoot:GROUP_JOINED) and redrawn
    -- automatically whenever new data arrives (Capabilities:NotifyChanged ->
    -- ScheduleVersionsRefresh below) -- the button just re-triggers the
    -- check on demand instead of waiting for a rejoin/reload. Cheap to
    -- re-run: VERSION_CHECK is one broadcast, and every reply (VACK for a
    -- match, HELLO for a mismatch) is a single whisper from an independent
    -- sender, not a shared cost -- see Protocol.COMMAND.VERSION_CHECK.
    local scanLabel = AceGUI:Create("Label")
    scanLabel:SetWidth(220)
    scanLabel:SetText("|cff7f8794Raid roster as of your last check|r")
    controls:AddChild(scanLabel)
    window.scanLabel = scanLabel

    local refreshButton = AceGUI:Create("Button")
    refreshButton:SetText("Check raid versions")
    refreshButton:SetWidth(160)
    refreshButton:SetHeight(28)
    refreshButton:SetCallback("OnClick", function()
      AQLoot.Capabilities:CheckRaidVersions()
    end)
    controls:AddChild(refreshButton)

    local printChat = AceGUI:Create("Button")
    printChat:SetText("Print chat")
    printChat:SetWidth(110)
    printChat:SetHeight(28)
    printChat:SetCallback("OnClick", function()
      AQLoot.Capabilities:PrintRoster()
    end)
    controls:AddChild(printChat)

    local header = CreateVersionColumns(true, 0)
    AddVersionCell(header, "  PLAYER", VERSION_NAME_WIDTH, { r = 0.95, g = 0.82, b = 0.32 }, GameFontNormalSmall)
    AddVersionCell(header, "VERSION", VERSION_NUMBER_WIDTH, { r = 0.95, g = 0.82, b = 0.32 }, GameFontNormalSmall)
    AddVersionCell(header, "STATUS", VERSION_STATUS_WIDTH, { r = 0.95, g = 0.82, b = 0.32 }, GameFontNormalSmall)
    window:AddChild(header)

    local scroll = AceGUI:Create("ScrollFrame")
    scroll:SetLayout("List")
    scroll:SetFullWidth(true)
    scroll:SetHeight(445)
    window:AddChild(scroll)
    window.scroll = scroll

    if not _G[VERSION_WINDOW_NAME] then
      table.insert(UISpecialFrames, VERSION_WINDOW_NAME)
    end
    _G[VERSION_WINDOW_NAME] = window
  end

  window:Show()
  self:RefreshVersionsWindow(window)
end

function GUI:RefreshVersionsWindow(window)
  if not window or not window.scroll then return end

  local report, summary = AQLoot.Capabilities:BuildRaidReport()
  summary = summary or {
    total = 0,
    ready = 0,
    mismatch = 0,
    problem = 0,
    missing = 0,
    reporting = 0,
  }

  window.summaryLabel:SetText(string.format(
    "|cff4de17bCurrent %d|r   |cffffc857Update %d|r   |cffff6666Missing %d|r"
      .."   |cff9da5b4Other %d|r     Your version: |cffffffff%s|r",
    summary.ready or 0,
    summary.mismatch or 0,
    summary.missing or 0,
    summary.problem or 0,
    tostring(AQLoot.version or "?")
  ))

  window.scroll:ReleaseChildren()

  if #report == 0 then
    local empty = AceGUI:Create("Label")
    empty:SetFullWidth(true)
    empty:SetText("\n|cffb8bec9Not in a raid or party.|r\nRoster populates automatically once you join a group.")
    empty:SetJustifyH("CENTER")
    window.scroll:AddChild(empty)
    window:SetStatusText("No group roster")
    return
  end

  for i = 1, #report do
    local data = report[i]
    local row = CreateVersionColumns(false, i)
    local displayName = data.name or "Unknown"
    if #displayName > 30 then
      displayName = string.sub(displayName, 1, 29).."..."
    end

    local nameColor = { r = 0.92, g = 0.93, b = 0.96 }
    local classColor = data.classFile and RAID_CLASS_COLORS and RAID_CLASS_COLORS[data.classFile]
    if classColor then
      nameColor = {
        r = classColor.r or 0.92,
        g = classColor.g or 0.93,
        b = classColor.b or 0.96,
      }
    end

    AddVersionCell(row, "  "..displayName, VERSION_NAME_WIDTH, nameColor)
    AddVersionCell(
      row,
      data.version or "Not detected",
      VERSION_NUMBER_WIDTH,
      { r = 0.72, g = 0.75, b = 0.8 }
    )
    AddVersionCell(
      row,
      data.statusLabel or data.status or "Unknown",
      VERSION_STATUS_WIDTH,
      { r = data.r or 1, g = data.g or 1, b = data.b or 1 }
    )
    window.scroll:AddChild(row)
  end

  local reporting = summary.reporting or math.max(
    0,
    (summary.total or #report) - (summary.missing or 0)
  )
  window:SetStatusText(string.format(
    "%d raid members  |  %d reporting AntiquityLoot",
    summary.total or #report,
    reporting
  ))
end

-- History browser (/rqlh, /rql history)

local HISTORY_WINDOW_NAME = "AQLootHistory"
local HISTORY_ROW_HEIGHT = 22
-- Reverse of Core/History.lua's CLASS_ID_BY_FILE -- needed here to turn the
-- persisted numeric classId back into a classFile string for
-- CLASS_ICON_TCOORDS (Blizzard's own global, keyed by classFile). Small
-- enough to duplicate rather than share, same reasoning as Master.lua's own
-- local CLASS_ID_BY_FILE/CLASS_FILE_BY_ID pair.
local HISTORY_CLASS_FILE_BY_ID = {
  [1] = "WARRIOR", [2] = "PALADIN", [3] = "HUNTER", [4] = "ROGUE", [5] = "PRIEST",
  [7] = "SHAMAN", [8] = "MAGE", [9] = "WARLOCK", [11] = "DRUID",
}
local HISTORY_COLUMNS = {
  { key = "date", label = "DATE", width = 110 },
  { key = "item", label = "ITEM", width = 240 },
  { key = "winner", label = "WINNER", width = 150 },
  { key = "class", label = "CLASS", width = 90 },
  { key = "de", label = "DE", width = 80 },
}

local HISTORY_ROW_WIDTH = 0
for _, column in ipairs(HISTORY_COLUMNS) do
  HISTORY_ROW_WIDTH = HISTORY_ROW_WIDTH + column.width
end

-- History only cares about progression-raid loot -- a 5-man award never
-- gets `entry.z` set in the first place (Core/History.lua's RecordAward
-- only records mapID when instanceType == "raid"), which already excludes
-- every dungeon. A raid that should not appear needs an explicit exclusion
-- by mapID (GetInstanceInfo's 8th return, stable per zone -- NOT the 9th
-- "instanceID" return, which is per-lockout and changes every reset). Add
-- a raid's mapID here if it should ever need excluding; everything
-- recorded with a raid mapID shows by default.
local HISTORY_EXCLUDED_RAID_MAP_IDS = {
}

-- AceGUIContainer-ScrollFrame.lua reserves 20px for the scrollbar once it
-- appears (self.scrollframe:SetPoint("BOTTOMRIGHT", -20, 0)), on top of the
-- header row/scroll frame's own -6 inset from window.content's right edge
-- and a little padding on the left -- without budgeting for that, a window
-- sized down to the columns' raw total gets the scrollbar drawn on top of
-- the DE column's text the moment there are enough rows to need scrolling.
local HISTORY_SCROLLBAR_WIDTH = 20
local HISTORY_WINDOW_MIN_WIDTH = HISTORY_ROW_WIDTH + HISTORY_SCROLLBAR_WIDTH + 40

-- Calendar-day key for entry.t, in the local timezone -- feeds the day
-- dropdown (RCLC-style per-day filter, see GUI:RefreshHistoryWindow).
-- Sortable as a plain string (YYYY-MM-DD), unlike the display format.
local function HistoryDayKey(entry)
  return date and date("%Y-%m-%d", entry.t or 0) or ""
end

local function HistoryDayLabel(dayKey)
  local y, m, d = dayKey:match("^(%d+)-(%d+)-(%d+)$")
  if not y then return dayKey end
  return string.format("%s/%s/%s", y, m, d)
end

-- Display name for the persisted classId, via Blizzard's own
-- LOCALIZED_CLASS_NAMES_MALE (keyed by classFile, same as CLASS_ICON_TCOORDS)
-- -- used for both the CLASS column's text and search-filter matching.
local function HistoryClassName(entry)
  local classFile = HISTORY_CLASS_FILE_BY_ID[entry.c]
  return classFile and LOCALIZED_CLASS_NAMES_MALE and LOCALIZED_CLASS_NAMES_MALE[classFile] or ""
end

local function HistorySortValue(column, entry, item)
  if column == "date" then return entry.t or 0 end
  if column == "item" then return string.lower((item and item.name) or "") end
  if column == "winner" then return string.lower(entry.w or "") end
  if column == "class" then return string.lower(HistoryClassName(entry)) end
  if column == "de" then return entry.d and 1 or 0 end
  return 0
end

local function CreateHistoryHeaderButton(parent, column, window)
  local button = CreateFrame("Button", nil, parent)
  button:SetSize(column.width, 20)
  local text = button:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  text:SetPoint("LEFT", 2, 0)
  text:SetTextColor(0.95, 0.82, 0.32)
  button.text = text
  button:SetScript("OnClick", function()
    if window.historySortColumn == column.key then
      window.historySortAscending = not window.historySortAscending
    else
      window.historySortColumn = column.key
      window.historySortAscending = true
    end
    GUI:RefreshHistoryWindow(window)
  end)
  return button
end

-- Re-derives name/icon/link from the persisted {itemId, suffixId} pair --
-- same "store cheap keys, re-derive at render time" decision RecordAward's
-- own design comment documents. Item:CreateForId resolves asynchronously
-- for an uncached item (placeholder fields returned immediately, real
-- values land via ON_CHANGE) -- the one-shot listener here just redraws the
-- whole (small) list again once that happens, rather than patching a
-- single row in place.
--
-- Cached per-window by itemId -- RefreshHistoryWindow calls this for every
-- row on EVERY refresh (search keystroke, sort click, sync merge, and this
-- very function's own ON_CHANGE callback), so without a cache each call
-- would spin up 20 brand-new Item objects and 20 fresh ON_CHANGE
-- registrations every time. For any item not yet Blizzard-cached, that
-- means a fresh async load per refresh, and each load landing triggers
-- another full refresh of all 20 rows -- a cascade that was visibly
-- stalling the UI for seconds on window open. Caching means each itemId is
-- ever only created and registered once; the item and its class/icon/name
-- never change after that, so nothing is lost by reusing it.
local function ResolveHistoryItem(window, entry)
  window.historyItemCache = window.historyItemCache or {}
  local cached = window.historyItemCache[entry.i]
  if cached then return cached end

  local item = AQLoot.Item:CreateForId(entry.i)
  if not item then return nil end
  window.historyItemCache[entry.i] = item

  if item.RegisterCallback then
    item:RegisterCallback(AQLoot.MESSAGE.ON_CHANGE, function()
      if window.frame and window.frame:IsShown() then
        GUI:ScheduleHistoryRefresh(window)
      end
    end)
  end
  return item
end

-- Collapses a burst of item-resolution ON_CHANGE callbacks into one
-- refresh. A fresh session's history can hold hundreds of entries whose
-- item names aren't in the client's local cache yet -- each one resolves
-- asynchronously, and without this, every single one landing would trigger
-- its own full RefreshHistoryWindow (re-filter, re-sort, re-render every
-- row) right on window open, which is real, visible lag even with pooled
-- row frames (see RefreshHistoryWindow's own comment). The window still
-- shows immediately with whatever's already resolvable synchronously
-- (ToggleHistoryWindow's own direct RefreshHistoryWindow call); this only
-- coalesces the follow-up refreshes as names trickle in afterward.
function GUI:ScheduleHistoryRefresh(window)
  if window.historyRefreshHandle then return end
  window.historyRefreshHandle = C_Timer.NewTimer(0.15, function()
    window.historyRefreshHandle = nil
    if window.frame and window.frame:IsShown() then
      self:RefreshHistoryWindow(window)
    end
  end)
end

-- Builds the row's frame tree exactly ONCE (see RefreshHistoryWindow's
-- rowFramePool) -- UpdateHistoryRow below re-populates it on every
-- subsequent refresh instead of tearing it down and recreating it. Row
-- content (icons/text) is filled in by that first UpdateHistoryRow call,
-- not here -- this only lays out the static structure.
local function CreateHistoryRow(parent)
  local row = CreateFrame("Frame", nil, parent)
  row:SetSize(1, HISTORY_ROW_HEIGHT)

  local background = row:CreateTexture(nil, "BACKGROUND")
  background:SetAllPoints(row)
  row.background = background

  local x = 0
  local dateCol, itemCol, winnerCol, classCol, deCol =
    HISTORY_COLUMNS[1], HISTORY_COLUMNS[2], HISTORY_COLUMNS[3], HISTORY_COLUMNS[4], HISTORY_COLUMNS[5]

  local dateText = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  dateText:SetPoint("LEFT", x + 2, 0)
  dateText:SetWidth(dateCol.width - 4 - 14)
  dateText:SetJustifyH("LEFT")
  row.dateText = dateText

  -- Manually-logged marker (History:RecordManualAward, via the Add Entry
  -- dialog) -- a plain frame wrapping the texture rather than mouse events
  -- straight on the texture, since a Texture object can't reliably receive
  -- OnEnter/OnLeave on its own. Hidden by default; UpdateHistoryRow only
  -- shows it for entry.m rows.
  local manualMarker = CreateFrame("Frame", nil, row)
  manualMarker:SetSize(14, 14)
  manualMarker:SetPoint("LEFT", x + dateCol.width - 16, 0)
  manualMarker:EnableMouse(true)
  local manualMarkerTexture = manualMarker:CreateTexture(nil, "OVERLAY")
  manualMarkerTexture:SetAllPoints(manualMarker)
  manualMarkerTexture:SetTexture("Interface\\GossipFrame\\AvailableQuestIcon")
  manualMarker:SetScript("OnEnter", function()
    local entry = row.entry
    if not entry then return end
    GameTooltip:SetOwner(manualMarker, "ANCHOR_RIGHT")
    GameTooltip:SetText(string.format(
      "Manually added by %s on %s",
      entry.mb or "Unknown",
      date and date("%m/%d/%y", entry.t or 0) or "?"
    ), 1, 1, 1, true)
    GameTooltip:Show()
  end)
  manualMarker:SetScript("OnLeave", function() GameTooltip:Hide() end)
  manualMarker:Hide()
  row.manualMarker = manualMarker
  x = x + dateCol.width

  local icon = row:CreateTexture(nil, "ARTWORK")
  icon:SetSize(HISTORY_ROW_HEIGHT - 4, HISTORY_ROW_HEIGHT - 4)
  icon:SetPoint("LEFT", x + 2, 0)
  row.icon = icon

  local itemText = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  itemText:SetPoint("LEFT", icon, "RIGHT", 4, 0)
  itemText:SetWidth(itemCol.width - HISTORY_ROW_HEIGHT - 4)
  itemText:SetJustifyH("LEFT")
  row.itemText = itemText

  -- Tooltip idiom borrowed from ItemRow.lua's ShowTooltip -- the only piece
  -- of that widget generic enough to reuse for a read-only row. Reads
  -- row.item (kept current by UpdateHistoryRow) rather than closing over an
  -- `item` local, since this same frame/closure is reused across many
  -- different entries over the row's pooled lifetime.
  local hoverRegion = CreateFrame("Frame", nil, row)
  hoverRegion:SetPoint("LEFT", icon, "LEFT")
  hoverRegion:SetPoint("RIGHT", itemText, "RIGHT")
  hoverRegion:SetHeight(HISTORY_ROW_HEIGHT)
  hoverRegion:EnableMouse(true)
  hoverRegion:SetScript("OnEnter", function()
    local item = row.item
    if not item or not item.link then return end
    GameTooltip:SetOwner(icon, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink(item.link)
    GameTooltip_ShowCompareItem(GameTooltip)
    GameTooltip:Show()
  end)
  hoverRegion:SetScript("OnLeave", function() GameTooltip:Hide() end)
  x = x + itemCol.width

  -- Class represented as an icon (CLASS_ICON_TCOORDS, Blizzard's own
  -- class-icon atlas), shown both here (next to the winner's name, for an
  -- at-a-glance read) and again in its own CLASS column below (text,
  -- sortable/matchable by HistorySortValue and the search box).
  local winnerClassIcon = row:CreateTexture(nil, "ARTWORK")
  winnerClassIcon:SetSize(HISTORY_ROW_HEIGHT - 6, HISTORY_ROW_HEIGHT - 6)
  winnerClassIcon:SetPoint("LEFT", x + 2, 0)
  row.winnerClassIcon = winnerClassIcon

  local winnerText = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  winnerText:SetPoint("LEFT", winnerClassIcon, "RIGHT", 4, 0)
  winnerText:SetWidth(winnerCol.width - HISTORY_ROW_HEIGHT - 4)
  winnerText:SetJustifyH("LEFT")
  row.winnerText = winnerText
  x = x + winnerCol.width

  local classIcon = row:CreateTexture(nil, "ARTWORK")
  classIcon:SetSize(HISTORY_ROW_HEIGHT - 6, HISTORY_ROW_HEIGHT - 6)
  classIcon:SetPoint("LEFT", x + 2, 0)
  row.classIcon = classIcon

  local classText = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  classText:SetPoint("LEFT", classIcon, "RIGHT", 4, 0)
  classText:SetWidth(classCol.width - HISTORY_ROW_HEIGHT - 4)
  classText:SetJustifyH("LEFT")
  row.classText = classText
  x = x + classCol.width

  local deText = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  deText:SetPoint("LEFT", x + 2, 0)
  deText:SetWidth(deCol.width - 4)
  deText:SetJustifyH("LEFT")
  row.deText = deText

  return row
end

-- Repopulates a pooled row (built once by CreateHistoryRow) with a
-- different entry/item -- the per-refresh counterpart that replaces
-- rebuilding the whole frame tree from scratch every time.
local function UpdateHistoryRow(row, index, entry, item)
  row.item = item
  row.entry = entry

  if row.background.SetColorTexture then
    row.background:SetColorTexture(1, 1, 1, index % 2 == 0 and 0.045 or 0.015)
  end

  row.dateText:SetText(date and date("%m/%d %H:%M", entry.t or 0) or "")
  row.manualMarker:SetShown(entry.m and true or false)

  row.icon:SetTexture(item and item.texture)

  local qualityColor = ITEM_QUALITY_COLORS and item and ITEM_QUALITY_COLORS[item.quality]
  if qualityColor then
    row.itemText:SetTextColor(qualityColor.r, qualityColor.g, qualityColor.b)
  else
    -- Reset to GameFontHighlightSmall's default -- a pooled row may have
    -- picked up a quality color from whatever entry it displayed last.
    row.itemText:SetTextColor(1, 1, 1)
  end
  -- item.name is nil while an uncached item is still resolving
  -- asynchronously (Blizzard hasn't returned GetItemInfo yet) -- show a
  -- placeholder rather than a blank cell so the window reads as "still
  -- loading this one," not broken; ScheduleHistoryRefresh repaints it once
  -- the name actually arrives.
  row.itemText:SetText(item and (item.name or "|cff808080Loading...|r") or "")

  local classFile = HISTORY_CLASS_FILE_BY_ID[entry.c]
  if classFile and CLASS_ICON_TCOORDS and CLASS_ICON_TCOORDS[classFile] then
    row.winnerClassIcon:SetTexture("Interface\\TargetingFrame\\UI-Classes-Circles")
    row.winnerClassIcon:SetTexCoord(unpack(CLASS_ICON_TCOORDS[classFile]))
  else
    row.winnerClassIcon:SetTexture(nil)
  end

  row.winnerText:SetText(entry.w or "")

  if classFile and CLASS_ICON_TCOORDS and CLASS_ICON_TCOORDS[classFile] then
    row.classIcon:SetTexture("Interface\\TargetingFrame\\UI-Classes-Circles")
    row.classIcon:SetTexCoord(unpack(CLASS_ICON_TCOORDS[classFile]))
  else
    row.classIcon:SetTexture(nil)
  end

  row.classText:SetText(HistoryClassName(entry))

  row.deText:SetText(entry.d and "Disenchanted" or "")
end

function GUI:ToggleHistoryWindow()
  local window = _G[HISTORY_WINDOW_NAME]
  if window and window.frame and window.frame:IsShown() then
    window.frame:Hide()
    return
  end

  if not window then
    window = self:CreateWindow(HISTORY_WINDOW_NAME, "AntiquityLoot - Loot History", {
      withTable = false,
      minWidth = HISTORY_WINDOW_MIN_WIDTH,
      minHeight = 340,
      defaultWidth = HISTORY_WINDOW_MIN_WIDTH + 70,
      defaultHeight = 480,
      escapeCloses = true,
      rclcSkin = true,
    })

    window.historySortColumn = "date"
    window.historySortAscending = false

    local content = window.content

    local searchBox = self:CreateSkinnableEditBox(content)
    searchBox:SetAutoFocus(false)
    searchBox:SetTextInsets(6, 6, 0, 0)
    searchBox:SetHeight(22)
    searchBox:SetWidth(220)
    searchBox:SetPoint("TOPLEFT", content, "TOPLEFT", 6, -46)

    -- "Search..." placeholder, same idiom as AQLoot.SearchField's own
    -- placeholder handling (Core/SearchField.lua's UpdateText/UpdateColors)
    -- but reimplemented locally rather than reused -- SearchField couples
    -- its OnTextChanged straight to a Filter object (self.filter:SetQuery),
    -- and History tracks its own plain query string
    -- (window.historySearchQuery) instead of using a Filter.
    local HISTORY_SEARCH_PLACEHOLDER = "Search..."
    local function UpdateHistorySearchColor(box)
      if box.historyFocused or box:GetText() ~= HISTORY_SEARCH_PLACEHOLDER then
        box:SetTextColor(1, 1, 1, 1)
      else
        box:SetTextColor(1, 1, 1, 0.4)
      end
    end
    searchBox:SetText(HISTORY_SEARCH_PLACEHOLDER)
    searchBox:SetCursorPosition(0)
    UpdateHistorySearchColor(searchBox)
    searchBox:SetScript("OnEscapePressed", function(box) box:ClearFocus() end)
    searchBox:SetScript("OnEnterPressed", function(box) box:ClearFocus() end)
    searchBox:SetScript("OnEditFocusGained", function(box)
      box.historyFocused = true
      if box:GetText() == HISTORY_SEARCH_PLACEHOLDER then
        box:SetText("")
      else
        box:HighlightText()
      end
      UpdateHistorySearchColor(box)
    end)
    searchBox:SetScript("OnEditFocusLost", function(box)
      box.historyFocused = false
      if box:GetText() == "" then
        box:SetText(HISTORY_SEARCH_PLACEHOLDER)
        box:SetCursorPosition(0)
      end
      UpdateHistorySearchColor(box)
    end)
    searchBox:SetScript("OnTextChanged", function(box)
      -- Guards against the two programmatic SetText(placeholder) calls
      -- above (initial creation, and on blur-while-empty) being mistaken
      -- for a real query -- box.historyFocused is already false by the
      -- time either of those fires.
      if not box.historyFocused then return end
      window.historySearchQuery = box:GetText()
      GUI:RefreshHistoryWindow(window)
    end)
    window.historySearchBox = searchBox

    -- Rows recorded with no zone (entry.z == nil) -- see RefreshHistoryWindow's
    -- filter comment. On by default: a whole run of real raid awards was
    -- recorded without a zone (pre-z rows, awards handed out after leaving
    -- the instance, and 6.8.7-6.8.8's add-path stamp bug), and those rows
    -- can't be re-zoned after the fact. Untick for strict raid-only. Sits
    -- above the search box -- the toolbar row below is already at the
    -- window's minimum width.
    local unzonedCheck = AceGUI:Create("CheckBox")
    unzonedCheck:SetLabel("Show unzoned")
    unzonedCheck:SetWidth(130)
    unzonedCheck.frame:SetParent(content)
    unzonedCheck.frame:ClearAllPoints()
    unzonedCheck.frame:SetPoint("BOTTOMLEFT", searchBox, "TOPLEFT", -4, 2)
    unzonedCheck:SetValue(AQLoot:GetPref("HistoryShowUnzoned", true) and true or false)
    unzonedCheck:SetCallback("OnValueChanged", function(_, _, value)
      AQLoot:SetPref("HistoryShowUnzoned", value and true or false)
      GUI:RefreshHistoryWindow(window)
    end)
    unzonedCheck.frame:Show()
    window.historyUnzonedCheck = unzonedCheck

    -- RCLC-style per-day filter -- "All Days" (value "") plus every
    -- calendar day actually represented in history, newest first. Options
    -- are rebuilt on every refresh (GUI:RefreshHistoryWindow) since the set
    -- of days present can grow as new awards land.
    local dayDropdown = AceGUI:Create("Dropdown")
    dayDropdown.frame:SetParent(content)
    dayDropdown:SetPoint("LEFT", searchBox, "RIGHT", 10, 0)
    dayDropdown:SetWidth(120)
    dayDropdown:SetText("All Days")
    dayDropdown:SetCallback("OnValueChanged", function(_, _, value)
      window.historySelectedDay = value ~= "" and value or nil
      GUI:RefreshHistoryWindow(window)
    end)
    window.historyDayDropdown = dayDropdown

    local clearButton = self:CreateSkinnableButton(content, "Clear History")
    clearButton:SetSize(120, 22)
    clearButton:SetPoint("LEFT", dayDropdown.frame, "RIGHT", 10, 0)
    clearButton:SetScript("OnClick", function()
      StaticPopupDialogs["AQLOOT_CLEAR_HISTORY"] = StaticPopupDialogs["AQLOOT_CLEAR_HISTORY"] or {
        text = "Permanently erase all recorded loot history for this character?",
        button1 = ACCEPT or "Accept",
        button2 = DECLINE or "Cancel",
        OnAccept = function()
          AQLoot.History:Clear()
          GUI:RefreshHistoryWindow(window)
        end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
        preferredIndex = 3,
      }
      StaticPopup_Show("AQLOOT_CLEAR_HISTORY")
    end)

    -- Manual catch-up for a missed award (disconnect, late join) -- never
    -- automatic, see Core/History.lua's sync-request flow. Opens a
    -- date-picker menu of every session on record locally (newest first)
    -- and syncs whichever one is picked (GUI:ShowContextMenu).

    local syncButton = self:CreateSkinnableButton(content, "Sync History")
    syncButton:SetSize(120, 22)
    syncButton:SetPoint("LEFT", clearButton, "RIGHT", 10, 0)
    syncButton:SetScript("OnClick", function()
      local sessions = AQLoot.History:GetSyncableSessions()
      if #sessions == 0 then
        AQLoot:Info("History: no session on record to sync.")
        return
      end

      local menu = {
        { text = "Sync loot history from...", isTitle = true, notCheckable = true },
      }
      for _, sessionEpoch in ipairs(sessions) do
        menu[#menu + 1] = {
          text = date and date("%m/%d/%y %H:%M", sessionEpoch) or tostring(sessionEpoch),
          notCheckable = true,
          func = function()
            CloseDropDownMenus()
            AQLoot.History:RequestSync(sessionEpoch)
          end,
        }
      end

      AQLoot.GUI:ShowContextMenu(syncButton, menu)
    end)

    -- Backfill for an award that never went through AQLoot's real assign
    -- flow at all (missed while the addon glitched, distributed entirely
    -- outside the addon) -- see GUI:ShowManualHistoryEntryDialog and
    -- History:RecordManualAward.
    local addEntryButton = self:CreateSkinnableButton(content, "Add Entry")
    addEntryButton:SetSize(100, 22)
    addEntryButton:SetPoint("LEFT", syncButton, "RIGHT", 10, 0)
    addEntryButton:SetScript("OnClick", function()
      GUI:ShowManualHistoryEntryDialog(window)
    end)

    local headerRow = CreateFrame("Frame", nil, content)
    headerRow:SetPoint("TOPLEFT", searchBox, "BOTTOMLEFT", -6, -8)
    headerRow:SetPoint("RIGHT", content, "RIGHT", -6, 0)
    headerRow:SetHeight(20)
    local hx = 0
    window.historyHeaderButtons = {}
    for _, column in ipairs(HISTORY_COLUMNS) do
      local button = CreateHistoryHeaderButton(headerRow, column, window)
      button:SetPoint("LEFT", hx, 0)
      headerRow:SetWidth((hx or 0) + column.width)
      hx = hx + column.width
      window.historyHeaderButtons[column.key] = button
    end

    local scroll = AceGUI:Create("ScrollFrame")
    scroll:SetLayout("List")
    scroll.frame:SetParent(content)
    scroll.frame:SetPoint("TOPLEFT", headerRow, "BOTTOMLEFT", 0, -4)
    scroll.frame:SetPoint("BOTTOMRIGHT", content, "BOTTOMRIGHT", -6, 6)
    scroll.frame:Show()
    window.historyScroll = scroll
  end

  window.frame:Show()
  self:RefreshHistoryWindow(window)
end

function GUI:RefreshHistoryWindow(window)
  if not window or not window.historyScroll then return end

  for _, column in ipairs(HISTORY_COLUMNS) do
    local button = window.historyHeaderButtons[column.key]
    local indicator = ""
    if window.historySortColumn == column.key then
      indicator = window.historySortAscending and " ^" or " v"
    end
    button.text:SetText(column.label..indicator)
  end

  -- Display-only filter: only progression-raid loot belongs in this view
  -- (5-mans never get entry.z set at all; a raid can be explicitly
  -- excluded -- see HISTORY_EXCLUDED_RAID_MAP_IDS).
  -- Nothing is deleted from the underlying data.
  --
  -- entry.z == nil is ambiguous: a real 5-man award, but also an entry
  -- recorded before this filter existed, synced from a peer without a `z`
  -- value, awarded after leaving the instance (pre-6.8.7), or added through
  -- a path that missed the add-time stamp (6.8.7-6.8.8). Far more real raid
  -- awards landed in that bucket than 5-man ones, so they're shown unless
  -- the viewer unticks "Show unzoned" (HistoryShowUnzoned pref, default on).
  -- A row WITH a zone is still filtered strictly against the exclusions.
  --
  -- entry.m (manually logged via the Add Entry dialog) bypasses this
  -- filter entirely, exclusions included -- there's no zone to check in
  -- the first place, and a human already vouched for the award being real
  -- raid loot when they typed it in.
  local showUnzoned = AQLoot:GetPref("HistoryShowUnzoned", true)
  local allEntries = AQLoot.History:GetEntries()
  local entries = {}
  for _, entry in ipairs(allEntries) do
    local zoneOk
    if entry.z then
      zoneOk = not HISTORY_EXCLUDED_RAID_MAP_IDS[entry.z]
    else
      zoneOk = showUnzoned
    end
    -- No winner = reopened and not (yet) re-awarded (History:RecordReopen)
    -- -- the drop is kept, but it isn't an award to show.
    if entry.w ~= nil and (entry.m or zoneOk) then
      entries[#entries + 1] = entry
    end
  end

  -- Rebuild the day dropdown's options from every entry on record (not the
  -- filtered set below) -- newest day first, "All Days" always pinned at
  -- the top. Re-set on every refresh since new awards can add a new day.
  if window.historyDayDropdown then
    local dayList, dayOrder, seenDays = { [""] = "All Days" }, { "" }, {}
    for _, entry in ipairs(entries) do
      local dayKey = HistoryDayKey(entry)
      if not seenDays[dayKey] then
        seenDays[dayKey] = true
        dayList[dayKey] = HistoryDayLabel(dayKey)
        dayOrder[#dayOrder + 1] = dayKey
      end
    end
    table.sort(dayOrder, function(a, b)
      if a == "" then return true end
      if b == "" then return false end
      return a > b
    end)
    window.historyDayDropdown:SetList(dayList, dayOrder)
    window.historyDayDropdown:SetValue(window.historySelectedDay or "")
  end

  -- A query wrapped in "double quotes" is an exact match against the whole
  -- field rather than a substring search -- e.g. "rk" matches only a field
  -- that IS "rk", not one that merely contains it (like "Rknpriest").
  local rawQuery = window.historySearchQuery or ""
  local trimmedQuery = rawQuery:match("^%s*(.-)%s*$")
  local exactQuery = #trimmedQuery >= 2 and trimmedQuery:sub(1, 1) == '"' and trimmedQuery:sub(-1) == '"'
  if exactQuery then trimmedQuery = trimmedQuery:sub(2, -2) end
  local query = string.lower(trimmedQuery)

  local function FieldMatches(value)
    if not value or value == "" then return false end
    value = string.lower(value)
    if exactQuery then return value == query end
    return string.find(value, query, 1, true) ~= nil
  end

  local rows = {}
  for _, entry in ipairs(entries) do
    if not window.historySelectedDay or HistoryDayKey(entry) == window.historySelectedDay then
      local item = ResolveHistoryItem(window, entry)
      local matches = query == ""
        or FieldMatches(item and item.name)
        or FieldMatches(entry.w)
        or FieldMatches(HistoryClassName(entry))
      if matches then
        rows[#rows + 1] = { entry = entry, item = item }
      end
    end
  end

  local column = window.historySortColumn
  local ascending = window.historySortAscending
  table.sort(rows, function(a, b)
    local va, vb = HistorySortValue(column, a.entry, a.item), HistorySortValue(column, b.entry, b.item)
    if va == vb then return false end
    if ascending then return va < vb end
    return va > vb
  end)

  window.historyScroll:ReleaseChildren()
  -- Always start a refresh unpaused -- a prior refresh's chunked row build
  -- (below) can be superseded mid-flight by this one and abort without
  -- ever reaching its own ResumeLayout call, which would otherwise leave
  -- the scroll frame permanently stuck paused for whichever refresh
  -- happens to finish next (e.g. the empty-results branch immediately
  -- below, which never re-pauses/resumes on its own).
  window.historyScroll:ResumeLayout()

  if #rows == 0 then
    local empty = AceGUI:Create("Label")
    empty:SetFullWidth(true)
    empty:SetText(#entries == 0 and "\n|cffb8bec9No loot history yet.|r"
      or "\n|cffb8bec9No results match your search.|r")
    empty:SetJustifyH("CENTER")
    window.historyScroll:AddChild(empty)
  else
    -- Row-frame pooling across refreshes was reverted (2026-09-04) -- it
    -- caused a real rendering regression (blank gaps between rows) that
    -- wasn't worth chasing blind through AceGUI's SimpleGroup recycling
    -- internals. This still rebuilds each row's frame tree fresh every
    -- refresh (known-correct), but fixes the other real cost: AceGUI's
    -- Container:AddChild calls self:DoLayout() on EVERY single call
    -- (AceGUI-3.0.lua), so adding N rows one at a time is O(n^2) worth of
    -- relayout, not O(n) -- PauseLayout/ResumeLayout defers all of that to
    -- one single layout pass at the end, same pattern AceGUI's own Table
    -- layout uses internally for exactly this reason.
    --
    -- On top of that, the whole build is chunked across ticks (C_Timer)
    -- instead of one long synchronous loop, so opening the window is never
    -- gated on building every row before anything appears -- the first
    -- chunk (and the window itself) shows immediately, the rest streams in
    -- a few rows at a time. window.historyRefreshGeneration guards against
    -- a stale in-flight chunk build continuing to add rows after a NEWER
    -- refresh (a keystroke, a sort click, this window closing) has already
    -- superseded it.
    window.historyRefreshGeneration = (window.historyRefreshGeneration or 0) + 1
    local generation = window.historyRefreshGeneration
    local ROWS_PER_CHUNK = 25

    window.historyScroll:PauseLayout()

    local function BuildChunk(startIndex)
      if window.historyRefreshGeneration ~= generation then return end
      if not window.frame or not window.frame:IsShown() then return end

      local endIndex = math.min(startIndex + ROWS_PER_CHUNK - 1, #rows)
      for i = startIndex, endIndex do
        local row = rows[i]
        local rowFrame = CreateHistoryRow(nil)
        UpdateHistoryRow(rowFrame, i, row.entry, row.item)

        local widget = AceGUI:Create("SimpleGroup")
        -- Fixed width, NOT SetFullWidth("fill") -- a "fill" child makes the
        -- ScrollFrame's List layout call child:SetWidth()+child:DoLayout()
        -- on EVERY row on every single relayout pass. The ScrollFrame's
        -- inner content frame is anchored to stretch with the visible
        -- viewport, so during a live window resize-drag its OnSizeChanged
        -- (and therefore a full relayout of all rows) fires on every
        -- rendered tick -- 20 rows each doing SetWidth -> OnWidthSet ->
        -- another nested content resize -> another DoLayout, many times a
        -- second, is what was tanking FPS while dragging the resize
        -- handle. Columns are fixed-width already (HISTORY_COLUMNS), so
        -- rows never needed to track window width in the first place -- a
        -- static width sidesteps the whole cascade.
        widget:SetWidth(HISTORY_ROW_WIDTH)
        widget:SetHeight(HISTORY_ROW_HEIGHT)
        widget.noAutoHeight = true
        -- AceGUI recycles SimpleGroup frames across Acquire/Release cycles,
        -- but has no idea about rowFrame -- a plain (non-AceGUI) frame
        -- manually parented onto widget.frame below. Without this, a prior
        -- refresh's leftover rowFrame stays attached to the same recycled
        -- frame, rendering underneath/behind the new one.
        if widget.frame.historyRowFrame then
          widget.frame.historyRowFrame:Hide()
          widget.frame.historyRowFrame:SetParent(nil)
        end
        rowFrame:SetParent(widget.frame)
        rowFrame:SetAllPoints(widget.frame)
        rowFrame:Show()
        widget.frame.historyRowFrame = rowFrame
        window.historyScroll:AddChild(widget)
      end

      if endIndex < #rows then
        C_Timer.After(0, function() BuildChunk(endIndex + 1) end)
      else
        window.historyScroll:ResumeLayout()
        window.historyScroll:DoLayout()
      end
    end

    BuildChunk(1)
  end

  local retentionDays = AQLoot.History:GetRetentionDays() or 60
  window:SetStatusText(string.format(
    "%d shown of %d total  \194\183  keeping %d days",
    #rows, #entries, retentionDays
  ))
end

-- Backfill entry point for an award that never went through AQLoot's real
-- assign flow (see History:RecordManualAward's own comment for why). Reuses
-- Autobid:ShowImportDialog's choice of a raw AceGUI Frame rather than
-- GUI:CreateWindow's persisted/resizable chrome -- this is a small
-- transient popup, not a window worth remembering size/position for.
function GUI:ShowManualHistoryEntryDialog(historyWindow)
  local window = self.manualHistoryWindow
  if not window then
    window = AceGUI:Create("Frame")
    window:SetTitle("Add History Entry")
    window:SetLayout("Flow")
    window:SetWidth(360)
    window:SetHeight(260)
    window:EnableResize(false)

    local status = window.frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    status:SetPoint("TOPLEFT", window.frame, "TOPLEFT", 17, -30)
    status:SetPoint("RIGHT", window.frame, "RIGHT", -17, 0)
    status:SetJustifyH("LEFT")
    status:SetTextColor(1, 0.82, 0)
    window.status = status

    local linkLabel = window.frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    linkLabel:SetPoint("TOPLEFT", status, "BOTTOMLEFT", 0, -14)
    linkLabel:SetText("Item link (shift-click to paste):")
    linkLabel:SetTextColor(0.9, 0.9, 0.9)

    local linkBox = self:CreateSkinnableEditBox(window.content)
    linkBox:SetPoint("TOPLEFT", linkLabel, "BOTTOMLEFT", 0, -4)
    linkBox:SetPoint("RIGHT", window.frame, "RIGHT", -17, 0)
    linkBox:SetHeight(20)
    linkBox:SetAutoFocus(false)
    window.linkBox = linkBox

    -- Same context-menu roster-picker pattern as
    -- Master:ShowItemHolderMenu -- gets class for free via
    -- Identity:Resolve at record time, no separate class field needed.
    local winnerButton = self:CreateSkinnableButton(window.content, "Winner: (none)")
    winnerButton:SetSize(280, 22)
    winnerButton:SetPoint("TOPLEFT", linkBox, "BOTTOMLEFT", 0, -14)
    window.winnerButton = winnerButton
    winnerButton:SetScript("OnClick", function()
      local candidates = {}
      AQLoot.Identity:ForEachRoster(function(_, entry)
        if entry and entry.fullName then candidates[#candidates + 1] = entry end
      end)
      table.sort(candidates, function(a, b)
        return (a.shortName or a.fullName) < (b.shortName or b.fullName)
      end)
      if #candidates == 0 then
        AQLoot:Info("No raid roster available to pick a winner from.")
        return
      end

      local menu = { { text = "Winner", isTitle = true, notCheckable = true } }
      for _, candidate in ipairs(candidates) do
        local candidateName = candidate.fullName
        menu[#menu + 1] = {
          text = candidate.shortName or candidateName,
          notCheckable = true,
          func = function()
            CloseDropDownMenus()
            window.selectedWinner = candidateName
            winnerButton:SetText("Winner: "..(candidate.shortName or candidateName))
          end,
        }
      end

      AQLoot.GUI:ShowContextMenu(winnerButton, menu)
    end)

    local deCheck = AceGUI:Create("CheckBox")
    deCheck:SetLabel("Disenchanted")
    deCheck.frame:SetParent(window.content)
    deCheck.frame:ClearAllPoints()
    deCheck.frame:SetPoint("TOPLEFT", winnerButton, "BOTTOMLEFT", -4, -8)
    deCheck.frame:Show()
    window.deCheck = deCheck

    local submitButton = self:CreateSkinnableButton(window.content, "Add Entry")
    submitButton:SetSize(120, 22)
    submitButton:SetPoint("BOTTOMLEFT", window.frame, "BOTTOMLEFT", 17, 17)
    submitButton:SetScript("OnClick", function()
      self:HandleManualHistorySubmit(window)
    end)
    window.submitButton = submitButton

    self.manualHistoryWindow = window
  end

  window.historyWindow = historyWindow
  window.selectedWinner = nil
  window.winnerButton:SetText("Winner: (none)")
  window.linkBox:SetText("")
  window.deCheck:SetValue(false)
  window.status:SetText("Shift-click an item link into the box, pick the winner, then Add Entry.")
  window.status:SetTextColor(1, 0.82, 0)
  window:Show()
end

-- Resolve-everything-then-commit, same discipline as Autobid:
-- ResolveAndCommitImport -- reject the whole submission on any missing
-- piece rather than writing a partial/malformed history row.
function GUI:HandleManualHistorySubmit(window)
  local text = window.linkBox:GetText() or ""
  local itemId = AQLoot.Protocol:ExtractItemId(text)
  if not itemId then
    window.status:SetText("That doesn't look like an item link -- shift-click an item into the box.")
    window.status:SetTextColor(1, 0.3, 0.3)
    return
  end

  local winner = window.selectedWinner
  if not winner then
    window.status:SetText("Pick a winner first.")
    window.status:SetTextColor(1, 0.3, 0.3)
    return
  end

  local reason = window.deCheck:GetValue() and AQLoot.Protocol.ASSIGNMENT.DISENCHANT
    or AQLoot.Protocol.ASSIGNMENT.STANDARD
  AQLoot.History:RecordManualAward(text, winner, reason)

  window:Hide()
  local historyWindow = window.historyWindow
  if historyWindow and historyWindow.frame and historyWindow.frame:IsShown() then
    self:RefreshHistoryWindow(historyWindow)
  end
end

function GUI:ShowLogWindow(log)
  if not log then return end

  local name = log.name:gsub("%s+", "")
  local window = _G[name] or AceGUI:Create("Frame")
  window:SetTitle(log.name)
  window:SetLayout("Fill")
  window:SetWidth(800)
  window:SetHeight(400)

  local backdrop = {
    bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
    edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
    tile = true, tileSize = 32, edgeSize = 32,
    insets = { left = 8, right = 8, top = 8, bottom = 8 }
  }
  window.frame:SetBackdrop(backdrop)
  window.frame:SetBackdropColor(0, 0, 0, 1)

  if not window.editBox then
    local editBox = AceGUI:Create("MultiLineEditBox")
    editBox:SetLabel(nil)
    editBox.button:Hide()

    window:AddChild(editBox)
    window.editBox = editBox
  end

  window.editBox:SetText(log:Dump())

  if not _G[name] then
    table.insert(UISpecialFrames, name)
  end
  _G[name] = window

  window:Show()

  window.editBox:SetFocus()
  window.editBox:HighlightText(0, -1)
end

-- Table

function GUI:CreateTable()
  local table = AceGUI:Create("ScrollFrame")
  table:SetLayout("List")

  -- Add inheritence from Table
  local meta = getmetatable(table)
  setmetatable(table, {
    __index = function(t, k)
      return Table[k] or meta.__index[k]
    end
  })

  table.rows = {}

  return table
end

-- string, number, any, function(row, data)
function Table:CreateRow(className, index, data, config)
  self:DeleteRowAtIndex(index)

  local row = AceGUI:Create(className)
  if not row then
    AQLoot:Error("Table failed to create row of unknown type '"..className.."'")
    return
  end

  row:SetFullWidth(true)

  local rowInfo = row:GetUserDataTable()
  rowInfo.className = className
  rowInfo.table = self
  rowInfo.config = config

  row:SetCallback("OnRelease", function()
    if rowInfo.data and rowInfo.data.UnregisterCallback then
      rowInfo.data:UnregisterCallback(AQLoot.MESSAGE.ON_CHANGE)
    end
  end)

  self.rows[index] = row
  self:ReloadRowAtIndex(index, data)

  local sibling = nil
  for i, r in pairs(self.rows) do
    if i > index then
      sibling = r
      break
    end
  end

  self:AddChild(row, sibling)

  return row
end

function Table:ReloadRow(row, data)
  for index, it in pairs(self.rows) do
    if it == row then
      self:ReloadRowAtIndex(index, data)
      break
    end
  end
end

function Table:ReloadRowAtIndex(index, data)
  local row = self.rows[index]
  if not row then return end

  local rowInfo = row:GetUserDataTable()

  if rowInfo.data and rowInfo.data.UnregisterCallback then
    rowInfo.data:UnregisterCallback(AQLoot.MESSAGE.ON_CHANGE)
  end

  rowInfo.data = data or rowInfo.data

  if rowInfo.data and rowInfo.data.RegisterCallback then
    rowInfo.data:RegisterCallback(AQLoot.MESSAGE.ON_CHANGE, function()
      if rowInfo.table then rowInfo.table:ReloadRow(row) end
    end)
  end

  if rowInfo.config then
    rowInfo.config(row, rowInfo.data)
  end
end

function Table:DeleteRowAtIndex(index)
  local row = self.rows[index]
  self.rows[index] = nil

  if not row then return end
  row:Release()

  for i = 1, #self.children do
    if self.children[i] == row then
      table.remove(self.children, i)
      break
    end
  end

  self:DoLayout()
end

function Table:GetRowCount()
  local count = 0
  for _ in pairs(self.rows) do
    count = count + 1
  end
  return count
end

function Table:Clear()
  for index, row in pairs(self.rows) do
    row:Release()
    self.rows[index] = nil
  end
  self.children = {}
end

-- Confirmation Dialog

-- Only one StaticPopup slot is ever shown for this template at a time (see
-- below) -- if several officers request to view the same session close
-- together, a second/third simultaneous request used to race for the same
-- popup slot and could go unshown entirely, leaving that requester hung on
-- "waiting for permission" forever with no dialog ever appearing for the
-- host to approve. Now every request is queued and shown one at a time,
-- advancing to the next pending sender whenever the current one resolves.
local ConfirmationData = {} -- sender -> { onAccept, onCancel }
local ConfirmationQueue = {} -- ordered list of senders awaiting their turn
local ActiveConfirmationSender = nil

local function AdvanceViewConfirmationQueue()
  while not ActiveConfirmationSender do
    local nextSender = table.remove(ConfirmationQueue, 1)
    if not nextSender then return end
    if ConfirmationData[nextSender] then
      GUI:DisplayViewConfirmation(nextSender)
    end
  end
end

function GUI:DisplayViewConfirmation(sender)
  ActiveConfirmationSender = sender
  local dialog = StaticPopup_Show("RQ_LOOT_VIEW_CONFIRMATION", sender)
  if not dialog then
    -- Only one request is ever active at a time now, so this shouldn't
    -- normally happen -- but don't leave the requester hung if it does.
    self:ResolveViewConfirmation(sender)
    return
  end
  dialog.data = { sender = sender }
end

function GUI:ResolveViewConfirmation(sender)
  ConfirmationData[sender] = nil
  if ActiveConfirmationSender == sender then
    ActiveConfirmationSender = nil
  end
  AdvanceViewConfirmationQueue()
end

StaticPopupDialogs["RQ_LOOT_VIEW_CONFIRMATION"] = {
  text = "[AntiquityLoot]\n%s is requesting access to view bids in your session.",
  button1 = ACCEPT,
  button2 = DECLINE,
  OnAccept = function(_, data)
    local entry = data.sender and ConfirmationData[data.sender]
    if entry and entry.onAccept then entry.onAccept() end
  end,
  OnCancel = function(_, data)
    local entry = data.sender and ConfirmationData[data.sender]
    if entry and entry.onCancel then entry.onCancel() end
  end,
  -- Fires after OnAccept/OnCancel too (closing the popup always hides it) --
  -- ResolveViewConfirmation only needs to run once per sender either way,
  -- and this is the one path that reliably fires regardless of *how* the
  -- popup closed (button click or Escape), so queue advancement lives here.
  OnHide = function(_, data)
    if data.sender then GUI:ResolveViewConfirmation(data.sender) end
  end,
  timeout = 0,
  whileDead = true,
  hideOnEscape = true,
  preferredIndex = 3,
}

function GUI:ShowViewConfirmation(sender, onAccept, onCancel)
  ConfirmationData[sender] = { onAccept = onAccept, onCancel = onCancel }

  if ActiveConfirmationSender == sender then
    -- Already showing for this sender -- callbacks above are refreshed,
    -- nothing else to do.
    return
  end

  if ActiveConfirmationSender then
    for _, queuedSender in ipairs(ConfirmationQueue) do
      if queuedSender == sender then return end
    end
    ConfirmationQueue[#ConfirmationQueue + 1] = sender
    return
  end

  self:DisplayViewConfirmation(sender)
end

function GUI:HideViewConfirmation(sender)
  if not sender then return end
  ConfirmationData[sender] = nil
  for i, queuedSender in ipairs(ConfirmationQueue) do
    if queuedSender == sender then
      table.remove(ConfirmationQueue, i)
      break
    end
  end
  if ActiveConfirmationSender == sender then
    StaticPopup_Hide("RQ_LOOT_VIEW_CONFIRMATION")
  end
end

-- Opens a context menu at the cursor from a flat entry list:
-- { text = ..., isTitle = true } for the heading, { text = ..., func = ... }
-- for each choice.
function GUI:ShowContextMenu(owner, entries)
  MenuUtil.CreateContextMenu(owner, function(_, rootDescription)
    for _, entry in ipairs(entries) do
      if entry.isTitle then
        rootDescription:CreateTitle(entry.text)
      else
        rootDescription:CreateButton(entry.text, entry.func)
      end
    end
  end)
end
