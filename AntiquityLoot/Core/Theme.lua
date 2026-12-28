local RqLoot = LibStub("AceAddon-3.0"):GetAddon("RqLoot")

local Theme = {}
RqLoot.Theme = Theme

local LCG = LibStub and LibStub("LibCustomGlow-1.0", true)
local WHITE = "Interface\\Buttons\\WHITE8x8"
local DEFAULT_FONT_PATH = "Fonts\\FRIZQT__.TTF"
local BUNDLED_EXPRESSWAY = "Interface\\AddOns\\AntiquityLoot\\Assets\\Fonts\\Expressway.ttf"

local function ResolveFontPath()
  -- 1. Check bundled Expressway.ttf if present in Assets\Fonts\
  local testFrame = CreateFrame and CreateFrame("Frame")
  local testFs = testFrame and testFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  if testFs and testFs.SetFont then
    local ok, loaded = pcall(testFs.SetFont, testFs, BUNDLED_EXPRESSWAY, 11, "")
    if ok and loaded then
      return BUNDLED_EXPRESSWAY
    end
  end
  -- 2. Check LibSharedMedia-3.0 (ElvUI / Details! / SharedMediaAdditionalFonts)
  local LSM = LibStub and LibStub("LibSharedMedia-3.0", true)
  if LSM and LSM.Fetch then
    local lsmPath = LSM:Fetch("font", "Expressway", true)
    if lsmPath and lsmPath ~= "" then
      return lsmPath
    end
  end
  -- 3. Fallback to Blizzard default
  return DEFAULT_FONT_PATH
end

local FONT_PATH = ResolveFontPath()
local CLASS_ICON_TEX = "Interface\\GLUES\\CHARACTERCREATE\\UI-CHARACTERCREATE-CLASSES"

-- Modern dark slate + teal accent palette (matches GUI.lua's signature teal).
Theme.COLORS = {
  bgShell      = { 0.043, 0.051, 0.071, 0.96 }, -- #0B0D12
  bgHeader     = { 0.055, 0.067, 0.094, 0.98 }, -- #0E1118
  bgCard       = { 0.071, 0.086, 0.122, 0.94 }, -- #12161F
  bgCardHover  = { 0.102, 0.125, 0.176, 0.96 }, -- #1A202D
  bgInput      = { 0.025, 0.030, 0.042, 0.98 },
  bgPillOff    = { 0.10, 0.12, 0.16, 0.90 },
  bgPillOn     = { 0.11, 0.28, 0.29, 0.95 },
  border       = { 0.20, 0.25, 0.32, 0.90 },
  borderStrong = { 0.62, 0.86, 0.87, 0.85 }, -- signature teal
  textPrimary  = { 0.93, 0.95, 0.97 },
  textMuted    = { 0.62, 0.67, 0.74 },
  textDim      = { 0.45, 0.50, 0.56 },
  accent       = { 0.62, 0.86, 0.87 },
  unique       = { 0.20, 0.86, 0.45 },
  tied         = { 0.98, 0.78, 0.22 },
  unlisted     = { 0.32, 0.68, 0.98 },
  assigned     = { 0.48, 0.52, 0.58 },
  danger       = { 0.95, 0.35, 0.35 },
  winnerRowBg  = { 0.08, 0.24, 0.16, 0.55 },
}

Theme.WHITE = WHITE
Theme.FONT_PATH = FONT_PATH

function Theme:ApplyBackdrop(frame, bgColor, borderColor, edgeSize)
  if not frame or not frame.SetBackdrop then return end
  frame:SetBackdrop({
    bgFile = WHITE,
    edgeFile = WHITE,
    tile = false,
    edgeSize = edgeSize or 1,
    insets = { left = 1, right = 1, top = 1, bottom = 1 },
  })
  local bg = bgColor or self.COLORS.bgShell
  local bd = borderColor or self.COLORS.border
  frame:SetBackdropColor(bg[1], bg[2], bg[3], bg[4] or 1)
  frame:SetBackdropBorderColor(bd[1], bd[2], bd[3], bd[4] or 1)
end

function Theme:GetFontPath()
  -- Re-check lazily in case LibSharedMedia registers Expressway after our addon loads
  if FONT_PATH == DEFAULT_FONT_PATH then
    local resolved = ResolveFontPath()
    if resolved and resolved ~= DEFAULT_FONT_PATH then
      FONT_PATH = resolved
      self.FONT_PATH = resolved
    end
  end
  return FONT_PATH
end

function Theme:CreateFontString(parent, size, color, flags, justify)
  local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  local fontPath = self:GetFontPath()
  local ok, loaded = false, false
  if fs.SetFont then
    ok, loaded = pcall(fs.SetFont, fs, fontPath, size or 11, flags or "")
  end
  if (not ok or not loaded) and fs.SetFont then
    pcall(fs.SetFont, fs, DEFAULT_FONT_PATH, size or 11, flags or "")
  end
  local c = color or self.COLORS.textPrimary
  fs:SetTextColor(c[1], c[2], c[3], c[4] or 1)
  if justify then fs:SetJustifyH(justify) end
  return fs
end

function Theme:CreateAccentBar(parent, r, g, b, width)
  local bar = parent:CreateTexture(nil, "ARTWORK")
  bar:SetColorTexture(r, g, b, 0.95)
  bar:SetWidth(width or 3)
  bar:SetPoint("TOPLEFT", 1, -1)
  bar:SetPoint("BOTTOMLEFT", 1, 1)
  return bar
end

function Theme:CreateCroppedIcon(parent, item, size)
  local s = size or 28
  local holder = CreateFrame("Frame", nil, parent, "BackdropTemplate")
  holder:SetSize(s + 2, s + 2)
  local q = item and item.quality
  if not q and item and item.link and GetItemInfo then
    local _, _, infoQ = GetItemInfo(item.link)
    q = infoQ
  end
  local qc = q and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
  local br, bg, bb = self.COLORS.border[1], self.COLORS.border[2], self.COLORS.border[3]
  if qc then br, bg, bb = qc.r, qc.g, qc.b end
  self:ApplyBackdrop(holder, { 0, 0, 0, 0.95 }, { br, bg, bb, 0.95 }, 1)

  local tex = holder:CreateTexture(nil, "ARTWORK")
  tex:SetPoint("TOPLEFT", 1, -1)
  tex:SetPoint("BOTTOMRIGHT", -1, 1)
  tex:SetTexCoord(0.07, 0.93, 0.07, 0.93)
  local texture = item and (item.texture or item.icon)
  if not texture and item and item.link then
    if GetItemIcon then texture = GetItemIcon(item.link) end
    if not texture and GetItemInfo then texture = select(10, GetItemInfo(item.link)) end
  end
  tex:SetTexture(texture or "Interface\\Icons\\INV_Misc_QuestionMark")
  holder.icon = tex
  return holder
end

function Theme:CreateClassIcon(parent, classFile, size)
  local s = size or 13
  local tex = parent:CreateTexture(nil, "ARTWORK")
  tex:SetSize(s, s)
  local coords = classFile and CLASS_ICON_TCOORDS and CLASS_ICON_TCOORDS[classFile]
  if coords then
    tex:SetTexture(CLASS_ICON_TEX)
    tex:SetTexCoord(coords[1] + 0.02, coords[2] - 0.02, coords[3] + 0.02, coords[4] - 0.02)
  else
    tex:SetTexture("Interface\\Icons\\INV_Misc_QuestionMark")
    tex:SetTexCoord(0.08, 0.92, 0.08, 0.92)
  end
  return tex
end

function Theme:CreateFlatButton(parent, text, width, height, opts)
  opts = opts or {}
  local btn = CreateFrame("Button", nil, parent, "BackdropTemplate")
  btn:SetSize(width or 100, height or 24)
  local bg = opts.bg or { 0.11, 0.14, 0.19, 0.96 }
  local bgHover = opts.bgHover or { 0.16, 0.21, 0.28, 0.98 }
  local bd = opts.border or self.COLORS.border
  local bdHover = opts.borderHover or self.COLORS.borderStrong
  self:ApplyBackdrop(btn, bg, bd, 1)

  local label = self:CreateFontString(btn, opts.fontSize or 11, opts.textColor or self.COLORS.textPrimary, "", "CENTER")
  label:SetPoint("CENTER", 0, 0)
  label:SetText(text or "")
  btn.text = label
  btn.SetText = function(_, t) label:SetText(t or "") end
  btn.GetText = function() return label:GetText() end

  btn._themeBg = bg
  btn._themeBgHover = bgHover
  btn._themeBd = bd
  btn._themeBdHover = bdHover

  btn:SetScript("OnEnter", function(selfBtn)
    selfBtn:SetBackdropColor(selfBtn._themeBgHover[1], selfBtn._themeBgHover[2], selfBtn._themeBgHover[3], selfBtn._themeBgHover[4] or 1)
    selfBtn:SetBackdropBorderColor(selfBtn._themeBdHover[1], selfBtn._themeBdHover[2], selfBtn._themeBdHover[3], selfBtn._themeBdHover[4] or 1)
    if selfBtn._onEnterExtra then selfBtn._onEnterExtra(selfBtn) end
  end)
  btn:SetScript("OnLeave", function(selfBtn)
    selfBtn:SetBackdropColor(selfBtn._themeBg[1], selfBtn._themeBg[2], selfBtn._themeBg[3], selfBtn._themeBg[4] or 1)
    selfBtn:SetBackdropBorderColor(selfBtn._themeBd[1], selfBtn._themeBd[2], selfBtn._themeBd[3], selfBtn._themeBd[4] or 1)
    if selfBtn._onLeaveExtra then selfBtn._onLeaveExtra(selfBtn) end
  end)
  local origSetScript = btn.SetScript
  btn.HookScript = btn.HookScript or origSetScript
  btn.SetTooltipHandlers = function(selfBtn, onEnter, onLeave)
    selfBtn._onEnterExtra = onEnter
    selfBtn._onLeaveExtra = onLeave
  end
  return btn
end

function Theme:CreateTogglePill(parent, text, initialState, onToggle)
  local btn = self:CreateFlatButton(parent, text, 102, 22, { fontSize = 10 })
  btn._checked = initialState and true or false
  local function applyState()
    if btn._checked then
      btn._themeBg = self.COLORS.bgPillOn
      btn._themeBd = self.COLORS.borderStrong
      btn.text:SetTextColor(self.COLORS.accent[1], self.COLORS.accent[2], self.COLORS.accent[3], 1)
    else
      btn._themeBg = self.COLORS.bgPillOff
      btn._themeBd = self.COLORS.border
      btn.text:SetTextColor(self.COLORS.textMuted[1], self.COLORS.textMuted[2], self.COLORS.textMuted[3], 1)
    end
    btn:SetBackdropColor(btn._themeBg[1], btn._themeBg[2], btn._themeBg[3], btn._themeBg[4] or 1)
    btn:SetBackdropBorderColor(btn._themeBd[1], btn._themeBd[2], btn._themeBd[3], btn._themeBd[4] or 1)
  end
  applyState()
  btn.SetChecked = function(_, v)
    btn._checked = v and true or false
    applyState()
  end
  btn.GetChecked = function() return btn._checked end
  btn:SetScript("OnClick", function()
    btn._checked = not btn._checked
    applyState()
    if onToggle then onToggle(btn._checked) end
  end)
  return btn
end

function Theme:SkinScrollbar(scrollFrame)
  if not scrollFrame then return end
  local sb = scrollFrame.ScrollBar or (scrollFrame.GetName and scrollFrame:GetName() and _G[scrollFrame:GetName() .. "ScrollBar"])
  if not sb then return end
  if sb.ScrollUpButton then sb.ScrollUpButton:Hide() sb.ScrollUpButton:SetSize(1, 1) end
  if sb.ScrollDownButton then sb.ScrollDownButton:Hide() sb.ScrollDownButton:SetSize(1, 1) end
  local name = sb.GetName and sb:GetName()
  if name then
    if _G[name .. "ScrollUpButton"] then _G[name .. "ScrollUpButton"]:Hide() end
    if _G[name .. "ScrollDownButton"] then _G[name .. "ScrollDownButton"]:Hide() end
    if _G[name .. "BG"] then _G[name .. "BG"]:Hide() end
    if _G[name .. "Top"] then _G[name .. "Top"]:Hide() end
    if _G[name .. "Bottom"] then _G[name .. "Bottom"]:Hide() end
    if _G[name .. "Middle"] then _G[name .. "Middle"]:Hide() end
  end
  sb:SetWidth(6)
  local thumb = sb.ThumbTexture or (sb.GetThumbTexture and sb:GetThumbTexture())
  if thumb then
    thumb:SetColorTexture(0.32, 0.42, 0.46, 0.78)
    thumb:SetWidth(6)
  end
end

function Theme:SetGlow(frame, enabled, color)
  if not frame or not LCG then return end
  local key = "AntiquityLootGlow"
  if enabled then
    if not frame._aqlGlowActive then
      local c = color or { 0.62, 0.86, 0.87, 0.9 }
      if LCG.PixelGlow_Start then
        pcall(LCG.PixelGlow_Start, frame, c, 8, 0.25, 6, 1.5, 0, 0, false, key)
      end
      frame._aqlGlowActive = true
    end
  else
    if frame._aqlGlowActive then
      if LCG.PixelGlow_Stop then
        pcall(LCG.PixelGlow_Stop, frame, key)
      end
      frame._aqlGlowActive = false
    end
  end
end

function Theme:PlaySoftSound()
  if not PlaySound then return end
  local id = (SOUNDKIT and SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON) or 856
  pcall(PlaySound, id, "SFX")
end
