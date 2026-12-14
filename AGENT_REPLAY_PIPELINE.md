# TTS Replay Notes (Agent)

Use extracted scripts in `src/` (managed by `tools/tts_pipeline.py`) for editing/inspection; avoid parsing `Grand-Archive-Fracturized.json` unless necessary.

Where replay events come from:
- `src/global/LuaScript.lua`
  - `ReplayNet.log(...)` batching/upload
  - `onLoadCard(...)` -> `CARD_LOADED`
  - `onUnloadCard(...)` -> `CARD_UNLOADED`
- `src/objects/7deec9-ga-load-menu/LuaScript.lua`
  - Calls `Global.call("onLoadCardRemote", ...)` / `Global.call("onUnloadCardRemote", ...)`

Workflow:
- Edit scripts under `src/`, then run `python tools/tts_pipeline.py pack` and `python tools/tts_pipeline.py check` to update `Grand-Archive-Fracturized.json`.
