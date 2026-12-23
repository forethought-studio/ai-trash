# rm_wrapper.ps1 — transparent Remove-Item replacement that routes files to ai-trash
#
# Dot-source this file from your $PROFILE to activate it:
#   . "$env:USERPROFILE\.ai-trash\rm_wrapper.ps1"
#
# This defines a Remove-Item function that shadows the built-in cmdlet.
# When the real cmdlet is needed it is called via its fully-qualified name:
#   Microsoft.PowerShell.Management\Remove-Item

# ─── Configuration ─────────────────────────────────────────────────────────────

$_AiTrashConfigPath = "$env:USERPROFILE\.config\ai-trash\config.ps1"

# Defaults — overridden by the user's config file when present.
$_AiTrashMode = 'selective'
$_AiTrashBypassPatterns = @()

$_AiTrashAiProcesses = @(
    'claude',       # Claude Code (Anthropic)
    'gemini',       # Gemini CLI (Google)
    'goose',        # Goose (Block)
    'opencode',     # OpenCode
    'aider',        # Aider
    'devin',        # Devin (Cognition)
    'kiro-cli'      # Kiro CLI (AWS)
)

$_AiTrashAiProcessArgs = @(
    'codex',        # OpenAI Codex CLI   (node .../codex/...)
    'aider',        # Aider              (python .../aider/...)
    'gemini-cli',   # Gemini CLI via npx (node .../@google/gemini-cli/...)
    'gh copilot',   # GitHub Copilot CLI (node .../gh-copilot/...)
    'openhands',    # OpenHands          (python .../openhands/...)
    'opencode'      # OpenCode           (belt+suspenders)
)

$_AiTrashAiEnvVars = @(
    'TERM_PROGRAM=cursor',       # Cursor IDE
    'TERM_PROGRAM=vscode',       # VS Code (Copilot, Cline, Continue, Roo, etc.)
    'TERM_PROGRAM=windsurf',     # Windsurf (formerly Codeium)
    'TERM_PROGRAM=WarpTerminal'  # Warp terminal
)

# Load user config — dot-sourced so it overrides the defaults above.
if (Test-Path $_AiTrashConfigPath) {
    . $_AiTrashConfigPath
    # Map config variable names to the internal prefixed names used here.
    if ($null -ne $MODE)            { $script:_AiTrashMode            = $MODE }
    if ($null -ne $AI_PROCESSES)    { $script:_AiTrashAiProcesses     = $AI_PROCESSES }
    if ($null -ne $AI_PROCESS_ARGS) { $script:_AiTrashAiProcessArgs   = $AI_PROCESS_ARGS }
    if ($null -ne $AI_ENV_VARS)     { $script:_AiTrashAiEnvVars       = $AI_ENV_VARS }
    if (Test-Path Variable:BYPASS_TRASH_PATTERNS) { $script:_AiTrashBypassPatterns = $BYPASS_TRASH_PATTERNS }
}

# ─── AI process detection ──────────────────────────────────────────────────────

function _AiTrash-IsAiProcess {
    # Tier 1: environment variable check — zero process lookup cost.
    foreach ($entry in $script:_AiTrashAiEnvVars) {
        $parts = $entry -split '=', 2
        if ($parts.Count -eq 2) {
            $varName  = $parts[0]
            $varValue = $parts[1]
            $actual   = [System.Environment]::GetEnvironmentVariable($varName)
            if ($actual -eq $varValue) { return $true }
        }
    }

    # Tier 2: walk the process tree from the current process up to PID 0/1.
    # Use CimInstance for a single snapshot — faster than repeated Get-Process calls.
    try {
        $allProcs = Get-CimInstance -ClassName Win32_Process -ErrorAction Stop |
                    Select-Object -Property ProcessId, ParentProcessId, Name, CommandLine
    } catch {
        return $false
    }

    # Build a hashtable keyed by PID for O(1) parent lookup.
    $procMap = @{}
    foreach ($p in $allProcs) {
        $procMap[$p.ProcessId] = $p
    }

    $currentPid = $PID
    $visited = [System.Collections.Generic.HashSet[int]]::new()

    while ($true) {
        if (-not $visited.Add($currentPid)) { break }   # loop guard

        $proc = $procMap[$currentPid]
        if ($null -eq $proc) { break }

        $procName = [System.IO.Path]::GetFileNameWithoutExtension($proc.Name)

        # Match executable name against AI_PROCESSES list.
        foreach ($ai in $script:_AiTrashAiProcesses) {
            if ($procName -eq $ai) { return $true }
        }

        # Match full command line against AI_PROCESS_ARGS (node/python wrappers).
        if ($null -ne $proc.CommandLine -and $script:_AiTrashAiProcessArgs.Count -gt 0) {
            foreach ($pattern in $script:_AiTrashAiProcessArgs) {
                if ($proc.CommandLine -like "*$pattern*") { return $true }
            }
        }

        $parentId = $proc.ParentProcessId
        if ($parentId -le 1 -or $parentId -eq $currentPid) { break }
        $currentPid = $parentId
    }

    return $false
}

# ─── Manifest helpers ──────────────────────────────────────────────────────────

$_AiTrashManifestPath = "$env:USERPROFILE\.config\ai-trash\manifest.json"

function _AiTrash-ReadManifest {
    $path = $script:_AiTrashManifestPath
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    try {
        $json    = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop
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

function _AiTrash-WriteManifest {
    param($Entries)
    $path = $script:_AiTrashManifestPath
    $dir  = Split-Path $path -Parent
    if (-not (Test-Path -LiteralPath $dir)) {
        $null = New-Item -ItemType Directory -Path $dir -Force -ErrorAction SilentlyContinue
    }
    try {
        $arr = @($Entries)
        if ($arr.Count -eq 0) {
            $json = '[]'
        } elseif ($arr.Count -eq 1) {
            $json = '[' + ($arr[0] | ConvertTo-Json -Depth 5 -Compress) + ']'
        } else {
            $json = $arr | ConvertTo-Json -Depth 5
        }
        Set-Content -LiteralPath $path -Value $json -Encoding UTF8 -ErrorAction Stop
    } catch { }
}

function _AiTrash-AddManifestEntry {
    param(
        [string]$OriginalPath,
        [string]$DeletedAt,
        [string]$DeletedBy,
        [string]$DeletedByProcess,
        [string]$OriginalSize,
        [string]$RecycleName
    )
    $entries = @(_AiTrash-ReadManifest)
    $entry   = [ordered]@{
        'original-path'      = $OriginalPath
        'deleted-at'         = $DeletedAt
        'deleted-by'         = $DeletedBy
        'deleted-by-process' = $DeletedByProcess
        'original-size'      = $OriginalSize
        'recycle-name'       = $RecycleName
    }
    $entries += $entry
    _AiTrash-WriteManifest -Entries $entries
}

# ─── Recycle-only Windows Shell operation ──────────────────────────────────────

function _AiTrash-RecycleItem {
    param([string]$Path)

    # A running session can still have the previous interop types loaded.
    if (-not ('AiTrash.WindowsShell.RecycleBin' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace AiTrash.WindowsShell
{
    // COM method order follows the Windows SDK's ShObjIdl_core.idl.
    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IShellItem
    {
        void BindToHandler(IntPtr context, ref Guid handler, ref Guid iid, out ITransferSource source);
        void GetParent(out IShellItem parent);
        [PreserveSig] int GetDisplayName(uint format, [MarshalAs(UnmanagedType.LPWStr)] out string name);
    }

    [ComImport, Guid("00ADB003-BDE9-45C6-8E29-D09F9353E108"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface ITransferSource
    {
        void Advise(IntPtr sink, out uint cookie);
        void Unadvise(uint cookie);
        void SetProperties(IntPtr properties);
        void OpenItem(IShellItem item, uint flags, ref Guid iid, out IntPtr opened);
        void MoveItem(IShellItem item, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name, uint flags, out IShellItem moved);
        [PreserveSig] int RecycleItem(IShellItem item, IShellItem destination, uint flags, out IShellItem recycled);
    }

    public static class RecycleBin
    {
        private const uint TSF_DELETE_RECYCLE_IF_POSSIBLE = 0x80;
        private const uint SIGDN_DESKTOPABSOLUTEPARSING = 0x80028000;

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, PreserveSig = false)]
        private static extern void SHCreateItemFromParsingName(string path, IntPtr context, ref Guid iid, out IShellItem item);

        [DllImport("shell32.dll", ExactSpelling = true, PreserveSig = false)]
        private static extern void SHGetKnownFolderItem(ref Guid id, uint flags, IntPtr token, ref Guid iid, out IShellItem item);

        public static int Move(string path, out string recycledPath)
        {
            IShellItem item = null, parent = null, bin = null, recycled = null;
            ITransferSource transfer = null;
            try
            {
                Guid itemId = typeof(IShellItem).GUID;
                Guid sourceId = typeof(ITransferSource).GUID;
                Guid transferHandler = new Guid("d5e346a1-f753-4932-b403-4574800e2498");
                Guid recycleBinFolder = new Guid("b7534046-3ecb-4c18-be4e-64cd4cb7d6ac");
                SHCreateItemFromParsingName(path, IntPtr.Zero, ref itemId, out item);
                item.GetParent(out parent);
                parent.BindToHandler(IntPtr.Zero, ref transferHandler, ref sourceId, out transfer);
                SHGetKnownFolderItem(ref recycleBinFolder, 0, IntPtr.Zero, ref itemId, out bin);

                // RecycleItem has no permanent-delete fallback. Check for the actual recycled item.
                int result = transfer.RecycleItem(item, bin, TSF_DELETE_RECYCLE_IF_POSSIBLE, out recycled);
                if (result < 0 || recycled == null)
                {
                    throw new COMException(String.Format("The Windows Shell returned 0x{0:X8}.", result), result);
                }
                return recycled.GetDisplayName(SIGDN_DESKTOPABSOLUTEPARSING, out recycledPath);
            }
            finally
            {
                if (recycled != null) Marshal.ReleaseComObject(recycled);
                if (bin != null) Marshal.ReleaseComObject(bin);
                if (transfer != null) Marshal.ReleaseComObject(transfer);
                if (parent != null) Marshal.ReleaseComObject(parent);
                if (item != null) Marshal.ReleaseComObject(item);
            }
        }
    }
}
'@
    }
    $recycledPath = $null
    $nameResult = [AiTrash.WindowsShell.RecycleBin]::Move($Path, [ref]$recycledPath)
    return @{ Path = $recycledPath; NameResult = $nameResult }
}

function _AiTrash-GetDeletingProcess {
    try {
        $allProcs = Get-CimInstance -ClassName Win32_Process -ErrorAction Stop |
                    Select-Object -Property ProcessId, ParentProcessId, Name, CommandLine
        $procMap = @{}
        foreach ($p in $allProcs) { $procMap[[int]$p.ProcessId] = $p }

        $proc = $procMap[$PID]
        $visited = [System.Collections.Generic.HashSet[int]]::new()
        while ($proc -and $visited.Add([int]$proc.ProcessId)) {
            $name = [System.IO.Path]::GetFileNameWithoutExtension($proc.Name)
            if ($name -in $script:_AiTrashAiProcesses) {
                if ($proc.CommandLine) { return $proc.CommandLine }
                return $proc.Name
            }
            if ($proc.CommandLine) {
                foreach ($pattern in $script:_AiTrashAiProcessArgs) {
                    if ($proc.CommandLine -like "*$pattern*") { return $proc.CommandLine }
                }
            }
            if ($proc.ParentProcessId -le 1) { break }
            $proc = $procMap[[int]$proc.ParentProcessId]
        }

        foreach ($entry in $script:_AiTrashAiEnvVars) {
            $parts = $entry -split '=', 2
            if ($parts.Count -eq 2 -and $parts[1] -and [System.Environment]::GetEnvironmentVariable($parts[0]) -eq $parts[1]) {
                return $parts[1]
            }
        }

        if ($procMap[$PID]) {
            $parent = $procMap[[int]$procMap[$PID].ParentProcessId]
            if ($parent) {
                if ($parent.CommandLine) { return $parent.CommandLine }
                return $parent.Name
            }
        }
    } catch { }
    return ''
}

# ─── Remove-Item override ──────────────────────────────────────────────────────

function Remove-Item {
    <#
    .SYNOPSIS
        Transparent Remove-Item replacement that routes files deleted by AI tools
        to the Windows Recycle Bin and refuses a permanent delete unless bypassed.
    .DESCRIPTION
        Dot-source rm_wrapper.ps1 from your PowerShell profile to activate.
        The original cmdlet is always available as:
            Microsoft.PowerShell.Management\Remove-Item
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact='Medium', DefaultParameterSetName='Path')]
    param(
        [Parameter(ParameterSetName='Path', Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [string[]]$Path,

        [Parameter(ParameterSetName='LiteralPath', Mandatory, ValueFromPipelineByPropertyName)]
        [Alias('PSPath')]
        [string[]]$LiteralPath,

        [switch]$Recurse,
        [switch]$Force,

        # Passthrough parameters forwarded to the real cmdlet when needed.
        [string]$Filter,
        [string[]]$Include,
        [string[]]$Exclude
    )

    begin {
        $allPaths = [System.Collections.Generic.List[string]]::new()
    }

    process {
        if ($LiteralPath) {
            foreach ($lp in $LiteralPath) {
                # Pipeline input from Get-Item binds PSPath to LiteralPath, which includes a
                # provider qualifier: "Microsoft.PowerShell.Core\FileSystem::C:\path\to\file".
                # Resolve-Path strips the qualifier; fall back to the raw value for missing paths
                # (e.g. Remove-Item -Force on a non-existent file).
                $rp = $null
                try { $rp = Resolve-Path -LiteralPath $lp -ErrorAction SilentlyContinue } catch {}
                $allPaths.Add($(if ($rp) { $rp.ProviderPath } else { $lp }))
            }
        } elseif ($Path) {
            foreach ($p in $Path) {
                # Expand wildcards the same way the real cmdlet would.
                $resolved = $null
                try {
                    $resolved = Resolve-Path -Path $p -ErrorAction SilentlyContinue
                } catch { }
                if ($resolved) {
                    foreach ($r in $resolved) { $allPaths.Add($r.ProviderPath) }
                } else {
                    $allPaths.Add($p)
                }
            }
        }
    }

    end {
        # Pass unsupported scenarios straight to the real cmdlet:
        # - WhatIf / Confirm interactive flows
        # - Filter / Include / Exclude (glob filtering within directories)
        if ($PSBoundParameters.ContainsKey('WhatIf') -or $PSBoundParameters.ContainsKey('Confirm') -or $Filter -or $Include -or $Exclude) {
            $params = @{ Path = $allPaths.ToArray(); Force = $Force; Recurse = $Recurse }
            if ($Filter)  { $params['Filter']  = $Filter }
            if ($Include) { $params['Include'] = $Include }
            if ($Exclude) { $params['Exclude'] = $Exclude }
            if ($PSBoundParameters.ContainsKey('Confirm')) { $params['Confirm'] = $true }
            if ($PSBoundParameters.ContainsKey('WhatIf'))  { $params['WhatIf']  = $true }
            Microsoft.PowerShell.Management\Remove-Item @params
            return
        }

        $hasForce   = $Force.IsPresent
        $hasRecurse = $Recurse.IsPresent
        $hasVerbose = $PSBoundParameters.ContainsKey('Verbose')

        # Guard: no user profile (e.g. SYSTEM account) — pass through unchanged.
        if ([string]::IsNullOrEmpty($env:USERPROFILE)) {
            Microsoft.PowerShell.Management\Remove-Item -LiteralPath $allPaths.ToArray() `
                -Recurse:$hasRecurse -Force:$hasForce
            return
        }

        $isAi = _AiTrash-IsAiProcess
        if ($script:_AiTrashMode -eq 'selective' -and -not $isAi) {
            Microsoft.PowerShell.Management\Remove-Item -LiteralPath $allPaths.ToArray() `
                -Recurse:$hasRecurse -Force:$hasForce
            return
        }

        $deletedByProcess = $null
        foreach ($f in $allPaths) {
            try {
                $item = Get-Item -LiteralPath $f -Force -ErrorAction Stop
            } catch {
                if (-not ($hasForce -and $_.CategoryInfo.Category -eq 'ObjectNotFound')) {
                    $PSCmdlet.WriteError($_)
                }
                continue
            }

            if ($item -isnot [System.IO.FileSystemInfo]) {
                $exception = [System.NotSupportedException]::new("'$f' is outside the filesystem.")
                $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new($exception, 'AiTrashNotFileSystem', 'InvalidArgument', $f))
                continue
            }

            $absPath = $item.FullName
            $bypass = $false
            foreach ($pattern in $script:_AiTrashBypassPatterns) {
                if ($pattern -and $absPath -match $pattern) {
                    $bypass = $true
                    break
                }
            }
            if ($bypass) {
                try {
                    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $absPath -Recurse:$hasRecurse -Force:$hasForce -ErrorAction Stop
                } catch { $PSCmdlet.WriteError($_) }
                continue
            }

            $origSize = if ($item -is [System.IO.FileInfo]) { $item.Length.ToString() } else { '' }
            try {
                $recycled = _AiTrash-RecycleItem -Path $absPath
            } catch {
                if ($isAi) {
                    $detail = $_.Exception.GetBaseException().Message
                    $exception = [System.IO.IOException]::new("'$f' cannot be sent to the Recycle Bin. Delete refused. $detail", $_.Exception)
                    $PSCmdlet.WriteError([System.Management.Automation.ErrorRecord]::new($exception, 'AiTrashRecycleFailed', 'WriteError', $f))
                } else {
                    Write-Warning "Remove-Item: '$f' cannot be sent to the Recycle Bin. Deleting permanently."
                    try {
                        Microsoft.PowerShell.Management\Remove-Item -LiteralPath $absPath -Recurse -Force -ErrorAction Stop
                        if ($hasVerbose) { Write-Host $f }
                    } catch { $PSCmdlet.WriteError($_) }
                }
                continue
            }

            if ($hasVerbose) { Write-Host $f }
            # A name lookup failure happens after recycling. Never retry the original path.
            if ($recycled.NameResult -lt 0) {
                Write-Warning ("Remove-Item: '$f' was sent to the Recycle Bin, but could not be tracked (Windows Shell 0x{0:X8})." -f $recycled.NameResult)
                continue
            }
            $recycleName = [IO.Path]::GetFileName([string]$recycled.Path)
            if (-not $recycleName -or -not $recycleName.StartsWith('$R', [StringComparison]::Ordinal) -or $recycleName.Length -le 2) {
                Write-Warning "Remove-Item: '$f' was sent to the Recycle Bin, but the Windows Shell returned no usable item name ('$($recycled.Path)')."
                continue
            }
            if ($null -eq $deletedByProcess) { $deletedByProcess = _AiTrash-GetDeletingProcess }
            _AiTrash-AddManifestEntry `
                -OriginalPath     $absPath `
                -DeletedAt        (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') `
                -DeletedBy        $env:USERNAME `
                -DeletedByProcess $deletedByProcess `
                -OriginalSize     $origSize `
                -RecycleName      $recycleName
        }
    }
}

# Export the function so it is available in the session.
if ($MyInvocation.CommandOrigin -eq 'Module') {
    Export-ModuleMember -Function Remove-Item
}
