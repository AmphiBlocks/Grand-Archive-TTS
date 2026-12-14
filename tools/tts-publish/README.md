# tts-publish

> Maintainer-only. Contributors never need this; it needs the Steam account that owns the Workshop items.

Publish the Riftbound and Grand Archive TTS mods to Steam Workshop without opening Tabletop Simulator.

TTS Workshop mods are legacy single-file Steam UGC items. The item's file is a Steam Cloud file
called `WorkshopUpload`, which holds the save object as BSON. This folder reproduces TTS's own
upload: encode the save to BSON, `FileWrite` it to Steam Cloud as app 286160, then
`CreatePublishedFileUpdateRequest`, `UpdatePublishedFileFile`, set the change note, and
`CommitPublishedFileUpdate`. It runs under the logged-in Steam desktop client, so there are no
passwords and no steamcmd.

## Requirements

- Steam running and logged in as the item owner.
- Tabletop Simulator closed. The tool refuses to run otherwise.
- .NET 9 SDK (the first run builds `bin\tts-publish.exe`) and Python 3.

## Publish (maintainers only)

From PowerShell at the repo root (targets and item ids are in `targets.json`):

```powershell
# Rehearse without touching Steam: pack + check + (derive) + encode + self-check
.\tools\tts-publish\publish.ps1 -Note "what changed" -PrepareOnly

# Also run the tool's read-only Steam checks (init, quota, item details); no upload
.\tools\tts-publish\publish.ps1 -Note "what changed" -DryRun

# Publish every target in targets.json (asks to confirm each item)
.\tools\tts-publish\publish.ps1 -Note "what changed"

# Publish one target to a different (scratch) item
.\tools\tts-publish\publish.ps1 -Note "scratch test" -Target <name> -Item <scratch item id>
```

What `publish.ps1` does, per target:

1. Runs `python tools/tts_pipeline.py pack` and `check`, so the save is exactly `pack(src/)`. `-NoPack` uses the save JSON as it is.
2. If the target has a `derive` script (GA Pantheon 4P: `ga_derive_4p.py`, the in-game "Toggle 2P / 4P" button), builds that save from the packed one.
3. Runs `tts_bson.py encode --stamp`. This sets `SaveName` = `GameMode` and `EpochTime`/`Date` = now, the same as TTS uploads. It then checks that the BSON decodes back to the source.
4. Runs `tts-publish update`:
   - checks you own the item and that it is a legacy `WorkshopUpload` item for app 286160;
   - backs up the current Workshop file to `backups\<item>\<item>_<time_updated>_<handle>.bson`;
   - asks for confirmation (`-Yes` skips the prompt), uploads and commits;
   - verifies that `file_size` matches, that `time_updated` advanced, and that the bytes match from both the SDK download and the CDN.
5. Downloads the item again, byte-compares it, and decodes it back to JSON to compare with the source.

Artifacts go to `out\<timestamp>\` (git-ignored, as are `bin\` and `backups\`). Afterwards, commit and push the packed save JSON so git matches Steam.

## Tool reference

`bin\tts-publish.exe` is built by `publish.ps1` on first use, or with `dotnet build src -c Release -o bin`.

```
tts-publish info     --item <id>
tts-publish download --item <id> --out <file>
tts-publish create   --file <save.bson> --title <t> --preview <png <1MB> [--description d] [--visibility private|friends|unlisted|public] [--tags a,b]
tts-publish update   --item <id> --file <save.bson> --note <text> [--backup-dir d] [--no-backup]
tts-publish verify   --item <id> --file <save.bson> [--min-updated <unix>]
  common: --dry-run  --yes  --json <summary.json>
  exit codes: 0 ok, 1 failure, 2 usage, 3 refused (TTS running / not owner / not confirmed)
```

Restore a backup: `tts-publish update --item <id> --file backups\<id>\<file>.bson --note "rollback"`.

```
python tts_bson.py encode  save.json out.bson [--save-name N] [--stamp | --epoch T]
python tts_bson.py decode  in.bson out.json
python tts_bson.py compare save.json in.bson [--ignore-header] [--float32]
python ga_derive_4p.py     fracturized.json pantheon.json
python ga_derive_4p.py --check fracturized.json pantheon_reference.(json|bson)
```

## Notes

- `native\steam_api64.dll` is Valve's signed redistributable from the Steamworks.NET 2024.8.0 standalone release (Steamworks SDK 1.60). It has to match the Steamworks.NET version. TTS's own copy (SDK 1.61) fails at init with a missing `SteamAPI_ISteamClient_GetISteamGameSearch` export.
- The BSON encoding was checked byte-for-byte: decoding each live item's file and re-encoding it reproduces it exactly (3606647746, 3430736587, 3429965513). `OwnerSteamID` is always written as int64, as TTS does.
- The legacy `ISteamRemoteStorage` Workshop calls are deprecated by Valve but are what TTS itself uses.
- While the tool runs, Steam shows you as "playing Tabletop Simulator" for a few seconds.
