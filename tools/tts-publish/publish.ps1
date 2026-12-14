<#
.SYNOPSIS
  Maintainer-only: pack -> (derive) -> BSON -> Steam Workshop update -> verify, without opening TTS.

.DESCRIPTION
  Targets come from targets.json next to this script (this repo's save and Workshop item ids).
  For each target:
    1. `python tools/tts_pipeline.py pack` then `check` (src/ -> save JSON). -NoPack skips both.
    2. optional derive step (GA Pantheon 4P = ga_derive_4p.py, the "Toggle 2P / 4P" button).
    3. tts_bson.py encode --stamp (SaveName = GameMode, EpochTime/Date = now, like TTS) and a
       decode-back self-check.
    4. tts-publish update: checks ownership and the legacy WorkshopUpload format, backs up the
       current Workshop file to backups\<item>\, asks to confirm (-Yes skips), uploads, then
       verifies file_size/time_updated and the bytes Steam serves.
    5. downloads the item again and byte-compares + decodes it back to the source.
  -PrepareOnly stops after step 3 (no Steam access at all). -DryRun also runs the tool's
  read-only checks (init, quota, item details) but uploads nothing.

  Needs: Steam running and logged in as the item owner; Tabletop Simulator closed;
  .NET 9 SDK (first run builds bin\tts-publish.exe); Python 3.

.EXAMPLE
  .\tools\tts-publish\publish.ps1 -Note "SP cards + v4-v6 deck codes" -PrepareOnly
  .\tools\tts-publish\publish.ps1 -Note "SP cards + v4-v6 deck codes" -DryRun
  .\tools\tts-publish\publish.ps1 -Note "SP cards + v4-v6 deck codes"
  .\tools\tts-publish\publish.ps1 -Note "scratch test" -Target riftbound -Item 1234567890   # another item
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Note,
  [switch]$DryRun,       # everything except the upload (Steam read-only calls still run)
  [switch]$PrepareOnly,  # pack/check/derive/encode/self-check only; never touches Steam
  [switch]$Yes,          # skip the per-item confirm prompt
  [switch]$NoPack,       # use the save JSON as it is (skip pack + check)
  [string[]]$Target,     # publish only these target names from targets.json
  [string]$Item,         # override the item id (requires exactly one -Target)
  [string]$Python = 'python'
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$repo = (Resolve-Path (Join-Path $here '..\..')).Path
$tool = Join-Path $here 'bin\tts-publish.exe'
$bson = Join-Path $here 'tts_bson.py'
$pipeline = Join-Path $repo 'tools\tts_pipeline.py'
$config = Get-Content -Raw (Join-Path $here 'targets.json') | ConvertFrom-Json
$save = Join-Path $repo $config.save

$targets = @($config.targets)
if ($Target) {
  $targets = @($targets | Where-Object { $Target -contains $_.name })
  if ($targets.Count -ne $Target.Count) { throw "unknown -Target; known: $(($config.targets | ForEach-Object name) -join ', ')" }
}
if ($Item) {
  if ($targets.Count -ne 1) { throw '-Item needs exactly one -Target' }
  $targets[0] = [pscustomobject]@{ name = $targets[0].name; item = $Item; derive = $targets[0].derive }
}

function Invoke-Step([string]$what, [scriptblock]$cmd) {
  Write-Host "`n=== $what" -ForegroundColor Cyan
  & $cmd
  if ($LASTEXITCODE -ne 0) { throw "$what failed (exit $LASTEXITCODE)" }
}

if (-not $PrepareOnly) {
  if (Get-Process -Name 'Tabletop Simulator' -ErrorAction SilentlyContinue) {
    throw 'Tabletop Simulator is running. Close it first.'
  }
  if (-not (Test-Path $tool)) {
    Invoke-Step 'build tts-publish' { dotnet build (Join-Path $here 'src') -c Release -o (Join-Path $here 'bin') --nologo -v q }
  }
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$out = Join-Path $here "out\$stamp"
New-Item -ItemType Directory -Force $out | Out-Null
$backups = Join-Path $here 'backups'

if ($NoPack) {
  Write-Host "`n=== pack skipped (-NoPack): using $save as is" -ForegroundColor Yellow
} else {
  Invoke-Step "pack src/ -> $($config.save)" { & $Python $pipeline pack }
  Invoke-Step 'check save == pack(src/)' { & $Python $pipeline check }
}
$dirty = git -C $repo status --porcelain -- $config.save 'src'
if ($dirty) { Write-Host "note: uncommitted changes in the save/src - commit them after publishing:`n$dirty" -ForegroundColor Yellow }

$results = @()
foreach ($t in $targets) {
  $src = $save
  if ($t.derive) {
    $src = Join-Path $out "$($t.name).json"
    $deriveScript = Join-Path $here $t.derive
    Invoke-Step "derive $($t.name) -> $src" { & $Python $deriveScript --quiet $save $src }
  }
  $file = Join-Path $out "$($t.name).WorkshopUpload.bson"
  Invoke-Step "encode $($t.name) -> $file" { & $Python $bson encode $src $file --stamp }
  Invoke-Step 'self-check: BSON decodes back to the source' { & $Python $bson compare $src $file --ignore-header }

  if (-not $PrepareOnly) {
    $toolArgs = @('update', '--item', $t.item, '--file', $file, '--note', $Note, '--backup-dir', $backups,
      '--json', (Join-Path $out "$($t.name).update.json"))
    if ($DryRun) { $toolArgs += '--dry-run' }
    if ($Yes) { $toolArgs += '--yes' }
    Invoke-Step "tts-publish update $($t.item) ($($t.name))$(if ($DryRun) {' [dry-run]'})" { & $tool @toolArgs }

    if (-not $DryRun) {
      $dl = Join-Path $out "$($t.name).downloaded.bson"
      Invoke-Step "download $($t.item) back from Steam" { & $tool download --item $t.item --out $dl }
      $same = [System.Linq.Enumerable]::SequenceEqual([IO.File]::ReadAllBytes($file), [IO.File]::ReadAllBytes($dl))
      if (-not $same) { throw "downloaded file for $($t.item) differs from the uploaded BSON" }
      Write-Host "byte-compare: downloaded == uploaded ($((Get-Item $dl).Length) bytes)"
      Invoke-Step 'downloaded file decoded to JSON == source' { & $Python $bson compare $src $dl --ignore-header }
    }
  }
  $results += [pscustomobject]@{ Target = $t.name; Item = $t.item; Bson = $file; Source = $src }
}

$mode = if ($PrepareOnly) { ' (prepare only, Steam not contacted)' } elseif ($DryRun) { ' (dry-run, nothing uploaded)' } else { '' }
Write-Host "`n=== done$mode" -ForegroundColor Green
$results | Format-Table -AutoSize
Write-Host "artifacts: $out"
if (-not $DryRun -and -not $PrepareOnly) { Write-Host 'Next: commit and push the packed save JSON so git matches Steam.' }
