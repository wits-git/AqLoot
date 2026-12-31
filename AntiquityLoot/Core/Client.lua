local AceGUI = LibStub("AceGUI-3.0")
local AQLoot = LibStub("AceAddon-3.0"):GetAddon("AQLoot")

local Client = {}
Client.__index = Client
AQLoot.Client = Client

-- Distinct RegisterCallback identities for BindOwnedSession's two ADD_ITEM
-- subscriptions -- real CallbackHandler-1.0 keys a registration by whatever
-- `self` it's called with (events[eventname][self] = regfunc), so both
-- registering with self=Client (or via `session:RegisterCallback`, which
-- always makes self=session) would make the second overwrite the first,
-- same collision documented in Master:AttachSessionCallbacks.
local ADD_ITEM_AUTOPASS_KEY = {}
local ADD_ITEM_AUTOBID_KEY = {}

-- Lua APIs
local _G, pairs, ipairs, next, select, setmetatable, tonumber, type = _G, pairs, ipairs, next, select, setmetatable, tonumber, type
local string, table = string, table

-- WoW APIs
local C_Item, C_Timer, GetTime = C_Item, C_Timer, GetTime
local GetInventoryItemLink, GetInventorySlotInfo = GetInventoryItemLink, GetInventorySlotInfo
local INVSLOT_FIRST_EQUIPPED, INVSLOT_LAST_EQUIPPED = INVSLOT_FIRST_EQUIPPED, INVSLOT_LAST_EQUIPPED
local DEFAULT_CHAT_FRAME, ChatTypeInfo = DEFAULT_CHAT_FRAME, ChatTypeInfo

-- Spread each bidder's automatic post-session-start traffic (loot ack,
-- autopass, autobid) across a window instead of every client firing at the
-- same fixed short delay -- the whole raid receiving SESSION_START within
-- the same second or two meant these previously fired in near-lockstep,
-- synchronizing exactly the kind of burst ChatThrottleLib's fair-share/
-- round-robin has to absorb all at once. See ScheduleLootAck/
-- ScheduleAutopass/ScheduleAutobid.
local AUTO_TRIGGER_JITTER_MIN = 1.0
local AUTO_TRIGGER_JITTER_MAX = 5.0
local function RandomAutoTriggerDelay()
  return AUTO_TRIGGER_JITTER_MIN + math.random() * (AUTO_TRIGGER_JITTER_MAX - AUTO_TRIGGER_JITTER_MIN)
end
-- Outbound bid batching: measured (real DEFLATE compression on a
-- representative envelope) at ~88% fewer bytes and ~90% fewer messages for
-- 25 players x 20 items versus one BID_REQUEST per click -- the envelope
-- framing (session ID, command, LibSerialize overhead) is paid once per
-- batch instead of once per item. BID_BATCH_DEBOUNCE catches a normal
-- click-through-the-loot-table burst; BID_BATCH_CEILING bounds how long a
-- slower, steady click cadence can hold a batch open before it's forced out
-- anyway (mirrors the pattern already used for master-side offline
-- resends/late-join invites).
local BID_BATCH_DEBOUNCE = 0.4
local BID_BATCH_CEILING = 2.5

-- Shared with ItemRow.lua's per-row name-width calculation (each row needs
-- to know the window's actual floor, not just "whatever's left" of its own
-- current width, since the window's minWidth is driven by the top row, not
-- the item row -- see ConfigureItemRow/CreateWindow). +25 over the raw
-- 550 floor reserves room for the item table's scrollbar -- AceGUI's stock
-- ScrollFrame shrinks the content area by 20px once a scrollbar appears
-- (3+ items), which otherwise clips the rightmost button (Pass) at the
-- window's minimum width, since that 20px wasn't in the original budget.
-- +28 (was 575) for Pass/Note growing from 28px to 42px (ItemRow.lua, to
-- match the tier buttons) -- that's +14 each added straight to the row's
-- fixed footprint, so the floor has to grow by the same amount or the
-- widened icons clip/bleed past the window's minimum width.
local CLIENT_WINDOW_MIN_WIDTH = 400
-- Caps how wide the window can be dragged, to roughly where the name column
-- (ItemRow.lua's NAME_MIN_WIDTH..NAME_MAX_WIDTH) maxes out, so widening past
-- that doesn't just add pointless trailing blank space after the buttons.
local CLIENT_WINDOW_MAX_WIDTH = 1200

-- CLIENT_WINDOW_MIN_WIDTH is in outer-window space (what SetMinResize/SetWidth
-- take), but ItemRow.lua's LayoutRightControls compares minContainerWidth
-- against the row's own frame width, which is narrower than the window by a
-- fixed, always-present chrome overhead: AceGUI's Frame container insets its
-- content area by 34px (AceGUIContainer-Frame.lua), and the item list's
-- ScrollFrame widget reserves another 20px once its scrollbar is visible
-- (AceGUIContainer-ScrollFrame.lua) -- the same 20px CLIENT_WINDOW_MIN_WIDTH's
-- own comment already budgets for, just on the window side, not the row side.
-- Without subtracting this here, the name column (and the tier buttons that
-- follow its right edge) stays frozen at its minimum until the window is
-- dragged this much past CLIENT_WINDOW_MIN_WIDTH, even though the extra
-- space is already there.
local ROW_CHROME_OVERHEAD = 34 + 20

-- Item names are truncated for display -- the row's tooltip/click handling
-- reads item.link directly (ItemRow.lua's OnTooltipClicked/ShowTooltip), so
-- the displayed text is purely cosmetic and safe to shorten. maxChars comes
-- from the row itself (GetNameCharBudget) -- it grows from 20 to 45 as the
-- window widens (ItemRow.lua's NAME_MIN_CHARS/NAME_MAX_CHARS), so this isn't
-- a fixed cap.
local function FormatTruncatedItemName(item, maxChars)
  local name = item.name or ""
  if #name > maxChars then
    name = name:sub(1, maxChars).."..."
  end
  local color = ITEM_QUALITY_COLORS[item.quality or 1]
  if color then
    return string.format("|cff%02x%02x%02x%s|r", color.r * 255, color.g * 255, color.b * 255, name)
  end
  return name
end

-- Tier buttons shown per item row, replacing the old dropdown. `tier` is an
-- abstract key, not a wire value -- Client:GetSemanticBidForTier() combines it
-- with the stored per-character Main/Alt role to produce the actual
-- Protocol.BID value the rest of the codebase already understands (no wire
-- protocol changes). Icon paths are placeholders -- swap freely, this table
-- is the only place they're referenced.
local TIER_BUTTONS = {
  { tier = "UPGRADE", label = "Upgrade", icon = "Interface\\Icons\\INV_Misc_Head_Dragon_Black" },
  { tier = "CONDITIONAL", label = "Conditional", icon = "Interface\\Icons\\INV_Misc_Head_Dragon_Blue" },
  { tier = "OFFSPEC", label = "Offspec", icon = "Interface\\Icons\\INV_Shield_06" },
}

-- Offspec is split into two buttons whose icon/label are derived from the
-- player's 2nd/3rd-ranked talent trees by points spent (AQLoot:GetTalentRanking,
-- the top tree is assumed to be the player's main spec). Both still submit
-- the same wire-level MAIN_OFFSPEC/ALT_OFFSPEC value (via
-- GetSemanticBidForTier) -- the split is a client-side label/icon affordance
-- only (which tree, not which bid type), Master has no notion of "which
-- offspec tree" was picked.
local OFFSPEC_FALLBACK_ICON = "Interface\\Icons\\INV_Shield_06"

-- Talent tree names can run long ("Enhancement", "Beast Mastery") and get cut
-- off illegibly at tier-button width, so we show a short abbreviation instead.
-- Keyed by (class token, talent tab index) rather than the tree name string --
-- GetTalentTabInfo's name is locale-dependent, but the class token and tab
-- ordering (Blizzard's fixed per-class tree order) are not. Falls back to a
-- 4-character truncation of the tree name if a class/index isn't listed here
-- -- just a byte-based substring, so multi-byte (e.g. non-Latin locale) names
-- may cut mid-character; accepted tradeoff.
local TALENT_ABBREV = {
  WARRIOR = { "Arms", "Fury", "Prot" },
  PALADIN = { "Holy", "Prot", "Ret" },
  HUNTER = { "Beast", "Marks", "Surv" },
  ROGUE = { "Assass", "Combat", "Sub" },
  PRIEST = { "Disc", "Holy", "Shadow" },
  SHAMAN = { "Ele", "Enhance", "Resto" },
  MAGE = { "Arcane", "Fire", "Frost" },
  WARLOCK = { "Aff", "Demo", "Destro" },
  DRUID = { "Balance", "Feral", "Resto" },
}

local function GetTalentTreeLabel(entry)
  if not entry then return nil end
  local abbrevSet = TALENT_ABBREV[entry.class]
  local abbrev = abbrevSet and abbrevSet[entry.tabIndex]
  if abbrev then return abbrev end
  return entry.name and string.sub(entry.name, 1, 4) or nil
end

-- Same shape as TALENT_ABBREV, but the entries are Protocol.OFFSPEC_TREES
-- key suffixes (e.g. "ENHANCEMENT") rather than display abbreviations --
-- used to resolve which MAIN_OFFSPEC_<TREE>/ALT_OFFSPEC_<TREE> bid value a
-- tier button click should submit. Keep in sync with both TALENT_ABBREV
-- above and Protocol.OFFSPEC_TREES if trees are ever added/renamed (they
-- won't be -- TBC content is frozen).
local TALENT_ENUM_KEY = {
  WARRIOR = { "ARMS", "FURY", "PROTECTION" },
  PALADIN = { "HOLY", "PROTECTION", "RETRIBUTION" },
  HUNTER = { "BEASTMASTERY", "MARKSMANSHIP", "SURVIVAL" },
  ROGUE = { "ASSASSINATION", "COMBAT", "SUBTLETY" },
  PRIEST = { "DISCIPLINE", "HOLY", "SHADOW" },
  SHAMAN = { "ELEMENTAL", "ENHANCEMENT", "RESTORATION" },
  MAGE = { "ARCANE", "FIRE", "FROST" },
  WARLOCK = { "AFFLICTION", "DEMONOLOGY", "DESTRUCTION" },
  DRUID = { "BALANCE", "FERALCOMBAT", "RESTORATION" },
}

local function GetTalentEnumKey(entry)
  if not entry then return nil end
  local keySet = TALENT_ENUM_KEY[entry.class]
  return keySet and keySet[entry.tabIndex] or nil
end

local EQUIP_LOC_SLOTS = {
  INVTYPE_HEAD = { "HeadSlot" },
  INVTYPE_NECK = { "NeckSlot" },
  INVTYPE_SHOULDER = { "ShoulderSlot" },
  INVTYPE_CLOAK = { "BackSlot" },
  INVTYPE_CHEST = { "ChestSlot" },
  INVTYPE_ROBE = { "ChestSlot" },
  INVTYPE_BODY = { "ShirtSlot" },
  INVTYPE_TABARD = { "TabardSlot" },
  INVTYPE_WRIST = { "WristSlot" },
  INVTYPE_HAND = { "HandsSlot" },
  INVTYPE_WAIST = { "WaistSlot" },
  INVTYPE_LEGS = { "LegsSlot" },
  INVTYPE_FEET = { "FeetSlot" },
  INVTYPE_SHIELD = { "SecondaryHandSlot" },
  INVTYPE_2HWEAPON = { "MainHandSlot", "SecondaryHandSlot" },
  INVTYPE_WEAPONMAINHAND = { "MainHandSlot" },
  INVTYPE_WEAPONOFFHAND = { "SecondaryHandSlot", fallback = "MainHandSlot" },
  INVTYPE_WEAPON = { "MainHandSlot", "SecondaryHandSlot" },
  INVTYPE_THROWN = { "RangedSlot", fallback = "MainHandSlot" },
  INVTYPE_RANGED = { "RangedSlot", fallback = "MainHandSlot" },
  INVTYPE_RANGEDRIGHT = { "RangedSlot", fallback = "MainHandSlot" },
  INVTYPE_RELIC = { "RangedSlot" },
  INVTYPE_FINGER = { "Finger0Slot", "Finger1Slot" },
  INVTYPE_HOLDABLE = { "SecondaryHandSlot", fallback = "MainHandSlot" },
  INVTYPE_TRINKET = { "TRINKET0SLOT", "TRINKET1SLOT" },
}

-- Lifecycle

function Client:Create()
  local client = {
    sessions = {},
    sessionsById = {},
    activeSession = nil,
    -- Sticky selection: once the user (or OPEN_CLIENT) picks a session, protocol
    -- traffic must not yank the UI to another live session.
    pinnedSessionId = nil,
    -- Sessions the player explicitly closed the window on (sessionId -> true).
    -- A later OPEN_CLIENT nudge for that session must not force it back open;
    -- only an explicit reopen (Show/Toggle) clears the entry.
    dismissedSessionIds = {},
    filter = AQLoot.Filter:CreateComposite(),
    classFilter = AQLoot.Filter:CreateForPlayerClassId(AQLoot.playerClass),
    equippedGear = {},
    pendingBidRequests = {}, -- requestId -> { sessionId, itemId, bid }
    pendingBidByItem = {}, -- sessionId#itemId -> requestId
    nextBidRequestId = 1,
  }
  setmetatable(client, Client)
  client.selectedFilter = AQLoot.Filter:CreateForSelected(client)
  client.listItemFilter = {
    Evaluate = function(_, item)
      if not item then return false end
      local winner = item.GetWinner and item:GetWinner() or nil
      if winner then return true end
      local session = client.activeSession
      if not session then return true end
      local listedInfo = nil
      if session:IsLocallyOwned() and AQLoot.rollPanel and AQLoot.rollPanel.GetListedItemStatus then
        listedInfo = AQLoot.rollPanel:GetListedItemStatus(session, item)
      elseif client.listedItemStatus and client.listedItemStatus[session.sessionId] then
        listedInfo = client.listedItemStatus[session.sessionId][item.itemId]
      end
      return listedInfo == nil
    end,
  }

  -- Protocol v2 lifecycle
  local P = AQLoot.Protocol.COMMAND
  AQLoot:AddCommandHandler(P.SESSION_START, function(sender, envelope)
    client:OnProtocolSessionStart(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.SESSION_PRELOAD_BEGIN, function(sender, envelope)
    client:OnProtocolPreloadBegin(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.SESSION_END, function(sender, envelope)
    client:OnProtocolSessionEnd(envelope.sessionId)
  end)
  AQLoot:AddCommandHandler(P.ITEM_ADDED, function(sender, envelope)
    client:OnProtocolRemoteItemAdded(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.ITEM_ADDED_BATCH, function(sender, envelope)
    client:OnProtocolRemoteItemAddedBatch(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.ITEM_REMOVED, function(sender, envelope)
    client:OnProtocolRemoteItemRemoved(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.ASSIGN_ITEM, function(sender, envelope)
    client:OnProtocolRemoteAssignItem(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.ASSIGN_ITEM_BATCH, function(sender, envelope)
    client:OnProtocolRemoteAssignItemBatch(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.REOPEN_ITEM, function(sender, envelope)
    client:OnProtocolRemoteReopenItem(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.SESSION_SNAPSHOT, function(sender, envelope)
    client:OnProtocolSessionStart(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.SESSION_INVITE, function(sender, envelope)
    client:OnProtocolSessionInvite(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.OPEN_CLIENT, function(sender, envelope)
    client:OnProtocolOpenClient(sender, envelope)
  end)
  -- BID_REQUEST is a RAID broadcast now -- Master.lua has its own separate
  -- handler on this same command (applies when it owns the session,
  -- Master:OnProtocolBidRequest); this one is every OTHER client applying
  -- someone else's bid straight off the broadcast. Both run unconditionally
  -- (see AQLoot:AddCommandHandler).
  AQLoot:AddCommandHandler(P.BID_REQUEST, function(sender, envelope)
    client:OnProtocolRemoteBidRequest(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.BID_REQUEST_BATCH, function(sender, envelope)
    client:OnProtocolRemoteBidRequestBatch(sender, envelope)
  end)
  AQLoot:AddCommandHandler(P.PUBLIC_ROLL_REQUEST, function(sender, envelope)
    client:OnProtocolPublicRollRequest(sender, envelope)
  end)

  AQLoot:RegisterEvent("PLAYER_EQUIPMENT_CHANGED", function(_, slot)
    client:UpdateEquippedGear(tonumber(slot))
  end)
  C_Timer.After(1, function() client:UpdateEquippedGear() end)

  return client
end

function Client:IndexSession(session)
  if not session or not session.sessionId then return end
  self.sessionsById[session.sessionId] = session

  -- Convenience name index for transitional bid whispers until Slice 3.
  if session.ownerName then
    self.sessions[session.ownerName] = session
  end
  if session.owner and session.owner ~= session.ownerName then
    self.sessions[session.owner] = session
  end
  if session:IsLocallyOwned() then
    self.sessions[AQLoot.player] = session
  end
end

function Client:UnindexSession(session)
  if not session then return end
  if session.sessionId then
    self.sessionsById[session.sessionId] = nil
  end
  if session.owner then self.sessions[session.owner] = nil end
  if session.ownerName then self.sessions[session.ownerName] = nil end
  if session:IsLocallyOwned() then
    self.sessions[AQLoot.player] = nil
  end
end

function Client:PinSession(sessionId)
  self.pinnedSessionId = sessionId
end

function Client:ClearPinnedSession(sessionId)
  if not sessionId or self.pinnedSessionId == sessionId then
    self.pinnedSessionId = nil
  end
end

-- Auto UI switches are blocked while a live pinned session still has items.
function Client:CanAutoSwitchTo(sessionId)
  if not self.pinnedSessionId then return true end
  if sessionId and self.pinnedSessionId == sessionId then return true end
  local pinned = self:GetSessionById(self.pinnedSessionId)
  if pinned and pinned:GetItemCount() > 0 then
    return false
  end
  return true
end

function Client:BindOwnedSession(session)
  if not session then return end

  -- Drop ghost owned generations left after reload recovery so GetOwnedSession
  -- cannot return an empty leftover and hide "Your Session" from the dropdown.
  local stale = {}
  for sessionId, existing in pairs(self.sessionsById) do
    if existing ~= session and existing:IsLocallyOwned() then
      stale[#stale + 1] = existing
    end
  end
  for i = 1, #stale do
    self:UnindexSession(stale[i])
  end

  self:IndexSession(session)

  -- Registered with an explicit self (not the `session:RegisterCallback`
  -- colon form, which would key all three of these -- and Master's own
  -- ADD_ITEM/BID_ITEM registrations on this same owned session -- by the
  -- session object itself, so whichever registered last silently overwrote
  -- the others. See the matching comment in Master:AttachSessionCallbacks.
  if not session.clientBidHooked then
    session.clientBidHooked = true
    session.RegisterCallback(self, AQLoot.MESSAGE.BID_ITEM, function(_, bidSession, item, bid, bidder)
      self:OnLocalBidApplied(bidSession, item, bid, bidder)
    end)
  end

  if not session.clientAutopassHooked then
    session.clientAutopassHooked = true
    session.RegisterCallback(ADD_ITEM_AUTOPASS_KEY, AQLoot.MESSAGE.ADD_ITEM, function(_, addSession)
      self:ScheduleAutopass(addSession)
    end)
  end

  if not session.clientAutobidHooked then
    session.clientAutobidHooked = true
    session.RegisterCallback(ADD_ITEM_AUTOBID_KEY, AQLoot.MESSAGE.ADD_ITEM, function(_, addSession)
      self:ScheduleAutobid(addSession)
    end)
  end

  -- Never steal a pinned remote session when rebinding owned.
  if not self.activeSession and self:CanAutoSwitchTo(session.sessionId) then
    self:SetActiveSession(session)
  elseif self.activeSession
    and self.activeSession:IsLocallyOwned()
    and session:IsLocallyOwned()
    and self.activeSession ~= session
    and self:CanAutoSwitchTo(session.sessionId)
  then
    self:SetActiveSession(session)
  end

  self:NotifySessionsChanged()
  if self.window and self.window:IsShown() then
    self:UpdateSessionInfo(true)
  end
end

function Client:UpdateEquippedGear(slot)
  if slot then
    self.equippedGear[slot] = GetInventoryItemLink("player", slot)
    return
  end

  for inventorySlot = INVSLOT_FIRST_EQUIPPED, INVSLOT_LAST_EQUIPPED do
    self.equippedGear[inventorySlot] = GetInventoryItemLink("player", inventorySlot)
  end
end

function Client:GetEquippedGearForItem(item)
  if not item then return nil, nil end

  local equipLoc = item.equipLoc
  if (not equipLoc or equipLoc == "") and item.link then
    equipLoc = select(4, C_Item.GetItemInfoInstant(item.link))
  end

  local slots = EQUIP_LOC_SLOTS[equipLoc]

  -- Reuse RCLC's token knowledge when present. Ordinary equippable items do
  -- not depend on RCLC; this only fills otherwise slotless tier/token items.
  if not slots and item.id and _G.RCTokenTable then
    local tokenSlot = _G.RCTokenTable[item.id]
    if tokenSlot == "Trinket" then
      slots = EQUIP_LOC_SLOTS.INVTYPE_TRINKET
    elseif tokenSlot and tokenSlot ~= "MultiSlots" then
      slots = { tokenSlot }
    end
  end

  if not slots then return nil, nil end

  local firstSlot = GetInventorySlotInfo(slots[1])
  local secondSlot = slots[2] and GetInventorySlotInfo(slots[2]) or nil
  local fallbackSlot = slots.fallback and GetInventorySlotInfo(slots.fallback) or nil

  if firstSlot then self:UpdateEquippedGear(firstSlot) end
  if secondSlot then self:UpdateEquippedGear(secondSlot) end
  if fallbackSlot then self:UpdateEquippedGear(fallbackSlot) end

  local gear1 = firstSlot and self.equippedGear[firstSlot] or nil
  if not gear1 and fallbackSlot then
    gear1 = self.equippedGear[fallbackSlot]
  end

  return gear1, secondSlot and self.equippedGear[secondSlot] or nil
end

-- Was: strip the color/hyperlink wrapper down to a bare "item:id:0:0:..."
-- string. Now goes one step further -- TBC gear has no bonus/gem/enchant
-- IDs to preserve (see Protocol:ExtractSuffixId's comment), so this
-- returns just "itemId" or "itemId:suffixId" (for a randomly-suffixed
-- piece) instead of the whole zero-padded item string. Master.lua's
-- GetGearPiece/GetItemLevel reconstruct a Blizzard-API-compatible lookup
-- key from this compact form.
function Client:CleanItemString(link)
  if not link then return nil end
  local itemId = AQLoot.Protocol:ExtractItemId(link)
  if not itemId then return nil end
  local suffixId = AQLoot.Protocol:ExtractSuffixId(link)
  return suffixId and (itemId..":"..suffixId) or tostring(itemId)
end

-- RCLC lootAck: report equipped g1/g2 for each loot item before any response.
function Client:BuildLootAckPayload(session, onlyItemIds)
  if not session then return nil end
  self:UpdateEquippedGear()

  local entries = {}
  for _, itemId in ipairs(session.itemOrder or {}) do
    if not onlyItemIds or onlyItemIds[itemId] then
      local item = session.items and session.items[itemId]
      if item then
        local gear1, gear2 = self:GetEquippedGearForItem(item)
        entries[#entries + 1] = {
          itemId = itemId,
          gear1 = self:CleanItemString(gear1),
          gear2 = self:CleanItemString(gear2),
        }
      end
    end
  end
  if #entries == 0 then return nil end

  return {
    guid = AQLoot.Identity:GetLocalGuid(),
    name = AQLoot.Identity:GetLocalFullName() or AQLoot.player,
    classId = AQLoot.playerClass,
    entries = entries,
  }
end

function Client:SendLootAck(session, onlyItemIds)
  if not session or session.preloading then return end
  -- Local draft stays quiet until Open Client publishes.
  if session:IsLocallyOwned() and not session.published then return end

  local payload = self:BuildLootAckPayload(session, onlyItemIds)
  if not payload then return end

  if session:IsLocallyOwned() then
    if AQLoot.master and AQLoot.master.ApplyLootAck then
      AQLoot.master:ApplyLootAck(
        AQLoot.Identity:GetLocalFullName() or AQLoot.player,
        session,
        payload
      )
    end
    return
  end

  -- RAID broadcast, not a whisper to the owner -- every raid member
  -- (officers included) captures gear comparison data passively and
  -- directly now, instead of the owner having to smuggle it into
  -- SESSION_SNAPSHOT as an officer-exclusive field. Queued at LOOT_ACK's
  -- own registered NORMAL priority (not Immediate/ALERT) -- comparison
  -- data isn't time-critical the way a bid confirmation is.
  AQLoot:BroadcastProtocol(
    AQLoot.Protocol.COMMAND.LOOT_ACK,
    session.sessionId,
    session.itemRevision or 0,
    nil,
    payload
  )
end

function Client:ScheduleLootAck(session, itemId)
  if not session or not session.sessionId or session.preloading then return end
  if session:IsLocallyOwned() and not session.published then return end

  self._lootAckPending = self._lootAckPending or {}
  local bucket = self._lootAckPending[session.sessionId]
  if not bucket then
    bucket = { sessionId = session.sessionId, itemIds = {} }
    self._lootAckPending[session.sessionId] = bucket
  end
  if itemId then
    bucket.itemIds[itemId] = true
  else
    bucket.all = true
  end
  if bucket.handle then return end

  bucket.handle = C_Timer.NewTimer(RandomAutoTriggerDelay(), function()
    bucket.handle = nil
    self._lootAckPending[session.sessionId] = nil
    local live = self.sessionsById[session.sessionId]
    if not live and AQLoot.master and AQLoot.master.ownSession
      and AQLoot.master.ownSession.sessionId == session.sessionId
    then
      live = AQLoot.master.ownSession
    end
    if not live or live.preloading then return end
    local only = (not bucket.all and next(bucket.itemIds)) and bucket.itemIds or nil
    self:SendLootAck(live, only)
  end)
end

function Client:CreateWindow()
  -- See CLIENT_WINDOW_MIN_WIDTH/MAX_WIDTH above for the exact budget (top
  -- row + item row + scrollbar reserve). minHeight/defaultHeight default to
  -- 300/500 (GUI.lua) -- far too tall now that the window is this compact
  -- horizontally.
  local window = AQLoot.GUI:CreateWindow("AQLootClient", "AntiquityLoot Session Client", {
    minWidth = CLIENT_WINDOW_MIN_WIDTH, maxWidth = CLIENT_WINDOW_MAX_WIDTH,
    defaultWidth = 690,
    minHeight = 180, defaultHeight = 280,
    -- Match Master's window skin (Master.lua) -- previously omitted here,
    -- so this fell through to CreateWindow's other branch (Blizzard's stock
    -- tooltip-background/dialog-box-border skin) instead.
    rclcSkin = true,
  })
  local savedScale = AQLoot:GetClientScalePref()
  local function ApplyContentScale(s)
    s = math.max(0.7, math.min(1.5, tonumber(s) or 1.0))
    window.content:SetScale(s)
    window.content:ClearAllPoints()
    window.content:SetPoint("TOPLEFT", window.frame, "TOPLEFT", 17 / s, -18 / s)
    window.content:SetPoint("BOTTOMRIGHT", window.frame, "BOTTOMRIGHT", -17 / s, 43 / s)
    window.content.yOffset = -26 / s
    if window.content.SetClipsChildren then
      window.content:SetClipsChildren(true)
    end
  end
  ApplyContentScale(savedScale)

  -- GUI:CreateWindow's own "OnClose" only clears the item table -- the
  -- window's native X button (Button_OnClick, AceGUIContainer-Frame.lua)
  -- calls the AceGUI widget's OWN Hide() directly, not Client:Hide(), so
  -- that's the only reliable place to catch every way this window can end
  -- up closed (X button, Escape-to-close via UISpecialFrames, and /rql's
  -- own Client:Hide(), which also just calls window:Hide() and lands here
  -- too). Overrides GUI.lua's default callback -- re-clears the table so
  -- that behavior isn't lost.
  window:SetCallback("OnClose", function(w)
    if w.table then w.table:Clear() end
    local sessionId = self.activeSession and self.activeSession.sessionId or self.pendingSessionId
    if sessionId then
      self.dismissedSessionIds = self.dismissedSessionIds or {}
      self.dismissedSessionIds[sessionId] = true
    end
  end)

  -- Search box docked cleanly in the bottom status bar next to Total Items.
  local searchField = AQLoot.SearchField:Create(window.frame)
  searchField:SetPlaceholderText("Search item...")
  searchField:SetPoint("BOTTOMLEFT", window.frame, "BOTTOMLEFT", 118, 16)
  searchField:SetWidth(145)
  searchField:SetFrameStrata(window.frame:GetFrameStrata())
  searchField:SetFrameLevel(window.frame:GetFrameLevel() + 20)
  if searchField.EnableMouse then searchField:EnableMouse(true) end
  searchField:HookScript("OnTextChanged", function()
    self:ReloadTable()
    self:UpdateSessionInfo()
  end)
  self.filter:AddFilter(searchField:GetFilter())

  -- Centered top filter strip: List Items | Selected | Unusable
  local filterBar = CreateFrame("Frame", nil, window.frame)
  filterBar:SetPoint("TOP", window.frame, "TOP", 0, -16)
  filterBar:SetSize(112 + 8 + 105 + 8 + 105, 22)

  local listFilterButton = AQLoot.GUI:CreateSkinnableButton(filterBar)
  listFilterButton:SetNormalFontObject("GameFontNormalSmall2")
  listFilterButton:SetHighlightFontObject("GameFontHighlightSmall2")
  listFilterButton:SetPoint("LEFT", filterBar, "LEFT", 0, 0)
  listFilterButton:SetSize(112, 22)
  listFilterButton:SetText("Hide List Items")
  listFilterButton:SetScript("OnClick", function() self:ToggleListItemFilter(true) end)
  listFilterButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Hide List Items", 1, 0.82, 0)
    GameTooltip:AddLine("Toggle whether to hide or show ranked-list items that don't require your vote.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  listFilterButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
  window.listFilterButton = listFilterButton
  if AQLoot:GetHideListItemsPref() then
    self.filter:AddFilter(self.listItemFilter)
    listFilterButton:SetText("Show List Items")
  end

  local hideSelectedButton = AQLoot.GUI:CreateSkinnableButton(filterBar)
  hideSelectedButton:SetNormalFontObject("GameFontNormalSmall2")
  hideSelectedButton:SetHighlightFontObject("GameFontHighlightSmall2")
  hideSelectedButton:SetPoint("LEFT", listFilterButton, "RIGHT", 8, 0)
  hideSelectedButton:SetSize(105, 22)
  hideSelectedButton:SetScript("OnClick", function() self:ToggleSelectedFilter(true) end)
  hideSelectedButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Hide Selected", 1, 0.82, 0)
    GameTooltip:AddLine("Toggle whether to hide or show items you've selected a bid on.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  hideSelectedButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
  hideSelectedButton:SetText("Hide Selected")
  window.hideSelectedButton = hideSelectedButton
  if AQLoot:GetHideSelectedPref() then
    self.filter:AddFilter(self.selectedFilter)
    hideSelectedButton:SetText("Show Selected")
  end

  local usableFilterButton = AQLoot.GUI:CreateSkinnableButton(filterBar)
  usableFilterButton:SetNormalFontObject("GameFontNormalSmall2")
  usableFilterButton:SetHighlightFontObject("GameFontHighlightSmall2")
  usableFilterButton:SetPoint("LEFT", hideSelectedButton, "RIGHT", 8, 0)
  usableFilterButton:SetSize(105, 22)
  usableFilterButton:SetScript("OnClick", function() self:ToggleClassFilter(true) end)
  usableFilterButton:SetScript("OnEnter", function(button)
    GameTooltip:SetOwner(button, "ANCHOR_TOP")
    GameTooltip:SetText("Hide Unusable", 1, 0.82, 0)
    GameTooltip:AddLine("Toggle whether to hide or show items unusable for you.", 1, 1, 1, true)
    GameTooltip:Show()
  end)
  usableFilterButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
  window.usableFilterButton = usableFilterButton

  -- Scale + Text sliders centered together below the bottom border,
  -- mirroring the title pill at the top. Both commit on mouse release.
  local pillBackdrop = {
    bgFile = "Interface\\Buttons\\WHITE8X8",
    edgeFile = "Interface\\Buttons\\WHITE8X8",
    edgeSize = 1,
    insets = { left = 0, right = 0, top = 0, bottom = 0 },
  }

  local controlsPill = CreateFrame("Frame", nil, window.frame, "BackdropTemplate")
  controlsPill:SetPoint("TOP", window.frame, "BOTTOM", 0, -2)
  controlsPill:SetSize(386, 24)
  controlsPill:SetBackdrop(pillBackdrop)
  controlsPill:SetBackdropColor(0.06, 0.08, 0.11, 0.92)
  controlsPill:SetBackdropBorderColor(0.22, 0.28, 0.36, 0.9)

  local pendingScale = savedScale
  local scaleLabel = controlsPill:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  scaleLabel:SetPoint("LEFT", 12, 0)
  scaleLabel:SetText(string.format("Scale: %d%%", math.floor(savedScale * 100 + 0.5)))

  local scaleSlider = CreateFrame("Slider", "AQLootClientScaleSlider", controlsPill, "OptionsSliderTemplate")
  scaleSlider:SetPoint("LEFT", scaleLabel, "RIGHT", 8, 0)
  scaleSlider:SetSize(102, 14)
  scaleSlider:SetMinMaxValues(0.7, 1.5)
  scaleSlider:SetValueStep(0.05)
  scaleSlider:SetObeyStepOnDrag(true)
  scaleSlider:SetValue(savedScale)
  if scaleSlider.Low then scaleSlider.Low:SetText("") end
  if scaleSlider.High then scaleSlider.High:SetText("") end
  if scaleSlider.Text then scaleSlider.Text:SetText("") end
  scaleSlider:SetScript("OnValueChanged", function(_, value)
    pendingScale = math.floor(value * 20 + 0.5) / 20
    scaleLabel:SetText(string.format("Scale: %d%%", math.floor(pendingScale * 100 + 0.5)))
  end)
  scaleSlider:SetScript("OnMouseUp", function()
    ApplyContentScale(pendingScale)
    AQLoot:SetClientScalePref(pendingScale)
    window:DoLayout()
    self:ReloadTable()
  end)
  window.scaleSlider = scaleSlider

  local savedTextSize = AQLoot:GetClientTextSizePref()
  local pendingTextSize = savedTextSize
  local textSizeLabel = controlsPill:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  textSizeLabel:SetPoint("LEFT", scaleSlider, "RIGHT", 18, 0)
  textSizeLabel:SetText(string.format("Text: %d", savedTextSize))

  local textSizeSlider = CreateFrame("Slider", "AQLootClientTextSizeSlider", controlsPill, "OptionsSliderTemplate")
  textSizeSlider:SetPoint("LEFT", textSizeLabel, "RIGHT", 8, 0)
  textSizeSlider:SetSize(102, 14)
  textSizeSlider:SetMinMaxValues(9, 18)
  textSizeSlider:SetValueStep(1)
  textSizeSlider:SetObeyStepOnDrag(true)
  textSizeSlider:SetValue(savedTextSize)
  if textSizeSlider.Low then textSizeSlider.Low:SetText("") end
  if textSizeSlider.High then textSizeSlider.High:SetText("") end
  if textSizeSlider.Text then textSizeSlider.Text:SetText("") end
  textSizeSlider:SetScript("OnValueChanged", function(_, value)
    pendingTextSize = math.floor(value + 0.5)
    textSizeLabel:SetText(string.format("Text: %d", pendingTextSize))
  end)
  textSizeSlider:SetScript("OnMouseUp", function()
    AQLoot:SetClientTextSizePref(pendingTextSize)
    self:ReloadTable()
  end)
  window.textSizeSlider = textSizeSlider

  local sessionDropdown = AceGUI:Create("Dropdown")
  window:AddChild(sessionDropdown)
  sessionDropdown:SetWidth(180)
  window.sessionDropdown = sessionDropdown

  -- Docked centered in the bottom status bar, rather than the top row --
  -- keeps the top row to search/session-scoped toggles only. Centered on
  -- window.frame itself (not the status bar sub-frame) at the same Y the
  -- library uses for its close button (BOTTOMRIGHT, 17) so it lines up with
  -- Close/Total Items. Safe to reposition freely here -- the custom
  -- "AQLootWindow" layout (GUI.lua) only manages children[1] (the item
  -- table), so this won't get reset by a later DoLayout pass.
  sessionDropdown.frame:ClearAllPoints()
  sessionDropdown.frame:SetPoint("BOTTOM", window.frame, "BOTTOM", 0, 15)

  -- Title stays at AceGUI's default top position (TOP+12) now -- it was
  -- moved to the bottom border earlier only to avoid colliding with the
  -- floating session dropdown, which now docks in the top row instead, so
  -- there's nothing left to collide with up here.

  sessionDropdown:SetCallback("OnValueChanged", function(_, _, sessionId)
    local session = self:GetSessionById(sessionId)
    if session then
      self:PinSession(sessionId)
      self:SetActiveSession(session)
    end
  end)

  window:DoLayout()

  return window
end

function Client:CanAutoOpenFromSender(sender, session)
  if not sender or not session then return false end
  -- Session owner may always force-open their loot UI (officer roster can be cold).
  if session:IsOwnedBy(sender) or session:IsLocallyOwned() then
    return true
  end
  if not AQLoot:GetPref("ShowClientOfficers") then
    return true
  end
  return AQLoot:IsGuildOfficer(sender) and true or false
end

function Client:OnProtocolOpenClient(sender, envelope)
  if not envelope or not envelope.sessionId then return end

  local session = self:GetSessionById(envelope.sessionId)
  if not session then
    -- Owner asked us to open a session we have not ingested yet. The
    -- session-start broadcast that justified sending OPEN_CLIENT is
    -- normally already in flight -- outracing it is ordinary arrival-order
    -- variance, not drift, so don't request a sync immediately. Just mark
    -- intent to open once it lands naturally. Only fall back to a real
    -- resync (genuine break-glass) if it still hasn't shown up after a
    -- few seconds -- covers the real gap case (reload, late join) without
    -- treating routine reordering as an error.
    self.pendingOpenSessionId = envelope.sessionId
    self.pendingSessionId = envelope.sessionId
    self:PinSession(envelope.sessionId)
    local sessionId, requester = envelope.sessionId, sender
    C_Timer.After(3, function()
      if self:GetSessionById(sessionId) then return end
      self:RequestSync(sessionId, requester, "open_client")
      AQLoot:Debug("OPEN_CLIENT for unknown session; requesting sync", sessionId, requester)
    end)
    return
  end

  local ownerGuid = select(1, AQLoot.Identity:ParseSessionId(envelope.sessionId))
  local senderOwns = session:IsOwnedBy(sender)
    or (ownerGuid and AQLoot.Identity:IsSamePlayer(sender, ownerGuid))
  if not senderOwns then
    AQLoot:Debug("OPEN_CLIENT rejected: sender is not session owner", sender, session.sessionId)
    return
  end

  -- Master's "Resend" button (Core/Master.lua's ForceReopenClientForCurrentSession)
  -- sets payload.force -- an explicit, deliberate re-nudge that must reach
  -- even a player who closed their window on purpose, unlike the routine
  -- OPEN_CLIENT nudges below (a second "Send Loot for Bids" press, a
  -- session-start echo, etc.) which respect that dismissal.
  local forced = envelope.payload and envelope.payload.force
  if not forced and self.dismissedSessionIds and self.dismissedSessionIds[session.sessionId] then
    AQLoot:Debug("OPEN_CLIENT ignored: player closed this session's window", session.sessionId)
    return
  end
  if forced and self.dismissedSessionIds then
    self.dismissedSessionIds[session.sessionId] = nil
  end

  if self:CanAutoOpenFromSender(sender, session) then
    -- Explicit ML Open Client may override a prior pin.
    self:PinSession(session.sessionId)
    self:ShowSessionById(session.sessionId)
  end
end

function Client:ShowSessionById(sessionId)
  if sessionId then
    self:PinSession(sessionId)
    local session = self:GetSessionById(sessionId)
    if session then
      self.pendingSessionId = nil
      self:SetActiveSession(session)
    else
      self.pendingSessionId = sessionId
      self:SetActiveSession(nil)
    end
  end

  self:Show()
end

function Client:EnsureActiveSessionVisible()
  if self.pinnedSessionId then
    local pinned = self:GetSessionById(self.pinnedSessionId)
    if pinned and pinned:GetItemCount() > 0 then
      if pinned ~= self.activeSession then
        self:SetActiveSession(pinned)
      end
      return
    end
    self:ClearPinnedSession(self.pinnedSessionId)
  end

  local active = self.activeSession
  if active and active:GetItemCount() > 0 then return end

  local fallback = self:GetFallbackSession()
  if fallback and fallback:GetItemCount() > 0 and fallback ~= active then
    self:SetActiveSession(fallback)
  end
end

function Client:PreferActiveSession(session)
  if not session or session:GetItemCount() == 0 or session.preloading then return end
  if not self:CanAutoSwitchTo(session.sessionId) then return end

  local active = self.activeSession
  -- Only auto-adopt when nothing useful is selected. Never yank away from a
  -- live owned session just because a remote snapshot arrived.
  if not active or active:GetItemCount() == 0 then
    self:SetActiveSession(session)
  end
end

function Client:MaybeAutoOpenSession(sender, session, snapshot)
  if not session or not snapshot or not snapshot.autoOpen then return end
  if not self:CanAutoOpenFromSender(sender, session) then
    return
  end
  -- Second force-open path besides OnProtocolOpenClient -- any resync whisper
  -- (Retry Offline, presence lean invite, wake sync, etc.) sets autoOpen=true
  -- too, so this needs the same "player closed this on purpose" guard or a
  -- resend during combat reopens the window just the same as a direct
  -- OPEN_CLIENT would.
  if self.dismissedSessionIds and self.dismissedSessionIds[session.sessionId] then
    AQLoot:Debug("Auto-open suppressed: player closed this session's window", session.sessionId)
    return
  end
  -- Respect sticky selection while the client window is already open.
  if self.window and self.window:IsShown() and not self:CanAutoSwitchTo(session.sessionId) then
    return
  end
  self:ShowSessionById(session.sessionId)
end

function Client:Show()
  if not self.window then
    self.window = self:CreateWindow()
    self:ToggleClassFilter(false)
  end

  self:EnsureActiveSessionVisible()
  self.window:Show()

  -- Explicit reopen (Toggle/ShowSessionById) always wins over a prior close --
  -- clear whichever session ends up on screen so OPEN_CLIENT nudges for it
  -- aren't suppressed anymore.
  local sessionId = self.activeSession and self.activeSession.sessionId or self.pendingSessionId
  if sessionId and self.dismissedSessionIds then
    self.dismissedSessionIds[sessionId] = nil
  end

  self:ReloadTable()
  self:UpdateSessionInfo(true)
end

function Client:Toggle()
  if self.window and self.window:IsShown() then
    self:Hide()
  else
    self:Show()
  end
end

function Client:Hide()
  if self.window then
    -- window:Hide() triggers AceGUI's own OnHide -> "OnClose" callback
    -- (CreateWindow above), which is what actually marks the session
    -- dismissed -- shared with every other way this window can close (X
    -- button, Escape), not duplicated here.
    self.window:Hide()
  end
end

function Client:Reset()
  self:Hide()
  for _, pending in pairs(self.pendingBidRequests) do
    if pending.retryHandle and pending.retryHandle.Cancel then
      pending.retryHandle:Cancel()
    end
  end
  self.sessions = {}
  self.sessionsById = {}
  self.activeSession = nil
  self.pinnedSessionId = nil
  self.dismissedSessionIds = {}
  self.pendingSessionId = nil
  self.pendingSessionOwner = nil
  self.pendingOpenSessionId = nil
  self.pendingWakeOpen = nil
  self.wakeSyncHandle = nil
  self.pendingBidRequests = {}
  self.pendingBidByItem = {}

  if AQLoot.master and AQLoot.master.ownSession then
    self:BindOwnedSession(AQLoot.master.ownSession)
  end
end

-- True when we already have a live remote loot session (skip wake pull).
function Client:HasLiveRemoteSession()
  for _, session in pairs(self.sessionsById or {}) do
    if session
      and not session:IsLocallyOwned()
      and not session.preloading
      and session:GetItemCount() > 0
    then
      return true
    end
  end
  return false
end

-- After reload / group join: pull any active ML session we missed.
-- Owner answers with one coalesced RAID lean snapshot; we open locally.
function Client:ScheduleWakeSync(reason)
  if self.wakeSyncHandle then return end
  if not IsInGroup() then return end
  if self:HasLiveRemoteSession() then return end
  -- Owners with a published session are the source of truth, not pullers.
  local master = AQLoot.master
  if master and master.ownSession and master.ownSession.published then
    return
  end

  self.wakeSyncHandle = C_Timer.NewTimer(0.6, function()
    self.wakeSyncHandle = nil
    if not IsInGroup() then return end
    if self:HasLiveRemoteSession() then return end
    local liveMaster = AQLoot.master
    if liveMaster and liveMaster.ownSession and liveMaster.ownSession.published then return end
    self.pendingWakeOpen = true
    self:RequestSync(nil, nil, reason or "client_wake")
  end)
end

-- GUI

function Client:UpdateSessionInfo(reloadDropdown)
  local window = self.window
  if not window or not window:IsShown() then return end

  self:EnsureActiveSessionVisible()

  local activeSession = self.activeSession
  local selectedSessionId = activeSession and activeSession.sessionId or self.pendingSessionId
  local itemCount = activeSession and activeSession:GetItemCount() or 0
  local rowCount = window.table:GetRowCount()
  local dropdown = window.sessionDropdown

  if reloadDropdown then
    local sessionList = {}
    local sessionOrder = {}
    local owned = self:GetOwnedSession()
    if owned and owned:GetItemCount() > 0 then
      sessionList[owned.sessionId] = "Your Session"
      table.insert(sessionOrder, owned.sessionId)
    end

    local remotes = {}
    for sessionId, session in pairs(self.sessionsById) do
      -- Hide silent preload shells until the owner presses Open Client.
      if session:GetItemCount() > 0 and not session:IsLocallyOwned() and not session.preloading then
        table.insert(remotes, session)
      end
    end
    table.sort(remotes, function(a, b)
      return (a.ownerName or "") < (b.ownerName or "")
    end)
    for _, session in ipairs(remotes) do
      sessionList[session.sessionId] = string.format("%s's Session", AQLoot.Identity:GetShortName(session.ownerName) or "Unknown")
      table.insert(sessionOrder, session.sessionId)
    end

    -- Show the dropdown whenever any loot session exists, even if the active
    -- one is temporarily empty, so remotes remain reachable.
    dropdown:SetList(sessionList, sessionOrder)
    dropdown:SetValue(selectedSessionId)
  end

  local sessionCount = 0
  for _, session in pairs(self.sessionsById) do
    if session:GetItemCount() > 0 and (session:IsLocallyOwned() or not session.preloading) then
      sessionCount = sessionCount + 1
    end
  end

  if selectedSessionId and sessionCount > 1 then
    dropdown.frame:Show()
  else
    dropdown.frame:Hide()
  end

  window:SetStatusText("Total Items: "..itemCount)

  if rowCount < itemCount then
    local filteredCount = itemCount - rowCount
    window.statustext2:SetText(string.format("(%d filtered)", filteredCount))
  else
    window.statustext2:SetText(nil)
  end
end

function Client:ReloadTable()
  if not self.window or not self.window:IsShown() then return end

  local table = self.window.table
  local savedScroll = (table.status or table.localstatus).scrollvalue

  table:Clear()

  if not self.activeSession then return end

  for index, itemId in ipairs(self.activeSession.itemOrder) do
    local item = self.activeSession.items[itemId]
    if item and self.filter:Evaluate(item) then
      table:CreateRow("AQLootItemRow", index, item, function(r, i)
        self:ConfigureItemRow(r, i)
      end)
    end
  end

  table:SetScroll(savedScroll)
end

-- Collapse snapshot/import redraw storms into one AceGUI rebuild.
function Client:ScheduleReloadTable(reloadDropdown)
  if not self.window or not self.window:IsShown() then return end
  if reloadDropdown then
    self._reloadDropdownPending = true
  end
  if self.reloadTableHandle then return end
  self.reloadTableHandle = C_Timer.NewTimer(0.03, function()
    self.reloadTableHandle = nil
    local dropdown = self._reloadDropdownPending
    self._reloadDropdownPending = nil
    self:ReloadTable()
    self:UpdateSessionInfo(dropdown)
  end)
end

-- Ephemeral "what did I bid this session" scratch, AntiquityLootCharDB-backed so it
-- survives reload/disconnect. Deliberately NOT part of any network-carried
-- state -- other players' live bids are pure observation off BID_REQUEST
-- broadcasts, but a client's own bid choice has nowhere else to come back
-- from once BuildBidPoolSnapshot/ApplyBidPoolSnapshot stop carrying the raw
-- bids roster (see Session.lua). Keyed by sessionId so a stale entry from an
-- ended session just goes unread rather than clobbering a concurrently
-- tracked one; OnProtocolSessionEnd deletes the entry outright once that
-- session is actually gone.
-- Matches SessionRegistry's tombstone TTL -- no real bidding window runs
-- anywhere close to this long, so anything older is dead weight, not a
-- session someone's still going to reload back into.
local ACTIVE_BID_TTL = 900

function Client:GetActiveBidStore(sessionId)
  if not sessionId then return nil end
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  if type(AntiquityLootCharDB.activeBids) ~= "table" then AntiquityLootCharDB.activeBids = {} end
  return AntiquityLootCharDB.activeBids[sessionId]
end

function Client:PersistLocalBid(sessionId, itemId, bid)
  if not sessionId or not itemId then return end
  if type(AntiquityLootCharDB) ~= "table" then AntiquityLootCharDB = { schemaVersion = 1 } end
  if type(AntiquityLootCharDB.activeBids) ~= "table" then AntiquityLootCharDB.activeBids = {} end
  local store = AntiquityLootCharDB.activeBids[sessionId]
  if not store then
    store = { bids = {} }
    AntiquityLootCharDB.activeBids[sessionId] = store
  end
  store.bids[itemId] = bid
  store.savedAt = GetServerTime()
end

-- Drops any activeBids slot older than ACTIVE_BID_TTL -- cleanup otherwise
-- only happens via OnProtocolSessionEnd, which depends on either an explicit
-- SESSION_END or a fresh SESSION_START from the same owner actually
-- arriving. A master that disconnects/crashes mid-raid and never sends
-- SESSION_END, with no replacement session ever showing up afterward, would
-- otherwise leak that slot in AntiquityLootCharDB forever. PersistLocalBid
-- refreshes savedAt on every bid, so an actively-bidding session never ages
-- out from under itself -- only a genuinely abandoned one does. Swept on
-- every SESSION_START observed (see OnProtocolSessionStart) rather than a
-- timer, since that already fires regularly whenever this client is
-- actually in a raid.
function Client:PruneStaleActiveBids()
  if type(AntiquityLootCharDB) ~= "table" or type(AntiquityLootCharDB.activeBids) ~= "table" then return end
  local now = GetServerTime()
  for sessionId, store in pairs(AntiquityLootCharDB.activeBids) do
    if type(store) ~= "table" or not store.savedAt or (now - store.savedAt) > ACTIVE_BID_TTL then
      AntiquityLootCharDB.activeBids[sessionId] = nil
    end
  end
end

-- Replays this character's own persisted bids back into a freshly (re)synced
-- session -- a full snapshot import wipes self.bids wholesale
-- (Session:_ImportSnapshotData), and the bid-pool axis no longer carries
-- other players' bids either, so nothing on the wire will ever tell this
-- client what it already picked. Only fills gaps; never overwrites a bid the
-- snapshot/session already has recorded (e.g. this is the session owner's
-- own copy, which is always authoritative).
function Client:RestoreLocalBids(session)
  if not session or not session.sessionId then return end
  local store = self:GetActiveBidStore(session.sessionId)
  if not store or type(store.bids) ~= "table" then return end
  local me = AQLoot.Identity:GetLocalFullName() or AQLoot.player
  for itemId, bid in pairs(store.bids) do
    local item = session:GetItemById(itemId)
    if item and session:GetBidForPlayer(item, me) == nil then
      session:ApplyBidApplied(me, item, bid, nil, nil, nil, nil, nil, false, false)
    end
  end
end

function Client:GetLocalNote(sessionId, itemId)
  if not self.localNotes then self.localNotes = {} end
  local bySession = self.localNotes[sessionId]
  return bySession and bySession[itemId] or nil
end

function Client:SetLocalNote(sessionId, itemId, note)
  if not self.localNotes then self.localNotes = {} end
  local bySession = self.localNotes[sessionId]
  if not bySession then
    bySession = {}
    self.localNotes[sessionId] = bySession
  end
  note = AQLoot.Protocol:SanitizeNote(note)
  bySession[itemId] = note
  return note
end

function Client:ConfigureItemRow(row, item)
  row.image:SetTexture(item.texture)
  row.ilvlText:SetText(item.ilvl)

  -- The row's name column only grows beyond its minimum once the window is
  -- wider than this floor -- ItemRow.lua has no way to know the window's
  -- actual minWidth on its own (it's driven by the top row, not the item
  -- row), so it has to be told. Converted to row-space via ROW_CHROME_OVERHEAD
  -- (see above) since this is compared against the row's own frame width, not
  -- the outer window's.
  row.minContainerWidth = CLIENT_WINDOW_MIN_WIDTH - ROW_CHROME_OVERHEAD

  -- Rows are pooled across both Client's bidding table and Master's
  -- assignment table (same AceGUI widget type) -- assert our selector every
  -- time rather than trusting whatever a prior reuse left it as. These also
  -- resolve the row's current layout (name column width), so run them
  -- before reading GetNameCharBudget() below.
  row:SetTierButtonsVisible(true)
  row:SetDropdownVisible(false)
  if row.SetTextSize then row:SetTextSize(AQLoot:GetClientTextSizePref()) end

  row.linkText:SetText(FormatTruncatedItemName(item, row:GetNameCharBudget()))
  -- Keeps the truncation in sync as the window is live-resized (not just on
  -- the next full ConfigureItemRow refresh) -- see ItemRow.lua's
  -- LayoutRightControls/OnWidthSet.
  row.onNameBudgetChanged = function(maxChars)
    row.linkText:SetText(FormatTruncatedItemName(item, maxChars))
  end

  local winner = item:GetWinner()
  local listedInfo = nil
  if not winner then
    if self.activeSession:IsLocallyOwned() and AQLoot.rollPanel and AQLoot.rollPanel.GetListedItemStatus then
      listedInfo = AQLoot.rollPanel:GetListedItemStatus(self.activeSession, item)
    elseif self.listedItemStatus and self.listedItemStatus[self.activeSession.sessionId] then
      listedInfo = self.listedItemStatus[self.activeSession.sessionId][item.itemId]
    end
  end
  local isListedLocked = listedInfo ~= nil and not winner
  row:SetBidTextVisible(winner or isListedLocked)
  if winner then
    row.bidText:SetText(AQLoot.Identity:GetShortName(winner))
  elseif isListedLocked then
    row.bidText:SetText(listedInfo.label or "On List")
  else
    row.bidText:SetText("")
  end

  local me = AQLoot.Identity:GetLocalFullName() or AQLoot.player
  local confirmedBid = self.activeSession:GetBidForPlayer(item, me)
    or self.activeSession:GetBidForPlayer(item, AQLoot.player)
  local pending = self:GetPendingBid(self.activeSession.sessionId, item.itemId)
  local displayBid = confirmedBid
  local pendingSuffix = ""
  if pending and pending.bid then
    if not confirmedBid or confirmedBid ~= pending.bid then
      displayBid = pending.bid
      pendingSuffix = "…"
    end
  end

  local sessionNote = self.activeSession:GetBidderNote(item, me)
    or self.activeSession:GetBidderNote(item, AQLoot.player)
  local localNote = self:GetLocalNote(self.activeSession.sessionId, item.itemId)
  local displayNote = localNote ~= nil and localNote or sessionNote
  row:SetNote(displayNote)

  local isPass = AQLoot.Protocol:IsPassLike(displayBid)
  row:SetPassed(isPass)

  local isDisenchant = winner ~= nil
    and self.activeSession:GetAssignmentReason(item) == AQLoot.Protocol.ASSIGNMENT.DISENCHANT
  row:SetDisenchanted(isDisenchant)

  local tierDefs = {
    TIER_BUTTONS[1],
    TIER_BUTTONS[2],
    TIER_BUTTONS[3],
  }

  for i, tierDef in ipairs(tierDefs) do
    local btn = row.tierButtons[i]
    btn:SetIconTexture(tierDef.icon)
    btn:SetLabelText(tierDef.label)
    local wonByMe = winner ~= nil and AQLoot.Identity:IsSamePlayer(winner, me)
    btn:SetPassOverlayVisible(isPass and not wonByMe and not isDisenchant)
    btn:SetWonOverlayVisible(wonByMe and not isDisenchant)
    btn:SetDisenchantOverlayVisible(isDisenchant)

    -- Each offspec button now resolves to a distinct tree-specific bid value
    -- (MAIN_OFFSPEC_<TREE>/ALT_OFFSPEC_<TREE>), so this plain equality check
    -- correctly highlights only the one actually picked.
    local tierBid = self:GetSemanticBidForTier(tierDef.tier, tierDef.offspecEntry)
    local isSelected = displayBid ~= nil and displayBid == tierBid
    if isSelected and pendingSuffix ~= "" then
      -- Glow fires on the same optimistic, local isSelected signal as the
      -- untint -- neither should wait on the Master ACK round-trip.
      btn:SetBorderColor("yellow") -- pending confirmation
      btn:SetActionButtonGlow(true)
    elseif isSelected then
      -- "grey" (not "white") skips SetBorderColor's icon-dimming special
      -- case, so the confirmed selection reads at full brightness next to
      -- its glow while unselected tiers stay dimmed.
      btn:SetBorderColor("grey")
      btn:SetActionButtonGlow(true) -- confirmed
    else
      btn:SetBorderColor("white")
      btn:SetActionButtonGlow(false)
    end
  end
  -- Tier buttons AND Pass are always clickable once the row exists -- bidding
  -- must not depend on item-pool-delivered lifecycle state (status/winner),
  -- only on the item being known locally at all (see BidOnItem's design
  -- intent: a bid after assignment is just recorded, never gated). Pass used
  -- to be hidden the moment an item got a winner (SetClientActionsVisible
  -- gated on `bidding and not winner`) while every OTHER response (BIS,
  -- Upgrade, Offspec, ...) stayed changeable -- Pass is a response like any
  -- other and shouldn't be the one response you can no longer switch to
  -- after the fact.
  if isListedLocked then
    row:SetTierButtonsEnabled(false)
    row:SetClientActionsVisible(false)
    for i = 1, #tierDefs do
      local b = row.tierButtons[i]
      if b then
        b:SetBorderColor("grey")
        b:SetActionButtonGlow(false)
      end
    end
  else
    row:SetTierButtonsEnabled(true)
    row:SetClientActionsVisible(true)
  end
  row.onTierClick = function(index)
    if isListedLocked then return end
    local tierDef = tierDefs[index]
    if not tierDef then return end
    local semanticBid = self:GetSemanticBidForTier(tierDef.tier, tierDef.offspecEntry)
    -- Re-clicking the already-selected/highlighted tier is a no-op for the
    -- player (nothing changes) but wasn't a no-op on the wire -- every click
    -- got a fresh, incrementing sequence number, so the master's
    -- stale-sequence check never caught it either; each one cost a full
    -- BID_REQUEST -> confirm round trip for zero actual change. displayBid
    -- is the same "pending overrides confirmed" value driving the glow
    -- above, so this matches what the player actually sees as selected.
    if semanticBid and semanticBid ~= displayBid then
      self:BidOnItem(item, semanticBid)
    end
  end
  row.onPassClick = function()
    if displayBid ~= AQLoot.Protocol.BID.PASS then
      self:BidOnItem(item, AQLoot.Protocol.BID.PASS)
    end
  end
  row.onNoteChanged = function(note)
    self:OnItemNoteChanged(item, note)
  end
end

function Client:OnItemNoteChanged(item, note)
  local session = self.activeSession
  if not session or not item then return end

  note = self:SetLocalNote(session.sessionId, item.itemId, note)
  local me = AQLoot.Identity:GetLocalFullName() or AQLoot.player
  local currentBid = session:GetBidForPlayer(item, me)
    or session:GetBidForPlayer(item, AQLoot.player)
  local pending = self:GetPendingBid(session.sessionId, item.itemId)
  local bid = (pending and pending.bid) or currentBid
  -- Notes ride with the response packet (RCLC). Re-send when a response exists
  -- so council sees updates without requiring a new dropdown pick. Not
  -- gated on item lifecycle state -- see BidOnItem's design intent.
  if bid then
    self:BidOnItem(item, bid)
  end
end

function Client:MakeBidRequestId()
  local id = string.format("%s-%d", AQLoot.Identity:GetLocalGuid() or AQLoot.player, self.nextBidRequestId)
  self.nextBidRequestId = self.nextBidRequestId + 1
  return id
end

function Client:PendingBidKey(sessionId, itemId)
  return string.format("%s#%s", tostring(sessionId), tostring(itemId))
end

-- BID_REQUEST is a RAID broadcast now (see BidOnItem/FlushBidBatch) and the
-- bidder applies their own bid locally at send time -- there is no more
-- "waiting for the master to confirm" window, so the retry/stall-detection
-- ladder that used to live here (SendPendingBid/ScheduleBidRetryOrGiveUp)
-- no longer has a coherent purpose: retrying the SAME broadcast doesn't
-- preferentially help one specific recipient (the master) receive it any
-- better than the first attempt did, since there's no per-recipient ack to
-- retry against anymore (there's no BID_REJECTED either now -- a rejection
-- is silent, see Master:ApplyBidRequest). This table exists purely to drive
-- the local "pending" (yellow, unconfirmed) vs "confirmed" (grey) tier-
-- button glow until this exact selection is reconciled against the
-- session's own bid state (see OnLocalBidApplied) -- not to drive any retry.
function Client:TrackPendingBid(requestId, sessionId, itemId, bid, owner, payload)
  local key = self:PendingBidKey(sessionId, itemId)
  local previous = self.pendingBidByItem[key]
  if previous then
    self.pendingBidRequests[previous] = nil
  end
  self.pendingBidRequests[requestId] = {
    sessionId = sessionId,
    itemId = itemId,
    bid = bid,
    owner = owner,
    payload = payload,
  }
  self.pendingBidByItem[key] = requestId
end

function Client:ClearPendingBid(requestId, sessionId, itemId, bid)
  -- Stale/unknown requestId must not wipe a newer in-flight selection for the item.
  if requestId then
    local pending = self.pendingBidRequests[requestId]
    if not pending then
      return
    end
    if bid and pending.bid and pending.bid ~= bid then
      return
    end
    if pending.retryHandle and pending.retryHandle.Cancel then
      pending.retryHandle:Cancel()
    end
    self.pendingBidRequests[requestId] = nil
    local key = self:PendingBidKey(pending.sessionId, pending.itemId)
    if self.pendingBidByItem[key] == requestId then
      self.pendingBidByItem[key] = nil
    end
    return
  end

  if not sessionId or not itemId then return end
  local key = self:PendingBidKey(sessionId, itemId)
  local tracked = self.pendingBidByItem[key]
  if not tracked then return end

  local pending = self.pendingBidRequests[tracked]
  if bid and pending and pending.bid and pending.bid ~= bid then
    return
  end

  if pending and pending.retryHandle and pending.retryHandle.Cancel then
    pending.retryHandle:Cancel()
  end
  self.pendingBidRequests[tracked] = nil
  self.pendingBidByItem[key] = nil
end

function Client:GetPendingBid(sessionId, itemId)
  local requestId = self.pendingBidByItem[self:PendingBidKey(sessionId, itemId)]
  return requestId and self.pendingBidRequests[requestId] or nil
end

-- A resync (SESSION_SNAPSHOT) can land after this client already applied a
-- bid locally and optimistically -- reconcile pendingBidRequests against
-- whatever the snapshot actually confirms so a stale "…" pending suffix
-- (see the row-render code above) doesn't linger in the UI past the point
-- where the real state is already known.
function Client:ReconcilePendingBidsForSession(session)
  if not session or not self.pendingBidRequests then return end
  local me = AQLoot.Identity:GetLocalFullName() or AQLoot.player
  for requestId, pending in pairs(self.pendingBidRequests) do
    if pending.sessionId == session.sessionId then
      local item = session.items and session.items[pending.itemId]
      local confirmedBid = item
        and (session:GetBidForPlayer(item, me) or session:GetBidForPlayer(item, AQLoot.player))
      if confirmedBid and confirmedBid == pending.bid then
        self:ClearPendingBid(requestId, pending.sessionId, pending.itemId, confirmedBid)
      end
    end
  end
end

-- Actions

function Client:GetSessionById(sessionId)
  return sessionId and self.sessionsById[sessionId] or nil
end

function Client:GetOwnedSession()
  -- Prefer the live ML pointer — reload recovery can leave an empty ghost
  -- owned session indexed alongside the restored one.
  if AQLoot.master and AQLoot.master.ownSession and AQLoot.master.ownSession:IsLocallyOwned() then
    local owned = AQLoot.master.ownSession
    -- Keep client index aligned so dropdown selection resolves to the live object.
    if self.sessionsById[owned.sessionId] ~= owned then
      self:IndexSession(owned)
    end
    return owned
  end

  local best, bestCount = nil, -1
  for _, session in pairs(self.sessionsById) do
    if session:IsLocallyOwned() then
      local count = session:GetItemCount()
      if count > bestCount then
        best, bestCount = session, count
      end
    end
  end
  if best then return best end
  return AQLoot.SessionRegistry:GetOwnedSession()
end

function Client:GetSelectedSessionId()
  return self.activeSession and self.activeSession.sessionId or self.pendingSessionId
end

-- True when `session` is the one currently shown in an open, visible
-- window -- the common gate before mutating a live row/refresh in place
-- instead of just updating off-screen state.
function Client:IsActiveWindowVisible(session)
  return session == self.activeSession and self.window ~= nil and self.window:IsShown()
end

function Client:NotifySessionsChanged()
  if AQLoot.master and AQLoot.master.OnClientSessionsChanged then
    AQLoot.master:OnClientSessionsChanged()
  end
end

function Client:GetFallbackSession()
  local owned = self:GetOwnedSession()
  if owned and owned:GetItemCount() > 0 then
    return owned
  end

  local remotes = {}
  for _, session in pairs(self.sessionsById) do
    if not session:IsLocallyOwned() and not session.preloading and session:GetItemCount() > 0 then
      table.insert(remotes, session)
    end
  end
  table.sort(remotes, function(a, b)
    return (a.ownerName or "") < (b.ownerName or "")
  end)
  if remotes[1] then return remotes[1] end

  return owned
end

function Client:SetActiveSession(session)
  if session then
    self.pendingSessionId = nil
    self.pendingSessionOwner = nil
  end

  if session ~= self.activeSession then
    self.activeSession = session
    self:OnSessionChanged(session, true)
  elseif session then
    self:UpdateSessionInfo(true)
  end
end

function Client:ToggleSelectedFilter(reload)
  if self.filter:ContainsFilter(self.selectedFilter) then
    self.filter:RemoveFilter(self.selectedFilter)
    AQLoot:SetHideSelectedPref(false)
    if self.window and self.window.hideSelectedButton then
      self.window.hideSelectedButton:SetText("Hide Selected")
    end
  else
    self.filter:AddFilter(self.selectedFilter)
    AQLoot:SetHideSelectedPref(true)
    if self.window and self.window.hideSelectedButton then
      self.window.hideSelectedButton:SetText("Show Selected")
    end
  end

  if reload then
    self:ReloadTable()
    self:UpdateSessionInfo()
  end
end

function Client:ToggleListItemFilter(reload)
  if self.filter:ContainsFilter(self.listItemFilter) then
    self.filter:RemoveFilter(self.listItemFilter)
    AQLoot:SetHideListItemsPref(false)
    if self.window and self.window.listFilterButton then
      self.window.listFilterButton:SetText("Hide List Items")
    end
  else
    self.filter:AddFilter(self.listItemFilter)
    AQLoot:SetHideListItemsPref(true)
    if self.window and self.window.listFilterButton then
      self.window.listFilterButton:SetText("Show List Items")
    end
  end

  if reload then
    self:ReloadTable()
    self:UpdateSessionInfo()
  end
end

function Client:ToggleClassFilter(reload)
  if self.filter:ContainsFilter(self.classFilter) then
    self.filter:RemoveFilter(self.classFilter)
    if self.window and self.window.usableFilterButton then
      self.window.usableFilterButton:SetText("Hide Unusable")
    end
  else
    self.filter:AddFilter(self.classFilter)
    if self.window and self.window.usableFilterButton then
      self.window.usableFilterButton:SetText("Show Unusable")
    end
  end

  if reload then
    self:ReloadTable()
    self:UpdateSessionInfo()
  end
end

function Client:UpdateRoleButton()
  -- Role toggle removed; all players are treated as Main.
end

-- true = unusable, false = usable, nil = tooltip/class data not ready yet.
function Client:ShouldAutopassItem(item)
  if not item or not self.classFilter then return false end
  if item.GetClassesAllowedMask then
    local mask = item:GetClassesAllowedMask()
    if mask == nil then return nil end
  end
  return not self.classFilter:Evaluate(item)
end

function Client:ScheduleAutopass(session)
  if not AQLoot:GetPref("AutoPass", true) then return end
  if not session or not session.sessionId then return end
  self.autopassPending = self.autopassPending or {}
  self.autopassPending[session.sessionId] = true
  if self.autopassHandle then return end
  self.autopassHandle = C_Timer.NewTimer(RandomAutoTriggerDelay(), function()
    self.autopassHandle = nil
    if not AQLoot:GetPref("AutoPass", true) then return end
    local pending = self.autopassPending or {}
    self.autopassPending = {}
    for sessionId in pairs(pending) do
      local target = self.sessionsById and self.sessionsById[sessionId]
      if target and self:AutopassUnusable(target) then
        self.autopassPending[sessionId] = true
      end
    end
    if self.autopassPending and next(self.autopassPending) then
      self:ScheduleAutopassRetry()
    end
  end)
end

function Client:ScheduleAutopassRetry()
  if not AQLoot:GetPref("AutoPass", true) then return end
  if self.autopassRetryHandle then return end
  self.autopassRetryHandle = C_Timer.NewTimer(1.0, function()
    self.autopassRetryHandle = nil
    if not AQLoot:GetPref("AutoPass", true) then return end
    local pending = self.autopassPending or {}
    self.autopassPending = {}
    for sessionId in pairs(pending) do
      local target = self.sessionsById and self.sessionsById[sessionId]
      if target and self:AutopassUnusable(target) then
        self.autopassPending[sessionId] = true
      end
    end
    if self.autopassPending and next(self.autopassPending) then
      self:ScheduleAutopassRetry()
    end
  end)
end

-- Returns true if some items still need a deferred retry (tooltip not ready).
function Client:AutopassUnusable(session)
  if not AQLoot:GetPref("AutoPass", true) then return false end
  if not session then return false end

  local me = AQLoot.Identity:GetLocalFullName() or AQLoot.player
  local deferred = false
  for _, itemId in ipairs(session.itemOrder or {}) do
    local item = session.items and session.items[itemId]
    if item and item:GetStatus() == AQLoot.STATUS.BIDDING then
      local existing = session:GetBidForPlayer(item, me)
        or session:GetBidForPlayer(item, AQLoot.player)
      local pending = self:GetPendingBid(session.sessionId, item.itemId)
      -- Never clobber a real response or a manual Pass; only fill empty slots.
      if not existing and not pending then
        local should = self:ShouldAutopassItem(item)
        if should == nil then
          deferred = true
        elseif should then
          self:BidOnItem(item, AQLoot.Protocol.BID.AUTOPASS, session)
        end
      end
    end
  end
  return deferred
end

-- Same debounce shape as ScheduleAutopass (0.35s, batched by sessionId) --
-- but no retry timer, since unlike class-usability (ShouldAutopassItem),
-- BiS membership is a plain itemId set lookup with no async tooltip/class
-- data dependency, so there's nothing to ever be "not ready yet" for.
--
-- Call sites mirror ScheduleAutopass's exactly (grep ScheduleAutopass\( to
-- keep them in sync) -- items reach this client through TWO separate paths
-- that both need their own trigger: the owned-session pub/sub ADD_ITEM
-- event (BindOwnedSession, for whoever's running the session), and the
-- remote-participant protocol handlers (OnProtocolRemoteItemAdded for a
-- single new item; the two snapshot-apply sites in OnProtocolSessionStart
-- for items that already existed when this client joined/resynced). Missing
-- either owner-side site never matters for the session owner (their own
-- session naturally goes through BindOwnedSession's hook too), but missing
-- the remote sites means a session PARTICIPANT (not the owner) never gets
-- checked at all.
function Client:ScheduleAutobid(session)
  if true then return end
  local autobid = AQLoot.autobid
  if not autobid then
    AQLoot:Debug("Autobid: ScheduleAutobid called but AQLoot.autobid doesn't exist")
    return
  end
  if not autobid.enabled then
    AQLoot:Debug("Autobid: ScheduleAutobid called but autobid.enabled is false")
    return
  end
  if not session or not session.sessionId then return end

  AQLoot:Debug("Autobid: scheduling check for session", session.sessionId)
  self.autobidPending = self.autobidPending or {}
  self.autobidPending[session.sessionId] = true
  if self.autobidHandle then return end

  self.autobidHandle = C_Timer.NewTimer(RandomAutoTriggerDelay(), function()
    self.autobidHandle = nil
    local pending = self.autobidPending or {}
    self.autobidPending = {}
    for sessionId in pairs(pending) do
      local target = self.sessionsById and self.sessionsById[sessionId]
      if target then self:AutobidBisItems(target) end
    end
  end)
end

-- Silently bids MAIN_BIS/ALT_BIS (via GetSemanticBidForTier, same as the
-- manual BIS button) on every currently-BIDDING item in `session` whose
-- REAL item ID is in the character's active spec+phase BiS list (Autobid:
-- GetActiveBisSet -- override-aware, same precedence as the RQLA display).
-- Same "never clobber a real response or a manual Pass" guard AutopassUnusable
-- uses -- only fills genuinely empty bid slots.
--
-- item.itemId (the session.itemOrder/session.items key, and what
-- BidOnItem/GetPendingBid key off) is a session-scoped SLOT identifier
-- (Session:AddItem's own auto-incrementing counter, so a session can hand
-- out two copies of the same real item and still tell them apart) -- NOT
-- the WoW item ID. The real WoW item ID is item.id (set by
-- Item:CreateForLink when the item is decoded off the wire, Core/Item.lua).
-- This exact trap was flagged in the original Autobid plan doc; got it
-- backwards on the first pass here, hence bisSet[itemId] never matching.
function Client:AutobidBisItems(session)
  if true then return end
  local autobid = AQLoot.autobid
  if not autobid or not autobid.enabled then return end
  if not session then return end

  local bisSet, bisClassToken, bisTabIndex, bisTokenRewards = autobid:GetActiveBisSet()
  local bisCount = 0
  if bisSet then for _ in pairs(bisSet) do bisCount = bisCount + 1 end end
  AQLoot:Debug(string.format("Autobid: checking session %s, active BiS set has %d item(s)", tostring(session.sessionId), bisCount))
  if not bisSet or not next(bisSet) then return end

  local me = AQLoot.Identity:GetLocalFullName() or AQLoot.player
  local bid = self:GetSemanticBidForTier("BIS", nil)
  local bisLabel = autobid:GetActiveBisLabel()

  for _, itemId in ipairs(session.itemOrder or {}) do
    local item = session.items and session.items[itemId]
    if item then
      local inSet = bisSet[item.id] or false
      local status = item:GetStatus()
      -- item.id is a tier-token's item ID for BIS_LISTS' token-backed entries
      -- (see AutobidData.lua's TOKEN_REWARDS) -- "already own this" must
      -- also recognize the already-redeemed reward, or Autobid would happily
      -- re-bid on a second copy of a token the player has no use for.
      -- Prefer the reward that actually put this token in the set (a list
      -- holding the reward item, see Autobid:GetActiveBisSet) -- it may be
      -- another spec's piece that the spec-scoped lookup wouldn't return.
      local pairedRewardId = (bisTokenRewards and bisTokenRewards[item.id])
        or autobid:GetPairedRewardId(bisClassToken, bisTabIndex, item.id)
      local owned = autobid:IsItemOwned(item.id, pairedRewardId)
      AQLoot:Debug(string.format("Autobid: item %d (real id %s) inBisSet=%s status=%s owned=%s", itemId, tostring(item.id), tostring(inSet), tostring(status), tostring(owned)))
      if inSet and status == AQLoot.STATUS.BIDDING and not owned then
        local existing = session:GetBidForPlayer(item, me)
          or session:GetBidForPlayer(item, AQLoot.player)
        local pending = self:GetPendingBid(session.sessionId, item.itemId)
        AQLoot:Debug(string.format("Autobid: item %d existing=%s pending=%s", itemId, tostring(existing), tostring(pending)))
        if not existing and not pending then
          AQLoot:Debug(string.format("Autobid: bidding %s on item %d (%s)", tostring(bid), itemId, bisLabel))
          self:BidOnItem(item, bid, session, bisLabel)
        end
      end
    end
  end
end

-- Re-checks every currently-tracked session against the BiS set -- used when
-- Autobid is freshly toggled on (or a copy/import/reset changes the active
-- list) so items already sitting open for bid get picked up immediately,
-- not just ones added afterward via ScheduleAutobid's ADD_ITEM hook.
function Client:SweepAutobid()
  if true then return end
  local autobid = AQLoot.autobid
  if not autobid or not autobid.enabled then return end
  if not self.sessionsById then return end
  for _, session in pairs(self.sessionsById) do
    self:ScheduleAutobid(session)
  end
end

-- Combines an abstract tier button (BIS/UPGRADE/PVP/OFFSPEC) with the stored
-- per-character role to produce the actual Protocol.BID value. Offspec is
-- tree-specific (MAIN_OFFSPEC_<TREE>/ALT_OFFSPEC_<TREE>, see
-- Protocol.OFFSPEC_TREES), so it also needs the ranking entry (offspecA/B
-- from AQLoot:GetTalentRanking) to resolve which tree's enum value to use --
-- this is what lets each offspec button map to a genuinely distinct bid
-- value, so plain displayBid == tierBid comparisons correctly highlight only
-- the one actually picked, and Master can show the tree name directly via
-- BID_TEXT without any separate metadata channel.
function Client:GetSemanticBidForTier(tier, offspecEntry)
  if tier == "BIS" then
    return AQLoot.Protocol.BID.MAIN_BIS
  elseif tier == "UPGRADE" then
    return AQLoot.Protocol.BID.MAIN_UPGRADE
  elseif tier == "CONDITIONAL" then
    return AQLoot.Protocol.BID.MAIN_CONDITIONAL
  elseif tier == "PVP" then
    return AQLoot.Protocol.BID.MAIN_PVP
  elseif tier == "OFFSPEC" then
    return AQLoot.Protocol.BID.MAIN_OFFSPEC
  end
  return nil
end

function Client:BidOnItem(item, bid, sessionOverride, isAutobid)
  local session = sessionOverride or self.activeSession
  if not session or not item or not item.itemId then
    -- Silent no-op otherwise -- most commonly hit when self.activeSession
    -- hasn't caught up to a just-created remote session shell yet (item
    -- deltas can outrun the fat, chunked SESSION_START broadcast under raid
    -- contention -- see Master.lua's OnSessionStartChunkSent comment), so a
    -- click during that window previously vanished with zero trace.
    AQLoot:Debug("BidOnItem bailed", "hasSession="..tostring(session ~= nil),
      "hasActiveSession="..tostring(self.activeSession ~= nil),
      "sessionOverride="..tostring(sessionOverride ~= nil),
      "hasItem="..tostring(item ~= nil),
      "itemId="..tostring(item and item.itemId))
    if not session then
      -- The one case a player can actually hit from a real click (missing
      -- item/itemId means the row itself is malformed, not something a user
      -- action produces) -- tell them instead of leaving the click looking
      -- like it did nothing, per the debug trace above.
      AQLoot:Info("Still syncing this session -- try that bid again in a moment.")
    end
    return
  end

  local semanticBid = AQLoot.Protocol:NormalizeBid(bid)
  if not semanticBid then
    AQLoot:Info("That bid type is incompatible with this session.")
    return
  end

  -- Not gated on item:GetStatus()/GetWinner() -- a bid after assignment is
  -- just recorded, never rejected (see the design comment on ApplyOwnerBid-
  -- AndGear). Bid capability must never depend on item-pool-delivered
  -- lifecycle state, only on the item being known locally at all (checked
  -- above).

  -- BidOnItemTrace: entry point for every real bid attempt that clears the
  -- guards above -- pairs with QueueBatchedBidTrace/FlushBidBatchTrace below
  -- to answer, from a live log, whether a click ever actually reaches the
  -- BroadcastProtocolImmediate call, or stalls somewhere in between.
  AQLoot:Debug("BidOnItemTrace", "itemId="..tostring(item.itemId), "bid="..tostring(bid),
    "isLocallyOwned="..tostring(session:IsLocallyOwned()), "isAutobid="..tostring(isAutobid or false))

  local requestId = self:MakeBidRequestId()
  self:UpdateEquippedGear()
  local gear1, gear2 = self:GetEquippedGearForItem(item)
  local note = self:GetLocalNote(session.sessionId, item.itemId)
  if note == nil then
    note = session:GetBidderNote(item, AQLoot.Identity:GetLocalFullName() or AQLoot.player)
  end
  note = AQLoot.Protocol:SanitizeNote(note)
  local payload = {
    requestId = requestId,
    bid = semanticBid,
    gear1 = self:CleanItemString(gear1),
    gear2 = self:CleanItemString(gear2),
    classId = AQLoot.playerClass,
    note = note,
    hasNote = true,
    -- String label (e.g. "Resto/T5") when this bid was auto-placed, false
    -- otherwise -- see Autobid:GetActiveBisLabel/Session:GetBidderAutobid.
    autobid = isAutobid or false,
  }

  if session:IsLocallyOwned() then
    self:TrackPendingBid(requestId, session.sessionId, item.itemId, semanticBid)
    local applied = AQLoot.master:ApplyBidRequest(
      AQLoot.Identity:GetLocalFullName() or AQLoot.player,
      session,
      item.itemId,
      payload
    )
    if applied and session:GetBidForPlayer(item, AQLoot.Identity:GetLocalFullName() or AQLoot.player) == semanticBid then
      self:ClearPendingBid(requestId, session.sessionId, item.itemId)
    elseif not applied then
      -- Rejected outright -- most commonly ApplyBidRequest's own
      -- "session not published yet" guard, hit when this fires during the
      -- background-warm window before the ML has pressed "Open Session
      -- Client" (see Master:PublishOwnedSessionStart's own re-check call
      -- for the other half of this fix). Nothing is actually in flight, so
      -- don't leave a phantom pending entry behind -- GetPendingBid's
      -- "already pending" guard in AutobidBisItems/the manual bid buttons
      -- would otherwise treat this item as spoken for forever and silently
      -- refuse to ever try it again.
      self:ClearPendingBid(requestId, session.sessionId, item.itemId)
    end
  else
    local owner = session.ownerName or session.owner
    if not owner then
      AQLoot:Debug("BidOnItemTrace bailed", "reason=unknown_owner", "itemId="..tostring(item.itemId))
      AQLoot:Error("Cannot bid: session owner is unknown")
      return
    end
    self:TrackPendingBid(requestId, session.sessionId, item.itemId, semanticBid, owner, payload)

    -- Apply locally, immediately -- BID_REQUEST is a RAID broadcast now
    -- (QueueBatchedBid/FlushBidBatch below), but SendCommMessage never
    -- loops a broadcast back to its own sender, so the bidder is the one
    -- client that has to apply its own bid without "observing" it. There
    -- is no more confirmation to wait for; broadcasting IS the action. A
    -- master-side rejection (malformed request only -- see Master:Apply-
    -- BidRequest) is silent now, logged locally on the master's own
    -- machine, not replied -- nothing left undoes this optimistic apply
    -- explicitly; it just self-heals off the next legitimate broadcast for
    -- this item, same as any other drift would.
    local me = AQLoot.Identity:GetLocalFullName() or AQLoot.player
    session:ApplyBidApplied(me, item, semanticBid, payload.gear1, payload.gear2, payload.classId, nil, note, true, payload.autobid, payload.roll)
    self:PersistLocalBid(session.sessionId, item.itemId, semanticBid)

    -- payload/owner passed explicitly, not re-read from pendingBidRequests --
    -- ApplyBidApplied above fires BID_ITEM synchronously, which
    -- Client:OnLocalBidApplied answers by calling ClearPendingBid on this
    -- exact requestId (it thinks it's clearing a confirmed-by-echo bid, the
    -- old architecture's use for that hook). That already deleted
    -- self.pendingBidRequests[requestId] by the time control gets back here
    -- -- QueueBatchedBid used to look the payload back up from there and
    -- silently no-op when it found nothing, which meant every remote bid
    -- applied locally but the RAID broadcast that was supposed to tell
    -- anyone else -- including the master -- never went out. No log, no
    -- error, no confirmation ever expected under this design, so it was
    -- invisible. Confirmed via full send-path trace: 100% reproducible, not
    -- a race -- see AntiquityLootDebugLogDB from 2026-08-11's raid.
    self:QueueBatchedBid(session, item, requestId, payload, owner)
  end

  if self:IsActiveWindowVisible(session) then
    local index = session:GetIndexOfItem(item)
    if index then
      -- "Hide Selected" is a standing mode, not a one-shot sweep -- an item
      -- that now fails the active filter (e.g. just got a bid) should drop
      -- out of view immediately, not wait for the button to be toggled again.
      if self.filter and not self.filter:Evaluate(item) then
        self.window.table:DeleteRowAtIndex(index)
      else
        self.window.table:ReloadRowAtIndex(index, item)
      end
      self:UpdateSessionInfo()
    end
  end
end

-- Accumulates a remote-session bid into a per-session outgoing batch instead
-- of sending BID_REQUEST immediately -- see BID_BATCH_DEBOUNCE/CEILING.
-- Flushes eagerly once every currently-BIDDING item in the session has
-- either an entry in this batch or an already-confirmed bid, since there's
-- nothing left worth waiting for; otherwise the debounce timer (reset on
-- every new addition) or the hard ceiling (fixed from when the batch first
-- opened, never reset) forces it out.
--
-- payload/owner are passed in directly by the caller (BidOnItem) rather
-- than looked up from self.pendingBidRequests[requestId] -- that entry is
-- reliably gone by the time this runs. BidOnItem calls
-- session:ApplyBidApplied just before this, which fires BID_ITEM
-- synchronously; Client:OnLocalBidApplied answers that by calling
-- ClearPendingBid on this exact requestId (repurposed from the old
-- confirmation-received hook, now firing on the immediate local self-apply
-- instead). That deleted pendingBidRequests[requestId] before this function
-- ever got a chance to read it, so every remote bid applied locally and
-- then silently never broadcast -- BroadcastProtocolImmediate was never
-- reached, no error, nothing logged. 100% reproducible, not a timing race
-- -- confirmed against the 2026-08-11 raid log where zero BID_REQUEST ever
-- left the client for anyone above 6.6.1.
function Client:QueueBatchedBid(session, item, requestId, payload, owner)
  if not payload then return end
  AQLoot:Debug("QueueBatchedBidTrace", "itemId="..tostring(item.itemId), "requestId="..tostring(requestId))

  self.bidBatches = self.bidBatches or {}
  local sessionId = session.sessionId
  local batch = self.bidBatches[sessionId]
  if not batch then
    batch = { items = {}, owner = owner, openedAt = GetTime() }
    self.bidBatches[sessionId] = batch
    batch.ceilingHandle = C_Timer.NewTimer(BID_BATCH_CEILING, function()
      self:FlushBidBatch(sessionId)
    end)
  end
  batch.items[item.itemId] = { itemId = item.itemId, payload = payload, requestId = requestId }

  if batch.debounceHandle and batch.debounceHandle.Cancel then
    batch.debounceHandle:Cancel()
  end

  if self:IsBidBatchComplete(session, batch) then
    AQLoot:Debug("QueueBatchedBidTrace batch complete, flushing immediately", "sessionId="..tostring(sessionId))
    self:FlushBidBatch(sessionId)
    return
  end

  batch.debounceHandle = C_Timer.NewTimer(BID_BATCH_DEBOUNCE, function()
    self:FlushBidBatch(sessionId)
  end)
end

function Client:IsBidBatchComplete(session, batch)
  local me = AQLoot.Identity:GetLocalFullName() or AQLoot.player
  for _, itemId in ipairs(session.itemOrder or {}) do
    local item = session.items and session.items[itemId]
    if item and item:GetStatus() == AQLoot.STATUS.BIDDING and not batch.items[itemId] then
      local confirmed = session:GetBidForPlayer(item, me) or session:GetBidForPlayer(item, AQLoot.player)
      if not confirmed then
        return false
      end
    end
  end
  return true
end

-- Sends whatever's accumulated as one broadcast (one item: plain
-- BID_REQUEST, same wire shape as before batching existed; several: one
-- BID_REQUEST_BATCH envelope). The bidder already applied every one of
-- these bids locally in BidOnItem before this ever runs -- this call is
-- purely the outbound broadcast, nothing waits on its result.
function Client:FlushBidBatch(sessionId)
  local batch = self.bidBatches and self.bidBatches[sessionId]
  if not batch then
    AQLoot:Debug("FlushBidBatchTrace bailed, no batch", "sessionId="..tostring(sessionId))
    return
  end
  self.bidBatches[sessionId] = nil
  if batch.debounceHandle and batch.debounceHandle.Cancel then batch.debounceHandle:Cancel() end
  if batch.ceilingHandle and batch.ceilingHandle.Cancel then batch.ceilingHandle:Cancel() end

  local entries = {}
  for _, entry in pairs(batch.items) do
    entries[#entries + 1] = entry
  end
  if #entries == 0 then
    AQLoot:Debug("FlushBidBatchTrace bailed, zero entries", "sessionId="..tostring(sessionId))
    return
  end
  AQLoot:Debug("FlushBidBatchTrace broadcasting", "sessionId="..tostring(sessionId), "entryCount="..#entries)

  -- RAID broadcast, not a whisper to batch.owner -- every raid member
  -- (not just the master) applies this the instant they observe it, see
  -- Client:OnProtocolRemoteBidRequest(Batch). No retry arming here anymore
  -- (see TrackPendingBid's comment) -- the bidder already applied this bid
  -- locally in BidOnItem before this function ever runs.
  if #entries == 1 then
    AQLoot:BroadcastProtocolImmediate(
      AQLoot.Protocol.COMMAND.BID_REQUEST,
      sessionId,
      0,
      entries[1].itemId,
      entries[1].payload
    )
  else
    local items = {}
    for i, entry in ipairs(entries) do
      items[i] = { itemId = entry.itemId, payload = entry.payload }
    end
    AQLoot:BroadcastProtocolImmediate(
      AQLoot.Protocol.COMMAND.BID_REQUEST_BATCH,
      sessionId,
      0,
      nil,
      { items = items }
    )
  end
end

-- Protocol v2 events

-- SESSION_ACK no longer exists. Nobody needs to acknowledge a snapshot:
-- readiness/presence is computed lazily on the master from data it already
-- has (roster minus who's bid, see Master:GetPresenceState), late-officer
-- view-grant runs off ongoing roster reconciliation (Master:Reconcile-
-- PresenceRoster -> SeedViewerAclFromRoster) instead of an ack side effect,
-- and enchanter capability now travels via ENCHANTER_REQUEST -> HELLO
-- (OnProtocolEnchanterRequest below). There is nothing left for any client
-- to report back after processing a snapshot.

function Client:RequestSync(sessionId, target, reason)
  -- Every RequestSync call site (unknown_session, unknown_item,
  -- revision_gap/stale_revision via RequestSyncOnRejectedRevision, etc.)
  -- funnels through here, so logging once centrally covers all of them --
  -- previously nothing logged which reason actually triggered a given
  -- resync, on either end of the wire (see Master:OnProtocolSyncRequest's
  -- "SyncReqTrace entry" for the other half).
  AQLoot:Debug("RequestSyncTrace", "reason="..tostring(reason), "sessionId="..tostring(sessionId),
    "target="..tostring(target))
  AQLoot.Sync:Request(sessionId, target, reason)
end

-- "stale_revision" isn't always a genuine duplicate/replay -- deltas for
-- different mutation types travel at different CTL priorities (e.g.
-- immediate ITEM_ADDED vs. an ALERT-tier ASSIGN_ITEM), so arrival order
-- at a client
-- doesn't always match the order the master applied them in. A message
-- that's actually fresh can land after the client's revision counter was
-- already bumped by something unrelated and get misjudged as stale.
-- Unlike revision_gap, that used to be a silent, unrecoverable drop for
-- every delta handler below. Request the same resync Sync:Request already
-- debounces/coalesces per (sessionId, target), so a genuinely stale replay
-- doesn't cause a resync storm.
function Client:RequestSyncOnRejectedRevision(sessionId, sender, reason)
  if reason == "revision_gap" or reason == "stale_revision" then
    self:RequestSync(sessionId, sender, reason)
  end
end

function Client:ReplaceOwnerSessions(ownerGuid, keepSessionId)
  if not ownerGuid then return end

  local stale = {}
  for sessionId, session in pairs(self.sessionsById) do
    if sessionId ~= keepSessionId and session.ownerGuid == ownerGuid and not session:IsLocallyOwned() then
      stale[#stale + 1] = sessionId
    end
  end
  for i = 1, #stale do
    self:OnProtocolSessionEnd(stale[i])
  end
end

function Client:CreateRemoteSessionShell(sender, sessionId, ownerGuid, ownerName)
  local session = AQLoot.Session:Create(ownerName or sender, {
    sessionId = sessionId,
    ownerGuid = ownerGuid,
    ownerName = ownerName or sender,
    readOnly = true,
  })
  session:RegisterCallback(AQLoot.MESSAGE.BID_ITEM, function(_, bidSession, item, bid, bidder)
    self:OnLocalBidApplied(bidSession, item, bid, bidder)
  end)
  -- A session hitting 0 items locally (e.g. the ML clearing awarded items
  -- before adding the next batch) is not the same as the session ending --
  -- the owner sends an explicit SESSION_END for that (handled by the
  -- P.SESSION_END callback below). Treating zero-items as "ended" here used
  -- to self-tombstone the session (SessionRegistry:EndSession), which then
  -- permanently rejected every later ITEM_ADDED/SESSION_SNAPSHOT for it --
  -- the item silently never showing up, and no way back in short of the
  -- 15-minute tombstone TTL.
  session:RegisterCallback(AQLoot.MESSAGE.ON_CHANGE, function(_, changedSession, index)
    self:OnSessionChanged(changedSession, false, index)
    self:NotifySessionsChanged()
  end)
  self:IndexSession(session)
  local registered, registerErr = AQLoot.SessionRegistry:Register(session)
  if not registered and registerErr == "owner_already_has_session" then
    self:ReplaceOwnerSessions(ownerGuid, sessionId)
    AQLoot.SessionRegistry:Register(session)
  end
  return session
end

-- Lean mid-window / manual probe from ML. ACK if we already have the session; else pull once.
function Client:OnProtocolSessionInvite(sender, envelope)
  if not envelope or not envelope.sessionId then return end
  if AQLoot.Identity:IsSamePlayer(sender, AQLoot.player) then return end
  if AQLoot.master and AQLoot.master.ownSession
    and envelope.sessionId == AQLoot.master.ownSession.sessionId
  then
    return
  end

  local payload = envelope.payload or {}
  local wantOpen = payload.autoOpen ~= false
  local needRevision = envelope.revision or payload.revision or 0
  local session = self.sessionsById[envelope.sessionId]

  if session and not session.preloading and (session.itemRevision or 0) >= needRevision and session:GetItemCount() > 0 then
    if wantOpen then
      self:MaybeAutoOpenSession(sender, session, { autoOpen = true })
    end
    return
  end

  if wantOpen then
    self.pendingOpenSessionId = envelope.sessionId
  end

  -- Rate-limit pull so a stuck invite cannot ping-pong with ML snapshots.
  local now = GetTime()
  self._inviteMissAt = self._inviteMissAt or {}
  local key = envelope.sessionId
  local last = self._inviteMissAt[key] or 0
  if (now - last) < 8 then
    return
  end
  self._inviteMissAt[key] = now
  self:RequestSync(envelope.sessionId, sender, "invite_miss")
end

-- Silent raid warm before Open Client. No ACK / autopass / UI open.
function Client:OnProtocolPreloadBegin(sender, envelope)
  if not envelope or not envelope.sessionId then return end
  if AQLoot.Identity:IsSamePlayer(sender, AQLoot.player) then return end
  if AQLoot.master and AQLoot.master.ownSession
    and envelope.sessionId == AQLoot.master.ownSession.sessionId
  then
    return
  end

  local payload = envelope.payload or {}
  local ownerGuid = payload.ownerGuid or select(1, AQLoot.Identity:ParseSessionId(envelope.sessionId))
  if ownerGuid and AQLoot.Identity:IsSamePlayer(ownerGuid, AQLoot.Identity:GetLocalGuid()) then
    return
  end
  if ownerGuid and not AQLoot.Identity:IsSamePlayer(sender, ownerGuid) then
    return
  end

  -- A delayed/reordered PRELOAD_BEGIN for a session that's already ended
  -- must not resurrect it -- SessionRegistry:Register (called inside
  -- CreateRemoteSessionShell) unconditionally clears any tombstone for the
  -- sessionId it's registering, so creating a shell here for stale traffic
  -- defeated the entire tombstone-rejection mechanism for exactly the case
  -- it exists for. Same fix applied at every other CreateRemoteSessionShell
  -- call site (see SessionRegistry:IsTombstoned).
  if not self.sessionsById[envelope.sessionId] and AQLoot.SessionRegistry:IsTombstoned(envelope.sessionId) then
    return
  end

  if ownerGuid then
    self:ReplaceOwnerSessions(ownerGuid, envelope.sessionId)
  end

  local session = self.sessionsById[envelope.sessionId]
  if not session then
    session = self:CreateRemoteSessionShell(sender, envelope.sessionId, ownerGuid, payload.ownerName)
  end
  session.preloading = true
  session.itemRevision = 0
  session.bidRevision = 0
  if payload.nextItemId then
    session.nextItemId = payload.nextItemId
  end
  if payload.policy then
    session.policy = payload.policy
  end
  self:NotifySessionsChanged()
end

function Client:OnProtocolSessionStart(sender, envelope)
  if not envelope or not envelope.sessionId then return end
  if AQLoot.Identity:IsSamePlayer(sender, AQLoot.player) then return end

  self:PruneStaleActiveBids()

  -- Never ingest our own ML session as a remote snapshot (solo self-whisper /
  -- channel echo). That used to ApplySnapshot(..., readOnly) onto ownSession.
  if AQLoot.master and AQLoot.master.ownSession
    and envelope.sessionId == AQLoot.master.ownSession.sessionId
  then
    return
  end

  -- Snapshots owned by the local player belong on master.ownSession only.
  -- Ingesting them as remotes hid "Your Session" after reload races.
  local snapshotOwnerGuid = envelope.payload and envelope.payload.ownerGuid
    or select(1, AQLoot.Identity:ParseSessionId(envelope.sessionId))
  if snapshotOwnerGuid and AQLoot.Identity:IsSamePlayer(snapshotOwnerGuid, AQLoot.Identity:GetLocalGuid()) then
    return
  end

  -- A scoped reply (Master:OnProtocolSyncRequest's two-axis scoping --
  -- Session:BuildItemPoolSnapshot/BuildBidPoolSnapshot) only ever gets sent
  -- to a client already known to be caught up on the OTHER axis, so it's
  -- handled entirely separately from the full-bootstrap logic below: no
  -- shell creation, no ReplaceOwnerSessions, no chat announcement. Just
  -- find the existing session and apply the one pool that's actually here.
  local scope = envelope.payload and envelope.payload.scope
  if scope == "item" or scope == "bid" then
    local existing = self.sessionsById[envelope.sessionId]
    if not existing then return end
    local ownerGuid = envelope.payload.ownerGuid or select(1, AQLoot.Identity:ParseSessionId(envelope.sessionId))
    if ownerGuid and not AQLoot.Identity:IsSamePlayer(sender, ownerGuid) then
      AQLoot:Debug("Ignoring scoped sync reply from non-owner", sender, envelope.sessionId)
      return
    end
    if scope == "item" then
      existing:ApplyItemPoolSnapshot(envelope.payload)
    else
      existing:ApplyBidPoolSnapshot(envelope.payload)
    end
    self:NotifySessionsChanged()
    return
  end

  -- Full snapshots may close revision gaps; delta revisions stay strict
  -- elsewhere. A stale one is now a hard reject like anywhere else -- there's
  -- no officer-exclusive payload left to salvage out of outdated data (gear/
  -- votes ride their own direct broadcasts now, see Session:BuildSnapshot).
  local accepted, reason = AQLoot.SessionRegistry:ShouldAcceptSnapshot(envelope.sessionId,
    envelope.payload and envelope.payload.itemRevision, envelope.payload and envelope.payload.bidRevision)
  if not accepted then
    return
  end

  local snapshot = envelope.payload
  if not snapshot or not snapshot.items then return end
  local isPreload = snapshot.preload and not snapshot.autoOpen

  local ownerGuid = snapshot.ownerGuid or select(1, AQLoot.Identity:ParseSessionId(envelope.sessionId))
  local senderGuid = AQLoot.Identity:GetGuid(sender)
  if ownerGuid and senderGuid and not AQLoot.Identity:IsSamePlayer(sender, ownerGuid) then
    AQLoot:Debug("Ignoring session snapshot from non-owner", sender, envelope.sessionId)
    return
  end

  -- One active remote session per owner; drop ghost generations from missed SESSION_END.
  if ownerGuid then
    self:ReplaceOwnerSessions(ownerGuid, envelope.sessionId)
  end

  -- Same-revision snapshots must not full-replace live bid state (wipes responses
  -- and feels like rubber-banding). Ack + optional open only.
  if reason == "duplicate_revision" and self.sessionsById[envelope.sessionId] then
    local existing = self.sessionsById[envelope.sessionId]
    -- The full-path re-check below (after this branch's early returns)
    -- never runs for a duplicate_revision snapshot -- re-check here too,
    -- or a view request that happened to land on this path never flips
    -- Master into remote-view mode.
    if AQLoot.master then
      AQLoot.master:RecheckPendingView(existing)
    end
    if isPreload then
      existing.preloading = true
      self:NotifySessionsChanged()
      return
    end
    existing.preloading = nil
    self:ScheduleLootAck(existing)
    self:ScheduleAutopass(existing)
    self:ScheduleAutobid(existing)
    local wakeOpen = self.pendingWakeOpen
    self.pendingWakeOpen = nil
    if self.pendingOpenSessionId == existing.sessionId then
      self.pendingOpenSessionId = nil
      self:MaybeAutoOpenSession(sender, existing, { autoOpen = true })
    elseif snapshot.autoOpen or wakeOpen then
      self:MaybeAutoOpenSession(sender, existing, { autoOpen = true })
    end
    self:NotifySessionsChanged()
    return
  end

  -- Delayed/reordered traffic for an already-ended session must not
  -- resurrect it -- see the matching comment in OnProtocolPreloadBegin.
  if not self.sessionsById[envelope.sessionId] and AQLoot.SessionRegistry:IsTombstoned(envelope.sessionId) then
    return
  end

  local session = self.sessionsById[envelope.sessionId]
  local created = false
  if not session then
    session = self:CreateRemoteSessionShell(sender, envelope.sessionId, ownerGuid, snapshot.ownerName)
    created = true
  end

  if ownerGuid then
    session.ownerGuid = ownerGuid
  end

  session:ApplySnapshot(snapshot)
  self:RestoreLocalBids(session)
  self:ReconcilePendingBidsForSession(session)
  if isPreload then
    session.preloading = true
    if created then
      -- Quiet warm — don't spam "started a new session" before Open Client.
      AQLoot:Debug("Preloaded session shell", envelope.sessionId, sender)
    end
    self:NotifySessionsChanged()
    return
  end

  session.preloading = nil
  if created then
    AQLoot:NotifyLocal(string.format("%s started a new session", snapshot.ownerName or sender), nil, nil, nil, false)
  end

  -- If this snapshot is what a pending view request was waiting on, this is
  -- where it completes -- see Master:RecheckPendingView.
  if AQLoot.master then
    AQLoot.master:RecheckPendingView(session)
    -- Gated on `created` (a genuinely new sessionId), not every resync of
    -- an already-known session -- mirrors RQL's own MaybeAutoOpenSession
    -- (above) in spirit, but a session only starts once, so there's no
    -- separate dismissed-tracking needed here the way Client's autoOpen has.
    if created then
      AQLoot.master:MaybeAutoViewSession(session)
    end
  end

  self:ScheduleLootAck(session)

  if self.pendingSessionId == session.sessionId then
    self:SetActiveSession(session)
  else
    -- Empty local "owned" sessions must not hide the live remote session.
    self:PreferActiveSession(session)
  end
  -- ACK first (presence READY), then autopass unusable so ML shows Autopass
  -- instead of "Candidate is selecting…". Manual bids still override.
  self:ScheduleAutopass(session)
  self:ScheduleAutobid(session)
  local wakeOpen = self.pendingWakeOpen
  self.pendingWakeOpen = nil
  if self.pendingOpenSessionId == session.sessionId then
    self.pendingOpenSessionId = nil
    self:MaybeAutoOpenSession(sender, session, { autoOpen = true })
  elseif snapshot.autoOpen or wakeOpen then
    self:MaybeAutoOpenSession(sender, session, { autoOpen = true })
  else
    self:MaybeAutoOpenSession(sender, session, snapshot)
  end
  self:NotifySessionsChanged()
end

function Client:OnProtocolSessionEnd(sessionId)
  if not sessionId then return end

  -- Master owns lifecycle of the live ownSession via PublishOwnedSessionEnd.
  -- Never tombstone that pointer from an echoed/remote SESSION_END — that left
  -- "Your Session" visible but Add/Clear failing with read-only errors.
  if AQLoot.master and AQLoot.master.ownSession
    and sessionId == AQLoot.master.ownSession.sessionId
  then
    return
  end

  local session = self.sessionsById[sessionId]
  local wasLocal = session and AQLoot.Identity:IsSamePlayer(session.ownerGuid, AQLoot.Identity:GetLocalGuid())
  AQLoot.SessionRegistry:EndSession(sessionId, session and session.itemRevision or 0, "remote_end",
    session and session.bidRevision or 0)

  if type(AntiquityLootCharDB) == "table" and type(AntiquityLootCharDB.activeBids) == "table" then
    AntiquityLootCharDB.activeBids[sessionId] = nil
  end

  for requestId, pending in pairs(self.pendingBidRequests) do
    if pending.sessionId == sessionId then
      if pending.retryHandle and pending.retryHandle.Cancel then
        pending.retryHandle:Cancel()
      end
      self.pendingBidRequests[requestId] = nil
      local key = self:PendingBidKey(pending.sessionId, pending.itemId)
      if self.pendingBidByItem[key] == requestId then
        self.pendingBidByItem[key] = nil
      end
    end
  end

  -- Any not-yet-flushed outgoing batch for this session is now orphaned --
  -- the pending-bid entries it references were just cleared above, and this
  -- session generation is gone, so there's nothing left to send it to.
  local batch = self.bidBatches and self.bidBatches[sessionId]
  if batch then
    if batch.debounceHandle and batch.debounceHandle.Cancel then batch.debounceHandle:Cancel() end
    if batch.ceilingHandle and batch.ceilingHandle.Cancel then batch.ceilingHandle:Cancel() end
    self.bidBatches[sessionId] = nil
  end

  if session then
    self:ClearPinnedSession(sessionId)
    self:UnindexSession(session)
    if session == self.activeSession then
      self:SetActiveSession(self:GetFallbackSession())
    else
      self:UpdateSessionInfo(true)
    end
    if AQLoot.master and AQLoot.master.OnClientSessionRemoved then
      AQLoot.master:OnClientSessionRemoved(sessionId, session)
    else
      self:NotifySessionsChanged()
    end
    if wasLocal and AQLoot.master and AQLoot.master.ownSession then
      self:BindOwnedSession(AQLoot.master.ownSession)
    end
  end
end

function Client:OnProtocolItemAdded(session, item, index)
  self:BindOwnedSession(session)
  if self:IsActiveWindowVisible(session) then
    if not self.filter or self.filter:Evaluate(item) then
      self.window.table:CreateRow("AQLootItemRow", index, item, function(r, i)
        self:ConfigureItemRow(r, i)
      end)
      self:UpdateSessionInfo()
    end
  elseif not self.activeSession then
    self:SetActiveSession(session)
  end
end

function Client:OnProtocolItemRemoved(session, itemId, index)
  self:BindOwnedSession(session)
  if self:IsActiveWindowVisible(session) and index then
    self.window.table:DeleteRowAtIndex(index)
    self:UpdateSessionInfo()
  end
end

function Client:OnProtocolAssignItem(session, itemId, winner, isByRandom, reason)
  self:BindOwnedSession(session)
  local item = session:GetItemById(itemId)
  if not item then return end
  local index = session:GetIndexOfItemId(itemId)
  if AQLoot.Identity:IsSamePlayer(winner, AQLoot.Identity:GetLocalFullName() or AQLoot.player) then
    if reason == AQLoot.Protocol.ASSIGNMENT.DISENCHANT then
      -- Disenchant assignments never play the raid warning sound, regardless of the pref.
      AQLoot:NotifyLocal(string.format("%s was assigned to you for disenchanting", item.link), nil, nil, nil, false)
    else
      AQLoot:NotifyLocal(string.format("You won %s", item.link))
    end
  end
  -- This is the ML's own session (Master.lua's direct-call shortcut for its
  -- own client), so TradeQueue population belongs here too, not just on the
  -- remote-raider path below -- it's the one hook every raider's client
  -- (ML included) runs for every assignment, which is what lets a single
  -- holder/winner check in TradeQueue cover all three roles.
  if AQLoot.tradeQueue then
    AQLoot.tradeQueue:OnItemAssigned(session, item, winner, reason, session:GetAssignmentHolder(item))
  end
  if self:IsActiveWindowVisible(session) and index then
    self.window.table:ReloadRowAtIndex(index, item)
  end
end

-- Mirrors OnProtocolAssignItem's shape (same-session direct-call shortcut,
-- row reload), minus the "you won"-style notification -- there's no winner
-- to notify about here, just the item going back up for bidding.
function Client:OnProtocolReopenItem(session, itemId)
  self:BindOwnedSession(session)
  local item = session:GetItemById(itemId)
  if not item then return end
  local index = session:GetIndexOfItemId(itemId)
  if AQLoot.tradeQueue then
    AQLoot.tradeQueue:OnItemReopened(session, item)
  end
  if self:IsActiveWindowVisible(session) and index then
    self.window.table:ReloadRowAtIndex(index, item)
  end
end

function Client:RejectNonOwnerMutation(sender, session)
  if not session then return true end
  if session:IsOwnedBy(sender) then return false end
  AQLoot:Debug("Rejected mutation from non-owner", sender, session.sessionId)
  return true
end

-- Shared session resolution for the single-entry and batch ITEM_ADDED
-- handlers below.
function Client:GetSessionForItemAdded(sender, envelope)
  if AQLoot.Identity:IsSamePlayer(sender, AQLoot.player) then return nil end
  local session = self.sessionsById[envelope.sessionId]
  -- Delayed/reordered traffic for an already-ended session must not
  -- resurrect it -- see the matching comment in OnProtocolPreloadBegin.
  if not session and AQLoot.SessionRegistry:IsTombstoned(envelope.sessionId) then
    return nil
  end
  if not session then
    -- Used to drop the ENTIRE message here (every item in it, batch or
    -- not) and wait on a full resync to recover -- live-diagnosed taking
    -- 51-84s in a real raid (SYNC_REQUEST/reply throttling under raid-scale
    -- concurrent load), reported as items simply not showing up for a long
    -- stretch after the loot master opened a session. A client missing its
    -- SESSION_PRELOAD_BEGIN/SESSION_START (late join, reload, a busy raid
    -- crowding it out) has no shell to apply these items to -- so create
    -- a minimal one right here instead of discarding real data we already
    -- have in hand. Still request a sync too, to catch anything genuinely
    -- missed before this message (bids, other item lifecycle events) --
    -- Sync:Request's own debounce/cooldown keeps this from adding to a
    -- resync storm.
    -- ownerGuid derived from the sessionId string itself (same pattern
    -- OnProtocolSessionStart uses) -- NewSessionState falls back to the
    -- LOCAL player's own GUID if ownerGuid is omitted and the sender's
    -- name can't be resolved via roster lookup, which would silently
    -- misattribute ownership and make every later mutation from the real
    -- owner get rejected as "non-owner".
    local ownerGuid = select(1, AQLoot.Identity:ParseSessionId(envelope.sessionId))
    session = self:CreateRemoteSessionShell(sender, envelope.sessionId, ownerGuid, sender)
    self:RequestSync(envelope.sessionId, sender, "unknown_session")

    -- The shell above sits inert until the real SESSION_PRELOAD_BEGIN/
    -- SESSION_START (self.activeSession only gets pointed at a session via
    -- OnProtocolSessionStart/PreferActiveSession) actually arrives -- under
    -- raid-scale outbound congestion that fat, chunked broadcast can lag the
    -- small, fast item deltas that already created this shell by tens of
    -- seconds (live-diagnosed: 27-71s in a real raid). Nothing about
    -- clicking Bid during that gap fails loudly -- Client:BidOnItem reads
    -- self.activeSession as its default target, finds nil, and silently
    -- no-ops (see its own guard). Promote the shell immediately instead of
    -- waiting, same CanAutoSwitchTo gate BindOwnedSession already uses for
    -- owned sessions, so the window/bid path is usable off whatever real
    -- item data we already have in hand rather than blocked on a broadcast
    -- that may still be a minute away.
    if not self.activeSession and self:CanAutoSwitchTo(session.sessionId) then
      self:SetActiveSession(session)
    end
  end
  if self:RejectNonOwnerMutation(sender, session) then return nil end
  return session
end

-- Shared by OnProtocolRemoteItemAdded (one entry) and
-- OnProtocolRemoteItemAddedBatch (many entries folded into one envelope by
-- Master:FlushItemAddedBatch) -- applies exactly one item's add.
function Client:ApplyItemAddedEntry(sender, session, itemPayload, index, revision)
  -- allowForwardJump: this client no longer receives every bid (whisper-only
  -- to the bidder/officers now, see Master:ApplyBidRequest), so its local
  -- revision can legitimately be far behind by the time an item lifecycle
  -- event lands -- that's not a gap needing a resync, see ShouldAcceptItemRevision.
  local accepted, reason = AQLoot.SessionRegistry:ShouldAcceptItemRevision(session.sessionId, revision, true)

  local ok, item, index2
  if accepted then
    ok, item, index2 = session:ApplyItemAdded(itemPayload, index, revision)
  elseif reason == "stale_revision" then
    -- An ITEM_ADDED entry is self-contained (the item's full payload, not
    -- an incremental diff) -- apply it directly rather than dropping it
    -- and waiting on a resync, matching the identical precedent in
    -- ApplyBidRequestEntry (which applies unconditionally, with no revision
    -- check at all). A dropped item previously only came back once
    -- RequestSyncOnRejectedRevision's resync completed, which can take
    -- several seconds under raid-scale SYNC_REQUEST/reply throttling
    -- (SYNC_REPLY_COOLDOWN, fanout coalescing) -- live-reported as "Add
    -- All -> Open Session" showing only 1 item for ~10s before the rest
    -- appeared all at once. nil revision, same as the bid case, so the
    -- counter is never regressed.
    ok, item, index2 = session:ApplyItemAdded(itemPayload, index, nil)
  else
    self:RequestSyncOnRejectedRevision(session.sessionId, sender, reason)
    return
  end
  if not ok then return end

  -- Preload warm must not autopass or open UI before the ML presses Open Client.
  if not session.preloading then
    self:ScheduleLootAck(session, item and item.itemId)
    self:ScheduleAutopass(session)
    self:ScheduleAutobid(session)
  end

  if self:IsActiveWindowVisible(session) then
    if not self.filter or self.filter:Evaluate(item) then
      self.window.table:CreateRow("AQLootItemRow", index2, item, function(r, i)
        self:ConfigureItemRow(r, i)
      end)
      self:UpdateSessionInfo()
    end
  end
end

function Client:OnProtocolRemoteItemAdded(sender, envelope)
  local session = self:GetSessionForItemAdded(sender, envelope)
  if not session then return end

  self:ApplyItemAddedEntry(sender, session, envelope.payload.item, envelope.payload.index, envelope.revision)
  self:NotifySessionsChanged()
end

function Client:OnProtocolRemoteItemAddedBatch(sender, envelope)
  local session = self:GetSessionForItemAdded(sender, envelope)
  if not session then return end

  local items = envelope.payload and envelope.payload.items
  if type(items) ~= "table" then return end

  for _, entry in ipairs(items) do
    if entry and entry.itemId then
      self:ApplyItemAddedEntry(sender, session, entry.item, entry.index, entry.revision)
    end
  end
  self:NotifySessionsChanged()
end

function Client:OnProtocolRemoteItemRemoved(sender, envelope)
  if AQLoot.Identity:IsSamePlayer(sender, AQLoot.player) then return end
  local session = self.sessionsById[envelope.sessionId]
  -- Delayed/reordered traffic for an already-ended session must not
  -- resurrect it -- see the matching comment in OnProtocolPreloadBegin.
  if not session and AQLoot.SessionRegistry:IsTombstoned(envelope.sessionId) then
    return
  end
  if not session then
    -- Same gap/fix as GetSessionForAssignItem/GetSessionForItemAdded --
    -- used to silently drop with zero recovery trigger.
    local ownerGuid = select(1, AQLoot.Identity:ParseSessionId(envelope.sessionId))
    session = self:CreateRemoteSessionShell(sender, envelope.sessionId, ownerGuid, sender)
    self:RequestSync(envelope.sessionId, sender, "unknown_session")
  end
  if self:RejectNonOwnerMutation(sender, session) then return end

  -- allowForwardJump: see the comment in OnProtocolRemoteItemAdded.
  local accepted, reason = AQLoot.SessionRegistry:ShouldAcceptItemRevision(envelope.sessionId, envelope.revision, true)

  local ok, _, _, index
  if accepted then
    ok, _, _, index = session:ApplyItemRemoved(envelope.itemId, envelope.revision)
  elseif reason == "stale_revision" then
    -- Self-contained entry (one itemId, a one-time monotonic removal --
    -- removedItemIds prevents itemId reuse, so this is idempotent) --
    -- apply directly instead of dropping it and waiting on a resync, same
    -- rationale as ApplyItemAddedEntry/ApplyAssignItemEntry. A missed
    -- removal is worse than a missed add: it leaves a ghost item in the
    -- client's list that the master already cleared, sitting there until
    -- the resync catches up. nil revision so the counter is never regressed.
    ok, _, _, index = session:ApplyItemRemoved(envelope.itemId, nil)
  else
    self:RequestSyncOnRejectedRevision(envelope.sessionId, sender, reason)
    return
  end
  if not ok then return end

  -- Do NOT treat a resulting item count of 0 as the session ending -- that
  -- was the same false-positive self-tombstone as the ON_CHANGE hook in
  -- CreateRemoteSessionShell (see the comment there): the ML clearing out
  -- awarded items before adding the next batch legitimately empties the
  -- session for a moment, and tombstoning here permanently rejects the
  -- ITEM_ADDED that follows. Real session end still arrives as an explicit
  -- SESSION_END, handled separately.

  if self:IsActiveWindowVisible(session) and index then
    self.window.table:DeleteRowAtIndex(index)
    self:UpdateSessionInfo()
  end
  self:NotifySessionsChanged()
end

-- Second return value (wasUnknown) tells ApplyAssignItemEntry not to fire
-- its OWN "unknown_item" resync on top of the "unknown_session" one just
-- requested here -- a freshly-created shell has no items by definition,
-- so the item lookup failing right after is expected, not a second gap.
function Client:GetSessionForAssignItem(sender, envelope)
  if AQLoot.Identity:IsSamePlayer(sender, AQLoot.player) then return nil end
  local session = self.sessionsById[envelope.sessionId]
  -- Delayed/reordered traffic for an already-ended session must not
  -- resurrect it -- see the matching comment in OnProtocolPreloadBegin.
  if not session and AQLoot.SessionRegistry:IsTombstoned(envelope.sessionId) then
    return nil
  end
  if not session then
    -- Same fix as GetSessionForItemAdded (which this used to NOT mirror at
    -- all): used to just drop the award here and return nil, with zero
    -- recovery trigger -- no shell, no RequestSync -- unlike every sibling
    -- handler. A client missing its session shell (late join, reload, a
    -- busy raid crowding out SESSION_PRELOAD_BEGIN/SESSION_START) would
    -- silently lose the award until some UNRELATED resync eventually
    -- happened to land -- live-reported as award announcements showing up
    -- 5+ minutes late. ApplyAssignItemEntry still needs the actual item to
    -- exist in session.items to apply the award itself (a shell alone
    -- isn't enough), but creating the shell + requesting a sync here means
    -- that resync fires immediately instead of waiting on chance.
    local ownerGuid = select(1, AQLoot.Identity:ParseSessionId(envelope.sessionId))
    session = self:CreateRemoteSessionShell(sender, envelope.sessionId, ownerGuid, sender)
    self:RequestSync(envelope.sessionId, sender, "unknown_session")
    if self:RejectNonOwnerMutation(sender, session) then return nil end
    return session, true
  end
  if self:RejectNonOwnerMutation(sender, session) then return nil end
  return session, false
end

-- Shared by OnProtocolRemoteAssignItem (one entry) and
-- OnProtocolRemoteAssignItemBatch (many entries folded into one envelope by
-- Master:FlushAssignBatch) -- applies exactly one item's award.
function Client:ApplyAssignItemEntry(sender, session, itemId, winner, isByRandom, revision, reason, sessionWasUnknown, holder)
  -- allowForwardJump: see the comment in OnProtocolRemoteItemAdded.
  local accepted, rejectReason = AQLoot.SessionRegistry:ShouldAcceptBidRevision(session.sessionId, revision, true)

  local assignmentReason = reason or AQLoot.Protocol.ASSIGNMENT.STANDARD
  local applied
  if accepted then
    applied = session:ApplyAssignment(itemId, winner, isByRandom, revision, assignmentReason, holder)
  elseif rejectReason == "stale_revision" then
    -- Self-contained entry (one item's final winner) -- apply directly
    -- instead of dropping it and waiting on a resync, same rationale as
    -- ApplyItemAddedEntry/ApplyBidRequestEntry. nil revision so the
    -- counter is never regressed.
    applied = session:ApplyAssignment(itemId, winner, isByRandom, nil, assignmentReason, holder)
  else
    self:RequestSyncOnRejectedRevision(session.sessionId, sender, rejectReason)
    return
  end
  if not applied then
    -- ApplyAssignment fails silently for two different reasons: no winner
    -- (malformed, shouldn't happen) or the item itself isn't known yet --
    -- e.g. this ASSIGN_ITEM raced ahead of its own ITEM_ADDED. Only the
    -- latter is a recoverable sync gap; mirror the unknown_session
    -- recovery these handlers already have, for the unknown-item case.
    -- Skip it if the SESSION itself was just discovered this call
    -- (sessionWasUnknown) -- a freshly-created shell has no items by
    -- definition, so GetSessionForAssignItem's own "unknown_session"
    -- resync already covers this; firing a second one here would be a
    -- redundant duplicate, not a distinct gap.
    if winner and not sessionWasUnknown and not session:GetItemById(itemId) then
      self:RequestSync(session.sessionId, sender, "unknown_item")
    end
    return
  end

  local item = session:GetItemById(itemId)

  -- Every raider's own local loot-history copy (Core/History.lua) -- the
  -- session owner records their own copy directly from Session:AssignItem
  -- (Core/Session.lua), never routed back through here for their own
  -- broadcast (AQLoot.lua's OnProtocolCommReceived drops self-sent,
  -- non-whisper messages). This is specifically every OTHER raider
  -- observing the award over the wire, which is the whole point of the
  -- per-raider-independent-copy design -- no separate broadcast needed,
  -- the assignment data was already arriving here regardless.
  if AQLoot.History and item and winner then
    AQLoot.History:RecordAward(item, winner, assignmentReason, session.sessionId)
  end

  -- Same TradeQueue hook as the local-session shortcut (OnProtocolAssignItem)
  -- -- every raider's client runs this for every assignment, so the
  -- holder/winner branch inside TradeQueue:OnItemAssigned covers all three
  -- roles (ML, physical holder, winner) regardless of whose broadcast it is.
  if AQLoot.tradeQueue and item then
    AQLoot.tradeQueue:OnItemAssigned(session, item, winner, assignmentReason, session:GetAssignmentHolder(item))
  end

  if item and item.link and winner then
    -- No local chat echo here -- Master:OnAssignItem now sends a real
    -- SendChatMessage to RAID/PARTY, which every member (addon or not)
    -- already sees; printing a second, addon-only copy would duplicate it.
    if AQLoot.Identity:IsSamePlayer(winner, AQLoot.Identity:GetLocalFullName() or AQLoot.player) then
      if assignmentReason == AQLoot.Protocol.ASSIGNMENT.DISENCHANT then
        -- Disenchant assignments never play the raid warning sound, regardless of the pref.
        AQLoot:NotifyLocal(string.format("%s was assigned to you for disenchanting", item.link), nil, nil, nil, false)
      else
        AQLoot:NotifyLocal(string.format("You won %s", item.link))
      end
    end
  end

  local index = session:GetIndexOfItemId(itemId)
  if self:IsActiveWindowVisible(session) and index then
    self.window.table:ReloadRowAtIndex(index, item)
  end
end

function Client:OnProtocolRemoteAssignItem(sender, envelope)
  local session, wasUnknown = self:GetSessionForAssignItem(sender, envelope)
  if not session then return end

  local winner = envelope.payload and envelope.payload.winner
  local isByRandom = envelope.payload and envelope.payload.isByRandom
  local reason = envelope.payload and envelope.payload.reason
  local holder = envelope.payload and envelope.payload.holder
  self:ApplyAssignItemEntry(sender, session, envelope.itemId, winner, isByRandom, envelope.revision, reason, wasUnknown, holder)
end

function Client:OnProtocolRemoteAssignItemBatch(sender, envelope)
  local session, wasUnknown = self:GetSessionForAssignItem(sender, envelope)
  if not session then return end

  local entries = envelope.payload and envelope.payload.entries
  if type(entries) ~= "table" then return end

  for _, entry in ipairs(entries) do
    if entry and entry.itemId then
      local payload = entry.payload or {}
      self:ApplyAssignItemEntry(sender, session, entry.itemId, payload.winner, payload.isByRandom, entry.revision, payload.reason, wasUnknown, payload.holder)
    end
  end
end

-- Mirrors OnProtocolRemoteAssignItem's shape (owner/revision guards, apply,
-- row reload), minus the chat announcement -- reopening isn't a new award
-- worth broadcasting to the raid.
function Client:OnProtocolRemoteReopenItem(sender, envelope)
  if AQLoot.Identity:IsSamePlayer(sender, AQLoot.player) then return end
  local session = self.sessionsById[envelope.sessionId]
  -- Delayed/reordered traffic for an already-ended session must not
  -- resurrect it -- see the matching comment in OnProtocolPreloadBegin.
  if not session and AQLoot.SessionRegistry:IsTombstoned(envelope.sessionId) then
    return
  end
  local sessionWasUnknown = false
  if not session then
    -- Same gap/fix as GetSessionForAssignItem/GetSessionForItemAdded --
    -- used to silently drop with zero recovery trigger.
    sessionWasUnknown = true
    local ownerGuid = select(1, AQLoot.Identity:ParseSessionId(envelope.sessionId))
    session = self:CreateRemoteSessionShell(sender, envelope.sessionId, ownerGuid, sender)
    self:RequestSync(envelope.sessionId, sender, "unknown_session")
  end
  if self:RejectNonOwnerMutation(sender, session) then return end

  -- allowForwardJump: see the comment in OnProtocolRemoteItemAdded.
  local accepted, reason = AQLoot.SessionRegistry:ShouldAcceptBidRevision(envelope.sessionId, envelope.revision, true)

  local itemId = envelope.itemId
  local reopened
  if accepted then
    reopened = session:ApplyReopen(itemId, envelope.revision)
  elseif reason == "stale_revision" then
    -- Self-contained entry (one itemId, clears its winner back to bidding)
    -- -- apply directly instead of dropping it and waiting on a resync,
    -- same rationale as ApplyItemAddedEntry/ApplyAssignItemEntry. nil
    -- revision so the counter is never regressed.
    reopened = session:ApplyReopen(itemId, nil)
  else
    self:RequestSyncOnRejectedRevision(envelope.sessionId, sender, reason)
    return
  end
  if not reopened then
    -- Same gap as ApplyAssignItemEntry -- ApplyReopen fails silently when
    -- the item itself isn't known yet (raced ahead of its own ITEM_ADDED).
    -- Recover via the same unknown_item resync trigger, unless the
    -- session itself was just discovered above (see the comment in
    -- ApplyAssignItemEntry for why that case is already covered).
    if not sessionWasUnknown and not session:GetItemById(itemId) then
      self:RequestSync(session.sessionId, sender, "unknown_item")
    end
    return
  end

  local item = session:GetItemById(itemId)
  if AQLoot.tradeQueue and item then
    AQLoot.tradeQueue:OnItemReopened(session, item)
  end
  local index = session:GetIndexOfItemId(itemId)
  if self:IsActiveWindowVisible(session) and index then
    self.window.table:ReloadRowAtIndex(index, item)
  end
end

-- Events


function Client:OnLocalBidApplied(session, item, bid, bidder)
  if not session or not item then return end

  if AQLoot.Identity:IsSamePlayer(bidder, AQLoot.player)
    or AQLoot.Identity:IsSamePlayer(bidder, AQLoot.Identity:GetLocalFullName()) then
    -- Only clear when the confirmed bid matches the optimistic selection.
    self:ClearPendingBid(nil, session.sessionId, item.itemId, bid)
  end

  if self:IsActiveWindowVisible(session) then
    local index = session:GetIndexOfItem(item)
    if index then
      if self.filter and not self.filter:Evaluate(item) then
        self.window.table:DeleteRowAtIndex(index)
      else
        self.window.table:ReloadRowAtIndex(index, item)
      end
      self:UpdateSessionInfo()
    end
  end
end

-- Shared by OnProtocolRemoteBidRequest (one entry) and
-- OnProtocolRemoteBidRequestBatch (many, from Client:FlushBidBatch's
-- batched send) -- BID_REQUEST is a RAID broadcast now (no more
-- BID_APPLIED confirmation), so every OTHER officer/master client applies a
-- bid straight off the broadcast the instant it's observed (see
-- GetSessionForBidRequest -- ordinary bidders never reach this at all,
-- mirroring the bidPool is an officer/master-only concern), the same way
-- the bidder's own client already applies it locally at send time
-- (Client:BidOnItem). No revision handling needed -- BID_REQUEST always
-- carries revision=0 (meaningless for this purpose) and bids never bumped
-- session revision even under the old design (see Session:ApplyOwnerBid-
-- AndGear's comment).
function Client:ApplyBidRequestEntry(sender, session, itemId, payload)
  payload = payload or {}
  local item = session:GetItemById(itemId)
  if not item then
    -- Items and bids travel on independent channels by design (item-pool
    -- payloads are bigger and debounced; bids are small and immediate), so
    -- a bid outracing its own item's ITEM_ADDED here is ordinary
    -- arrival-order variance, not drift. Officers/master are explicitly
    -- content with eventual consistency on this data (see the design
    -- discussion) -- the master's own authoritative session.bids already
    -- has this bid regardless, so the next legitimate bid-pool resync this
    -- officer's client does for any reason carries it anyway. Just drop it
    -- rather than build machinery to chase a gap nobody needs closed
    -- immediately.
    return
  end

  local bidderName = AQLoot.Identity:GetFullName(sender) or sender
  local noteSpecified = payload.hasNote == true or payload.note ~= nil
  local ok = session:ApplyBidApplied(
    bidderName,
    item,
    payload.bid,
    payload.gear1,
    payload.gear2,
    payload.classId,
    nil,
    payload.note,
    noteSpecified,
    payload.autobid,
    payload.roll
  )
  if not ok then return end

  if self:IsActiveWindowVisible(session) then
    local index = session:GetIndexOfItemId(item.itemId)
    if index then
      if self.filter and not self.filter:Evaluate(item) then
        self.window.table:DeleteRowAtIndex(index)
      else
        self.window.table:ReloadRowAtIndex(index, item)
      end
      self:UpdateSessionInfo()
    end
  end

  if AQLoot.master and AQLoot.master.session == session then
    AQLoot.master:ReloadItem(session, item)
  end
end

-- Common session resolution/validation shared by the single-entry and
-- batch handlers below.
function Client:GetSessionForBidRequest(sender, envelope)
  if not envelope or not envelope.sessionId then return nil end

  -- The bidder already applied their own bid locally at send time
  -- (Client:BidOnItem) -- observing their own broadcast here would
  -- double-apply it. SendCommMessage never actually loops a broadcast back
  -- to its own sender, so this is mostly a belt-and-suspenders guard, not
  -- something expected to fire in practice.
  if AQLoot.Identity:IsSamePlayer(sender, AQLoot.player) then return nil end

  local session = self:GetSessionById(envelope.sessionId)
  if not session then
    self:RequestSync(envelope.sessionId, sender, "unknown_session")
    return nil
  end

  -- BID_REQUEST comes FROM the bidder, never the session owner -- unlike
  -- ITEM_ADDED/ASSIGN_ITEM/etc., which are owner-canonical and must reject
  -- anything not sent by the real owner. RejectNonOwnerMutation used to sit
  -- here too, but session:IsOwnedBy(sender) is false for essentially every
  -- real bid (sender is the bidder, not the owner), so it silently dropped
  -- every incoming bid on every client except the session owner's own
  -- Master.lua (OnProtocolBidRequest, a separate registration with no such
  -- check) -- the owner's loot resolution kept working while everyone else
  -- mirroring/viewing the session (including remote/officer view) never saw
  -- a single bid land. Trust the RAID broadcast sender as the bidder
  -- identity, same as every other client already does per the comment on
  -- ApplyBidRequestEntry above.

  -- A session this client OWNS already gets this bid applied directly
  -- through Master:ApplyBidRequest's own registration -- skip the
  -- self-echo here.
  if session:IsLocallyOwned() then return nil end

  -- Ordinary bidders have no legitimate use for anyone else's bid data --
  -- they only ever act on their OWN selection, applied locally at send
  -- time. Mirroring the full bidPool is an officer/master concern only
  -- (that's the whole reason BID_REQUEST is a cheap raid-wide broadcast
  -- instead of the master having to push fat bidPool snapshots to every
  -- officer -- see the design discussion this implements). Gate on guild-
  -- officer rank (AQLoot:IsGuildOfficer), checked locally with no network
  -- round trip -- there is no separate authorization list to consult
  -- (see Master:GetTrustedOfficerGuids/IsTrustedOfficer, which this
  -- mirrors exactly). Anyone else just drops it here: no storage, no row
  -- reload, for the ~20+ raid members who were never going to look at
  -- this data at all.
  if not AQLoot:IsGuildOfficer(AQLoot.player) then return nil end

  return session
end

function Client:OnProtocolRemoteBidRequest(sender, envelope)
  if not envelope or not envelope.itemId then return end
  local session = self:GetSessionForBidRequest(sender, envelope)
  if not session then return end

  self:ApplyBidRequestEntry(sender, session, envelope.itemId, envelope.payload)
end

function Client:OnProtocolRemoteBidRequestBatch(sender, envelope)
  local session = self:GetSessionForBidRequest(sender, envelope)
  if not session then return end

  local entries = envelope.payload and envelope.payload.items
  if type(entries) ~= "table" then return end

  for _, entry in ipairs(entries) do
    if entry and entry.itemId then
      self:ApplyBidRequestEntry(sender, session, entry.itemId, entry.payload)
    end
  end
end

function Client:OnDeleteItem(sender, index)
  local session = self.sessions[sender]

  if not session then
    AQLoot:Debug("Received", AQLoot.MESSAGE.DELETE_ITEM, "for untracked session", sender)
    return
  end

  session:RemoveItemAtIndex(index)

  if self:IsActiveWindowVisible(session) then
    self.window.table:DeleteRowAtIndex(index)
    self:UpdateSessionInfo()
  end
end

function Client:OnSessionChanged(session, reloadDropdown, index)
  if session ~= self.activeSession then return end

  -- Indexed changes are already applied via ADD/DELETE/BID/ASSIGN handlers.
  -- Full rebuilds (snapshots/imports) coalesce so AceGUI isn't torn down N times.
  if not index and self.window and self.window:IsShown() then
    self:ScheduleReloadTable(reloadDropdown)
    return
  end

  self:UpdateSessionInfo(reloadDropdown)
end

function Client:ShowRollPrompt(itemLabel)
  local T = AQLoot.Theme
  if not self._rollPromptFrame then
    local f = CreateFrame("Frame", "AntiquityLootRollPrompt", UIParent, "BackdropTemplate")
    f:SetSize(280, 96)
    f:SetPoint("CENTER", UIParent, "CENTER", 0, 140)
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    if T and T.ApplyBackdrop then
      T:ApplyBackdrop(f, T.COLORS.bgShell, T.COLORS.borderStrong, 1)
    end
    local title = T and T:CreateFontString(f, 12, T.COLORS.textPrimary, "OUTLINE", "CENTER") or f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOP", 0, -12)
    title:SetText("Your Turn to Roll")
    local itemTxt = T and T:CreateFontString(f, 11, T.COLORS.accent, "", "CENTER") or f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    itemTxt:SetPoint("TOP", title, "BOTTOM", 0, -4)
    itemTxt:SetWidth(256)
    itemTxt:SetWordWrap(false)
    f.itemTxt = itemTxt
    local rollBtn
    if T and T.CreateFlatButton then
      rollBtn = T:CreateFlatButton(f, "Roll (1-100)", 128, 28, {
        bg = { 0.08, 0.24, 0.14, 0.96 },
        bgHover = { 0.12, 0.34, 0.20, 0.98 },
        border = { 0.22, 0.78, 0.42, 0.85 },
        textColor = T.COLORS.unique,
      })
    else
      rollBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
      rollBtn:SetSize(128, 28)
      rollBtn:SetText("Roll (1-100)")
    end
    rollBtn:SetPoint("BOTTOM", 0, 12)
    rollBtn:SetScript("OnClick", function()
      if type(_G.RandomRoll) == "function" then pcall(_G.RandomRoll, 1, 100) else AQLoot:Info("Please type /roll (1-100).") end
      f:Hide()
    end)
    local closeX = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    closeX:SetSize(20, 20)
    closeX:SetPoint("TOPRIGHT", -2, -2)
    closeX:SetScript("OnClick", function() f:Hide() end)
    self._rollPromptFrame = f
  end
  self._rollPromptFrame.itemTxt:SetText(tostring(itemLabel or "Item"))
  self._rollPromptFrame:Show()
end

function Client:OnProtocolPublicRollRequest(sender, envelope)
  if type(envelope) ~= "table" then return end
  local payload = envelope.payload
  if type(payload) ~= "table" then return end

  local session = (envelope.sessionId and self.GetSessionById and self:GetSessionById(envelope.sessionId)) or self.activeSession
  if not session then return end
  -- Only trust roll requests from the session owner when owner identity is known and comparable.
  if sender then
    local ownerGuid = session.ownerGuid
    local ownerName = session.ownerName
    if not ownerName and session.owner and not tostring(session.owner):match("^Player%-") then
      ownerName = session.owner
    end
    local matched = false
    if ownerName then
      if AQLoot.Identity and AQLoot.Identity.IsSamePlayer then
        matched = AQLoot.Identity:IsSamePlayer(sender, ownerName)
      end
      if not matched then
        local sShort = tostring(sender):match("^([^%-]+)") or ""
        local oShort = tostring(ownerName):match("^([^%-]+)") or ""
        matched = (sShort ~= "" and oShort ~= "" and sShort:lower() == oShort:lower())
      end
      if not matched then
        AQLoot:Info("[Auto-Roll] Ignored roll request: sender=" .. tostring(sender) .. " owner=" .. tostring(ownerName))
        return
      end
    elseif ownerGuid and AQLoot.Identity and AQLoot.Identity.GetGuid then
      local sGuid = AQLoot.Identity:GetGuid(sender)
      if sGuid and sGuid ~= ownerGuid then
        AQLoot:Info("[Auto-Roll] Ignored roll request: guid mismatch")
        return
      end
    end
  end

  local token = payload.token
  if token then
    self._seenPublicRollTokens = self._seenPublicRollTokens or {}
    if self._seenPublicRollTokens[token] then return end
    self._seenPublicRollTokens[token] = true
  end

  local eligibleKeys = payload.eligibleKeys
  local eligibleGuids = payload.eligibleGuids
  local isEligible = false

  -- 1. Prefer exact UnitGUID match (immune to WoW Forever surnames/spaces).
  local myGuid = UnitGUID and UnitGUID("player") or nil
  if myGuid and type(eligibleGuids) == "table" then
    for _, g in ipairs(eligibleGuids) do
      if g == myGuid then
        isEligible = true
        break
      end
    end
  end

  -- 2. Fallback to full name (GetLocalFullName includes Forever surname), then UnitName("player").
  local myFull = (AQLoot.Identity and AQLoot.Identity.GetLocalFullName and AQLoot.Identity:GetLocalFullName()) or ""
  local myFullKey = (myFull:match("^([^%-]+)") or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
  local myFirst = ((UnitName("player") or ""):match("^([^%-]+)") or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
  local myFirstKey = myFirst
  if not isEligible and type(eligibleKeys) == "table" then
    for _, k in ipairs(eligibleKeys) do
      local norm = (tostring(k or ""):match("^([^%-]+)") or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
      if norm ~= "" and ((myFullKey ~= "" and norm == myFullKey) or (myFirstKey ~= "" and norm == myFirstKey)) then
        isEligible = true
        break
      end
    end
  end
  if not isEligible then
    AQLoot:Debug("[Auto-Roll] Not eligible:", myFullKey, myFirstKey)
    return
  end

  local itemLabel = payload.itemLink or "the item"
  -- Listen briefly for our own CHAT_MSG_SYSTEM roll so if WoW silently blocks
  -- RandomRoll without a hardware click, we show a one-click "Roll (1-100)" button.
  self._awaitingMyRollToken = token or true
  if not self._myRollWatchFrame then
    local wf = CreateFrame("Frame")
    wf:RegisterEvent("CHAT_MSG_SYSTEM")
    wf:SetScript("OnEvent", function(_, _, text)
      if self._awaitingMyRollToken and type(text) == "string" and text:find("%(1%-100%)") then
        local myFullName = (AQLoot.Identity and AQLoot.Identity.GetLocalFullName and AQLoot.Identity:GetLocalFullName()) or ""
        local myFullShort = (myFullName:match("^([^%-]+)") or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
        local myFirstShort = ((UnitName("player") or ""):match("^([^%-]+)") or ""):lower()
        local lowText = text:lower()
        if (myFullShort ~= "" and lowText:sub(1, #myFullShort + 1) == (myFullShort .. " "))
          or (myFirstShort ~= "" and lowText:sub(1, #myFirstShort + 1) == (myFirstShort .. " ")) then
          self._awaitingMyRollToken = nil
          if self._rollPromptFrame then self._rollPromptFrame:Hide() end
        end
      end
    end)
    self._myRollWatchFrame = wf
  end

  local rr = _G.RandomRoll
  if type(rr) ~= "function" then
    AQLoot:Info("Auto-roll API (_G.RandomRoll) unavailable — please type /roll (1-100) for " .. tostring(itemLabel) .. ".")
    self:ShowRollPrompt(itemLabel)
    return
  end
  local ok, err = pcall(rr, 1, 100)
  if not ok then
    AQLoot:Info("Auto-roll blocked (" .. tostring(err) .. ") — click Roll (1-100) for " .. tostring(itemLabel) .. ".")
    self:ShowRollPrompt(itemLabel)
    return
  end
  if C_Timer and C_Timer.After then
    local activeTok = self._awaitingMyRollToken
    C_Timer.After(1.0, function()
      if self._awaitingMyRollToken == activeTok then
        self:ShowRollPrompt(itemLabel)
      end
    end)
  end
end
