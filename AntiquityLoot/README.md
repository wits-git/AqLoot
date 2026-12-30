# AntiquityLoot

**Built by Wit, forked off RqLoot** (originally by iko, Rq, and Bluephobia).

AntiquityLoot is a streamlined World of Warcraft loot distribution addon designed for guilds running **ranked wishlists** (such as ThatsMyBiS) alongside fast **parallel bidding and public `/roll` tracking**.

## Key Features

### Parallel Roll Panel (`/aqpanel` or `/aqlp`)
Restricted to the Raid Leader, Raid Assistants, and Master Looter (always accessible solo for testing). Handles an entire raid night from a single window:
- **1. On List — Ready to Assign:** Automatically highlights the unique highest-ranked present raider with one-click **Confirm & Announce** or batch **Confirm All Ready**.
- **2. On List — Tied Roll-Off:** Click **Roll Item** to announce the tied ranked-list players in raid/party chat and trigger a public server-side `/roll (1–100)`, with **Reroll Tie** and **Award & Announce**.
- **3. Not on List — Parallel Bids & Public Rolls:** Collects raider bids (`Main > Alt`: `List > Upgrade > Conditional > Offspec`), live response counters (`X/Y responded`), **Roll Item** to trigger public `/roll (1–100)`, **Reroll Tie**, and a **Disenchant** picker.
- **Single-Panel Controls:** **Add All** tradeable drops, **Alt + Left-Click** bag items directly into the panel, **Send Loot for Bids**, **Trade (N)** queue shortcut, **Show Assigned** toggle, and **Clear Session**.
- **Left-Side Icon Strip:** Live color-bordered item icons (green = ready, gold = tied, blue = unlisted, grey = assigned) with full tooltips and **right-click to remove** individual items.
- **Guild Ranks & `[Pug]` Tags:** Displays each raider's live guild rank from the guild roster (or `[Pug]` if unguilded).
- **Duplicate Drop Protection:** Awarding a ranked-list item automatically crosses that player off so a second copy (such as duplicate tier tokens) promotes the next eligible player immediately.
- **Raid-Only Filtering:** Only raiders currently in the raid/party group are matched against imported wishlists (falls back to the full list when solo for testing).

### ThatsMyBiS (TMB) Integration
- **Import TMB:** Paste a **Just Wishlists** CSV export from `Guild > Exports` on ThatsMyBiS (or simple `PlayerName, ItemID, Rank` lines). Automatically skips already-received items (`received_at`) and deprioritizes alt/offspec entries (`character_is_alt`, `is_offspec`).
- **Export Loot Log (Discord & TMB CSV):** Click **Loot Log** in `/aqpanel` to copy a readable Discord summary **or** toggle to **Format: TMB CSV** to paste directly into ThatsMyBiS under `Loot > Assign Loot > Import Loot From CSV` (automatically flagging off-spec items and skipping Disenchant rows).

### Streamlined Raider Client (`/aql`)
- Three clean choice buttons: **Upgrade**, **Conditional**, and **Offspec**, plus **Pass** and **Note**.
- Ranked-list drops automatically grey out the choice buttons with a `List #N` / `Tied #N` badge so raiders immediately see why they can't bid.
- When the Loot Master clicks **Roll Item**, eligible players automatically execute a public server-side `/roll (1–100)`, and the first valid roll per round is locked to prevent roll fishing.

### Modern Flat UI
- Cohesive dark-slate and teal theme across `/aqpanel`, `/aql`, `/aqlm`, the Trade Queue, and popups.
- Automatically uses **Expressway** font if bundled at `Interface\AddOns\AntiquityLoot\Assets\Fonts\Expressway.ttf` or registered via `LibSharedMedia-3.0`, falling back safely to Blizzard's default font.

## Slash Commands
- `/aql` — Open the raider session client
- `/aqpanel` (or `/aqlp`) — Open the officer Parallel Roll Panel
- `/aqlm` — Open the Master Console (single-item removal, equipped gear inspection, notes, Resend, Retry Offline, Trade Queue, Counterspell)
- `/aqlh` — Open Loot History

## Credits
Built by **Wit**, forked off **RqLoot** (by iko, Rq, and Bluephobia).
