local AceConfig = LibStub("AceConfig-3.0")
local AceConfigDialog = LibStub("AceConfigDialog-3.0")

local AddonName = "RqLoot"
local RqLoot = LibStub("AceAddon-3.0"):GetAddon(AddonName)

local AUTO_ADD_QUALITY_VALUES = {
  [3] = "Rare or higher",
  [4] = "Epic or higher",
  [5] = "Legendary only",
}

-- Response choices for Core/LootRoll.lua's Group Loot Need/Greed/Pass
-- auto-roll -- shared by both the personal-default dropdowns (Loot Rolls
-- tab) and the raid-leader broadcast dropdowns (Loot Master tab). Must
-- match LootRoll.lua's RESPONSE table exactly.
local LOOT_ROLL_RESPONSE_VALUES = {
  NONE = "Do Nothing",
  PASS = "Pass",
  NEED = "Need",
}
local LOOT_ROLL_RESPONSE_SORTING = { "NONE", "PASS", "NEED" }

-- Standard WoW item-quality hex colors (ITEM_QUALITY_COLORS' own values for
-- Uncommon/Rare/Epic/Legendary) -- hardcoded rather than read from
-- ITEM_QUALITY_COLORS at table-build time, since this is just static label
-- text, not anything that needs to track a client-side table that could in
-- principle differ.
local QUALITY_LABEL_GREEN = "|cff1eff00Green|r"
local QUALITY_LABEL_BLUE = "|cff0070ddBlue|r"
local QUALITY_LABEL_EPIC = "|cffa335eeEpic|r"
local QUALITY_LABEL_LEGENDARY = "|cffff8000Legendary|r"

function RqLoot:RegisterOptionsTable()
  local options = {
    name = string.format("%s  |cff8b95a5v%s|r", AddonName, self.version or "?"),
    type = "group",
    childGroups = "tab",
    args = {
      general = {
        order = 1,
        name = "General",
        type = "group",
        args = {
          header = {
            order = 0,
            type = "description",
            name = "Slash commands:  |cffffffff/aql|r client  ·  |cffffffff/aqpanel|r roll panel  ·  |cffffffff/aqlm|r master loot  ·  |cffffffff/aql opt|r  ·  |cffffffff/aql versions|r  ·  |cffffffff/aql timers|r  ·  |cffffffff/aql trade|r",
            fontSize = "medium",
          },
          notifyRaidNotice = {
            order = 1,
            name = "Raid warning banner",
            desc = "Show a brief on-screen raid notice for session start, wins, and similar events.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("NotifyRaidNotice", val) end,
            get = function() return self:GetPref("NotifyRaidNotice", true) end,
          },
          notifyFlash = {
            order = 2,
            name = "Flash taskbar on notify",
            desc = "Flash the WoW icon on the taskbar when a notify fires (useful if the game is in the background).",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("NotifyFlash", val) end,
            get = function() return self:GetPref("NotifyFlash", true) end,
          },
          notifyWinSound = {
            order = 3,
            name = "Play sound when you win an item",
            desc = "Play the Raid Warning sound when you're awarded (or assigned for disenchanting) an item.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("NotifyWinSound", val) end,
            get = function() return self:GetPref("NotifyWinSound", false) end,
          },
          openButtons = {
            order = 4,
            type = "group",
            name = "Quick open",
            inline = true,
            args = {
              openClient = {
                order = 1,
                name = "Open Session Client",
                type = "execute",
                func = function()
                  if self.client then self.client:Show() end
                end,
              },
              openMaster = {
                order = 2,
                name = "Open Master Loot",
                type = "execute",
                func = function()
                  if self.master then self.master:Show() end
                end,
              },
              openVersions = {
                order = 3,
                name = "Raid Versions",
                type = "execute",
                func = function()
                  if RqLoot.Capabilities then RqLoot.Capabilities:ShowRoster() end
                end,
              },
            },
          },
        },
      },

      lootMaster = {
        order = 2,
        name = "Loot Master",
        type = "group",
        args = {
          autoAdd = {
            order = 1,
            name = "Auto-add looted items",
            desc = "When you loot an item of the quality below, draft it into your session automatically.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("AutoAdd", val) end,
            get = function() return self:GetPref("AutoAdd") end,
          },
          autoAddQuality = {
            order = 2,
            name = "Auto-add minimum quality",
            desc = "Only auto-add items at or above this quality.",
            type = "select",
            values = AUTO_ADD_QUALITY_VALUES,
            width = 1.5,
            disabled = function() return not self:GetPref("AutoAdd") end,
            set = function(_, val) self:SetPref("AutoAddQuality", val) end,
            get = function() return self:GetPref("AutoAddQuality", 4) end,
          },
          autoRemove = {
            order = 3,
            name = "Auto-remove traded / missing items",
            desc = "Remove items from your session when they leave your bags (after a trade, bank, etc.).",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("AutoRemove", val) end,
            get = function() return self:GetPref("AutoRemove", true) end,
          },
          autoAllowOfficers = {
            order = 4,
            name = "Auto-allow officers to view bids",
            desc = "Automatically accept guild officers who request to watch your live loot session.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("AutoAllowOfficers", val) end,
            get = function() return self:GetPref("AutoAllowOfficers", true) end,
          },
          confirmClear = {
            order = 5,
            name = "Confirm before Clear All",
            desc = "Ask for confirmation before ending your loot session with Clear All.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("ConfirmClearSession", val) end,
            get = function() return self:GetPref("ConfirmClearSession", true) end,
          },
          requireLootAuthority = {
            order = 6,
            name = "Require loot authority to start a session",
            desc = "Only the raid leader, a raid assistant, or the assigned Master Looter can publish a loot session to the raid. Turn off if your raid's leadership setup doesn't fit that model.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("RequireLootAuthority", val) end,
            get = function() return self:GetPref("RequireLootAuthority", true) end,
          },
          -- No "I have Officer Chat permission" checkbox here -- Master:
          -- CanUseOfficerChat auto-detects via IsTrustedOfficer's guild-rank
          -- read instead of a manual pref nobody remembered to set.
          autoMLGroup = {
            order = 7,
            type = "group",
            name = "Auto-ML to Self",
            inline = true,
            args = {
              autoML = {
                order = 1,
                name = "Enable Auto-ML to self",
                desc = "When you are the Master Looter and open a loot window, automatically Master Loot matching items to yourself. Leave off if running another loot addon like Gargul.",
                type = "toggle",
                width = "full",
                set = function(_, val)
                  if self.AutoML and self.AutoML.SetEnabled then
                    self.AutoML:SetEnabled(val)
                  else
                    self:SetPref("AutoML", val)
                  end
                end,
                get = function() return self:GetPref("AutoML", false) end,
              },
              autoMLQuality = {
                order = 2,
                name = "Minimum quality",
                desc = "Only auto-ML items at or above this quality.",
                type = "select",
                values = AUTO_ADD_QUALITY_VALUES,
                width = 1.3,
                disabled = function() return not self:GetPref("AutoML", false) end,
                set = function(_, val) self:SetPref("AutoMLQuality", val) end,
                get = function() return self:GetPref("AutoMLQuality", 4) end,
              },
              autoMLSkipQuest = {
                order = 3,
                name = "Skip quest items",
                desc = "Do not auto-ML quest items.",
                type = "toggle",
                width = 1.0,
                disabled = function() return not self:GetPref("AutoML", false) end,
                set = function(_, val) self:SetPref("AutoMLSkipQuest", val) end,
                get = function() return self:GetPref("AutoMLSkipQuest", true) end,
              },
              autoMLSkipLegendary = {
                order = 4,
                name = "Skip legendary items",
                desc = "Leave Legendary items (quality 5, such as Undying Leaf) on the boss for manual assignment.",
                type = "toggle",
                width = 1.1,
                disabled = function() return not self:GetPref("AutoML", false) end,
                set = function(_, val) self:SetPref("AutoMLSkipLegendary", val) end,
                get = function() return self:GetPref("AutoMLSkipLegendary", true) end,
              },
              autoMLSkipBoE = {
                order = 5,
                name = "Skip BoE items",
                desc = "Leave Bind-on-Equip items on the corpse instead of auto-ML'ing them to yourself.",
                type = "toggle",
                width = 1.0,
                disabled = function() return not self:GetPref("AutoML", false) end,
                set = function(_, val) self:SetPref("AutoMLSkipBoE", val) end,
                get = function() return self:GetPref("AutoMLSkipBoE", false) end,
              },
              autoMLAnnounce = {
                order = 6,
                name = "Chat confirmation",
                desc = "Print a local chat line each time an item is auto-ML'd to you.",
                type = "toggle",
                width = 1.2,
                disabled = function() return not self:GetPref("AutoML", false) end,
                set = function(_, val) self:SetPref("AutoMLAnnounce", val) end,
                get = function() return self:GetPref("AutoMLAnnounce", true) end,
              },
            },
          },
          lootRollPolicy = {
            order = 8,
            type = "group",
            name = "Raid Loot Roll Policy",
            inline = true,
            args = {
              desc = {
                order = 0,
                type = "description",
                name = "Set a raid-wide rule per item quality for Blizzard's own Group Loot Need/Greed/Pass popup (Core/LootRoll.lua -- unrelated to AntiquityLoot bidding), then click Broadcast. This overrides a raider's own default (Loot Rolls tab) while they're in this raid -- unless they've ticked \"Ignore the raid's loot-roll rule\" there -- and persists for them across a disconnect/reload -- but it's a manual, one-shot send for now (v1): a raider who joins after you click it won't have it until you click again.",
              },
              green = {
                order = 1, name = QUALITY_LABEL_GREEN, type = "select", width = 0.8,
                values = LOOT_ROLL_RESPONSE_VALUES, sorting = LOOT_ROLL_RESPONSE_SORTING,
                set = function(_, val) self:SetPref("RollBroadcastGreen", val) end,
                get = function() return self:GetPref("RollBroadcastGreen", "NONE") end,
              },
              blue = {
                order = 2, name = QUALITY_LABEL_BLUE, type = "select", width = 0.8,
                values = LOOT_ROLL_RESPONSE_VALUES, sorting = LOOT_ROLL_RESPONSE_SORTING,
                set = function(_, val) self:SetPref("RollBroadcastBlue", val) end,
                get = function() return self:GetPref("RollBroadcastBlue", "NONE") end,
              },
              epic = {
                order = 3, name = QUALITY_LABEL_EPIC, type = "select", width = 0.8,
                values = LOOT_ROLL_RESPONSE_VALUES, sorting = LOOT_ROLL_RESPONSE_SORTING,
                set = function(_, val) self:SetPref("RollBroadcastEpic", val) end,
                get = function() return self:GetPref("RollBroadcastEpic", "NONE") end,
              },
              legendary = {
                order = 4, name = QUALITY_LABEL_LEGENDARY, type = "select", width = 0.8,
                values = LOOT_ROLL_RESPONSE_VALUES, sorting = LOOT_ROLL_RESPONSE_SORTING,
                set = function(_, val) self:SetPref("RollBroadcastLegendary", val) end,
                get = function() return self:GetPref("RollBroadcastLegendary", "NONE") end,
              },
              broadcast = {
                order = 5,
                name = "Broadcast to Raid",
                desc = "Only works while in a raid, and only the raid leader, an assistant, or the Master Looter can send it (same authority check as starting a session).",
                type = "execute",
                disabled = function() return not IsInRaid() end,
                func = function()
                  if not self.lootRoll then return end
                  self.lootRoll:BroadcastPolicy(
                    self:GetPref("RollBroadcastGreen", "NONE"),
                    self:GetPref("RollBroadcastBlue", "NONE"),
                    self:GetPref("RollBroadcastEpic", "NONE"),
                    self:GetPref("RollBroadcastLegendary", "NONE")
                  )
                end,
              },
            },
          },
        },
      },

      client = {
        order = 3,
        name = "Client",
        type = "group",
        args = {
          autoPass = {
            order = 1,
            name = "Autopass unusable items",
            desc = "Automatically pass items your class cannot use. You can still change the response afterward.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("AutoPass", val) end,
            get = function() return self:GetPref("AutoPass", true) end,
          },
          showClientOfficers = {
            order = 2,
            name = "Only officers may force-open my client",
            desc = "When enabled, only the loot master (and guild officers for non-owner opens) can auto-open your loot window. The session owner can always open it.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("ShowClientOfficers", val) end,
            get = function() return self:GetPref("ShowClientOfficers") end,
          },
          autoOpenOfficerView = {
            order = 3,
            name = "Auto-open officer view for other loot sessions",
            desc = "If you're a guild officer, automatically open the Master console in view mode the moment another loot master starts a session.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("AutoOpenOfficerView", val) end,
            get = function() return self:GetPref("AutoOpenOfficerView", true) end,
          },
        },
      },

      lootRolls = {
        order = 4,
        name = "Loot Rolls",
        type = "group",
        args = {
          header = {
            order = 0,
            type = "description",
            name = "Auto-respond to Blizzard's own Need/Greed/Pass loot roll popup (Group Loot only -- unrelated to AntiquityLoot's own bidding) based on item quality. A raid leader's broadcast rule (Loot Master tab) overrides your default below while you're in that raid, unless you tick \"Ignore the raid's loot-roll rule\".",
          },
          ignoreRaidPolicy = {
            order = 0.5,
            name = "Ignore the raid's loot-roll rule",
            desc = "Always use your own settings below, even when the raid leader, an assistant or the Master Looter broadcasts a raid-wide loot-roll rule.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("RollIgnoreRaidPolicy", val) end,
            get = function() return self:GetPref("RollIgnoreRaidPolicy", false) end,
          },
          rollGreen = {
            order = 1, name = QUALITY_LABEL_GREEN.." (Uncommon)", type = "select", width = 1.2,
            values = LOOT_ROLL_RESPONSE_VALUES, sorting = LOOT_ROLL_RESPONSE_SORTING,
            set = function(_, val) self:SetPref("RollDefaultGreen", val) end,
            get = function() return self:GetPref("RollDefaultGreen", "NONE") end,
          },
          rollBlue = {
            order = 2, name = QUALITY_LABEL_BLUE.." (Rare)", type = "select", width = 1.2,
            values = LOOT_ROLL_RESPONSE_VALUES, sorting = LOOT_ROLL_RESPONSE_SORTING,
            set = function(_, val) self:SetPref("RollDefaultBlue", val) end,
            get = function() return self:GetPref("RollDefaultBlue", "NONE") end,
          },
          rollEpic = {
            order = 3, name = QUALITY_LABEL_EPIC, type = "select", width = 1.2,
            values = LOOT_ROLL_RESPONSE_VALUES, sorting = LOOT_ROLL_RESPONSE_SORTING,
            set = function(_, val) self:SetPref("RollDefaultEpic", val) end,
            get = function() return self:GetPref("RollDefaultEpic", "NONE") end,
          },
          rollLegendary = {
            order = 4, name = QUALITY_LABEL_LEGENDARY, type = "select", width = 1.2,
            values = LOOT_ROLL_RESPONSE_VALUES, sorting = LOOT_ROLL_RESPONSE_SORTING,
            set = function(_, val) self:SetPref("RollDefaultLegendary", val) end,
            get = function() return self:GetPref("RollDefaultLegendary", "NONE") end,
          },
        },
      },

      tradeTimers = {
        order = 5,
        name = "Trade Timers",
        type = "group",
        args = {
          showTradeTimers = {
            order = 1,
            name = "Show loot trade timers",
            desc = "Display countdown bars for BoE / trade-time remaining on loot in your bags. Same as /aql timers.",
            type = "toggle",
            width = "full",
            set = function(_, val)
              if not self.tradeTimers then return end
              if val then
                self.tradeTimers:Open()
                -- Re-scan so bars appear if items are already in bags.
                if self.tradeTimers.ScheduleScan then
                  self.tradeTimers:ScheduleScan(0.1)
                end
              else
                self.tradeTimers:Hide()
              end
            end,
            get = function()
              return not self:GetPref("TradeTimersHidden", true)
            end,
          },
          tradeTimersDesc = {
            order = 2,
            type = "description",
            name = "Timers appear automatically when tradeable loot is in your bags (unless you hide them). Drag to move; resize from the corner to change how many rows are shown. Double-click the header to collapse to a thin strip. Ctrl+scroll to resize. Hover a row for a button to hide that drop (Shift-click to hide that item permanently).",
          },
          clearHiddenTimers = {
            order = 3,
            name = "Clear hidden loot timer items",
            desc = "Undo every per-drop and per-item hide from the trade timers window. Same as /aql timers reset.",
            type = "execute",
            func = function()
              if self.tradeTimers then self.tradeTimers:ResetHidden() end
            end,
          },
        },
      },

      history = {
        order = 6,
        name = "History",
        type = "group",
        args = {
          retentionDays = {
            order = 1,
            name = "Keep loot history for (days)",
            desc = "Awards older than this are dropped automatically. Default 60 days, up to 120.",
            type = "range",
            width = "full",
            min = 60,
            max = 120,
            step = 1,
            set = function(_, val) RqLoot.History:SetRetentionDays(val) end,
            get = function() return RqLoot.History:GetRetentionDays() or 60 end,
          },
          clearHistory = {
            order = 2,
            name = "Clear History",
            desc = "Permanently erase all recorded loot history for this character. Same as /aql history clear.",
            type = "execute",
            confirm = true,
            confirmText = "Permanently erase all recorded loot history for this character?",
            func = function() RqLoot.History:Clear() end,
          },
        },
      },

      developer = {
        order = 7,
        name = "Developer",
        type = "group",
        args = {
          debugLog = {
            order = 1,
            name = "Enable debug log",
            desc = "Record extra debug lines for bug reports. Use /aql dlog to view.",
            type = "toggle",
            width = "full",
            set = function(_, val) self:SetPref("DebugLog", val) end,
            get = function() return self:GetPref("DebugLog") end,
          },
          showDebugLog = {
            order = 2,
            name = "Open Debug Log",
            type = "execute",
            func = function()
              if self.debugLog and RqLoot.GUI then
                RqLoot.GUI:ShowLogWindow(self.debugLog)
              end
            end,
          },
          showVersions = {
            order = 3,
            name = "Show Raid Versions",
            desc = "Probe the raid for AntiquityLoot versions. Same as /aql versions.",
            type = "execute",
            func = function()
              if RqLoot.Capabilities then RqLoot.Capabilities:ShowRoster() end
            end,
          },
        },
      },
    },
  }

  AceConfig:RegisterOptionsTable(AddonName, options)
  -- Root + child panels so Classic's options UI gets a clear sidebar, not one endless page.
  local _, categoryID = AceConfigDialog:AddToBlizOptions(AddonName, AddonName, nil, "general")
  AceConfigDialog:AddToBlizOptions(AddonName, "Loot Master", AddonName, "lootMaster")
  AceConfigDialog:AddToBlizOptions(AddonName, "Client", AddonName, "client")
  AceConfigDialog:AddToBlizOptions(AddonName, "Loot Rolls", AddonName, "lootRolls")
  AceConfigDialog:AddToBlizOptions(AddonName, "Trade Timers", AddonName, "tradeTimers")
  AceConfigDialog:AddToBlizOptions(AddonName, "History", AddonName, "history")
  AceConfigDialog:AddToBlizOptions(AddonName, "Developer", AddonName, "developer")
  self.optionsCategoryID = categoryID
end
