# AI Layout Notes - Grand Archive (Fracturized)

Last updated: 2026-12-14

## Scope
These notes track only the parts needed for booster/collation and script work. Avoid dumping full object inventories here.

## Key Files
- Packed save (what TTS loads and what is published): `Grand-Archive-Fracturized.json`
- Script source of truth: `src/` (see `CONTRIBUTING.md`)
  - Global: `src/global/LuaScript.lua`, `src/global/XmlUI.xml`
  - Objects: `src/objects/<guid>-<slug>/LuaScript.lua` (contained objects: `<bag-guid>.<guid>-<slug>`)
  - `src/manifest.json` maps each file to its object by GUID chain (generated; do not hand-edit)
- Generator: `build_ga_collation_data.py`

## Preferred AI Workflow
1. `python tools/tts_pipeline.py extract` - pull any edits made in TTS into `src/`.
2. `python tools/tts_pipeline.py context` - writes `build/context/CONTEXT.md` (script index) and `build/context/CALLS.json` (Global.call / GUID reference graph).
3. Edit files under `src/` only. Never edit script strings inside `Grand-Archive-Fracturized.json`.
4. `python tools/tts_pipeline.py pack` then `python tools/tts_pipeline.py check`.
5. `python tools/lua_syntax_check.py`.

## Key Script Objects
- `c2d323` `GA_EffectLibrary` (`src/objects/c2d323-ga-effectlibrary/`)
  - Effect/lookup data.
- `d0d9a6` `GA_CollationLibrary` (`src/objects/d0d9a6-ga-collationlibrary/`)
  - Booster card records, pools, and collation definitions.
- Booster prototype `650a62.caded0` `Flip it to Rip it` (`src/objects/650a62.caded0-flip-it-to-rip-it/`)
  - Right-click mode switching.
  - Calls `Global.RipBoosterPack` with selected `collation_name`.

## Booster Architecture
- Infinite bag (`650a62`) spawns the booster prototype (`caded0`).
- Booster script selects mode/art + collation id.
- Global script asks `GA_CollationLibrary.GeneratePack` for UUIDs.
- Global script resolves card payload via `GA_CollationLibrary.getCardData` and spawns via existing deck pipeline.

## Current Data Model Choices
- Collation library is optimized for size and load time:
  - Pool comments removed.
  - Card records are sparse (booster fields only).
  - DFC orientation data included only when needed.
  - Identical pools are aliased rather than duplicated.
- Effect data remains in `GA_EffectLibrary`; avoid duplicating it in collation data.

## Working Rule
- If set tagging is inconsistent, prefer prefix-filter strategy with controlled fallbacks and document any special-case mapping here.
- One-time object placement fixes: edit the object's `Transform` in `Grand-Archive-Fracturized.json` directly; `pack` leaves non-script fields alone.
