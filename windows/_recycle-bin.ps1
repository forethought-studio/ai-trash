# _recycle-bin.ps1 — shared Recycle Bin helpers
#
# Dot-sourced by ai-trash.ps1 and ai-trash-cleanup.ps1.
# DO NOT dot-source from a PowerShell profile — use rm_wrapper.ps1 for that.

# Returns Matched (with the $R path), Gone, or Unresolved for a manifest row.
function _FindInRecycleBin {
    param($Entry, [object[]]$Manifest)
    $paths = @(_RecycleBinPaths -OriginalPath $Entry.'original-path' |
        Where-Object { Test-Path -LiteralPath $_ })
    if ($paths.Count -eq 0) { return [PSCustomObject]@{ State = 'Gone' } }

    $name = $Entry.PSObject.Properties['recycle-name']
    if ($name) {
        if ($name.Value -is [string] -and $name.Value.Length -gt 2 -and
            $name.Value.StartsWith('$R', [StringComparison]::Ordinal)) {
            foreach ($path in $paths) {
                if ([string]::Equals([IO.Path]::GetFileName($path), $name.Value, [StringComparison]::Ordinal)) {
                    return [PSCustomObject]@{ State = 'Matched'; Path = $path; DeletedAt = $null }
                }
            }
        }
        return [PSCustomObject]@{ State = 'Gone' }
    }

    $samePath = @($Manifest | Where-Object { $_.'original-path' -ieq $Entry.'original-path' })
    $namedClaims = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($row in $samePath) {
        $rowName = $row.PSObject.Properties['recycle-name']
        if ($rowName -and $rowName.Value -is [string]) { $null = $namedClaims.Add($rowName.Value) }
    }
    $legacyRows = @($samePath | Where-Object { -not $_.PSObject.Properties['recycle-name'] })
    $records = [System.Collections.Generic.List[object]]::new()
    foreach ($path in $paths) {
        if ($namedClaims.Contains([IO.Path]::GetFileName($path))) { continue }
        try {
            $record = _ReadRecycleBinRecord -RFilePath $path
        } catch {
            Write-Warning "ai-trash: could not read Recycle Bin metadata for '$path': $_"
            return [PSCustomObject]@{ State = 'Unresolved' }
        }
        $records.Add([PSCustomObject]@{
            Path = $path
            DeletedAt = $record.DeletedAt
            Claims = @($legacyRows | Where-Object { _MatchesLegacyRecord -Entry $_ -Record $record })
        })
    }

    $candidates = @($records | Where-Object { $_.Claims -contains $Entry })
    if ($candidates.Count -eq 1 -and $candidates[0].Claims.Count -eq 1) {
        return [PSCustomObject]@{ State = 'Matched'; Path = $candidates[0].Path; DeletedAt = $candidates[0].DeletedAt }
    }

    # Drop a legacy row only when every remaining item's owner is established.
    foreach ($record in $records) {
        if ($record.Claims.Count -ne 1 -or
            @($records | Where-Object { $_.Claims -contains $record.Claims[0] }).Count -ne 1) {
            return [PSCustomObject]@{ State = 'Unresolved' }
        }
    }
    return [PSCustomObject]@{ State = 'Gone' }
}

function _MatchesLegacyRecord {
    param($Entry, $Record)
    $recordedAt = [DateTime]::MinValue
    $utc = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if (-not [DateTime]::TryParseExact($Entry.'deleted-at', 'yyyy-MM-ddTHH:mm:ssZ',
        [Globalization.CultureInfo]::InvariantCulture, $utc, [ref]$recordedAt)) { return $false }

    # Older wrappers recorded whole seconds just before asking Windows to recycle.
    # Count the record's whole seconds as well, so the 60th second is in range.
    $delay = ($Record.DeletedAt - $recordedAt).TotalSeconds
    if ($delay -lt 0 -or $delay -ge 61) { return $false }

    $size = [string]$Entry.'original-size'
    $bytes = 0L
    return $size -eq '' -or ([long]::TryParse($size, [ref]$bytes) -and $bytes -eq $Record.Size)
}

function _RecycleBinItemIsOlderThan {
    param($Item, [DateTime]$Cutoff)
    try {
        $deletedAt = $Item.DeletedAt
        if ($null -eq $deletedAt) { $deletedAt = (_ReadRecycleBinRecord -RFilePath $Item.Path).DeletedAt }
        return $deletedAt -lt $Cutoff.ToUniversalTime()
    } catch {
        Write-Warning "ai-trash: could not read when '$($Item.Path)' was deleted: $_"
        return $false
    }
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

# Reads the size and actual UTC deletion time from the item's $I metadata file.
# $I format: [int64 version][int64 size][int64 FILETIME][int32 pathLen (v2 only)][UTF-16LE path]
function _ReadRecycleBinRecord {
    param([string]$RFilePath)
    $bytes = [System.IO.File]::ReadAllBytes((_GetIFile -RFilePath $RFilePath))
    return [PSCustomObject]@{
        Size = [System.BitConverter]::ToInt64($bytes, 8)
        DeletedAt = [DateTime]::FromFileTimeUtc([System.BitConverter]::ToInt64($bytes, 16))
    }
}

# Returns the $I metadata file path corresponding to a $R file path.
function _GetIFile {
    param([string]$RFilePath)
    $parent = Split-Path $RFilePath -Parent
    $leaf   = Split-Path $RFilePath -Leaf   # e.g. $R123456.txt
    $iLeaf  = '$I' + $leaf.Substring(2)     # e.g. $I123456.txt
    return Join-Path $parent $iLeaf
}
