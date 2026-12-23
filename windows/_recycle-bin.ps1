# _recycle-bin.ps1 — shared Recycle Bin helpers
#
# Dot-sourced by ai-trash.ps1 and ai-trash-cleanup.ps1.
# DO NOT dot-source from a PowerShell profile — use rm_wrapper.ps1 for that.

# Finds the Recycle Bin item whose stored original path matches OriginalPath.
# When DeletedAt is provided and the same path was deleted more than once, returns
# the copy whose deletion time is closest to it.
# Returns [PSCustomObject]@{ Path = <$R file> }, or $null if not found.
function _FindInRecycleBin {
    param([string]$OriginalPath, [string]$DeletedAt = '')
    $paths = @(_RecycleBinPaths -OriginalPath $OriginalPath)
    if ($paths.Count -eq 0) { return $null }

    $wanted = [DateTimeOffset]::MinValue
    $dated  = [DateTimeOffset]::TryParse($DeletedAt, [Globalization.CultureInfo]::InvariantCulture,
                                         [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$wanted)
    if ($paths.Count -eq 1 -or -not $dated) { return [PSCustomObject]@{ Path = $paths[0] } }

    $best      = $paths[0]
    $bestDelta = [double]::MaxValue
    foreach ($path in $paths) {
        try {
            $delta = [Math]::Abs(((_DeletedAtUtc -RFilePath $path) - $wanted.UtcDateTime).TotalSeconds)
            if ($delta -lt $bestDelta) { $best = $path; $bestDelta = $delta }
        } catch { Write-Warning "ai-trash: could not read when '$path' was deleted: $_" }
    }
    return [PSCustomObject]@{ Path = $best }
}

# Lists the $R file of every Recycle Bin item that was deleted from OriginalPath.
function _RecycleBinPaths {
    param([string]$OriginalPath)
    # COM Shell.Application works in interactive sessions.
    try {
        $found = @(foreach ($item in (New-Object -ComObject Shell.Application).Namespace(10).Items()) {
            $from = $item.ExtendedProperty('System.Recycle.DeletedFrom')
            if (-not [string]::IsNullOrEmpty($from) -and (Join-Path $from $item.Name) -ieq $OriginalPath) { $item.Path }
        })
        if ($found.Count -gt 0) { return $found }
    } catch { Write-Verbose "ai-trash: no shell session, reading the Recycle Bin folder directly: $_" }

    # Headless sessions: read $RECYCLE.BIN\<SID> directly.
    $sid    = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $binDir = Join-Path ([System.IO.Path]::GetPathRoot($OriginalPath)) "`$RECYCLE.BIN\$sid"
    if (-not (Test-Path -LiteralPath $binDir)) { return }
    foreach ($iFile in (Get-ChildItem -LiteralPath $binDir -Filter '$I*' -Force -ErrorAction SilentlyContinue)) {
        try {
            $bytes = [System.IO.File]::ReadAllBytes($iFile.FullName)
            if ($bytes.Length -lt 28) { continue }
            $pathStart = if ([System.BitConverter]::ToInt64($bytes, 0) -ge 2) { 28 } else { 24 }
            $path      = [System.Text.Encoding]::Unicode.GetString($bytes, $pathStart, $bytes.Length - $pathStart).TrimEnd([char]0)
            if ($path -ieq $OriginalPath) { Join-Path $binDir ('$R' + $iFile.Name.Substring(2)) }
        } catch { Write-Verbose "ai-trash: skipped unreadable Recycle Bin record '$($iFile.FullName)': $_" }
    }
}

# Returns when an item was deleted, in UTC, from its $I metadata file.
# $I format: [int64 version][int64 size][int64 FILETIME][int32 pathLen (v2 only)][UTF-16LE path]
function _DeletedAtUtc {
    param([string]$RFilePath)
    $bytes = [System.IO.File]::ReadAllBytes((_GetIFile -RFilePath $RFilePath))
    return [DateTime]::FromFileTimeUtc([System.BitConverter]::ToInt64($bytes, 16))
}

# Returns the $I metadata file path corresponding to a $R file path.
function _GetIFile {
    param([string]$RFilePath)
    $parent = Split-Path $RFilePath -Parent
    $leaf   = Split-Path $RFilePath -Leaf   # e.g. $R123456.txt
    $iLeaf  = '$I' + $leaf.Substring(2)     # e.g. $I123456.txt
    return Join-Path $parent $iLeaf
}
