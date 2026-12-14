# Contributing to Grand-Archive-TTS

Thanks for helping! Bug fixes, new cards, images, and script improvements are all welcome.

**AI-assisted PRs are welcome.** Say in the PR which parts were AI-assisted, and make sure you
have read, run and tested the result yourself - you are responsible for what you submit.

## Repo layout

| Path | What it is |
| --- | --- |
| `src/global/`, `src/objects/<guid>-<slug>/` | **Source of truth for all Lua scripts and XmlUI.** Edit these. |
| `src/manifest.json` | Generated map from each file to its object (by GUID). Do not hand-edit. |
| `Grand-Archive-Fracturized.json` | The packed TTS save that players load and that gets published. Built from `src/` by `pack`. |
| `card_images/grand_archive/` | Card images, `<10-char-id>.jpg`. |
| `build_ga_collation_data.py`, `build_ga_effect_lookup.py`, `build_tcg_arena_cardlist.py` | Data/lookup generation helpers. |
| `tools/tts_pipeline.py` | extract / pack / check / context. |
| `tools/tts-publish/` | Steam Workshop publishing (Fracturized + Pantheon 4P). **Maintainer only.** |

Objects that sit inside a bag or deck use the bag's GUID as a prefix, e.g.
`src/objects/650a62.caded0-flip-it-to-rip-it/`.

## The one rule: edit `src/`, never the packed JSON

The script strings inside `Grand-Archive-Fracturized.json` are generated. CI runs
`python tools/tts_pipeline.py check`, which fails if the packed save does not equal
`pack(src/)` - for example if a script was edited directly in the JSON, or `src/` was
edited but not packed.

Non-script data (object positions, decks, images on objects) still lives only in the JSON.
Change those in TTS (see "Working in TTS" below) or, for one-off coordinate fixes, edit the
object's `Transform` in the JSON directly.

## Setup

- Python 3.9+ (no packages needed for the pipeline and lint scripts)
- Lua 5.2+ (`luac5.2` matches TTS's MoonSharp best; 5.3/5.4 also work)
- Tabletop Simulator, to try your change

## Everyday workflow

```sh
# 1. If you changed anything in TTS and saved, pull it into src/ first
python tools/tts_pipeline.py extract

# 2. Edit files under src/

# 3. Pack src/ into the save and verify
python tools/tts_pipeline.py pack
python tools/tts_pipeline.py check

# 4. Run the Lua syntax check and image lint
python tools/lua_syntax_check.py          # add --luac luac5.2 if needed
python tools/lint_images.py --base origin/master

# 5. Commit src/ AND Grand-Archive-Fracturized.json (and src/manifest.json if it changed)
```

`pack` refuses to overwrite a script that was changed in the JSON since the last
extract (e.g. you edited it in TTS) - run `extract` first. `extract` refuses to overwrite
`src/` edits you have not packed yet. `--force` overrides either.

`python tools/tts_pipeline.py context` writes `build/context/CONTEXT.md` and `CALLS.json`
(a script index and Global.call / GUID reference graph) - handy for orienting yourself or an AI.

### Working in TTS

To test, copy (or symlink) `Grand-Archive-Fracturized.json` into
`Documents/My Games/Tabletop Simulator/Saves/` and load it from Games -> Save & Load.
If you edit scripts in TTS's editor, or move/add objects, save over that file, copy it
back into the repo, then run `extract` so `src/` picks up the changes. A new scripted
object only gets a `src/` folder after it exists in the save and you run `extract`.

## Card images

- `card_images/grand_archive/<10-char-id>.jpg`, where `<10-char-id>` is the card's 10-character alphanumeric edition/image id.
- A real baseline JPEG (not a renamed PNG/WebP), portrait card aspect (`w/h` between `0.68` and `0.76`), width `>= 280` px (`>= 600` px recommended for new images).
- Only submit art you are allowed to share.

CI (`tools/lint_images.py`) checks all of the above.

## Line endings

Everything text is LF (`.gitattributes` enforces it, regardless of `core.autocrlf`).
`pack` restores any CRLFs the save needs for untouched scripts, so diffs stay clean.

## Publishing to Steam Workshop

Publishing is **maintainer-only** and happens after a PR is merged and tested in TTS
(`tools/tts-publish/README.md`). It publishes both `ga-fracturized` and the derived `ga-pantheon-4p` item (`tools/tts-publish/ga_derive_4p.py`).
