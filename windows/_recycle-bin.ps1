# _recycle-bin.ps1 — shared Recycle Bin helpers
#
# Dot-sourced by ai-trash.ps1 and ai-trash-cleanup.ps1.
# DO NOT dot-source from a PowerShell profile — use rm_wrapper.ps1 for that.

# Finds the Recycle Bin item belonging to a manifest entry.
# Rows without a recycle-name need a unique match at the recorded UTC second.
# Returns [PSCustomObject]@{ Path = <$R file> }, or $null if not found.
function _FindInRecycleBin {
    param($Entry, [object[]]$Manifest)
    $paths = @(_RecycleBinPaths -OriginalPath $Entry.'original-path')
    if ($paths.Count -eq 0) { return $null }

    $name = $Entry.PSObject.Properties['recycle-name']
    if ($name) {
        if ($name.Value -isnot [string] -or $name.Value.Length -le 2 -or
            -not $name.Value.StartsWith('$R', [StringComparison]::Ordinal)) { return $null }
        foreach ($path in $paths) {
            if ([string]::Equals([IO.Path]::GetFileName($path), $name.Value, [StringComparison]::Ordinal) -and
                (Test-Path -LiteralPath $path)) { return [PSCustomObject]@{ Path = $path } }
        }
        return $null
    }

    # Both manifest readers normalize deleted-at to the old wrapper's UTC format.
    # A legacy row must be the only claimant on either side of the match.
    $wanted = $Entry.'deleted-at'
    if ($wanted -isnot [string] -or -not $wanted) { return $null }
    $samePath = @($Manifest | Where-Object { $_.'original-path' -ieq $Entry.'original-path' })
    $legacyClaims = @($samePath | Where-Object {
        -not $_.PSObject.Properties['recycle-name'] -and $_.'deleted-at' -eq $wanted
    })
    if ($legacyClaims.Count -ne 1) { return $null }

    $datedPaths = @(foreach ($path in $paths) {
        try {
            $deleted = _DeletedAtUtc -RFilePath $path
            if ($deleted.ToString('yyyy-MM-ddTHH:mm:ssZ') -eq $wanted) { $path }
        } catch {
            Write-Warning "ai-trash: could not read when '$path' was deleted: $_"
            return $null
        }
    })
    if ($datedPaths.Count -ne 1 -or -not (Test-Path -LiteralPath $datedPaths[0])) { return $null }

    $leaf = [IO.Path]::GetFileName($datedPaths[0])
    foreach ($other in $samePath) {
        $otherName = $other.PSObject.Properties['recycle-name']
        if ($otherName -and $otherName.Value -is [string] -and
            [string]::Equals($otherName.Value, $leaf, [StringComparison]::Ordinal)) { return $null }
    }
    return [PSCustomObject]@{ Path = $datedPaths[0] }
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
