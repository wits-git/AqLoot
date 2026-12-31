# AntiquityLoot

**Built by Wit, forked off RqLoot** (originally by iko, Rq, and Bluephobia).

AntiquityLoot is a streamlined World of Warcraft loot distribution addon designed for guilds running **ranked wishlists** (such as ThatsMyBiS) alongside fast **parallel bidding and public `/roll` tracking**.

## Key Features

### Parallel Roll Panel (`/aqpanel` or `/aqlp`)
Restricted to the Raid Leader, Raid Assistants, and Master Looter (always accessible solo for testing). Handles an entire raid night from a single window:
- **On List — Ready to Assign:** Automatically highlights the unique highest-ranked present raider with one-click **Confirm & Announce** or batch **Confirm All Ready**.
- **On List — Tied Roll-Off:** Click **Roll Item** to announce the tied ranked-list players in raid/party chat and trigger a public server-side `/roll (1–100)`, with **Reroll Tie** and **Award & Announce**.
- **Not on List — Parallel Bids & Public Rolls:** Collects raider bids (`Main List > Main Upgrade > Main Conditional > Main Offspec > Alt List > Alt Upgrade > Alt Conditional > Alt Offspec`), live response counters (`X/Y responded`), **Roll Item** to trigger public `/roll (1–100)`, **Reroll Tie**, and a **Disenchant** picker when all bidders pass.
- **Active Roll Control:** While a roll is running, **Roll Item** switches to **Cancel X/Y**. Awarding or removing the item automatically cancels the active roll.
- **Undo Award:** Toggle **Show Assigned** and click **Undo Award** on any live awarded item to reopen it, remove its Loot Log entry, and re-award to someone else.
- **Single-Panel Controls:** **Add All** tradeable drops, **Alt + Left-Click** bag items directly into the panel, `/aql add` for items not in your bags, **Send Loot for Bids**, **Force Open** (re-opens `/aql` for raiders who closed it), **Import TMB**, **Trade (N)** queue shortcut, **Show Assigned** toggle, **Loot Log**, and **Clear Session**.
- **Left-Side Icon Strip:** Live color-bordered item icons (green = ready, gold = tied, blue = unlisted, grey = assigned) with full tooltips and **right-click to remove** individual items.
- **Guild Ranks & `[Pug]` Tags:** Displays each raider's live guild rank from the guild roster (or `[Pug]` if unguilded) and uses guild rank to separate Main vs. Alt priority (falling back to TMB role/flag for pugs).
- **Duplicate Drop Protection:** Awarding a ranked-list item automatically crosses that player off so a second copy (such as duplicate tier tokens) promotes the next eligible player immediately.
- **Raid-Only Filtering:** Only raiders currently in the raid/party group are matched against imported wishlists (falls back to the full list when solo for testing).
- **Auto-ML Legendary Skip:** Master Looter auto-looting skips legendary items by default (configurable in **Settings → AQLoot → Loot Master**) so they stay on the boss corpse for manual assignment.

### ThatsMyBiS (TMB) Integration
- **Import TMB:** Paste a **Just Wishlists** CSV export from `Guild > Exports` on ThatsMyBiS (or simple `PlayerName, ItemID, Rank` lines). Automatically skips already-received items (`received_at`), respects `character_is_alt`, keeps `is_offspec` entries in the matching Main/Alt offspec tier (without demoting Mains to Alt), and preserves already-awarded marks when re-importing mid-session.
- **Export Loot Log (Discord & TMB CSV):** Click **Loot Log** in `/aqpanel` to copy a readable Discord summary **or** toggle to **Format: TMB CSV** to paste directly into ThatsMyBiS under `Loot > Assign Loot > Import Loot From CSV` (automatically flagging off-spec items and skipping Disenchant rows).

### Streamlined Raider Client (`/aql`)
- Clean action buttons (**Upgrade**, **Conditional**, **Offspec**, and **Pass**) aligned flush to the right with no extra clutter.
- Ranked-list drops automatically grey out the choice buttons with a `List #N` / `Tied #N` badge so raiders immediately see why they can't bid.
- Centered top filter buttons: **Hide/Show List Items**, **Hide/Show Selected**, and **Hide/Show Unusable**.
- Bottom **Search item...** box and centered **Scale** (`70%–150%`, scales inside contents) and **Text** (`9–18`) sliders that apply on mouse release. All preferences, window position, and size persist across sessions.
- Session dropdown automatically hides when only one session is active.
- When the Loot Master clicks **Roll Item**, eligible players automatically execute a public server-side `/roll (1–100)`, and the first valid roll per round is locked to prevent roll fishing.

### Group Loot Auto-Rolls (`Settings → AQLoot → Loot Rolls`)
- Automatically respond **Need** or **Pass** to Blizzard's Group Loot popup by item quality (**Uncommon**, **Rare**, **Epic**, **Legendary**).
- Officers can broadcast a raid-wide rule from the **Loot Master** tab (individual raiders can opt out with **"Ignore the raid's loot-roll rule"**).

### Single-Folder Install & Modern Flat UI
- Everything (including Loot History) is built into the single `AntiquityLoot` folder — no separate companion addon required.
- Cohesive flat dark-slate and teal theme across `/aqpanel`, `/aql`, the Trade Queue, Loot History, and popups.
- Automatically uses **Expressway** font if bundled at `Interface\AddOns\AntiquityLoot\Assets\Fonts\Expressway.ttf` or registered via `LibSharedMedia-3.0`, falling back safely to Blizzard's default font.

## Slash Commands
- `/aql` — Open the raider session client
- `/aql add [Item Link]` or `/aql add <itemID>` — Manually add an item that isn't in your bags (Raid Leader / Assistants / Master Looter)
- `/aqpanel` (or `/aqlp`) — Open the officer Parallel Roll Panel
- `/aqlh` — Open Loot History
- `/aql opt` — Open **Settings → AQLoot**
## Credits
Built by **Wit**, forked off **RqLoot** (by iko, Rq, and Bluephobia).
