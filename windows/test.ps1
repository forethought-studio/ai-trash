#Requires -Version 5.1
# test.ps1 — automated test suite for ai-trash Windows PowerShell scripts
#
# Usage: pwsh -File windows/test.ps1

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ─── Colour helpers ────────────────────────────────────────────────────────────

$script:FAILURES = 0
function _Pass { param([string]$msg) Write-Host "  PASS  $msg" -ForegroundColor Green }
function _Fail { param([string]$msg) Write-Host "  FAIL  $msg" -ForegroundColor Red; $script:FAILURES++ }
function _Skip { param([string]$msg) Write-Host "  SKIP  $msg" -ForegroundColor Yellow }
function _Section { param([string]$msg) Write-Host ""; Write-Host "── $msg ──" }

# ─── Isolated test environment ─────────────────────────────────────────────────

$RepoDir  = Split-Path $PSScriptRoot -Parent
$WorkDir  = Join-Path $env:USERPROFILE "ai-trash-test-$PID"
$TestHome = Join-Path $WorkDir "home"
$ConfDir  = Join-Path $TestHome ".config\ai-trash"
$ManifestPath = Join-Path $ConfDir "manifest.json"

New-Item -ItemType Directory -Force -Path $WorkDir, $TestHome, $ConfDir | Out-Null

# Override USERPROFILE so rm_wrapper and ai-trash use our isolated home
$env:USERPROFILE = $TestHome

$testConfigPath = Join-Path $ConfDir 'config.ps1'
Copy-Item -LiteralPath "$RepoDir\windows\config.default.ps1" -Destination $testConfigPath
@'
$BYPASS_TRASH_PATTERNS = @('\\bypass-no-bin\.txt$')
'@ | Add-Content -LiteralPath $testConfigPath

# Dot-source the wrapper into this script scope.
# All $script: variables it sets live here, and Remove-Item overrides this session.
. "$RepoDir\windows\rm_wrapper.ps1"

# Override mode for tests (these $script: vars are now in this scope)
$script:_AiTrashMode     = 'always'
$script:_AiTrashManifestPath = $ManifestPath

# ─── Helper: call ai-trash CLI ─────────────────────────────────────────────────

function _AiTrash {
    param([string[]]$CliArgs)
    & pwsh -NoProfile -NonInteractive -File "$RepoDir\windows\ai-trash.ps1" @CliArgs 2>&1
}

# ─── Helper: set mode ─────────────────────────────────────────────────────────

function _SetMode { param([string]$Mode) $script:_AiTrashMode = $Mode }

# ─── Helper: read test manifest ───────────────────────────────────────────────

function _ReadTestManifest {
    if (-not (Test-Path -LiteralPath $ManifestPath)) { return @() }
    try {
        $json    = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8
        $entries = $json | ConvertFrom-Json
        if ($null -eq $entries) { return @() }
        # PS7 auto-converts ISO 8601 strings to DateTime during JSON parse; normalize back to strings.
        foreach ($e in @($entries)) {
            $dat = $e.'deleted-at'
            if ($dat -is [DateTime]) { $e.'deleted-at' = $dat.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
        }
        return @($entries)
    } catch { return @() }
}

# ─── Helper: find file in Recycle Bin ─────────────────────────────────────────

function _FindInBin {
    param([string]$OriginalPath)
    # Read the bin directly so Explorer's cached items cannot outlive a fixture.
    # $I file format: [int64 version][int64 size][int64 FILETIME][int32 pathLen (v2 only)][UTF-16LE path]
    try {
        $sid    = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $root   = [System.IO.Path]::GetPathRoot($OriginalPath)
        $binDir = Join-Path $root "`$RECYCLE.BIN\$sid"
        if (Test-Path -LiteralPath $binDir) {
            $iFiles = Get-ChildItem -LiteralPath $binDir -Filter '$I*' -Force -ErrorAction SilentlyContinue
            foreach ($iFile in $iFiles) {
                try {
                    $bytes = [System.IO.File]::ReadAllBytes($iFile.FullName)
                    if ($bytes.Length -lt 28) { continue }
                    $version   = [System.BitConverter]::ToInt64($bytes, 0)
                    $pathStart = if ($version -ge 2) { 28 } else { 24 }
                    $pathBytes = $bytes[$pathStart..($bytes.Length - 1)]
                    $path      = [System.Text.Encoding]::Unicode.GetString($pathBytes).TrimEnd([char]0)
                    if ($path -ieq $OriginalPath) {
                        $payload = Join-Path $binDir ('$R' + $iFile.Name.Substring(2))
                        if (Test-Path -LiteralPath $payload) {
                            return [PSCustomObject]@{ Path = $payload; RecordPath = $iFile.FullName }
                        }
                    }
                } catch { }
            }
        }
    } catch { }

    return $null
}

function _SetBinDeletionTime {
    param([string]$RecordPath, [DateTime]$DeletedAt)
    $bytes = [IO.File]::ReadAllBytes($RecordPath)
    [BitConverter]::GetBytes($DeletedAt.ToFileTimeUtc()).CopyTo($bytes, 16)
    [IO.File]::WriteAllBytes($RecordPath, $bytes)
}

# ──────────────────────────────────────────────────────────────────────────────
# Tests
# ──────────────────────────────────────────────────────────────────────────────

_Section "ai-trash CLI: status on empty trash"
$out = (_AiTrash @('status')) -join "`n"
if ($out -match 'AI trash is empty') { _Pass "status: empty trash" }
else { _Fail "status: expected 'AI trash is empty', got: $out" }

_Section "ai-trash CLI: list on empty trash"
$out = (_AiTrash @('list')) -join "`n"
if ($out -match 'AI trash is empty') { _Pass "list: empty trash" }
else { _Fail "list: expected 'AI trash is empty', got: $out" }

_Section "rm_wrapper: always mode — file goes to Recycle Bin"
_SetMode 'always'
$f = Join-Path $WorkDir "always-test.txt"
"hello" | Set-Content $f
$absF = [System.IO.Path]::GetFullPath($f)
Remove-Item -LiteralPath $f

# Check manifest entry was written.
$manifestEntries = _ReadTestManifest
$manifestEntry   = $manifestEntries | Where-Object { $_.'original-path' -ieq $absF }
if ($manifestEntry) { _Pass "always: manifest entry created" }
else { _Fail "always: manifest entry not found. Manifest: $(Get-Content $ManifestPath -Raw -EA SilentlyContinue)" }

# Check file actually appears in Recycle Bin.
$binItem = _FindInBin -OriginalPath $absF
if ($binItem) { _Pass "always: file in Windows Recycle Bin" }
else { _Fail "always: file not found in Recycle Bin" }

_Section "rm_wrapper: always mode — manifest metadata correct"
if ($manifestEntry) {
    if ($manifestEntry.'original-path' -ieq $absF) { _Pass "meta: original-path" }
    else { _Fail "meta: original-path='$($manifestEntry.'original-path')' want '$absF'" }

    if ($manifestEntry.'deleted-at' -match '^\d{4}-\d{2}-\d{2}T') { _Pass "meta: deleted-at ($($manifestEntry.'deleted-at'))" }
    else { _Fail "meta: deleted-at='$($manifestEntry.'deleted-at')'" }

    if ($manifestEntry.'deleted-by') { _Pass "meta: deleted-by ($($manifestEntry.'deleted-by'))" }
    else { _Fail "meta: deleted-by empty" }

    $nameProperty = $manifestEntry.PSObject.Properties['recycle-name']
    if ($nameProperty -and $binItem -and $nameProperty.Value -ceq [IO.Path]::GetFileName($binItem.Path)) {
        _Pass 'meta: recycle-name is the exact $R leaf'
    } else {
        _Fail 'meta: manifest recycle-name does not match the $R leaf'
    }
} else {
    _Fail "meta: manifest entry not found, skipping metadata tests"
}

_Section "ai-trash CLI: status shows item"
$out = (_AiTrash @('status')) -join "`n"
if ($out -match 'Items:\s*(\d+)') {
    $count = [int]$Matches[1]
    if ($count -ge 1) { _Pass "status: reports $count item(s)" } else { _Fail "status: item count=$count" }
} else { _Fail "status: unexpected output: $out" }

_Section "ai-trash CLI: list shows item with timestamp"
$out = (_AiTrash @('list')) -join "`n"
if ($out -match 'always-test\.txt') { _Pass "list: item appears" }
else { _Fail "list: item not shown. Output: $out" }
if ($out -match '\d{4}-\d{2}-\d{2}') { _Pass "list: deletion timestamp shown" }
else { _Fail "list: timestamp missing. Output: $out" }

_Section "rm_wrapper: always mode — restore from Recycle Bin"
$f2    = Join-Path $WorkDir "restore-me.txt"
$absF2 = [System.IO.Path]::GetFullPath($f2)
"restore-content" | Set-Content $f2
Remove-Item -LiteralPath $f2

$binCheck = _FindInBin -OriginalPath $absF2
if ($binCheck) {
    $out = (_AiTrash @('restore', 'restore-me.txt')) -join "`n"
    if (Test-Path $f2) {
        _Pass "restore: file restored from Recycle Bin"
        $content = (Get-Content $f2 -Raw).Trim()
        if ($content -eq 'restore-content') { _Pass "restore: content intact" }
        else { _Fail "restore: content='$content'" }
        # Verify the manifest entry was removed after a successful restore.
        $staleEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absF2 }
        if (-not $staleEntry) { _Pass "restore: manifest entry removed after restore" }
        else { _Fail "restore: stale manifest entry remains after restore" }
    } else { _Fail "restore: file not at original path after restore. Output: $out" }
} else { _Fail "restore: file not found in Recycle Bin before restore" }

_Section "rm_wrapper: always mode — directory goes to Recycle Bin"
$d    = Join-Path $WorkDir "testdir"
$absD = [System.IO.Path]::GetFullPath($d)
New-Item -ItemType Directory $d | Out-Null
New-Item -ItemType Directory "$d\subdir" | Out-Null
"x" | Set-Content "$d\file.txt"
Remove-Item -LiteralPath $d -Recurse
$dirEntry = (_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absD }
if ($dirEntry) { _Pass "always: directory manifest entry created" }
else { _Fail "always: directory manifest entry not found. Manifest: $(Get-Content $ManifestPath -Raw -EA SilentlyContinue)" }

_Section "rm_wrapper: name collision — two files with same name"
$fa = Join-Path $WorkDir "collision.txt"
"first"  | Set-Content $fa; Remove-Item -LiteralPath $fa
Start-Sleep -Seconds 2   # ensure distinct second-precision deleted-at timestamps
"second" | Set-Content $fa; Remove-Item -LiteralPath $fa
$collEntries = (_ReadTestManifest) | Where-Object { (Split-Path $_.'original-path' -Leaf) -eq 'collision.txt' }
$collCount   = ($collEntries | Measure-Object).Count
if ($collCount -ge 2) { _Pass "collision: both copies tracked in manifest ($collCount entries)" }
else { _Fail "collision: expected 2 manifest entries for collision.txt, found $collCount" }

_Section "rm_wrapper: collision restore — most recent version restored"
$out = (_AiTrash @('restore', 'collision.txt')) -join "`n"
if (Test-Path $fa) {
    _Pass "collision restore: file restored"
    $restoredContent = (Get-Content $fa -Raw).Trim()
    if ($restoredContent -eq 'second') { _Pass "collision restore: most-recent content ('second') restored" }
    else { _Fail "collision restore: expected 'second', got '$restoredContent'" }
    $collAfter = @(_ReadTestManifest) | Where-Object { (Split-Path $_.'original-path' -Leaf) -eq 'collision.txt' }
    if ($collAfter.Count -eq 1) { _Pass "collision restore: one manifest entry remains after restore" }
    else { _Fail "collision restore: expected 1 remaining entry, found $($collAfter.Count)" }
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fa -Force -ErrorAction SilentlyContinue
} else { _Fail "collision restore: file not restored. Output: $out" }

_Section "restore: same path deleted four times comes back newest first"
# Four copies, so a lookup that ignores deletion times cannot pass by luck.
$fv = Join-Path $WorkDir "versions.txt"
foreach ($v in 1..4) {
    "v$v" | Set-Content $fv; Remove-Item -LiteralPath $fv
    Start-Sleep -Seconds 2   # distinct second-precision deleted-at timestamps
}
$order = foreach ($v in 1..4) {
    $null = _AiTrash @('restore', 'versions.txt')
    if (Test-Path $fv) { (Get-Content $fv -Raw).Trim(); Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fv -Force }
    else { 'missing' }
}
if (($order -join ' ') -eq 'v4 v3 v2 v1') { _Pass "restore versions: newest first" }
else { _Fail "restore versions: expected 'v4 v3 v2 v1', got '$($order -join ' ')'" }

_Section "rm_wrapper: missing file with -Force — no error"
try {
    Remove-Item -LiteralPath (Join-Path $WorkDir "does-not-exist.txt") -Force
    _Pass "-Force on missing file exits cleanly"
} catch { _Fail "-Force on missing file threw: $_" }

_Section "rm_wrapper: missing file without -Force — throws"
try {
    Remove-Item -LiteralPath (Join-Path $WorkDir "does-not-exist.txt")
    _Fail "missing file without -Force should have thrown"
} catch { _Pass "missing file without -Force throws as expected" }

_Section "rm_wrapper: selective mode — non-AI caller passes through (permanent delete)"
_SetMode 'selective'
$fSel    = Join-Path $WorkDir "selective-passthrough.txt"
"selective-content" | Set-Content $fSel
$absFSel = [System.IO.Path]::GetFullPath($fSel)
Remove-Item -LiteralPath $fSel

if (-not (Test-Path $fSel)) { _Pass "selective: file deleted" }
else { _Fail "selective: file still exists after Remove-Item" }

$selEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFSel }
if (-not $selEntry) { _Pass "selective: no manifest entry (non-AI caller bypasses ai-trash)" }
else { _Fail "selective: manifest entry unexpectedly created for non-AI caller" }

$selBinItem = _FindInBin -OriginalPath $absFSel
if (-not $selBinItem) { _Pass "selective: not in Recycle Bin (permanent delete)" }
else { _Fail "selective: file in Recycle Bin; expected permanent delete for non-AI caller" }
_SetMode 'always'

_Section "rm_wrapper: safe mode — non-AI caller deleted, manifest entry written"
_SetMode 'safe'
$fSafe    = Join-Path $WorkDir "safe-passthrough.txt"
"safe-content" | Set-Content $fSafe
$absFSafe = [System.IO.Path]::GetFullPath($fSafe)
Remove-Item -LiteralPath $fSafe

# File must be gone from its original path (Recycle Bin or permanent delete — both acceptable in headless CI).
if (-not (Test-Path $fSafe)) { _Pass "safe: file deleted from original path" }
else { _Fail "safe: file still exists after Remove-Item" }

# Safe mode now writes manifest metadata for all deletions (including non-AI).
$safeEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFSafe }
if ($safeEntry) { _Pass "safe: manifest entry created (metadata always written)" }
else { _Fail "safe: no manifest entry — safe mode should write metadata for all deletions" }
_SetMode 'always'

_Section "rm_wrapper: safe mode — AI caller (TERM_PROGRAM=cursor) still routes to ai-trash"
$savedTermProgramSafe = $env:TERM_PROGRAM
$env:TERM_PROGRAM = 'cursor'
_SetMode 'safe'
$fSafeAi    = Join-Path $WorkDir "safe-ai-caller.txt"
$absFSafeAi = [System.IO.Path]::GetFullPath($fSafeAi)
"safe-ai-content" | Set-Content $fSafeAi
Remove-Item -LiteralPath $fSafeAi

if (-not (Test-Path $fSafeAi)) { _Pass "safe AI: file deleted" }
else { _Fail "safe AI: file still exists" }

$safeAiEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFSafeAi }
if ($safeAiEntry) { _Pass "safe AI: manifest entry created (AI caller in safe mode routes to ai-trash)" }
else { _Fail "safe AI: no manifest entry — AI caller in safe mode should go to ai-trash" }

$safeAiBinItem = _FindInBin -OriginalPath $absFSafeAi
if ($safeAiBinItem) { _Pass "safe AI: file in Recycle Bin" }
else { _Fail "safe AI: file not in Recycle Bin" }

$env:TERM_PROGRAM = $savedTermProgramSafe
_SetMode 'always'

_Section "rm_wrapper: selective mode — AI env var (TERM_PROGRAM=cursor) routes to ai-trash"
$savedTermProgram = $env:TERM_PROGRAM
$env:TERM_PROGRAM = 'cursor'
_SetMode 'selective'
$fEnv    = Join-Path $WorkDir "envvar-ai.txt"
"envvar-content" | Set-Content $fEnv
$absFEnv = [System.IO.Path]::GetFullPath($fEnv)
Remove-Item -LiteralPath $fEnv

if (-not (Test-Path $fEnv)) { _Pass "env-var: file deleted" }
else { _Fail "env-var: file still exists" }

$envEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFEnv }
if ($envEntry) { _Pass "env-var: manifest entry created (TERM_PROGRAM=cursor detected as AI)" }
else { _Fail "env-var: no manifest entry — TERM_PROGRAM=cursor not detected as AI caller" }

$envBinItem = _FindInBin -OriginalPath $absFEnv
if ($envBinItem) { _Pass "env-var: file in Recycle Bin" }
else { _Fail "env-var: file not in Recycle Bin" }

$env:TERM_PROGRAM = $savedTermProgram
_SetMode 'always'

_Section "rm_wrapper: multiple paths in one Remove-Item call"
$fm1    = Join-Path $WorkDir "multi1.txt"; "m1" | Set-Content $fm1
$fm2    = Join-Path $WorkDir "multi2.txt"; "m2" | Set-Content $fm2
$absFm1 = [System.IO.Path]::GetFullPath($fm1)
$absFm2 = [System.IO.Path]::GetFullPath($fm2)
Remove-Item -LiteralPath $fm1, $fm2

if (-not (Test-Path $fm1)) { _Pass "multi: file 1 deleted" } else { _Fail "multi: file 1 still exists" }
if (-not (Test-Path $fm2)) { _Pass "multi: file 2 deleted" } else { _Fail "multi: file 2 still exists" }
$m1Entry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFm1 }
$m2Entry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFm2 }
if ($m1Entry) { _Pass "multi: file 1 manifest entry created" } else { _Fail "multi: file 1 not in manifest" }
if ($m2Entry) { _Pass "multi: file 2 manifest entry created" } else { _Fail "multi: file 2 not in manifest" }

_Section "rm_wrapper: wildcard path expansion (Remove-Item -Path *.txt)"
$fw1    = Join-Path $WorkDir "wildcard-a.txt"; "wa" | Set-Content $fw1
$fw2    = Join-Path $WorkDir "wildcard-b.txt"; "wb" | Set-Content $fw2
$absFw1 = [System.IO.Path]::GetFullPath($fw1)
$absFw2 = [System.IO.Path]::GetFullPath($fw2)
Remove-Item -Path (Join-Path $WorkDir "wildcard-*.txt")

if (-not (Test-Path $fw1)) { _Pass "wildcard: file 1 deleted" } else { _Fail "wildcard: file 1 still exists" }
if (-not (Test-Path $fw2)) { _Pass "wildcard: file 2 deleted" } else { _Fail "wildcard: file 2 still exists" }
$wc1Entry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFw1 }
$wc2Entry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFw2 }
if ($wc1Entry) { _Pass "wildcard: file 1 in manifest" } else { _Fail "wildcard: file 1 not in manifest" }
if ($wc2Entry) { _Pass "wildcard: file 2 in manifest" } else { _Fail "wildcard: file 2 not in manifest" }

_Section "rm_wrapper: pipeline input (Get-Item | Remove-Item)"
$fPipe    = Join-Path $WorkDir "pipeline-test.txt"
$absFPipe = [System.IO.Path]::GetFullPath($fPipe)
"pipe-content" | Set-Content $fPipe
Get-Item -LiteralPath $fPipe | Remove-Item

if (-not (Test-Path $fPipe)) { _Pass "pipeline: file deleted" } else { _Fail "pipeline: file still exists" }
$pipeEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFPipe }
if ($pipeEntry) { _Pass "pipeline: file in manifest" } else { _Fail "pipeline: file not in manifest" }
$pipeBinItem = _FindInBin -OriginalPath $absFPipe
if ($pipeBinItem) { _Pass "pipeline: file in Recycle Bin" } else { _Fail "pipeline: file not in Recycle Bin" }

_Section "rm_wrapper: -Verbose flag prints deleted file path"
$fVerbose   = Join-Path $WorkDir "verbose-test.txt"
"verbose-content" | Set-Content $fVerbose
$verboseOut = (Remove-Item -LiteralPath $fVerbose -Verbose) 6>&1
$verboseStr = ($verboseOut | ForEach-Object { "$_" }) -join "`n"

if (-not (Test-Path $fVerbose)) { _Pass "verbose: file deleted" }
else { _Fail "verbose: file still exists after Remove-Item -Verbose" }

$verboseManEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq ([System.IO.Path]::GetFullPath($fVerbose)) }
if ($verboseManEntry) { _Pass "verbose: manifest entry created" }
else { _Fail "verbose: no manifest entry" }

if ($verboseStr -match [regex]::Escape($fVerbose)) { _Pass "verbose: file path printed to output" }
else { _Fail "verbose: file path not in output. Got: '$verboseStr'" }

_Section "rm_wrapper: path with spaces in name"
$fSpaces   = Join-Path $WorkDir "file with spaces.txt"
$absSpaces = [System.IO.Path]::GetFullPath($fSpaces)
"spaced" | Set-Content -LiteralPath $fSpaces
Remove-Item -LiteralPath $fSpaces

$spacesEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absSpaces }
if ($spacesEntry) { _Pass "spaces: file with spaces tracked in manifest" }
else { _Fail "spaces: file with spaces not in manifest. Manifest: $(Get-Content $ManifestPath -Raw -EA SilentlyContinue)" }

$spacesBinItem = _FindInBin -OriginalPath $absSpaces
if ($spacesBinItem) { _Pass "spaces: file with spaces in Recycle Bin" }
else { _Fail "spaces: file with spaces not in Recycle Bin" }

_Section "ai-trash CLI: list — stale manifest entry shown as GONE and removed"
$phantomPath  = Join-Path $WorkDir "phantom-gone.txt"
$absPhantom   = [System.IO.Path]::GetFullPath($phantomPath)
$staleEntries = @(_ReadTestManifest)
$phantomEntry = [ordered]@{
    'original-path'      = $absPhantom
    'deleted-at'         = (Get-Date).AddHours(-1).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    'deleted-by'         = $env:USERNAME
    'deleted-by-process' = 'test'
    'original-size'      = '0'
}
_AiTrash-WriteManifest -Entries ($staleEntries + @($phantomEntry))
$countBeforeList = @(_ReadTestManifest).Count

$out = (_AiTrash @('list')) -join "`n"

$countAfterList = @(_ReadTestManifest).Count
if ($out -match 'phantom-gone') { _Pass "list stale: GONE item shown in output" }
else { _Fail "list stale: GONE item not shown. Output: $out" }
if ($countAfterList -eq $countBeforeList - 1) { _Pass "list stale: stale entry removed from manifest" }
else { _Fail "list stale: expected $($countBeforeList - 1) entries after list, got $countAfterList" }

_Section "ai-trash CLI: restore — stale manifest entry (bin item gone) warns and exits non-zero"
$phantomRestorePath = Join-Path $WorkDir "phantom-restore.txt"
$absPhantomRestore  = [System.IO.Path]::GetFullPath($phantomRestorePath)
$prEntries          = @(_ReadTestManifest)
$prPhantomEntry     = [ordered]@{
    'original-path'      = $absPhantomRestore
    'deleted-at'         = (Get-Date).AddHours(-1).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    'deleted-by'         = $env:USERNAME
    'deleted-by-process' = 'test'
    'original-size'      = '0'
}
_AiTrash-WriteManifest -Entries ($prEntries + @($prPhantomEntry))

_AiTrash @('restore', 'phantom-restore.txt') | Out-Null
if ($LASTEXITCODE -ne 0) { _Pass "restore stale: exits non-zero when bin item gone" }
else { _Fail "restore stale: unexpectedly exited 0" }
$staleStill = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absPhantomRestore }
if (-not $staleStill) { _Pass "restore stale: stale manifest entry removed" }
else { _Fail "restore stale: stale entry still in manifest after failed restore" }

_Section "ai-trash CLI: restore — no argument exits non-zero"
_AiTrash @('restore') | Out-Null
if ($LASTEXITCODE -ne 0) { _Pass "restore no-arg: exits non-zero" }
else { _Fail "restore no-arg: unexpectedly exited 0" }

_Section "ai-trash CLI: restore — unknown item exits non-zero"
_AiTrash @('restore', 'definitely-not-in-trash-xyzzy.txt') | Out-Null
if ($LASTEXITCODE -ne 0) { _Pass "restore not-found: exits non-zero" }
else { _Fail "restore not-found: unexpectedly exited 0" }

_Section "ai-trash CLI: restore — overwrite prompt accepts y"
$fOwY    = Join-Path $WorkDir "overwrite-y.txt"
$absFOwY = [System.IO.Path]::GetFullPath($fOwY)
"original" | Set-Content $fOwY
Remove-Item -LiteralPath $fOwY
"blocker" | Set-Content $fOwY
$owYOut = ("y" | & pwsh -NoProfile -File "$RepoDir\windows\ai-trash.ps1" restore overwrite-y.txt 2>&1) -join "`n"
if (Test-Path $fOwY) {
    $owYContent = (Get-Content $fOwY -Raw).Trim()
    if ($owYContent -eq 'original') { _Pass "restore overwrite y: original content restored" }
    else { _Fail "restore overwrite y: content='$owYContent' (expected 'original')" }
} else { _Fail "restore overwrite y: file missing after restore. Output: $owYOut" }

_Section "ai-trash CLI: restore — overwrite prompt aborted by n"
$fOwN    = Join-Path $WorkDir "overwrite-n.txt"
$absFOwN = [System.IO.Path]::GetFullPath($fOwN)
"to-trash" | Set-Content $fOwN
Remove-Item -LiteralPath $fOwN
"keep-this" | Set-Content $fOwN
"n" | & pwsh -NoProfile -File "$RepoDir\windows\ai-trash.ps1" restore overwrite-n.txt 2>&1 | Out-Null
if (Test-Path $fOwN) {
    $owNContent = (Get-Content $fOwN -Raw).Trim()
    if ($owNContent -eq 'keep-this') { _Pass "restore overwrite n: existing file preserved" }
    else { _Fail "restore overwrite n: content='$owNContent'" }
} else { _Fail "restore overwrite n: file missing after aborted restore" }

_Section "ai-trash CLI: restore — recreates missing parent directory"
$deepParent = Join-Path $WorkDir "deep\nested\dir"
New-Item -ItemType Directory -Force -Path $deepParent | Out-Null
$fDeep      = Join-Path $deepParent "deep-file.txt"
"deep-content" | Set-Content $fDeep
$absFDeep   = [System.IO.Path]::GetFullPath($fDeep)
Remove-Item -LiteralPath $fDeep
Microsoft.PowerShell.Management\Remove-Item -LiteralPath (Join-Path $WorkDir "deep") -Recurse -Force
if (-not (Test-Path (Join-Path $WorkDir "deep"))) { _Pass "restore parent: parent dir removed" }
else { _Fail "restore parent: failed to remove parent dir" }
$out = (_AiTrash @('restore', 'deep-file.txt')) -join "`n"
if (Test-Path $fDeep) {
    _Pass "restore parent: file restored to recreated directory"
    if ((Get-Content $fDeep -Raw).Trim() -eq 'deep-content') { _Pass "restore parent: content intact" }
    else { _Fail "restore parent: content corrupted" }
} else { _Fail "restore parent: file not at original path. Output: $out" }

_Section "ai-trash-cleanup.ps1: old legacy item purged from manifest and Recycle Bin"
# Delete a file so it lands in the bin + manifest.
$cleanupOldFile = Join-Path $WorkDir "cleanup-old.txt"
"old" | Set-Content $cleanupOldFile
$absCleanupOld = [System.IO.Path]::GetFullPath($cleanupOldFile)
Remove-Item -LiteralPath $cleanupOldFile

$preCleanupEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absCleanupOld }
if ($preCleanupEntry) { _Pass "cleanup: pre-cleanup manifest entry present" }
else { _Fail "cleanup: file not in manifest before cleanup test" }

# Backdate both records to 31 days ago and use the pre-recycle-name format.
$cleanupOldBin = _FindInBin -OriginalPath $absCleanupOld
if (-not $cleanupOldBin) { throw "cleanup: no Recycle Bin pair for '$absCleanupOld'" }
$oldDate = [DateTime]::UtcNow.AddDays(-31)
_SetBinDeletionTime -RecordPath $cleanupOldBin.RecordPath -DeletedAt $oldDate
$allEntries = @(_ReadTestManifest)
foreach ($e in $allEntries) {
    if ($e.'original-path' -ieq $absCleanupOld) {
        $e.'deleted-at' = $oldDate.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $e.PSObject.Properties.Remove('recycle-name')
    }
}
_AiTrash-WriteManifest -Entries $allEntries

$countBeforeCleanup = @(_ReadTestManifest).Count

# Run the cleanup script (inherits the test USERPROFILE so it uses the test manifest).
& pwsh -NoProfile -NonInteractive -File "$RepoDir\windows\ai-trash-cleanup.ps1" -DaysOld 30 2>&1 | Out-Null

$afterEntries = @(_ReadTestManifest)

# Old entry must be gone from manifest.
$oldEntryAfter = $afterEntries | Where-Object { $_.'original-path' -ieq $absCleanupOld }
if (-not $oldEntryAfter) { _Pass "cleanup: old manifest entry removed" }
else { _Fail "cleanup: old manifest entry still present after cleanup" }

# Recent entries must be untouched.
$expectedAfter = $countBeforeCleanup - 1
if ($afterEntries.Count -eq $expectedAfter) { _Pass "cleanup: recent entries kept ($($afterEntries.Count) remain)" }
else { _Fail "cleanup: expected $expectedAfter entries after cleanup, got $($afterEntries.Count)" }

# The actual $R/$I files must be deleted from the Recycle Bin.
$cleanupPayloadExists = Test-Path -LiteralPath $cleanupOldBin.Path
$cleanupRecordExists = Test-Path -LiteralPath $cleanupOldBin.RecordPath
if (-not $cleanupPayloadExists -and -not $cleanupRecordExists) {
    _Pass 'cleanup: old legacy payload and record deleted from Recycle Bin'
} else {
    _Fail "cleanup: old legacy files remain. Payload exists: $cleanupPayloadExists. Record exists: $cleanupRecordExists"
}

_Section "ai-trash-cleanup.ps1: entry with unparseable deleted-at is kept"
$preBadDate   = @(_ReadTestManifest)
$badDateEntry = [ordered]@{
    'original-path'      = (Join-Path $WorkDir "bad-date-phantom.txt")
    'deleted-at'         = 'not-a-valid-date'
    'deleted-by'         = $env:USERNAME
    'deleted-by-process' = 'test'
    'original-size'      = '0'
}
_AiTrash-WriteManifest -Entries ($preBadDate + @($badDateEntry))

& pwsh -NoProfile -NonInteractive -File "$RepoDir\windows\ai-trash-cleanup.ps1" -DaysOld 30 2>&1 | Out-Null

$postBadDate = @(_ReadTestManifest)
$survived    = $postBadDate | Where-Object { $_.'deleted-at' -eq 'not-a-valid-date' }
if ($survived) { _Pass "cleanup bad-date: entry with unparseable date not purged" }
else { _Fail "cleanup bad-date: entry with unparseable date was incorrectly purged" }

# Remove phantom entry so it does not affect subsequent tests.
_AiTrash-WriteManifest -Entries (@(_ReadTestManifest) | Where-Object { $_.'deleted-at' -ne 'not-a-valid-date' })

_Section "ai-trash-cleanup.ps1: old manifest entry with no bin item removed from manifest"
$ghostPath     = Join-Path $WorkDir "ghost-no-bin.txt"
$absGhostNoBin = [System.IO.Path]::GetFullPath($ghostPath)
$ghostNoBinEntry = [ordered]@{
    'original-path'      = $absGhostNoBin
    'deleted-at'         = (Get-Date).AddDays(-31).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    'deleted-by'         = $env:USERNAME
    'deleted-by-process' = 'test'
    'original-size'      = '0'
}
$preGhostEntries = @(_ReadTestManifest)
_AiTrash-WriteManifest -Entries ($preGhostEntries + @($ghostNoBinEntry))
$countBeforeGhost = @(_ReadTestManifest).Count

& pwsh -NoProfile -NonInteractive -File "$RepoDir\windows\ai-trash-cleanup.ps1" -DaysOld 30 2>&1 | Out-Null

$afterGhost = @(_ReadTestManifest)
$ghostStill = $afterGhost | Where-Object { $_.'original-path' -ieq $absGhostNoBin }
if (-not $ghostStill) { _Pass "cleanup no-bin: old entry without bin item removed from manifest" }
else { _Fail "cleanup no-bin: entry still present despite no bin item and old date" }
if ($afterGhost.Count -eq $countBeforeGhost - 1) { _Pass "cleanup no-bin: manifest count correct ($($afterGhost.Count) remain)" }
else { _Fail "cleanup no-bin: expected $($countBeforeGhost - 1) entries, got $($afterGhost.Count)" }

_Section "ai-trash CLI: empty --older-than without value exits non-zero"
_AiTrash @('empty', '--older-than') | Out-Null
if ($LASTEXITCODE -ne 0) { _Pass "empty --older-than: missing value exits non-zero" }
else { _Fail "empty --older-than: missing value unexpectedly exited 0" }

_Section "ai-trash CLI: empty unknown option exits non-zero"
_AiTrash @('empty', '--unknown-option') | Out-Null
if ($LASTEXITCODE -ne 0) { _Pass "empty unknown-option: exits non-zero" }
else { _Fail "empty unknown-option: unexpectedly exited 0" }

_Section "ai-trash CLI: empty --older-than (recent items not deleted)"
$beforeCount = @(_ReadTestManifest).Count
_AiTrash @('empty', '--force', '--older-than', '1') | Out-Null
$afterCount = @(_ReadTestManifest).Count
if ($beforeCount -eq $afterCount) { _Pass "empty --older-than 1: recent items untouched" }
else { _Fail "empty --older-than 1: item count changed ($beforeCount -> $afterCount)" }

_Section "ai-trash CLI: empty --force"
$beforeCount = @(_ReadTestManifest).Count
_AiTrash @('empty', '--force') | Out-Null
$afterCount = @(_ReadTestManifest).Count
if ($afterCount -eq 0) { _Pass "empty --force: manifest cleared (was $beforeCount items)" }
else { _Fail "empty --force: $afterCount manifest items remain" }

_Section "ai-trash CLI: status after empty"
$out = (_AiTrash @('status')) -join "`n"
if ($out -match 'AI trash is empty') { _Pass "status: empty after empty --force" }
else { _Fail "status: unexpected output after empty: $out" }

_Section "ai-trash CLI: version"
$out = (_AiTrash @('version')) -join "`n"
if ($out -match '1\.\d+\.\d+') { _Pass "version: $($out.Trim())" }
else { _Fail "version: unexpected output: $out" }

_Section "ai-trash CLI: unknown command exits non-zero"
_AiTrash @('badcommand') | Out-Null
if ($LASTEXITCODE -ne 0) { _Pass "unknown command: exits non-zero" }
else { _Fail "unknown command: unexpectedly exited 0" }

_Section "ai-trash CLI: status size formatting (B / K / M / G)"
$fmtBase = @(_ReadTestManifest)
foreach ($tc in @(
    [pscustomobject]@{ Label='512B';  Bytes='512';        Pattern='512B'  },
    [pscustomobject]@{ Label='1.5K';  Bytes='1536';       Pattern='1\.5K' },
    [pscustomobject]@{ Label='2.0M';  Bytes='2097152';    Pattern='2\.0M' },
    [pscustomobject]@{ Label='2.0G';  Bytes='2147483648'; Pattern='2\.0G' }
)) {
    _AiTrash-WriteManifest -Entries @([ordered]@{
        'original-path'      = (Join-Path $WorkDir 'fmt-size.txt')
        'deleted-at'         = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        'deleted-by'         = $env:USERNAME
        'deleted-by-process' = 'test'
        'original-size'      = $tc.Bytes
    })
    $out = (_AiTrash @('status')) -join "`n"
    _AiTrash-WriteManifest -Entries $fmtBase
    if ($out -match $tc.Pattern) { _Pass "FmtSize: $($tc.Label)" }
    else { _Fail "FmtSize: $($tc.Label) — expected pattern '$($tc.Pattern)' in: $out" }
}

_Section "ai-trash CLI: status shows oldest and newest item names"
$nowStr  = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$oldStr  = (Get-Date).AddHours(-2).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$statusBase = @(_ReadTestManifest)
_AiTrash-WriteManifest -Entries @(
    [ordered]@{ 'original-path' = (Join-Path $WorkDir 'newest-item.txt'); 'deleted-at' = $nowStr; 'deleted-by' = $env:USERNAME; 'deleted-by-process' = 'test'; 'original-size' = '100' },
    [ordered]@{ 'original-path' = (Join-Path $WorkDir 'oldest-item.txt'); 'deleted-at' = $oldStr; 'deleted-by' = $env:USERNAME; 'deleted-by-process' = 'test'; 'original-size' = '200' }
)
$out = (_AiTrash @('status')) -join "`n"
_AiTrash-WriteManifest -Entries $statusBase
if ($out -match 'Oldest:.*oldest-item') { _Pass "status: oldest item name shown" }
else { _Fail "status: oldest item not shown. Output: $out" }
if ($out -match 'Newest:.*newest-item') { _Pass "status: newest item name shown" }
else { _Fail "status: newest item not shown. Output: $out" }

# ──────────────────────────────────────────────────────────────────────────────
# Additional gap-coverage tests
# ──────────────────────────────────────────────────────────────────────────────

_Section "rm_wrapper: -WhatIf passthrough — file not deleted"
_SetMode 'always'
$fWhatIf = Join-Path $WorkDir "whatif-test.txt"
"whatif-content" | Set-Content $fWhatIf
Remove-Item -LiteralPath $fWhatIf -WhatIf
if (Test-Path $fWhatIf) { _Pass "WhatIf: file still exists (not deleted)" }
else { _Fail "WhatIf: file was deleted despite -WhatIf" }
$whatIfEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq ([System.IO.Path]::GetFullPath($fWhatIf)) }
if (-not $whatIfEntry) { _Pass "WhatIf: no manifest entry created" }
else { _Fail "WhatIf: manifest entry unexpectedly created" }
Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fWhatIf -Force -ErrorAction SilentlyContinue

_Section "rm_wrapper: -WhatIf combined with -Force — file not deleted"
$fWhatIfForce = Join-Path $WorkDir "whatif-force.txt"
"wif" | Set-Content $fWhatIfForce
Remove-Item -LiteralPath $fWhatIfForce -WhatIf -Force
if (Test-Path $fWhatIfForce) { _Pass "WhatIf+Force: file still exists" }
else { _Fail "WhatIf+Force: file was deleted" }
Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fWhatIfForce -Force -ErrorAction SilentlyContinue

_Section "rm_wrapper: -Filter passthrough — bypasses ai-trash (no manifest entry)"
$fFilter = Join-Path $WorkDir "filter-passthru.log"
$absFilter = [System.IO.Path]::GetFullPath($fFilter)
"a" | Set-Content $fFilter
# -Filter causes the wrapper to pass through to real Remove-Item (no ai-trash)
Remove-Item -Path (Join-Path $WorkDir "filter-passthru.*") -Filter "*.log"
if (-not (Test-Path $fFilter)) { _Pass "Filter: file deleted" }
else { _Fail "Filter: file still exists" }
# Key: no manifest entry — confirms passthrough to real cmdlet
$filterEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFilter }
if (-not $filterEntry) { _Pass "Filter: no manifest entry (passed through to real cmdlet)" }
else { _Fail "Filter: manifest entry created (should bypass ai-trash)" }

_Section "rm_wrapper: -Include passthrough"
$fInclA = Join-Path $WorkDir "incl-a.log"
$fInclB = Join-Path $WorkDir "incl-b.txt"
"a" | Set-Content $fInclA
"b" | Set-Content $fInclB
Remove-Item -Path (Join-Path $WorkDir "incl-*") -Include "*.log"
if (-not (Test-Path $fInclA)) { _Pass "Include: included file deleted" }
else { _Fail "Include: included file still exists" }
if (Test-Path $fInclB) { _Pass "Include: non-included file kept" }
else { _Fail "Include: non-included file was deleted" }
Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fInclB -Force -ErrorAction SilentlyContinue

_Section "rm_wrapper: -Exclude passthrough"
$fExclA = Join-Path $WorkDir "excl-del.log"
$fExclB = Join-Path $WorkDir "excl-keep.txt"
"a" | Set-Content $fExclA
"b" | Set-Content $fExclB
Remove-Item -Path (Join-Path $WorkDir "excl-*") -Exclude "*.txt"
if (-not (Test-Path $fExclA)) { _Pass "Exclude: non-excluded file deleted" }
else { _Fail "Exclude: non-excluded file still exists" }
if (Test-Path $fExclB) { _Pass "Exclude: excluded file kept" }
else { _Fail "Exclude: excluded file was deleted" }
Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fExclB -Force -ErrorAction SilentlyContinue

_Section "rm_wrapper: corrupted manifest.json — ReadManifest returns empty array"
$backupManifest = $null
if (Test-Path -LiteralPath $ManifestPath) {
    $backupManifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8
}
# Write invalid JSON
Set-Content -LiteralPath $ManifestPath -Value '{ this is not valid json !!!' -Encoding UTF8
$corruptResult = @(_AiTrash-ReadManifest)
if ($corruptResult.Count -eq 0) { _Pass "corrupt manifest: ReadManifest returns empty array" }
else { _Fail "corrupt manifest: ReadManifest returned $($corruptResult.Count) entries" }
# Restore manifest
if ($null -ne $backupManifest) { Set-Content -LiteralPath $ManifestPath -Value $backupManifest -Encoding UTF8 }
else { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $ManifestPath -Force -ErrorAction SilentlyContinue }

_Section "rm_wrapper: empty manifest.json — ReadManifest returns empty array"
if (Test-Path -LiteralPath $ManifestPath) {
    $backupManifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8
} else { $backupManifest = $null }
Set-Content -LiteralPath $ManifestPath -Value '' -Encoding UTF8
$emptyResult = @(_AiTrash-ReadManifest)
if ($emptyResult.Count -eq 0) { _Pass "empty manifest: ReadManifest returns empty array" }
else { _Fail "empty manifest: ReadManifest returned $($emptyResult.Count) entries" }
if ($null -ne $backupManifest) { Set-Content -LiteralPath $ManifestPath -Value $backupManifest -Encoding UTF8 }
else { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $ManifestPath -Force -ErrorAction SilentlyContinue }

_Section "rm_wrapper: manifest with null deleted-at — ReadManifest handles gracefully"
if (Test-Path -LiteralPath $ManifestPath) {
    $backupManifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8
} else { $backupManifest = $null }
Set-Content -LiteralPath $ManifestPath -Value '[{"original-path":"C:\\test.txt","deleted-at":null,"deleted-by":"user","deleted-by-process":"test","original-size":"0"}]' -Encoding UTF8
$nullFieldResult = @(_AiTrash-ReadManifest)
if ($nullFieldResult.Count -eq 1) { _Pass "null field: ReadManifest returns 1 entry" }
else { _Fail "null field: ReadManifest returned $($nullFieldResult.Count) entries (expected 1)" }
if ($null -ne $backupManifest) { Set-Content -LiteralPath $ManifestPath -Value $backupManifest -Encoding UTF8 }
else { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $ManifestPath -Force -ErrorAction SilentlyContinue }

_Section "rm_wrapper: manifest round-trip — WriteManifest then ReadManifest preserves data"
if (Test-Path -LiteralPath $ManifestPath) {
    $backupManifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8
} else { $backupManifest = $null }
$rtEntries = @(
    [ordered]@{ 'original-path' = 'C:\test\a.txt'; 'deleted-at' = '2025-01-15T10:30:00Z'; 'deleted-by' = 'user'; 'deleted-by-process' = 'claude'; 'original-size' = '1024' },
    [ordered]@{ 'original-path' = 'C:\test\b.txt'; 'deleted-at' = '2025-01-16T11:00:00Z'; 'deleted-by' = 'user'; 'deleted-by-process' = 'cursor'; 'original-size' = '2048' }
)
_AiTrash-WriteManifest -Entries $rtEntries
$rtRead = @(_AiTrash-ReadManifest)
if ($rtRead.Count -eq 2) { _Pass "round-trip: 2 entries preserved" }
else { _Fail "round-trip: expected 2 entries, got $($rtRead.Count)" }
if ($rtRead[0].'original-path' -eq 'C:\test\a.txt') { _Pass "round-trip: original-path preserved" }
else { _Fail "round-trip: original-path='$($rtRead[0].'original-path')'" }
if ($null -ne $backupManifest) { Set-Content -LiteralPath $ManifestPath -Value $backupManifest -Encoding UTF8 }
else { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $ManifestPath -Force -ErrorAction SilentlyContinue }

_Section "rm_wrapper: WriteManifest with empty array writes []"
if (Test-Path -LiteralPath $ManifestPath) {
    $backupManifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8
} else { $backupManifest = $null }
_AiTrash-WriteManifest -Entries @()
$emptyJson = (Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8).Trim()
if ($emptyJson -eq '[]') { _Pass "WriteManifest empty: writes []" }
else { _Fail "WriteManifest empty: wrote '$emptyJson' (expected '[]')" }
if ($null -ne $backupManifest) { Set-Content -LiteralPath $ManifestPath -Value $backupManifest -Encoding UTF8 }
else { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $ManifestPath -Force -ErrorAction SilentlyContinue }

_Section "rm_wrapper: USERPROFILE empty — falls through to real cmdlet"
# Temporarily unset USERPROFILE to test the guard
$savedProfile = $env:USERPROFILE
$env:USERPROFILE = ''
$fGuard = Join-Path $WorkDir "guard-test.txt"
"guard" | Set-Content -LiteralPath $fGuard
try {
    Remove-Item -LiteralPath $fGuard
    if (-not (Test-Path $fGuard)) { _Pass "USERPROFILE guard: file deleted via real cmdlet" }
    else { _Fail "USERPROFILE guard: file still exists" }
} catch {
    _Fail "USERPROFILE guard: threw: $_"
}
$env:USERPROFILE = $savedProfile

_Section "rm_wrapper: multiple files — first missing without -Force, second still processed"
$fExist = Join-Path $WorkDir "exists-file.txt"
"exists" | Set-Content $fExist
$absFExist = [System.IO.Path]::GetFullPath($fExist)
$fMissing = Join-Path $WorkDir "missing-file-12345.txt"
# Remove both — missing file should error, but existing file should still be processed
$errOut = $null
try {
    Remove-Item -LiteralPath $fMissing, $fExist -ErrorAction SilentlyContinue
} catch { $errOut = $_ }
if (-not (Test-Path $fExist)) { _Pass "cascade: existing file still processed after missing file" }
else { _Fail "cascade: existing file not processed" }
$cascadeEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absFExist }
if ($cascadeEntry) { _Pass "cascade: manifest entry created for existing file" }
else { _Fail "cascade: no manifest entry for existing file" }

_Section "rm_wrapper: -Recurse on directory with nested contents"
$dRecurse = Join-Path $WorkDir "recurse-dir"
New-Item -ItemType Directory (Join-Path $dRecurse "sub1\sub2") -Force | Out-Null
"a" | Set-Content (Join-Path $dRecurse "root.txt")
"b" | Set-Content (Join-Path $dRecurse "sub1\mid.txt")
"c" | Set-Content (Join-Path $dRecurse "sub1\sub2\deep.txt")
$absDRecurse = [System.IO.Path]::GetFullPath($dRecurse)
Remove-Item -LiteralPath $dRecurse -Recurse
if (-not (Test-Path $dRecurse)) { _Pass "Recurse: directory deleted" }
else { _Fail "Recurse: directory still exists" }
$recurseEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absDRecurse }
if ($recurseEntry) { _Pass "Recurse: manifest entry created" }
else { _Fail "Recurse: no manifest entry" }

_Section "rm_wrapper: file with unicode characters in name"
$fUnicode = Join-Path $WorkDir "café-résumé.txt"
$absUnicode = [System.IO.Path]::GetFullPath($fUnicode)
"unicode" | Set-Content -LiteralPath $fUnicode
Remove-Item -LiteralPath $fUnicode
if (-not (Test-Path -LiteralPath $fUnicode)) { _Pass "unicode: file deleted" }
else { _Fail "unicode: file still exists" }
$unicodeEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absUnicode }
if ($unicodeEntry) { _Pass "unicode: manifest entry created" }
else { _Fail "unicode: no manifest entry" }

_Section "rm_wrapper: hidden file can be recovered after an AI delete"
$fHidden = Join-Path $WorkDir ".hidden-config"
$absHidden = [System.IO.Path]::GetFullPath($fHidden)
'hidden contents' | Set-Content -LiteralPath $fHidden -NoNewline
(Get-Item -LiteralPath $fHidden -Force).Attributes = 'Hidden'
$visibleWithoutForce = $null -ne (Get-Item -LiteralPath $fHidden -ErrorAction SilentlyContinue)
$savedHiddenTermProgram = $env:TERM_PROGRAM
try {
    $env:TERM_PROGRAM = 'cursor'
    _SetMode 'selective'
    $hiddenOutput = Remove-Item -LiteralPath $fHidden -Force -ErrorAction Continue 2>&1 3>&1
} finally {
    $env:TERM_PROGRAM = $savedHiddenTermProgram
    _SetMode 'always'
}
$hiddenEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absHidden }
$hiddenBinItem = _FindInBin -OriginalPath $absHidden
if (-not [IO.File]::Exists($fHidden) -and $hiddenEntry -and $hiddenBinItem) {
    $hiddenRestoreOutput = (_AiTrash @('restore', '.hidden-config')) -join "`n"
    if ($LASTEXITCODE -eq 0 -and [IO.File]::Exists($fHidden) -and [IO.File]::ReadAllText($fHidden) -eq 'hidden contents') {
        _Pass 'hidden: restored original contents from the Recycle Bin'
    } else { _Fail "hidden: restore failed. Output: $hiddenRestoreOutput" }
} else {
    _Fail "hidden: expected a recoverable deletion. Get-Item without Force found it: $visibleWithoutForce. Manifest: $([bool]$hiddenEntry). Bin: $([bool]$hiddenBinItem). Output: $hiddenOutput"
}

_Section 'rm_wrapper: a volume without a Recycle Bin'
# A substituted drive can delete files but cannot recycle them. It needs no
# registry changes or elevated privileges and points only into the test folder.
$usedDriveNames = (Get-PSDrive -PSProvider FileSystem).Name
$driveLetter = 90..68 | ForEach-Object { [string][char]$_ } |
    Where-Object { $_ -notin $usedDriveNames } | Select-Object -First 1
if (-not $driveLetter) { throw 'No free drive letter for the Recycle Bin test' }
$substDrive = "${driveLetter}:"
subst.exe $substDrive $WorkDir
if ($LASTEXITCODE -ne 0) { throw "Could not create disposable drive $substDrive" }

$savedNoBinTermProgram = $env:TERM_PROGRAM
$manifestBeforeNoBin = @(_ReadTestManifest)
try {
    $env:TERM_PROGRAM = 'cursor'
    foreach ($mode in @('selective', 'safe', 'always')) {
        _SetMode $mode
        $blockedSource = Join-Path $WorkDir "keep-no-bin-$mode.txt"
        $blockedPath = "$substDrive\keep-no-bin-$mode.txt"
        'keep these contents' | Set-Content -LiteralPath $blockedSource -NoNewline
        if (-not (Test-Path -LiteralPath $blockedPath)) { throw "Could not reach test fixture at '$blockedPath'" }

        $blockedOutput = Remove-Item -LiteralPath $blockedPath -ErrorAction Continue 2>&1 3>&1
        $blockedSucceeded = $?
        $blockedError = $blockedOutput | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }
        $blockedEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -in ($blockedPath, $blockedSource) }
        $contentsKept = [IO.File]::Exists($blockedSource) -and [IO.File]::ReadAllText($blockedSource) -eq 'keep these contents'
        if (-not $blockedSucceeded -and "$blockedError" -match 'cannot be sent to the Recycle Bin' -and $contentsKept -and -not $blockedEntry) {
            _Pass "no bin ($mode AI): refused with an error and kept original contents"
        } else {
            _Fail "no bin ($mode AI): expected refusal. Success: $blockedSucceeded. Contents kept: $contentsKept. Manifest: $([bool]$blockedEntry). Output: $blockedOutput"
        }
    }

    _SetMode 'selective'
    $bypassSource = Join-Path $WorkDir 'bypass-no-bin.txt'
    $bypassPath = "$substDrive\bypass-no-bin.txt"
    Set-Content -LiteralPath $bypassSource -Value 'explicit bypass'
    $bypassOutput = Remove-Item -LiteralPath $bypassPath -ErrorAction Continue 2>&1 3>&1
    $bypassSucceeded = $?
    $bypassEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -in ($bypassPath, $bypassSource) }
    if ($bypassSucceeded -and -not [IO.File]::Exists($bypassSource) -and -not $bypassEntry -and -not $bypassOutput) {
        _Pass 'no bin (AI bypass): matching file permanently deleted'
    } else { _Fail "no bin (AI bypass): expected a direct delete. Success: $bypassSucceeded. Manifest: $([bool]$bypassEntry). Output: $bypassOutput" }

    _SetMode 'always'
    $env:TERM_PROGRAM = $null
    $humanSource = Join-Path $WorkDir 'human-no-bin.txt'
    $humanPath = "$substDrive\human-no-bin.txt"
    Set-Content -LiteralPath $humanSource -Value 'human delete'
    $humanOutput = Remove-Item -LiteralPath $humanPath -ErrorAction Continue 2>&1 3>&1
    $humanSucceeded = $?
    $humanWarning = $humanOutput | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }
    $humanEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -in ($humanPath, $humanSource) }
    if ($humanSucceeded -and -not [IO.File]::Exists($humanSource) -and -not $humanEntry -and "$humanWarning" -match 'cannot be sent to the Recycle Bin\. Deleting permanently\.') {
        _Pass 'no bin (human): warned and permanently deleted the file'
    } else { _Fail "no bin (human): expected a warning and deletion. Success: $humanSucceeded. Manifest: $([bool]$humanEntry). Output: $humanOutput" }
} finally {
    $env:TERM_PROGRAM = $savedNoBinTermProgram
    _SetMode 'always'
    # Keep any stale entries from a failed assertion out of subsequent CLI tests.
    _AiTrash-WriteManifest -Entries $manifestBeforeNoBin
    subst.exe $substDrive /d
    if ($LASTEXITCODE -ne 0) { _Fail "could not remove disposable drive $substDrive" }
}

_Section 'rm_wrapper: an AI delete exceeds the Recycle Bin size limit'
$oversizedPath = Join-Path $WorkDir 'oversized-sparse.txt'
Set-Content -LiteralPath $oversizedPath -Value 'oversized fixture' -NoNewline
$savedOversizedTermProgram = $env:TERM_PROGRAM
try {
    $sparseSetup = fsutil.exe sparse setflag $oversizedPath 2>&1
    if ($LASTEXITCODE -eq 0 -and ([IO.File]::GetAttributes($oversizedPath) -band [IO.FileAttributes]::SparseFile)) {
        # Stretch a sparse file past the size of the whole volume without allocating that space.
        $volume = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($oversizedPath))
        $oversizedLength = $volume.TotalSize + 1MB
        $file = [IO.File]::OpenWrite($oversizedPath)
        try { $file.SetLength($oversizedLength) } finally { $file.Dispose() }

        $env:TERM_PROGRAM = 'cursor'
        $oversizedOutput = Remove-Item -LiteralPath $oversizedPath -ErrorAction Continue 2>&1 3>&1
        $oversizedSucceeded = $?
        $oversizedError = $oversizedOutput | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }
        $oversizedEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $oversizedPath }
        $oversizedKept = [IO.File]::Exists($oversizedPath) -and (Get-Item -LiteralPath $oversizedPath).Length -eq $oversizedLength
        if (-not $oversizedSucceeded -and "$oversizedError" -match 'cannot be sent to the Recycle Bin' -and $oversizedKept -and -not $oversizedEntry) {
            _Pass 'oversized: refused with an error and kept the sparse file'
        } else {
            _Fail "oversized: expected refusal. Success: $oversizedSucceeded. File kept: $oversizedKept. Output: $oversizedOutput"
        }
    } elseif ($env:GITHUB_ACTIONS -eq 'true') {
        _Fail "oversized: could not initialize sparse test file: $sparseSetup"
    } else {
        _Skip "oversized: sparse test file unavailable: $sparseSetup"
    }
} finally {
    $env:TERM_PROGRAM = $savedOversizedTermProgram
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $oversizedPath -Force -ErrorAction SilentlyContinue
}

_Section "rm_wrapper: read-only file with -Force"
$fReadOnly = Join-Path $WorkDir "readonly-test.txt"
$absReadOnly = [System.IO.Path]::GetFullPath($fReadOnly)
"readonly" | Set-Content -LiteralPath $fReadOnly
(Get-Item -LiteralPath $fReadOnly).IsReadOnly = $true
Remove-Item -LiteralPath $fReadOnly -Force
if (-not (Test-Path -LiteralPath $fReadOnly)) { _Pass "readonly: file deleted with -Force" }
else { _Fail "readonly: file still exists" }
$roEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absReadOnly }
if ($roEntry) { _Pass "readonly: manifest entry created" }
else { _Fail "readonly: no manifest entry" }

_Section "ai-trash CLI: status with entry missing original-size"
$statusBase2 = @(_ReadTestManifest)
_AiTrash-WriteManifest -Entries @([ordered]@{
    'original-path'      = (Join-Path $WorkDir 'no-size.txt')
    'deleted-at'         = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    'deleted-by'         = $env:USERNAME
    'deleted-by-process' = 'test'
    'original-size'      = ''
})
$out = (_AiTrash @('status')) -join "`n"
_AiTrash-WriteManifest -Entries $statusBase2
if ($out -match 'Items:\s*1') { _Pass "status no-size: item counted" }
else { _Fail "status no-size: unexpected output: $out" }
# Size line should be absent when all sizes are empty
if ($out -notmatch 'Size:') { _Pass "status no-size: Size line omitted" }
else { _Fail "status no-size: Size line unexpectedly shown: $out" }

_Section "ai-trash CLI: status with entry having unparseable deleted-at"
$statusBase3 = @(_ReadTestManifest)
_AiTrash-WriteManifest -Entries @([ordered]@{
    'original-path'      = (Join-Path $WorkDir 'bad-date-status.txt')
    'deleted-at'         = 'not-a-date'
    'deleted-by'         = $env:USERNAME
    'deleted-by-process' = 'test'
    'original-size'      = '100'
})
$out = (_AiTrash @('status')) -join "`n"
_AiTrash-WriteManifest -Entries $statusBase3
if ($out -match 'Items:\s*1') { _Pass "status bad-date: item counted" }
else { _Fail "status bad-date: unexpected output: $out" }
# Oldest/Newest should be absent when date is unparseable
if ($out -notmatch 'Oldest:') { _Pass "status bad-date: Oldest line omitted" }
else { _Fail "status bad-date: Oldest line unexpectedly shown" }

_Section "ai-trash CLI: list output format — header present"
# Put a real file in trash so list has something to show
$fListFmt = Join-Path $WorkDir "list-fmt.txt"
"fmt" | Set-Content $fListFmt
Remove-Item -LiteralPath $fListFmt
$out = (_AiTrash @('list')) -join "`n"
if ($out -match 'NAME') { _Pass "list format: header NAME present" }
else { _Fail "list format: header NAME missing" }
if ($out -match 'DELETED \(UTC\)') { _Pass "list format: header DELETED (UTC) present" }
else { _Fail "list format: header DELETED (UTC) missing" }
if ($out -match 'ORIGINAL PATH') { _Pass "list format: header ORIGINAL PATH present" }
else { _Fail "list format: header ORIGINAL PATH missing" }
if ($out -match 'item\(s\) in AI trash') { _Pass "list format: footer with item count" }
else { _Fail "list format: footer missing. Output: $out" }

_Section "ai-trash CLI: help command shows usage"
$out = (_AiTrash @('help')) -join "`n"
if ($out -match 'Usage:') { _Pass "help: shows usage" }
else { _Fail "help: unexpected output: $out" }
if ($out -match 'Commands:') { _Pass "help: shows commands" }
else { _Fail "help: Commands section missing" }

_Section "ai-trash CLI: empty with no items shows message"
# First clear everything
_AiTrash @('empty', '--force') | Out-Null
$out = (_AiTrash @('empty', '--force')) -join "`n"
if ($out -match 'No items to delete') { _Pass "empty no-items: correct message" }
else { _Fail "empty no-items: unexpected output: $out" }

_Section "ai-trash CLI: empty --older-than with value — old items deleted, recent kept"
# Create real files and delete them so they're in the bin
$fOlderDel = Join-Path $WorkDir "older-del.txt"
$fRecentKeep = Join-Path $WorkDir "recent-keep.txt"
"old" | Set-Content $fOlderDel
"new" | Set-Content $fRecentKeep
Remove-Item -LiteralPath $fOlderDel
Remove-Item -LiteralPath $fRecentKeep
# Keep the actual Recycle Bin and manifest deletion times in sync.
$olderBin = _FindInBin -OriginalPath $fOlderDel
$recentBin = _FindInBin -OriginalPath $fRecentKeep
if (-not $olderBin -or -not $recentBin) { throw 'empty --older-than 5: expected old and recent Recycle Bin pairs' }
$old10 = [DateTime]::UtcNow.AddDays(-10)
_SetBinDeletionTime -RecordPath $olderBin.RecordPath -DeletedAt $old10
$olderEntries = @(_ReadTestManifest)
foreach ($e in $olderEntries) {
    if ((Split-Path $e.'original-path' -Leaf) -eq 'older-del.txt') {
        $e.'deleted-at' = $old10.ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
}
_AiTrash-WriteManifest -Entries $olderEntries
# Empty items older than 5 days
_AiTrash @('empty', '--force', '--older-than', '5') | Out-Null
$afterOlder = @(_ReadTestManifest)
$oldGone = -not ($afterOlder | Where-Object { (Split-Path $_.'original-path' -Leaf) -eq 'older-del.txt' })
$newKept = $afterOlder | Where-Object { (Split-Path $_.'original-path' -Leaf) -eq 'recent-keep.txt' }
if ($oldGone) { _Pass "empty --older-than 5: old entry removed" }
else { _Fail "empty --older-than 5: old entry still present" }
if ($newKept) { _Pass "empty --older-than 5: recent entry kept" }
else { _Fail "empty --older-than 5: recent entry was removed" }
if ((Test-Path -LiteralPath $olderBin.Path) -or (Test-Path -LiteralPath $olderBin.RecordPath)) {
    _Fail 'empty --older-than 5: old Recycle Bin payload or record remains'
} else { _Pass 'empty --older-than 5: old Recycle Bin payload and record deleted' }
if ((Test-Path -LiteralPath $recentBin.Path) -and (Test-Path -LiteralPath $recentBin.RecordPath)) {
    _Pass 'empty --older-than 5: recent Recycle Bin payload and record kept'
} else { _Fail 'empty --older-than 5: recent Recycle Bin payload or record is missing' }

_Section "ai-trash-cleanup.ps1: recent entry preserved (not purged)"
$fCleanupNew = Join-Path $WorkDir "cleanup-recent.txt"
"recent" | Set-Content $fCleanupNew
$absCleanupNew = [System.IO.Path]::GetFullPath($fCleanupNew)
Remove-Item -LiteralPath $fCleanupNew
$preNewEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absCleanupNew }
if ($preNewEntry) { _Pass "cleanup recent: entry present before cleanup" }
else { _Fail "cleanup recent: entry not found before cleanup" }
& pwsh -NoProfile -NonInteractive -File "$RepoDir\windows\ai-trash-cleanup.ps1" -DaysOld 30 2>&1 | Out-Null
$postNewEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absCleanupNew }
if ($postNewEntry) { _Pass "cleanup recent: recent entry preserved after cleanup" }
else { _Fail "cleanup recent: recent entry was incorrectly purged" }

foreach ($purge in @('cleanup', 'legacy cleanup', 'empty --older-than')) {
    _Section "${purge}: preserves a newer deletion after the old copy is gone"
    $replacementPath = Join-Path $WorkDir "$($purge.Split(' ')[0])-replacement.txt"
    'old contents' | Set-Content -LiteralPath $replacementPath -NoNewline
    Remove-Item -LiteralPath $replacementPath
    $oldBin = _FindInBin -OriginalPath $replacementPath
    $entries = @(_ReadTestManifest)
    $oldEntry = $entries | Where-Object { $_.'original-path' -ieq $replacementPath }
    if (-not $oldBin -or -not $oldEntry) { throw "${purge}: could not recycle the old fixture at '$replacementPath'" }
    $expiredAt = [DateTime]::UtcNow.AddDays(-31)
    $expiredText = $expiredAt.ToString('yyyy-MM-ddTHH:mm:ssZ')
    _SetBinDeletionTime -RecordPath $oldBin.RecordPath -DeletedAt $expiredAt
    $oldEntry.'deleted-at' = $expiredText
    if ($purge -eq 'legacy cleanup') { $oldEntry.PSObject.Properties.Remove('recycle-name') }
    _AiTrash-WriteManifest -Entries $entries

    # Simulate the old item being removed outside ai-trash, leaving its manifest entry.
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath @($oldBin.Path, $oldBin.RecordPath) -Force
    'replacement contents' | Set-Content -LiteralPath $replacementPath -NoNewline
    Remove-Item -LiteralPath $replacementPath
    $replacementBin = _FindInBin -OriginalPath $replacementPath
    $entries = @(_ReadTestManifest)
    $replacementEntry = $entries | Where-Object {
        $_.'original-path' -ieq $replacementPath -and $_.'deleted-at' -ne $expiredText
    }
    if (-not $replacementBin -or -not $replacementEntry) { throw "${purge}: could not recycle the replacement at '$replacementPath'" }
    $replacementAt = [DateTime]::UtcNow.AddDays(-1)
    $replacementText = $replacementAt.ToString('yyyy-MM-ddTHH:mm:ssZ')
    _SetBinDeletionTime -RecordPath $replacementBin.RecordPath -DeletedAt $replacementAt
    $replacementEntry.'deleted-at' = $replacementText
    if ($purge -eq 'legacy cleanup') { $replacementEntry.PSObject.Properties.Remove('recycle-name') }
    _AiTrash-WriteManifest -Entries $entries

    $purgeOutput = if ($purge -like '*cleanup') {
        & pwsh -NoProfile -NonInteractive -File "$RepoDir\windows\ai-trash-cleanup.ps1" -DaysOld 30 2>&1
    } else {
        _AiTrash @('empty', '--force', '--older-than', '30')
    }
    $remaining = @(_ReadTestManifest | Where-Object { $_.'original-path' -ieq $replacementPath })
    $payloadKept = [IO.File]::Exists($replacementBin.Path) -and
        [IO.File]::ReadAllText($replacementBin.Path) -ceq 'replacement contents'
    $recordKept = [IO.File]::Exists($replacementBin.RecordPath)
    if ($LASTEXITCODE -eq 0 -and $payloadKept -and $recordKept -and
        $remaining.Count -eq 1 -and $remaining[0].'deleted-at' -eq $replacementText) {
        _Pass "${purge}: removed only the stale entry and kept the replacement contents and record"
    } else {
        $remainingDates = ($remaining | ForEach-Object { $_.'deleted-at' }) -join ', '
        _Fail "${purge}: expected only the replacement to remain. Contents kept: $payloadKept. Record kept: $recordKept. Manifest dates: $remainingDates. Output: $purgeOutput"
    }
}

_Section 'ai-trash CLI: list drops competing same-second entries and restore keeps the right copy'
$sameSecondPath = Join-Path $WorkDir 'same-second.txt'
'same-second contents' | Set-Content -LiteralPath $sameSecondPath -NoNewline
Remove-Item -LiteralPath $sameSecondPath
$sameSecondBin = _FindInBin -OriginalPath $sameSecondPath
$entries = @(_ReadTestManifest)
$sameSecondEntry = $entries | Where-Object { $_.'original-path' -ieq $sameSecondPath }
if (-not $sameSecondBin -or -not $sameSecondEntry) { throw "list: could not recycle the fixture at '$sameSecondPath'" }
$recordBytes = [IO.File]::ReadAllBytes($sameSecondBin.RecordPath)
$sameSecondAt = [DateTime]::FromFileTimeUtc([BitConverter]::ToInt64($recordBytes, 16))
$sameSecondEntry.'deleted-at' = $sameSecondAt.ToString('yyyy-MM-ddTHH:mm:ssZ')
$staleLegacy = $sameSecondEntry | Select-Object *
$staleLegacy.PSObject.Properties.Remove('recycle-name')
$staleNamed = $sameSecondEntry | Select-Object *
$otherName = [IO.Path]::GetFileName($recentBin.Path)
$staleNamed | Add-Member -NotePropertyName 'recycle-name' -NotePropertyValue $otherName -Force
_AiTrash-WriteManifest -Entries ($entries + @($staleLegacy, $staleNamed))

$listOutput = (_AiTrash @('list')) -join "`n"
$sameSecondRemaining = @(_ReadTestManifest | Where-Object { $_.'original-path' -ieq $sameSecondPath })
$remainingName = if ($sameSecondRemaining.Count -eq 1) { $sameSecondRemaining[0].PSObject.Properties['recycle-name'] }
if ($LASTEXITCODE -eq 0 -and $remainingName -and $remainingName.Value -ceq [IO.Path]::GetFileName($sameSecondBin.Path)) {
    _Pass 'list: kept the named same-second item and dropped both stale entries'
} else {
    _Fail "list: expected one matching same-second entry, found $($sameSecondRemaining.Count). Output: $listOutput"
}

$restoreOutput = (_AiTrash @('restore', 'same-second.txt')) -join "`n"
if ($LASTEXITCODE -eq 0 -and [IO.File]::Exists($sameSecondPath) -and
    [IO.File]::ReadAllText($sameSecondPath) -ceq 'same-second contents') {
    _Pass 'restore: restored the contents of the tracked same-second item'
} else { _Fail "restore: could not recover the tracked same-second contents. Output: $restoreOutput" }

_Section 'ai-trash CLI: list and restore a legacy item recycled three seconds after its manifest time'
$legacyDelayedPath = Join-Path $WorkDir 'legacy-delayed.txt'
$legacyContents = 'legacy contents'
$legacyContents | Set-Content -LiteralPath $legacyDelayedPath -NoNewline
Remove-Item -LiteralPath $legacyDelayedPath
$legacyDelayedBin = _FindInBin -OriginalPath $legacyDelayedPath
$entries = @(_ReadTestManifest)
$legacyDelayedEntry = $entries | Where-Object { $_.'original-path' -ieq $legacyDelayedPath }
if (-not $legacyDelayedBin -or -not $legacyDelayedEntry) { throw "Could not recycle '$legacyDelayedPath'" }
$recordBytes = [IO.File]::ReadAllBytes($legacyDelayedBin.RecordPath)
$legacyRecycleAt = [DateTime]::FromFileTimeUtc([BitConverter]::ToInt64($recordBytes, 16))
$legacyDelayedEntry.'deleted-at' = $legacyRecycleAt.AddSeconds(-3).ToString('yyyy-MM-ddTHH:mm:ssZ')
$legacyDelayedEntry.PSObject.Properties.Remove('recycle-name')
_AiTrash-WriteManifest -Entries $entries

$listOutput = (_AiTrash @('list')) -join "`n"
$legacyListLine = $listOutput -split "`n" | Where-Object { $_ -match '^legacy-delayed\.txt\s' }
if ($LASTEXITCODE -eq 0 -and $legacyListLine -and $legacyListLine -notmatch '\b(GONE|CHECK)\b') {
    _Pass 'list: showed the delayed legacy item as available'
} else { _Fail "list: expected the delayed legacy item to be available. Output: $listOutput" }

$restoreOutput = (_AiTrash @('restore', 'legacy-delayed.txt')) -join "`n"
if ($LASTEXITCODE -eq 0 -and [IO.File]::Exists($legacyDelayedPath) -and
    [IO.File]::ReadAllText($legacyDelayedPath) -ceq $legacyContents) {
    _Pass 'restore: recovered the delayed legacy item contents'
} else { _Fail "restore: expected '$legacyContents' at '$legacyDelayedPath'. Output: $restoreOutput" }
foreach ($file in @($legacyDelayedBin.Path, $legacyDelayedBin.RecordPath)) {
    if ([IO.File]::Exists($file)) { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $file -Force }
}

_Section 'Windows commands keep unresolved legacy rows and respect the actual recycle time'
$daySeconds = 86400
$legacyCases = @(
    @{ Name = 'old-row-cleanup'; Command = 'cleanup'; RowSeconds = -$daySeconds; BinSeconds = (29 * $daySeconds) }
    @{ Name = 'old-row-empty'; Command = 'empty'; RowSeconds = -$daySeconds; BinSeconds = (29 * $daySeconds) }
    @{ Name = 'old-row-list'; Command = 'list'; RowSeconds = -$daySeconds; BinSeconds = (29 * $daySeconds) }
    @{ Name = 'old-row-restore'; Command = 'restore'; RowSeconds = -$daySeconds; BinSeconds = (29 * $daySeconds) }
    @{ Name = 'cutoff-cleanup'; Command = 'cleanup'; RowSeconds = -25; BinSeconds = 30 }
    @{ Name = 'cutoff-empty'; Command = 'empty'; RowSeconds = -25; BinSeconds = 30 }
    @{ Name = 'conflicting-claims'; Command = 'restore'; RowSeconds = -4; BinSeconds = 0 }
    @{ Name = 'size-mismatch'; Command = 'restore'; RowSeconds = -3; BinSeconds = 0 }
)
foreach ($case in $legacyCases) {
    $leaf = "legacy-$($case.Name).txt"
    $fixturePath = Join-Path $WorkDir $leaf
    $legacyContents | Set-Content -LiteralPath $fixturePath -NoNewline
    Remove-Item -LiteralPath $fixturePath
    $fixtureBin = _FindInBin -OriginalPath $fixturePath
    $entries = @(_ReadTestManifest)
    $entry = $entries | Where-Object { $_.'original-path' -ieq $fixturePath }
    if (-not $fixtureBin -or -not $entry) { throw "Could not recycle '$fixturePath'" }
    $entry.PSObject.Properties.Remove('recycle-name')

    # Set both timestamps immediately before invoking the command. The cutoff
    # cases put the row just outside 30 days and the actual recycle time inside.
    $cutoff = (Get-Date).AddDays(-30).ToUniversalTime()
    _SetBinDeletionTime -RecordPath $fixtureBin.RecordPath -DeletedAt ($cutoff.AddSeconds($case.BinSeconds))
    $entry.'deleted-at' = $cutoff.AddSeconds($case.RowSeconds).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $expectedDates = @($entry.'deleted-at')
    if ($case.Name -eq 'conflicting-claims') {
        $otherClaim = $entry | Select-Object *
        $otherClaim.'deleted-at' = $cutoff.AddSeconds(-3).ToString('yyyy-MM-ddTHH:mm:ssZ')
        $entries += $otherClaim
        $expectedDates += $otherClaim.'deleted-at'
    }
    if ($case.Name -eq 'size-mismatch') { $entry.'original-size' = '1' }
    _AiTrash-WriteManifest -Entries $entries

    $commandOutput = switch ($case.Command) {
        'cleanup' { & pwsh -NoProfile -NonInteractive -File "$RepoDir\windows\ai-trash-cleanup.ps1" -DaysOld 30 2>&1 }
        'empty'   { _AiTrash @('empty', '--force', '--older-than', '30') }
        'list'    { _AiTrash @('list') }
        'restore' { _AiTrash @('restore', $leaf) }
    }
    $exitCode = $LASTEXITCODE
    $expectedExit = if ($case.Command -eq 'restore') { 1 } else { 0 }
    $remaining = @(_ReadTestManifest | Where-Object { $_.'original-path' -ieq $fixturePath } | ForEach-Object { $_.'deleted-at' } | Sort-Object)
    $datesKept = ($remaining -join ', ') -ceq ($expectedDates -join ', ')
    $contentsKept = [IO.File]::Exists($fixtureBin.Path) -and [IO.File]::ReadAllText($fixtureBin.Path) -ceq $legacyContents
    $recordKept = [IO.File]::Exists($fixtureBin.RecordPath)
    $wasRestored = [IO.File]::Exists($fixturePath)
    if ($exitCode -eq $expectedExit -and $datesKept -and $contentsKept -and $recordKept -and -not $wasRestored) {
        _Pass "$($case.Name): kept the legacy manifest and Recycle Bin files"
    } else {
        _Fail "$($case.Name): expected manifest dates $($expectedDates -join ', '), found $($remaining -join ', '). Contents kept: $contentsKept. Record kept: $recordKept. Restored: $wasRestored. Exit: $exitCode (expected $expectedExit). Output: $commandOutput"
    }
    foreach ($file in @($fixtureBin.Path, $fixtureBin.RecordPath)) {
        if ([IO.File]::Exists($file)) { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $file -Force }
    }
    _AiTrash-WriteManifest -Entries @(_ReadTestManifest | Where-Object { $_.'original-path' -ine $fixturePath })
}

_Section "rm_wrapper: _AiTrash-IsAiProcess — detects TERM_PROGRAM=cursor"
$savedTP = $env:TERM_PROGRAM
$env:TERM_PROGRAM = 'cursor'
$isAiCursor = _AiTrash-IsAiProcess
$env:TERM_PROGRAM = $savedTP
if ($isAiCursor -eq $true) { _Pass "IsAiProcess: detects TERM_PROGRAM=cursor" }
else { _Fail "IsAiProcess: did not detect cursor" }

_Section "rm_wrapper: _AiTrash-IsAiProcess — detects TERM_PROGRAM=vscode"
$savedTP2 = $env:TERM_PROGRAM
$env:TERM_PROGRAM = 'vscode'
$isAiVscode = _AiTrash-IsAiProcess
$env:TERM_PROGRAM = $savedTP2
if ($isAiVscode -eq $true) { _Pass "IsAiProcess: detects TERM_PROGRAM=vscode" }
else { _Fail "IsAiProcess: did not detect vscode" }

_Section "rm_wrapper: _AiTrash-IsAiProcess — detects TERM_PROGRAM=windsurf"
$savedTP3 = $env:TERM_PROGRAM
$env:TERM_PROGRAM = 'windsurf'
$isAiWindsurf = _AiTrash-IsAiProcess
$env:TERM_PROGRAM = $savedTP3
if ($isAiWindsurf -eq $true) { _Pass "IsAiProcess: detects TERM_PROGRAM=windsurf" }
else { _Fail "IsAiProcess: did not detect windsurf" }

_Section "rm_wrapper: _AiTrash-IsAiProcess — no AI env var, checks process tree"
# With no AI env vars set, it should still work (may or may not detect AI depending on parent)
$savedTP4 = $env:TERM_PROGRAM
$env:TERM_PROGRAM = $null
$isAiNoEnv = _AiTrash-IsAiProcess
$env:TERM_PROGRAM = $savedTP4
# This test just verifies it doesn't throw — result depends on actual process tree
if ($null -ne $isAiNoEnv) { _Pass "IsAiProcess no-env: returned $isAiNoEnv without error" }
else { _Fail "IsAiProcess no-env: returned null" }

_Section "rm_wrapper: selective mode with AI env var — routes to ai-trash"
$savedTP5 = $env:TERM_PROGRAM
$env:TERM_PROGRAM = 'cursor'
_SetMode 'selective'
$fSelAi = Join-Path $WorkDir "selective-ai.txt"
$absSelAi = [System.IO.Path]::GetFullPath($fSelAi)
"selective-ai" | Set-Content $fSelAi
Remove-Item -LiteralPath $fSelAi
$env:TERM_PROGRAM = $savedTP5
_SetMode 'always'
$selAiEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absSelAi }
if ($selAiEntry) { _Pass "selective AI: manifest entry created" }
else { _Fail "selective AI: no manifest entry" }
$selAiBin = _FindInBin -OriginalPath $absSelAi
if ($selAiBin) { _Pass "selective AI: file in Recycle Bin" }
else { _Fail "selective AI: file not in Recycle Bin" }

_Section "rm_wrapper: original-size captured for file"
$fSize = Join-Path $WorkDir "size-test.txt"
$absSize = [System.IO.Path]::GetFullPath($fSize)
"exactly twenty chars" | Set-Content -LiteralPath $fSize -NoNewline
$expectedSize = (Get-Item -LiteralPath $fSize).Length.ToString()
Remove-Item -LiteralPath $fSize
$sizeEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absSize }
if ($sizeEntry -and $sizeEntry.'original-size' -eq $expectedSize) {
    _Pass "original-size: captured correctly ($expectedSize)"
} else {
    _Fail "original-size: expected '$expectedSize', got '$($sizeEntry.'original-size')'"
}

_Section "rm_wrapper: original-size empty for directory"
$dSize = Join-Path $WorkDir "sizedir"
New-Item -ItemType Directory $dSize -Force | Out-Null
"x" | Set-Content "$dSize\file.txt"
$absDSize = [System.IO.Path]::GetFullPath($dSize)
Remove-Item -LiteralPath $dSize -Recurse
$dirSizeEntry = @(_ReadTestManifest) | Where-Object { $_.'original-path' -ieq $absDSize }
if ($dirSizeEntry -and [string]::IsNullOrEmpty($dirSizeEntry.'original-size')) {
    _Pass "dir size: original-size empty for directory"
} else {
    _Fail "dir size: original-size='$($dirSizeEntry.'original-size')' (expected empty)"
}

_Section "ai-trash CLI: restore — item not found prints error"
$out = (_AiTrash @('restore', 'absolutely-nonexistent-xyzzy-999.txt')) -join "`n"
if ($LASTEXITCODE -ne 0) { _Pass "restore not-found: exits non-zero" }
else { _Fail "restore not-found: unexpectedly exited 0" }
if ($out -match 'not found') { _Pass "restore not-found: error message present" }
else { _Fail "restore not-found: no error message. Output: $out" }

_Section "ai-trash CLI: version format"
$out = (_AiTrash @('version')) -join "`n"
if ($out -match '^ai-trash \d+\.\d+\.\d+') { _Pass "version format: 'ai-trash X.Y.Z'" }
else { _Fail "version format: unexpected: $out" }

_Section "ai-trash CLI: empty --older-than without value shows error"
$out = (_AiTrash @('empty', '--older-than')) -join "`n"
if ($LASTEXITCODE -ne 0) { _Pass "empty --older-than no-value: exits non-zero" }
else { _Fail "empty --older-than no-value: unexpectedly exited 0" }

_Section "ai-trash CLI: empty --unknown-flag shows error"
$out = (_AiTrash @('empty', '--bogus')) -join "`n"
if ($LASTEXITCODE -ne 0) { _Pass "empty --bogus: exits non-zero" }
else { _Fail "empty --bogus: unexpectedly exited 0" }

# ─── Cleanup ──────────────────────────────────────────────────────────────────
# Empty any remaining Recycle Bin entries from our tests before removing WorkDir.
_AiTrash @('empty', '--force') | Out-Null

if (Test-Path $WorkDir) {
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $WorkDir -Recurse -Force -EA SilentlyContinue
}

# ─── Summary ──────────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "──────────────────────────────────────"
if ($script:FAILURES -eq 0) {
    Write-Host "All tests passed." -ForegroundColor Green
    exit 0
} else {
    Write-Host "$($script:FAILURES) test(s) failed." -ForegroundColor Red
    exit 1
}
