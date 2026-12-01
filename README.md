# Quartermaster

Part of the **Hoarder Deluxe** collection of Dragon's Dogma 2 mods (REFramework Lua).

Quartermaster keeps your party's supplies in order at home or inn storage. Give each party member a
loadout (how many of each item they should carry), then one key press stashes the extras or restocks
what's missing.

## Features

- **Deposit**: F6 stashes the selected member's items onto stacks storage already has, keeping the
  amounts their loadout says to keep.
- **Withdraw**: F6 restocks the selected member up to their loadout amounts.
- **Ctrl+F6** does the whole party, in either screen.
- **In-game panel** beside the storage screen, following whichever character is selected:
  - per-member loadouts: everyone uses the built-in **Default** until you pick another, or **none**
    to leave a member out entirely
  - new loadouts named after the member, created empty or from their current bag, or copied from
    another member's loadout
  - keep amounts per item (−/+, Shift for ±5, click the number to keep what's in the bag)
  - item locks, tab filters, a "storage items" toggle and a preview of what F6 will move
  - results with weight moved, and **Undo** for 20 seconds
  - a **?** help page explaining every column, colour and rule
- Only Curatives, Implements, Materials and Valuables are managed. Equipment, quest and key items are
  never touched, and spare lanterns stay locked unless you unlock them.

## Requirements

- [REFramework](https://github.com/praydog/REFramework)
- Optional: the [REFramework D2D plugin](https://github.com/cursey/reframework-d2d) for the panel's full
  look. Without it the panel still works, drawn in a simpler style.

## Install

**With a mod manager**

1. Download `Quartermaster-vX.Y.Z.zip` from [Releases](../../releases/latest).
2. Add the zip (don't unpack it) to any Dragon's Dogma 2 mod manager that installs REFramework
   script mods. The zip has `modinfo.ini` and `reframework` at its root.
3. Enable **Hoarder Deluxe - Quartermaster**.

To update, replace the old version with the new zip.

**By hand**

Unpack the zip and copy its `reframework` folder into the game folder (next to `DD2.exe`).

## Use

Open home or inn storage, choose Deposit or Withdraw, and use the Quartermaster panel beside it.
Pick a character in the game's storage screen, choose their loadout in the panel, set keep amounts,
then press F6 (or Ctrl+F6 for the whole party). The panel's **?** button explains the rest.

## Settings

Open the REFramework menu (Insert) and expand **Hoarder Deluxe: Quartermaster** under Script
Generated UI.

| Option | Default |
|---|---|
| Hotkey (Ctrl + hotkey = whole party) | F6 |
| Show the storage panel, Reset panel position | On |
| Deposit food that rots | On |
| Deposit Curatives / Implements / Materials / Valuables | All on |

Loadouts, keep amounts and locks are all set on the panel. Settings are saved to
`reframework\data\Quartermaster.json`.

Formerly called StorageStacker; its settings are carried over automatically.

## License

The mod is MIT licensed (see `LICENSE`). The bundled Noto Sans fonts are under the SIL Open Font
License 1.1 (see `reframework/fonts/HoarderDeluxe-NotoSans-OFL.txt`).

Dragon's Dogma 2 is a game by Capcom. This mod is not affiliated with Capcom.
