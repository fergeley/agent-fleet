$ErrorActionPreference = 'Stop'

if (-not ('FleetNotifyPath' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class FleetNotifyPath {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern uint GetFinalPathNameByHandleW(IntPtr file, StringBuilder path, uint size, uint flags);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);
    public static string FinalPath(string path) {
        IntPtr handle = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        if (handle == new IntPtr(-1)) return null;
        try {
            var builder = new StringBuilder(2048);
            uint length = GetFinalPathNameByHandleW(handle, builder, (uint)builder.Capacity, 0);
            if (length == 0 || length >= builder.Capacity) return null;
            string text = builder.ToString();
            if (text.StartsWith(@"\\?\UNC\", StringComparison.Ordinal)) return @"\\" + text.Substring(8);
            if (text.StartsWith(@"\\?\", StringComparison.Ordinal)) return text.Substring(4);
            return text;
        } finally { CloseHandle(handle); }
    }
    public static bool CanReplace(string path) {
        IntPtr handle = CreateFileW(path, 0x00010000, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        if (handle == new IntPtr(-1)) return false;
        CloseHandle(handle);
        return true;
    }
}
'@
}

function Get-FleetNotifyRoot([string]$InstallRoot) {
    Join-Path $InstallRoot 'notifications'
}

function Get-FleetNotifyEventNames {
    @('done', 'permission', 'question', 'attention', 'error', 'subagent_done')
}

function Test-FleetNotifyNotes($Value) {
    if ($Value -is [System.Collections.IDictionary]) {
        if (-not $Value.Contains('Notes')) { return $false }
        $Value = $Value['Notes']
    }
    if ($Value -isnot [Array] -or $Value.Count -lt 1) { return $false }
    foreach ($pair in $Value) {
        if ($pair -isnot [Array] -or $pair.Count -ne 2) { return $false }
        $frequency = [double]$pair[0]
        $milliseconds = [double]$pair[1]
        if ($frequency -le 0 -or $milliseconds -le 0) { return $false }
    }
    $true
}

function Prepare-FleetNotifyDefaults([string]$NotifyRoot) {
    $notify = Join-Path $NotifyRoot 'FleetNotify.ps1'
    if (-not (Test-Path -LiteralPath $notify -PathType Leaf)) { throw "The notification script is missing: $notify" }
    & $notify -Root $NotifyRoot -PrepareAll | Out-Null
}

function Get-FleetNotifyOpenCodeSounds([string]$NotifyRoot, [switch]$DryRun) {
    $notify = Join-Path $NotifyRoot 'FleetNotify.ps1'
    if (-not (Test-Path -LiteralPath $notify -PathType Leaf)) { throw "The notification script is missing: $notify" }
    $sounds = [ordered]@{}
    foreach ($event in @('done', 'permission', 'question', 'error', 'subagent_done')) {
        $arguments = @{ Client = 'OpenCode'; Event = $event; Root = $NotifyRoot; NoJob = $true }
        if ($DryRun) { $arguments['PathOnly'] = $true } else { $arguments['Prepare'] = $true }
        $lines = @(& $notify @arguments)
        $path = [string](@($lines | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }) | Select-Object -Last 1)
        if ([string]::IsNullOrWhiteSpace($path)) { throw "The OpenCode $event sound could not be resolved." }
        if (-not $DryRun -and -not (Test-Path -LiteralPath $path -PathType Leaf)) {
            $generatedRoot = [IO.Path]::GetFullPath((Join-Path $NotifyRoot 'sounds'))
            $fullPath = [IO.Path]::GetFullPath($path)
            if ($fullPath.StartsWith($generatedRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
                throw "The OpenCode $event sound was not created: $path"
            }
        }
        $sounds[$event] = if ($DryRun) { $path } else { [IO.Path]::GetFullPath($path) }
    }
    $sounds
}

function Get-FleetNotifyConflicts([string]$ConfigRoot = '', [switch]$IgnoreEnvironment) {
    try {
        $conflicts = [Collections.Generic.List[object]]::new()
        $claudePath = Get-FleetNotifyClaudePath $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment
        $settings = Read-FleetNotifyJson $claudePath
        if ($null -eq $settings -or $settings -isnot [System.Collections.IDictionary]) { return @() }
        $hooks = $settings['hooks']
        if ($hooks -isnot [System.Collections.IDictionary]) { return @() }
        $events = [Collections.Generic.List[string]]::new()
        foreach ($event in @($hooks.Keys)) {
            foreach ($group in @($hooks[$event])) {
                if ($null -eq $group -or $group -isnot [System.Collections.IDictionary]) { continue }
                foreach ($handler in @($group['hooks'])) {
                    if ($null -eq $handler -or $handler -isnot [System.Collections.IDictionary]) { continue }
                    $id = [string]$handler['_id']
                    $command = [string]$handler['command']
                    if ($id -like 'claude-ping-*' -or $command -match 'claude-ping|127\.0\.0\.1:1987[0-9]') {
                        $events.Add([string]$event)
                    }
                }
            }
        }
        if ($events.Count -gt 0) {
            $conflicts.Add([pscustomobject]@{
                Client = 'Claude'
                Kind = 'Claude Watch'
                Events = @($events | Select-Object -Unique)
                Message = 'Claude Watch also plays a sound for these events. Disable it in VS Code settings, or accept two sounds.'
            })
        }
        $conflicts.ToArray()
    } catch {
        @()
    }
}

function ConvertTo-FleetNotifyPathKey([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try {
        if (Test-Path -LiteralPath $Path) {
            $final = [FleetNotifyPath]::FinalPath($Path)
            if (-not [string]::IsNullOrWhiteSpace($final)) {
                return $final.TrimEnd([char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar))
            }
        }
        $full = [IO.Path]::GetFullPath($Path)
        return $full.TrimEnd([char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar))
    } catch {
        return $Path.Replace('/', '\')
    }
}

# ConfigRoot is the base home for clients without a config-directory variable.
# CLAUDE_CONFIG_DIR, CODEX_HOME, and XDG_CONFIG_HOME override it, matching each client's own resolution.
function Get-FleetNotifyClaudePath([string]$ConfigRoot, [switch]$IgnoreEnvironment) {
    if (-not $IgnoreEnvironment) {
        $base = [Environment]::GetEnvironmentVariable('CLAUDE_CONFIG_DIR', 'Process')
        if (-not [string]::IsNullOrWhiteSpace($base)) { return Join-Path $base 'settings.json' }
    }
    if (-not [string]::IsNullOrWhiteSpace($ConfigRoot)) { return Join-Path $ConfigRoot '.claude/settings.json' }
    Join-Path ([Environment]::GetFolderPath('UserProfile')) '.claude/settings.json'
}

function Get-FleetNotifyCodexPath([string]$ConfigRoot, [switch]$IgnoreEnvironment) {
    if (-not $IgnoreEnvironment) {
        $base = [Environment]::GetEnvironmentVariable('CODEX_HOME', 'Process')
        if (-not [string]::IsNullOrWhiteSpace($base)) { return Join-Path $base 'hooks.json' }
    }
    if (-not [string]::IsNullOrWhiteSpace($ConfigRoot)) { return Join-Path $ConfigRoot '.codex/hooks.json' }
    Join-Path ([Environment]::GetFolderPath('UserProfile')) '.codex/hooks.json'
}

function Get-FleetNotifyAntigravityPath([string]$ConfigRoot) {
    if (-not [string]::IsNullOrWhiteSpace($ConfigRoot)) { return Join-Path $ConfigRoot '.gemini/config/hooks.json' }
    Join-Path ([Environment]::GetFolderPath('UserProfile')) '.gemini/config/hooks.json'
}

function Get-FleetNotifyOpenCodePath([string]$ConfigRoot, [switch]$IgnoreEnvironment) {
    $directory = ''
    if (-not $IgnoreEnvironment) {
        $base = [Environment]::GetEnvironmentVariable('XDG_CONFIG_HOME', 'Process')
        if (-not [string]::IsNullOrWhiteSpace($base)) { $directory = Join-Path $base 'opencode' }
    }
    if ([string]::IsNullOrWhiteSpace($directory)) {
        if (-not [string]::IsNullOrWhiteSpace($ConfigRoot)) { $directory = Join-Path $ConfigRoot '.config/opencode' }
        else { $directory = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.config/opencode' }
    }
    $cli = Join-Path $directory 'cli.json'
    $tui = Join-Path $directory 'tui.json'
    if (Test-Path -LiteralPath $cli -PathType Leaf) { return $cli }
    if (Test-Path -LiteralPath $tui -PathType Leaf) { return $tui }
    $cli
}

function Read-FleetNotifyJson([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $text = [IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    $text | ConvertFrom-Json -AsHashtable -ErrorAction Stop
}

function Resolve-FleetNotifyWritePath([string]$Path) {
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        $target = if ($null -ne $item.PSObject.Properties['LinkTarget']) { [string]$item.LinkTarget } else { '' }
        if ([string]::IsNullOrWhiteSpace($target)) { return $Path }
        if (-not [IO.Path]::IsPathRooted($target)) {
            $target = Join-Path ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))) $target
        }
        return [IO.Path]::GetFullPath($target)
    } catch {
        return $Path
    }
}

function Write-FleetNotifyJson([string]$Path, $Value) {
    $writePath = Resolve-FleetNotifyWritePath $Path
    $directory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($writePath))
    if ($directory) { [void][IO.Directory]::CreateDirectory($directory) }
    $temporary = Join-Path $directory ('.' + [IO.Path]::GetFileName($writePath) + '.' + [Guid]::NewGuid().ToString('n') + '.tmp')
    try {
        [IO.File]::WriteAllText($temporary, ($Value | ConvertTo-Json -Depth 20), [Text.UTF8Encoding]::new($false))
        for ($attempt = 1; ; $attempt++) {
            try {
                [IO.File]::Move($temporary, $writePath, $true)
                break
            } catch [UnauthorizedAccessException], [IO.IOException] {
                if ($attempt -ge 40) { throw }
                Start-Sleep -Milliseconds 25
            }
        }
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
    }
}

function Get-FleetNotifyPowerShellPath([string]$InstallRoot, [string]$Profile = '') {
    if ($Profile -and $Profile -cnotmatch '^[a-z][a-z0-9-]{0,31}\z') { throw 'The Fleet profile name is invalid.' }
    $manifestPath = if ($Profile) { Join-Path $InstallRoot "profiles/$Profile/manifest.json" } else { Join-Path $InstallRoot 'manifest.json' }
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        try {
            $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            if ($manifest.PowerShell -is [string] -and -not [string]::IsNullOrWhiteSpace($manifest.PowerShell)) {
                return [IO.Path]::GetFullPath($manifest.PowerShell)
            }
        } catch { }
    }
    $command = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($command -and $command.Source) { return [IO.Path]::GetFullPath($command.Source) }
    throw 'The PowerShell 7 executable could not be resolved.'
}

function ConvertTo-FleetNotifyCommandPath([string]$Path) {
    if ($Path.Contains('"')) { throw "A notification path cannot contain a double quote: $Path" }
    $Path.Replace('\', '/')
}

function New-FleetNotifyHookCommand([string]$PowerShell, [string]$Script, [string[]]$Arguments) {
    $exe = ConvertTo-FleetNotifyCommandPath $PowerShell
    $file = ConvertTo-FleetNotifyCommandPath $Script
    $parts = @('"' + $exe + '"', '-NoLogo', '-NoProfile', '-File', ('"' + $file + '"'))
    foreach ($argument in $Arguments) {
        if ($argument.Contains('"')) { throw "A notification argument cannot contain a double quote: $argument" }
        $parts += ('"' + $argument + '"')
    }
    $parts -join ' '
}

function Backup-FleetNotifyFile([string]$Path, [string]$BackupRoot) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    [void][IO.Directory]::CreateDirectory($BackupRoot)
    $name = ($Path -replace '[\\/:*?"<>|]', '_')
    $backup = Join-Path $BackupRoot ($name + '.bak')
    Copy-Item -LiteralPath $Path -Destination $backup -Force
    $backup
}

function Get-FleetNotifyFileHash([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Test-FleetNotifyHandler($Handler) {
    $id = [string]$Handler['_id']
    $command = [string]$Handler['command']
    ($id -like 'fleet-notify-*') -or ($command -match 'FleetNotify(\.ps1|Antigravity\.ps1)')
}

function Remove-FleetNotifyHandlers($Groups) {
    $kept = [Collections.Generic.List[object]]::new()
    foreach ($group in @($Groups)) {
        if ($null -eq $group -or $group -isnot [System.Collections.IDictionary]) { continue }
        $handlers = @($group['hooks'] | Where-Object { $null -ne $_ })
        $filtered = @($handlers | Where-Object { -not (Test-FleetNotifyHandler $_) })
        if ($filtered.Count -gt 0) {
            $group['hooks'] = $filtered
            $kept.Add($group)
        }
    }
    return $kept.ToArray()
}

function Get-FleetNotifyHooksMap($Settings) {
    if ($Settings.Contains('hooks') -and $Settings['hooks'] -is [System.Collections.IDictionary]) { return $Settings['hooks'] }
    $hooks = [ordered]@{}
    $Settings['hooks'] = $hooks
    $hooks
}

function Test-FleetNotifySettings([string]$Path, [string[]]$Events) {
    $settings = Read-FleetNotifyJson $Path
    if ($null -eq $settings -or -not $settings.Contains('hooks') -or $settings['hooks'] -isnot [System.Collections.IDictionary]) { return $false }
    $hooks = $settings['hooks']
    foreach ($event in $Events) {
        if (-not $hooks.Contains($event)) { continue }
        foreach ($group in @($hooks[$event])) {
            if ($null -eq $group -or $group -isnot [System.Collections.IDictionary]) { continue }
            foreach ($handler in @($group['hooks'])) {
                if ($null -ne $handler -and (Test-FleetNotifyHandler $handler)) { return $true }
            }
        }
    }
    return $false
}

function Install-FleetNotifyClaude([string]$Path, [string]$PowerShell, [string]$Notify, [switch]$DryRun) {
    $settings = Read-FleetNotifyJson $Path
    if ($null -eq $settings) { $settings = [ordered]@{} }
    $hooks = Get-FleetNotifyHooksMap $settings
    foreach ($event in @('Stop', 'Notification', 'StopFailure')) {
        $hooks[$event] = @(Remove-FleetNotifyHandlers $hooks[$event] | Where-Object { $null -ne $_ })
    }
    $stop = New-FleetNotifyHookCommand $PowerShell $Notify @('-Client', 'Claude', '-Event', 'done')
    $permission = New-FleetNotifyHookCommand $PowerShell $Notify @('-Client', 'Claude', '-Event', 'permission')
    $attention = New-FleetNotifyHookCommand $PowerShell $Notify @('-Client', 'Claude', '-Event', 'attention')
    $errorCommand = New-FleetNotifyHookCommand $PowerShell $Notify @('-Client', 'Claude', '-Event', 'error')
    $hooks['Stop'] = @($hooks['Stop'] | Where-Object { $null -ne $_ }) + @([ordered]@{
        hooks = @([ordered]@{ type = 'command'; command = $stop; async = $true; timeout = 10 })
    })
    $hooks['Notification'] = @($hooks['Notification'] | Where-Object { $null -ne $_ }) + @(
        [ordered]@{
            matcher = 'permission_prompt'
            hooks = @([ordered]@{ type = 'command'; command = $permission; async = $true; timeout = 10 })
        },
        [ordered]@{
            matcher = 'idle_prompt'
            hooks = @([ordered]@{ type = 'command'; command = $attention; async = $true; timeout = 10 })
        }
    )
    $hooks['StopFailure'] = @($hooks['StopFailure'] | Where-Object { $null -ne $_ }) + @([ordered]@{
        hooks = @([ordered]@{ type = 'command'; command = $errorCommand; async = $true; timeout = 10 })
    })
    if (-not $DryRun) { Write-FleetNotifyJson $Path $settings }
    [pscustomobject]@{ Path = $Path; Hooks = @('Stop', 'Notification', 'StopFailure') }
}

function Install-FleetNotifyCodex([string]$Path, [string]$PowerShell, [string]$Notify, [switch]$DryRun) {
    $settings = Read-FleetNotifyJson $Path
    if ($null -eq $settings) { $settings = [ordered]@{} }
    $hooks = Get-FleetNotifyHooksMap $settings
    foreach ($event in @('Stop', 'PermissionRequest')) {
        $hooks[$event] = @(Remove-FleetNotifyHandlers $hooks[$event] | Where-Object { $null -ne $_ })
    }
    $stop = New-FleetNotifyHookCommand $PowerShell $Notify @('-Client', 'Codex', '-Event', 'done')
    $permission = New-FleetNotifyHookCommand $PowerShell $Notify @('-Client', 'Codex', '-Event', 'permission')
    $hooks['Stop'] = @($hooks['Stop'] | Where-Object { $null -ne $_ }) + @([ordered]@{
        hooks = @([ordered]@{ type = 'command'; command = $stop; async = $true; timeout = 10 })
    })
    $hooks['PermissionRequest'] = @($hooks['PermissionRequest'] | Where-Object { $null -ne $_ }) + @([ordered]@{
        hooks = @([ordered]@{ type = 'command'; command = $permission; async = $true; timeout = 10 })
    })
    if (-not $DryRun) { Write-FleetNotifyJson $Path $settings }
    [pscustomobject]@{ Path = $Path; Hooks = @('Stop', 'PermissionRequest') }
}

function Install-FleetNotifyAntigravity([string]$Path, [string]$PowerShell, [string]$Wrapper, [switch]$DryRun) {
    $settings = Read-FleetNotifyJson $Path
    if ($null -eq $settings) { $settings = [ordered]@{} }
    $attention = New-FleetNotifyHookCommand $PowerShell $Wrapper @('-Event', 'attention')
    $done = New-FleetNotifyHookCommand $PowerShell $Wrapper @('-Event', 'done')
    $settings['fleet-notify'] = [ordered]@{
        PreToolUse = @([ordered]@{
            matcher = 'ask_permission|ask_question'
            hooks = @([ordered]@{ type = 'command'; command = $attention; timeout = 10 })
        })
        Stop = @([ordered]@{ type = 'command'; command = $done; timeout = 10 })
    }
    if (-not $DryRun) { Write-FleetNotifyJson $Path $settings }
    [pscustomobject]@{ Path = $Path; Hooks = @('PreToolUse:ask_permission|ask_question', 'Stop') }
}

function Install-FleetNotifyOpenCode([string]$Path, [string]$NotifyRoot, $SoundPaths, [switch]$DryRun) {
    $settings = Read-FleetNotifyJson $Path
    if ($null -eq $settings) {
        $settings = [ordered]@{ '$schema' = 'https://opencode.ai/v2/cli.json' }
    }
    if ($null -eq $SoundPaths) { $SoundPaths = Get-FleetNotifyOpenCodeSounds $NotifyRoot -DryRun:$DryRun }
    $attention = if ($settings.Contains('attention') -and $settings['attention'] -is [System.Collections.IDictionary]) { $settings['attention'] } else { [ordered]@{} }
    $sounds = if ($attention.Contains('sounds') -and $attention['sounds'] -is [System.Collections.IDictionary]) { $attention['sounds'] } else { [ordered]@{} }
    $attention['enabled'] = $true
    $attention['notifications'] = $true
    $attention['sound'] = $true
    if (-not $attention.Contains('volume')) { $attention['volume'] = 0.4 }
    $sounds['done'] = [string]$SoundPaths['done']
    $sounds['permission'] = [string]$SoundPaths['permission']
    $sounds['question'] = [string]$SoundPaths['question']
    $sounds['error'] = [string]$SoundPaths['error']
    $sounds['subagent_done'] = [string]$SoundPaths['subagent_done']
    $attention['sounds'] = $sounds
    $settings['attention'] = $attention
    if (-not $DryRun) { Write-FleetNotifyJson $Path $settings }
    [pscustomobject]@{ Path = $Path; Hooks = @('attention') }
}

function Test-FleetNotifyOpenCodeFleetState([string]$Path, [string]$NotifyRoot) {
    $settings = Read-FleetNotifyJson $Path
    if ($null -eq $settings -or $settings -isnot [System.Collections.IDictionary] -or -not $settings.Contains('attention') -or $settings['attention'] -isnot [System.Collections.IDictionary]) { return $false }
    $sounds = $settings['attention']['sounds']
    if ($sounds -isnot [System.Collections.IDictionary]) { return $false }
    $generatedRoot = [IO.Path]::GetFullPath((Join-Path $NotifyRoot 'sounds'))
    $generatedRoot = $generatedRoot.TrimEnd([char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)) + [IO.Path]::DirectorySeparatorChar
    $matches = 0
    foreach ($key in @('done', 'permission', 'question', 'error', 'subagent_done')) {
        if (-not $sounds.Contains($key)) { continue }
        try {
            $fullPath = [IO.Path]::GetFullPath([string]$sounds[$key])
            if ($fullPath.StartsWith($generatedRoot, [StringComparison]::OrdinalIgnoreCase)) { $matches++ }
        } catch { }
    }
    return $matches -ge 1
}

function Read-FleetNotifyHistory([string]$Root) {
    $data = Read-FleetNotifyJson (Join-Path $Root 'history.json')
    $files = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $data -and $data -is [System.Collections.IDictionary] -and
        $data.Contains('Files') -and $data['Files'] -is [System.Collections.IDictionary]) {
        foreach ($key in @($data['Files'].Keys)) {
            if ([string]::IsNullOrWhiteSpace([string]$key)) { continue }
            $files[(ConvertTo-FleetNotifyPathKey ([string]$key))] = $data['Files'][$key]
        }
    }
    [pscustomobject]@{ Files = $files }
}

function Write-FleetNotifyHistory([string]$Root, $History) {
    $path = Join-Path $Root 'history.json'
    $files = [ordered]@{}
    foreach ($key in @($History.Files.Keys)) { $files[$key] = $History.Files[$key] }
    if ($files.Count -eq 0) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        return
    }
    Write-FleetNotifyJson $path ([ordered]@{ Files = $files })
}

function Get-FleetNotifyPreservedAttention($Attention, [string]$NotifyRoot = '') {
    $preserved = [ordered]@{}
    if ($Attention -isnot [System.Collections.IDictionary]) { return $preserved }
    foreach ($key in @('enabled', 'notifications', 'sound', 'volume')) {
        if (-not $Attention.Contains($key)) { continue }
        if ($key -eq 'volume' -or -not [bool]$Attention[$key]) { $preserved[$key] = $Attention[$key] }
    }
    if ($Attention.Contains('sounds') -and $Attention['sounds'] -is [System.Collections.IDictionary]) {
        $generatedRoot = ''
        if (-not [string]::IsNullOrWhiteSpace($NotifyRoot)) {
            $generatedRoot = [IO.Path]::GetFullPath((Join-Path $NotifyRoot 'sounds'))
            $generatedRoot = $generatedRoot.TrimEnd([char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)) + [IO.Path]::DirectorySeparatorChar
        }
        $preservedSounds = [ordered]@{}
        foreach ($soundKey in @($Attention['sounds'].Keys)) {
            $value = [string]$Attention['sounds'][$soundKey]
            $isFleet = $false
            if (-not [string]::IsNullOrWhiteSpace($generatedRoot)) {
                try {
                    $fullPath = [IO.Path]::GetFullPath($value)
                    $isFleet = $fullPath.StartsWith($generatedRoot, [StringComparison]::OrdinalIgnoreCase)
                } catch { }
            }
            if (-not $isFleet) { $preservedSounds[$soundKey] = $value }
        }
        if ($preservedSounds.Count -gt 0) { $preserved['sounds'] = $preservedSounds }
    }
    $preserved
}

function Install-FleetNotifyHooks([string]$InstallRoot, [string]$ConfigRoot = '', [string]$Profile = '', [switch]$IgnoreEnvironment, [switch]$DryRun) {
    $root = Get-FleetNotifyRoot $InstallRoot
    $notify = Join-Path $root 'FleetNotify.ps1'
    $wrapper = Join-Path $root 'FleetNotifyAntigravity.ps1'
    if (-not (Test-Path -LiteralPath $notify -PathType Leaf)) { throw "The notification script is missing: $notify" }
    if (-not (Test-Path -LiteralPath $wrapper -PathType Leaf)) { throw "The Antigravity notification wrapper is missing: $wrapper" }
    $powerShell = Get-FleetNotifyPowerShellPath $InstallRoot $Profile
    $backupRoot = Join-Path $root ('backups/' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))
    $receiptPath = Join-Path $root 'install.json'
    $history = Read-FleetNotifyHistory $root
    $existing = Read-FleetNotifyJson $receiptPath
    $existingByPath = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $existing) {
        foreach ($entry in @($existing['Files'])) {
            $entryPath = [string]$entry['Path']
            if ([string]::IsNullOrWhiteSpace($entryPath)) { continue }
            $existingByPath[(ConvertTo-FleetNotifyPathKey $entryPath)] = $entry
        }
    }
    $matrixPath = Join-Path $root 'notifications.json'
    $matrix = Read-FleetNotifyJson $matrixPath
    if ($null -eq $matrix -or $matrix -isnot [System.Collections.IDictionary]) {
        throw 'The notification matrix must be a JSON object.'
    }
    $matrixEvents = $matrix['Events']
    $matrixTones = $matrix['Tones']
    if ($matrixEvents -isnot [System.Collections.IDictionary] -or $matrixTones -isnot [System.Collections.IDictionary]) {
        throw 'The notification matrix is missing Events or Tones.'
    }
    foreach ($eventName in Get-FleetNotifyEventNames) {
        if (-not $matrixEvents.Contains($eventName)) { throw "The notification matrix is missing an event: $eventName" }
        $value = $matrixEvents[$eventName]
        if ($value -is [string]) {
            if ([string]::IsNullOrWhiteSpace($value)) { throw "The notification matrix has an empty event: $eventName" }
            continue
        }
        if (-not (Test-FleetNotifyNotes $value)) {
            throw "The notification matrix has an invalid event: $eventName"
        }
    }
    $localPath = Join-Path $root 'notifications.local.json'
    $localData = $null
    if (Test-Path -LiteralPath $localPath -PathType Leaf) {
        $localData = Read-FleetNotifyJson $localPath
        if ($null -ne $localData -and $localData -isnot [System.Collections.IDictionary]) {
            throw 'The notification local override must be a JSON object.'
        }
    }
    $mutedByFleet = $null -ne $localData -and (
        ($localData.Contains('muted') -and [bool]$localData['muted']) -or
        ($localData.Contains('OpenCodeMuted') -and [bool]$localData['OpenCodeMuted'])
    )
    $targets = @(
        [pscustomobject]@{ Name = 'Claude'; Path = (Get-FleetNotifyClaudePath $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment) }
        [pscustomobject]@{ Name = 'Codex'; Path = (Get-FleetNotifyCodexPath $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment) }
        [pscustomobject]@{ Name = 'Antigravity'; Path = (Get-FleetNotifyAntigravityPath $ConfigRoot) }
        [pscustomobject]@{ Name = 'OpenCode'; Path = (Get-FleetNotifyOpenCodePath $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment) }
    )
    foreach ($target in $targets) {
        $targetDirectory = Split-Path -Parent $target.Path
        if (-not $DryRun -and -not [string]::IsNullOrWhiteSpace($targetDirectory)) { [void][IO.Directory]::CreateDirectory($targetDirectory) }
        if (Test-Path -LiteralPath $target.Path -PathType Container) { throw "The notification config is a directory: $($target.Path)" }
        if (Test-Path -LiteralPath $target.Path -PathType Leaf) {
            $item = Get-Item -LiteralPath $target.Path -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReadOnly) { throw "The notification config is read-only: $($target.Path)" }
            $existingConfig = Read-FleetNotifyJson $target.Path
            if ($null -ne $existingConfig -and $existingConfig -isnot [System.Collections.IDictionary]) {
                throw "The notification config must be a JSON object: $($target.Path)"
            }
            if (-not $DryRun -and -not [FleetNotifyPath]::CanReplace($target.Path)) {
                throw "The notification config cannot be replaced now: $($target.Path)"
            }
        }
        if (-not $DryRun -and -not [string]::IsNullOrWhiteSpace($targetDirectory)) {
            $probe = Join-Path $targetDirectory ('.fleet-notify-probe-' + [Guid]::NewGuid().ToString('n'))
            try { [IO.File]::WriteAllText($probe, '') } finally { if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe -Force } }
        }
    }
    if (-not $DryRun) { Prepare-FleetNotifyDefaults $root }
    $openCodeSounds = Get-FleetNotifyOpenCodeSounds $root -DryRun:$DryRun
    $targetPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($target in $targets) { [void]$targetPaths.Add((ConvertTo-FleetNotifyPathKey $target.Path)) }
    $files = [Collections.Generic.List[object]]::new()
    foreach ($entry in @($existingByPath.Values)) {
        $entryPath = [string]$entry['Path']
        if ([string]::IsNullOrWhiteSpace($entryPath)) { continue }
        if (-not $targetPaths.Contains((ConvertTo-FleetNotifyPathKey $entryPath))) { $files.Add($entry) }
    }
    foreach ($target in $targets) {
        $targetKey = ConvertTo-FleetNotifyPathKey $target.Path
        $currentHash = Get-FleetNotifyFileHash $target.Path
        $existingEntry = $existingByPath[$targetKey]
        $historyEntry = if ($history.Files.ContainsKey($targetKey)) { $history.Files[$targetKey] } else { $null }
        $changed = $false
        if ($null -ne $existingEntry) {
            $backup = [string]$existingEntry['Backup']
            $changed = [bool]$existingEntry['Changed'] -or ($currentHash -ne [string]$existingEntry['Hash'])
        } else {
            $backup = if ($DryRun) { $null } else { Backup-FleetNotifyFile $target.Path $backupRoot }
        }
        $noReceiptContaminated = if ($null -eq $existingEntry) {
            if ($null -ne $historyEntry) { $true }
            elseif ($target.Name -eq 'OpenCode') { Test-FleetNotifyOpenCodeFleetState $target.Path $root }
            else { Test-FleetNotifyFileHasFleetHooks $target.Path $target.Name }
        } else { $false }
        if ($noReceiptContaminated) { $changed = $true }
        $currentAttention = $null
        if ($target.Name -eq 'OpenCode' -and (Test-Path -LiteralPath $target.Path -PathType Leaf)) {
            $currentSettings = Read-FleetNotifyJson $target.Path
            if ($null -ne $currentSettings -and $currentSettings.Contains('attention') -and $currentSettings['attention'] -is [System.Collections.IDictionary]) {
                $currentAttention = $currentSettings['attention']
            }
        }
        $originalAttention = $null
        $originalKnown = $false
        if ($target.Name -eq 'OpenCode') {
            if ($null -ne $existingEntry -and $existingEntry.Contains('OriginalAttention')) {
                $originalAttention = $existingEntry['OriginalAttention']
                $originalKnown = $true
            } elseif ($null -ne $historyEntry -and $historyEntry -is [System.Collections.IDictionary] -and
                $historyEntry.Contains('OriginalAttention')) {
                $originalAttention = $historyEntry['OriginalAttention']
                $originalKnown = $true
            } elseif ($null -ne $currentAttention -and -not $noReceiptContaminated) {
                $originalAttention = $currentAttention
                $originalKnown = $true
            }
            if ($noReceiptContaminated -and -not $originalKnown) {
                $originalAttention = Get-FleetNotifyPreservedAttention $currentAttention $root
            }
            $priorEntry = if ($null -ne $existingEntry) {
                $existingEntry
            } elseif ($null -ne $historyEntry -and $historyEntry -is [System.Collections.IDictionary] -and
                $historyEntry.Contains('InstalledAttention') -and $null -ne $historyEntry['InstalledAttention']) {
                $historyEntry
            } else { $null }
            if ($null -ne $priorEntry -and $priorEntry.Contains('InstalledAttention') -and $null -ne $currentAttention) {
                $previousInstalled = $priorEntry['InstalledAttention']
                if ($previousInstalled -is [System.Collections.IDictionary]) {
                    if ($null -eq $originalAttention) { $originalAttention = [ordered]@{} }
                    foreach ($key in @('enabled', 'notifications', 'sound', 'volume')) {
                        if ($key -eq 'sound' -and $mutedByFleet -and $currentAttention.Contains('sound') -and -not [bool]$currentAttention['sound']) { continue }
                        if ($previousInstalled.Contains($key) -and $currentAttention.Contains($key) -and [string]$currentAttention[$key] -cne [string]$previousInstalled[$key]) {
                            $originalAttention[$key] = $currentAttention[$key]
                        }
                    }
                    $previousSounds = if ($previousInstalled.Contains('sounds') -and $previousInstalled['sounds'] -is [System.Collections.IDictionary]) { $previousInstalled['sounds'] } else { [ordered]@{} }
                    $currentSounds = if ($currentAttention.Contains('sounds') -and $currentAttention['sounds'] -is [System.Collections.IDictionary]) { $currentAttention['sounds'] } else { [ordered]@{} }
                    $originalSounds = if ($originalAttention.Contains('sounds') -and $originalAttention['sounds'] -is [System.Collections.IDictionary]) { $originalAttention['sounds'] } else { [ordered]@{} }
                    foreach ($key in @('done', 'permission', 'question', 'error', 'subagent_done')) {
                        if ($previousSounds.Contains($key) -and $currentSounds.Contains($key) -and [string]$currentSounds[$key] -cne [string]$previousSounds[$key]) {
                            $originalSounds[$key] = $currentSounds[$key]
                        }
                    }
                    if ($originalSounds.Count -gt 0 -or $originalAttention.Contains('sounds')) {
                        $originalAttention['sounds'] = $originalSounds
                    }
                }
            }
            $mutedPath = if ($null -ne $localData -and $localData -is [System.Collections.IDictionary] -and $localData.Contains('OpenCodeMutedPath')) { [string]$localData['OpenCodeMutedPath'] } else { '' }
            $markerMatchesTarget = -not [string]::IsNullOrWhiteSpace($mutedPath) -and
                (ConvertTo-FleetNotifyPathKey $mutedPath) -ieq (ConvertTo-FleetNotifyPathKey $target.Path)
            $fleetCreatedFile = $noReceiptContaminated -or ($null -ne $existingEntry -and [string]::IsNullOrWhiteSpace([string]$existingEntry['Backup']))
            if ($target.Name -eq 'OpenCode' -and -not $fleetCreatedFile -and $markerMatchesTarget -and
                $null -ne $localData -and $localData.Contains('OpenCodeMutedOriginal')) {
                if ($null -eq $originalAttention) { $originalAttention = [ordered]@{} }
                $originalAttention['sound'] = [bool]$localData['OpenCodeMutedOriginal']
            }
        }
        switch ($target.Name) {
            'Claude' { [void](Install-FleetNotifyClaude $target.Path $powerShell $notify -DryRun:$DryRun) }
            'Codex' { [void](Install-FleetNotifyCodex $target.Path $powerShell $notify -DryRun:$DryRun) }
            'Antigravity' { [void](Install-FleetNotifyAntigravity $target.Path $powerShell $wrapper -DryRun:$DryRun) }
            'OpenCode' { [void](Install-FleetNotifyOpenCode $target.Path $root $openCodeSounds -DryRun:$DryRun) }
        }
        $installedAttention = $null
        if ($target.Name -eq 'OpenCode') {
            $installedSettings = Read-FleetNotifyJson $target.Path
            if ($null -ne $installedSettings -and $installedSettings.Contains('attention') -and $installedSettings['attention'] -is [System.Collections.IDictionary]) {
                $installedAttention = $installedSettings['attention']
            }
        }
        $files.Add([ordered]@{
            Client = $target.Name
            Path = if ($DryRun) { $target.Path } else { ConvertTo-FleetNotifyPathKey $target.Path }
            Backup = $backup
            Changed = $changed
            OriginalAttention = $originalAttention
            InstalledAttention = $installedAttention
            Hash = if ($DryRun) { '' } else { Get-FleetNotifyFileHash $target.Path }
        })
        if (-not $DryRun) {
            $history.Files[$targetKey] = [ordered]@{
                Client = $target.Name
                OriginalAttention = $originalAttention
                InstalledAttention = $installedAttention
                InstalledAtUtc = [DateTime]::UtcNow.ToString('o')
            }
        }
    }
    $receipt = [ordered]@{
        InstalledAtUtc = [DateTime]::UtcNow.ToString('o')
        InstallRoot = $InstallRoot
        Files = $files.ToArray()
    }
    if (-not $DryRun) {
        Write-FleetNotifyJson (Join-Path $root 'install.json') $receipt
        try { Write-FleetNotifyHistory $root $history } catch { }
        if ($mutedByFleet) {
            try {
                $newOpenCodePath = @($targets | Where-Object { $_.Name -ceq 'OpenCode' })[0].Path
                $currentLocal = Read-FleetNotifyJson $localPath
                $oldPath = if ($currentLocal -is [System.Collections.IDictionary] -and $currentLocal.Contains('OpenCodeMutedPath')) { [string]$currentLocal['OpenCodeMutedPath'] } else { '' }
                if (-not [string]::IsNullOrWhiteSpace($oldPath) -and
                    (ConvertTo-FleetNotifyPathKey $oldPath) -ine (ConvertTo-FleetNotifyPathKey $newOpenCodePath) -and
                    (Test-Path -LiteralPath $oldPath -PathType Leaf)) {
                    [void](Set-FleetNotifyOpenCodeMuted $InstallRoot $false -ConfigRoot $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment -PreferPath $oldPath)
                }
                [void](Set-FleetNotifyOpenCodeMuted $InstallRoot $true -ConfigRoot $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment -PreferPath $newOpenCodePath)
            } catch { }
        }
    }
    [pscustomobject]@{ Result = if ($DryRun) { 'planned' } else { 'installed' }; Files = $files.ToArray(); Conflicts = @(Get-FleetNotifyConflicts $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment) }
}

function Remove-FleetNotifyOpenCodeSettings([string]$Path, $OriginalAttention, $InstalledAttention, [switch]$DryRun) {
    $settings = Read-FleetNotifyJson $Path
    if ($null -eq $settings -or -not $settings.Contains('attention') -or $settings['attention'] -isnot [System.Collections.IDictionary]) { return $false }
    $attention = $settings['attention']
    $original = if ($OriginalAttention -is [System.Collections.IDictionary]) { $OriginalAttention } else { [ordered]@{} }
    $installed = if ($InstalledAttention -is [System.Collections.IDictionary]) { $InstalledAttention } else { [ordered]@{} }
    foreach ($key in @('enabled', 'notifications', 'sound', 'volume')) {
        if (-not $installed.Contains($key) -or -not $attention.Contains($key)) { continue }
        if ([string]$attention[$key] -cne [string]$installed[$key]) { continue }
        if ($original.Contains($key)) { $attention[$key] = $original[$key] } else { $attention.Remove($key) }
    }
    $installedSounds = if ($installed.Contains('sounds') -and $installed['sounds'] -is [System.Collections.IDictionary]) { $installed['sounds'] } else { [ordered]@{} }
    $originalSounds = if ($original.Contains('sounds') -and $original['sounds'] -is [System.Collections.IDictionary]) { $original['sounds'] } else { [ordered]@{} }
    $sounds = if ($attention.Contains('sounds') -and $attention['sounds'] -is [System.Collections.IDictionary]) { $attention['sounds'] } else { [ordered]@{} }
    $fleetSounds = @($installedSounds.Values | ForEach-Object { ConvertTo-FleetNotifyPathKey ([string]$_) })
    foreach ($key in @('done', 'permission', 'question', 'error', 'subagent_done')) {
        if (-not $installedSounds.Contains($key) -or -not $sounds.Contains($key)) { continue }
        if ([string]$sounds[$key] -ine [string]$installedSounds[$key]) { continue }
        if ($originalSounds.Contains($key)) {
            $originalValue = [string]$originalSounds[$key]
            if ((ConvertTo-FleetNotifyPathKey $originalValue) -ieq (ConvertTo-FleetNotifyPathKey ([string]$installedSounds[$key]))) { $sounds[$key] = $originalValue }
            elseif ($fleetSounds -contains (ConvertTo-FleetNotifyPathKey $originalValue)) { $sounds.Remove($key) }
            else { $sounds[$key] = $originalValue }
        } else {
            $sounds.Remove($key)
        }
    }
    if ($sounds.Count -gt 0) { $attention['sounds'] = $sounds } else { $attention.Remove('sounds') }
    if ($attention.Count -eq 0) { $settings.Remove('attention') }
    if (-not $DryRun) { Write-FleetNotifyJson $Path $settings }
    return $true
}

function Test-FleetNotifyFileHasFleetHooks([string]$Path, [string]$Client, [string[]]$FleetPaths = @()) {
    try {
        $text = [IO.File]::ReadAllText($Path)
        if ($text -match 'FleetNotify(\.ps1|Antigravity\.ps1)') { return $true }
        if ($Client -eq 'OpenCode') {
            $settings = Read-FleetNotifyJson $Path
            if ($null -ne $settings -and $settings.Contains('attention') -and $settings['attention'] -is [System.Collections.IDictionary]) {
                $sounds = $settings['attention']['sounds']
                if ($sounds -is [System.Collections.IDictionary]) {
                    $fleetKeys = @($FleetPaths | ForEach-Object { ConvertTo-FleetNotifyPathKey $_ })
                    foreach ($key in @('done', 'permission', 'question', 'error', 'subagent_done')) {
                        if (-not $sounds.Contains($key)) { continue }
                        $value = [string]$sounds[$key]
                        if ($fleetKeys.Count -gt 0) {
                            if ($fleetKeys -contains (ConvertTo-FleetNotifyPathKey $value)) { return $true }
                        } elseif ($value -match '\\Media\\|\\notifications\\sounds\\') {
                            return $true
                        }
                    }
                }
            }
        }
    } catch { }
    return $false
}

function Uninstall-FleetNotifyHooks([string]$InstallRoot, [string]$ConfigRoot = '', [switch]$IgnoreEnvironment, [switch]$DryRun) {
    $root = Get-FleetNotifyRoot $InstallRoot
    $localPath = Join-Path $root 'notifications.local.json'
    $localData = try { Read-FleetNotifyJson $localPath } catch { $null }
    $mutedByFleet = $null -ne $localData -and $localData -is [System.Collections.IDictionary] -and (
        ($localData.Contains('muted') -and [bool]$localData['muted']) -or
        ($localData.Contains('OpenCodeMuted') -and [bool]$localData['OpenCodeMuted'])
    )
    if (-not $DryRun -and $mutedByFleet) {
        try { [void](Set-FleetNotifyOpenCodeMuted $InstallRoot $false -ConfigRoot $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment) } catch { }
    }
    $receiptPath = Join-Path $root 'install.json'
    $receipt = Read-FleetNotifyJson $receiptPath
    $history = Read-FleetNotifyHistory $root
    $receiptFiles = [Collections.Generic.List[object]]::new()
    $knownPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $receipt -and $receipt['Files'] -is [Array]) {
        foreach ($file in @($receipt['Files'])) {
            $receiptFiles.Add($file)
            $filePath = [string]$file['Path']
            if (-not [string]::IsNullOrWhiteSpace($filePath)) { [void]$knownPaths.Add((ConvertTo-FleetNotifyPathKey $filePath)) }
        }
    }
    foreach ($key in @($history.Files.Keys)) {
        $keyPath = ConvertTo-FleetNotifyPathKey ([string]$key)
        if ($knownPaths.Contains($keyPath)) { continue }
        $entry = $history.Files[$key]
        if ($entry -isnot [System.Collections.IDictionary]) { continue }
        $receiptFiles.Add([ordered]@{
            Client = [string]$entry['Client']
            Path = $keyPath
            Backup = ''
            Changed = $true
            Hash = ''
            OriginalAttention = $entry['OriginalAttention']
            InstalledAttention = $entry['InstalledAttention']
        })
        [void]$knownPaths.Add($keyPath)
    }
    if ($receiptFiles.Count -eq 0) {
        return [pscustomobject]@{ Result = 'not-installed'; Files = @() }
    }
    $results = [Collections.Generic.List[object]]::new()
    foreach ($file in $receiptFiles) {
        $path = [string]$file['Path']
        $pathKey = ConvertTo-FleetNotifyPathKey $path
        $backup = [string]$file['Backup']
        $installedHash = [string]$file['Hash']
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            $results.Add([pscustomobject]@{ Path = $path; Result = 'missing' })
            [void]$history.Files.Remove($pathKey)
            continue
        }
        $changed = [bool]$file['Changed']
        $currentHash = Get-FleetNotifyFileHash $path
        $backupExists = -not [string]::IsNullOrWhiteSpace($backup) -and (Test-Path -LiteralPath $backup -PathType Leaf)
        $backupValid = $true
        if (-not [string]::IsNullOrWhiteSpace($backup) -and $backupExists) {
            try {
                $backupData = Read-FleetNotifyJson $backup
                if ($null -eq $backupData -or $backupData -isnot [System.Collections.IDictionary]) { $backupValid = $false }
            } catch { $backupValid = $false }
        }
        $fleetPaths = @()
        if ($file['InstalledAttention'] -is [System.Collections.IDictionary] -and
            $file['InstalledAttention'].Contains('sounds') -and
            $file['InstalledAttention']['sounds'] -is [System.Collections.IDictionary]) {
            $fleetPaths = @($file['InstalledAttention']['sounds'].Values | ForEach-Object { [string]$_ })
        }
        $restore = $currentHash -eq $installedHash -and -not $changed -and ([string]::IsNullOrWhiteSpace($backup) -or $backupExists)
        if ($restore -and (-not $backupValid -or (Test-FleetNotifyFileHasFleetHooks $backup ([string]$file['Client']) $fleetPaths))) {
            $restore = $false
        }
        if ($restore) {
            if (-not $DryRun) {
                for ($attempt = 1; ; $attempt++) {
                    try {
                        if ([string]::IsNullOrWhiteSpace($backup)) { Remove-Item -LiteralPath $path -Force }
                        else { Copy-Item -LiteralPath $backup -Destination $path -Force }
                        break
                    } catch [UnauthorizedAccessException], [IO.IOException] {
                        if ($attempt -ge 40) { throw }
                        Start-Sleep -Milliseconds 25
                    }
                }
            }
            $results.Add([pscustomobject]@{ Path = $path; Result = if ($DryRun) { 'would-restore' } else { 'restored' } })
            if (-not $DryRun) { [void]$history.Files.Remove($pathKey) }
            continue
        }
        $missingBackup = $currentHash -eq $installedHash -and -not $changed -and -not [string]::IsNullOrWhiteSpace($backup) -and -not $backupExists
        $removed = if ($missingBackup) { 'backup-missing' } elseif ($DryRun) { 'would-remove-hooks' } else { 'hooks-removed' }
        switch ([string]$file['Client']) {
            'Claude' {
                $settings = Read-FleetNotifyJson $path
                if ($null -ne $settings -and $settings.Contains('hooks') -and $settings['hooks'] -is [System.Collections.IDictionary]) {
                    $hooks = $settings['hooks']
                    foreach ($event in @('Stop', 'Notification', 'StopFailure')) {
                        if ($hooks.Contains($event)) {
                            $hooks[$event] = @(Remove-FleetNotifyHandlers $hooks[$event])
                            if (@($hooks[$event]).Count -eq 0) { $hooks.Remove($event) }
                        }
                    }
                    if ($hooks.Count -eq 0) { $settings.Remove('hooks') }
                    if (-not $DryRun) { Write-FleetNotifyJson $path $settings }
                }
                $results.Add([pscustomobject]@{ Path = $path; Result = $removed })
            }
            'Codex' {
                $settings = Read-FleetNotifyJson $path
                if ($null -ne $settings -and $settings.Contains('hooks') -and $settings['hooks'] -is [System.Collections.IDictionary]) {
                    $hooks = $settings['hooks']
                    foreach ($event in @('Stop', 'PermissionRequest')) {
                        if ($hooks.Contains($event)) {
                            $hooks[$event] = @(Remove-FleetNotifyHandlers $hooks[$event])
                            if (@($hooks[$event]).Count -eq 0) { $hooks.Remove($event) }
                        }
                    }
                    if ($hooks.Count -eq 0) { $settings.Remove('hooks') }
                    if (-not $DryRun) { Write-FleetNotifyJson $path $settings }
                }
                $results.Add([pscustomobject]@{ Path = $path; Result = $removed })
            }
            'Antigravity' {
                $settings = Read-FleetNotifyJson $path
                if ($null -ne $settings -and $settings.Contains('fleet-notify')) {
                    $settings.Remove('fleet-notify')
                    if (-not $DryRun) { Write-FleetNotifyJson $path $settings }
                }
                $results.Add([pscustomobject]@{ Path = $path; Result = $removed })
            }
            'OpenCode' {
                if (Remove-FleetNotifyOpenCodeSettings $path $file['OriginalAttention'] $file['InstalledAttention'] -DryRun:$DryRun) {
                    $results.Add([pscustomobject]@{ Path = $path; Result = $removed })
                    if (-not $DryRun -and [string]::IsNullOrWhiteSpace($backup) -and (Test-Path -LiteralPath $path -PathType Leaf)) {
                        $remainingSettings = try { Read-FleetNotifyJson $path } catch { $null }
                        if ($remainingSettings -is [System.Collections.IDictionary]) {
                            $remainingKeys = @($remainingSettings.Keys)
                            if ($remainingKeys.Count -eq 0 -or ($remainingKeys.Count -eq 1 -and [string]$remainingKeys[0] -ceq '$schema')) {
                                Remove-Item -LiteralPath $path -Force
                            }
                        }
                    }
                } else {
                    $results.Add([pscustomobject]@{ Path = $path; Result = 'kept-changed' })
                }
            }
            default {
                $results.Add([pscustomobject]@{ Path = $path; Result = 'kept-changed' })
            }
        }
        $last = $results[$results.Count - 1]
        if (-not $DryRun -and $last.Path -ceq $path -and $last.Result -cne 'kept-changed') {
            [void]$history.Files.Remove($pathKey)
        }
    }
    if (-not $DryRun) { try { Write-FleetNotifyHistory $root $history } catch { } }
    $remaining = @($results | Where-Object { $_.Result -in @('kept-changed', 'backup-missing') })
    if (-not $DryRun -and $remaining.Count -eq 0) { Remove-Item -LiteralPath $receiptPath -Force -ErrorAction SilentlyContinue }
    $overall = if ($DryRun) { 'planned' } elseif ($remaining.Count -gt 0) { 'partial' } else { 'uninstalled' }
    [pscustomobject]@{ Result = $overall; Files = $results.ToArray() }
}

function Test-FleetNotifyOpenCodeInstalled([string]$Path, [string]$InstallRoot) {
    $settings = Read-FleetNotifyJson $Path
    if ($null -eq $settings -or $settings -isnot [System.Collections.IDictionary] -or -not $settings.Contains('attention') -or $settings['attention'] -isnot [System.Collections.IDictionary]) { return $false }
    $sounds = $settings['attention']['sounds']
    if ($sounds -isnot [System.Collections.IDictionary]) { return $false }
    $root = Get-FleetNotifyRoot $InstallRoot
    $expected = $null
    $hasReceiptEntry = $false
    $receipt = Read-FleetNotifyJson (Join-Path $root 'install.json')
    if ($null -ne $receipt -and $receipt['Files']) {
        $fullPath = ConvertTo-FleetNotifyPathKey $Path
        $entry = @($receipt['Files'] | Where-Object {
            -not [string]::IsNullOrWhiteSpace([string]$_['Path']) -and (ConvertTo-FleetNotifyPathKey ([string]$_['Path'])) -ieq $fullPath
        })[0]
        if ($null -ne $entry) {
            $hasReceiptEntry = $true
            if ($entry['InstalledAttention'] -is [System.Collections.IDictionary] -and $entry['InstalledAttention'].Contains('sounds')) {
                $expected = $entry['InstalledAttention']['sounds']
            }
        }
    }
    if ($null -eq $expected) {
        $history = Read-FleetNotifyHistory $root
        $pathKey = ConvertTo-FleetNotifyPathKey $Path
        if ($history.Files.ContainsKey($pathKey)) {
            $historyEntry = $history.Files[$pathKey]
            if ($historyEntry -is [System.Collections.IDictionary] -and $historyEntry.Contains('InstalledAttention') -and
                $historyEntry['InstalledAttention'] -is [System.Collections.IDictionary] -and $historyEntry['InstalledAttention'].Contains('sounds')) {
                $expected = $historyEntry['InstalledAttention']['sounds']
            }
        }
    }
    if ($null -eq $expected) {
        try { $expected = Get-FleetNotifyOpenCodeSounds $root -DryRun } catch { $expected = $null }
    }
    if ($null -eq $expected) { return $false }
    $matches = 0
    foreach ($key in @('done', 'permission', 'question', 'error', 'subagent_done')) {
        if ($expected.Contains($key) -and $sounds.Contains($key) -and
            (ConvertTo-FleetNotifyPathKey ([string]$sounds[$key])) -ieq (ConvertTo-FleetNotifyPathKey ([string]$expected[$key]))) {
            $matches++
        }
    }
    return $matches -ge $(if ($hasReceiptEntry) { 3 } else { 5 })
}

function Get-FleetNotifyStatus([string]$InstallRoot, [string]$ConfigRoot = '', [switch]$IgnoreEnvironment) {
    $root = Get-FleetNotifyRoot $InstallRoot
    $local = Read-FleetNotifyJson (Join-Path $root 'notifications.local.json')
    if ($null -ne $local -and $local -isnot [System.Collections.IDictionary]) { throw 'The notification local override must be a JSON object.' }
    $muted = (Test-Path -LiteralPath (Join-Path $root 'mute')) -or ($null -ne $local -and $local.Contains('muted') -and [bool]$local['muted'])
    $installed = Test-Path -LiteralPath (Join-Path $root 'install.json')
    $hooks = [ordered]@{
        Claude = $false
        Codex = $false
        Antigravity = $false
        OpenCode = $false
    }
    $hooks.Claude = Test-FleetNotifySettings (Get-FleetNotifyClaudePath $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment) @('Stop', 'Notification', 'StopFailure')
    $hooks.Codex = Test-FleetNotifySettings (Get-FleetNotifyCodexPath $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment) @('Stop', 'PermissionRequest')
    $antigravity = Read-FleetNotifyJson (Get-FleetNotifyAntigravityPath $ConfigRoot)
    if ($null -ne $antigravity) { $hooks.Antigravity = $antigravity.Contains('fleet-notify') }
    $hooks.OpenCode = Test-FleetNotifyOpenCodeInstalled (Get-FleetNotifyOpenCodePath $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment) $InstallRoot
    $log = @()
    $logPath = Join-Path $root 'notify.log'
    if (Test-Path -LiteralPath $logPath -PathType Leaf) { $log = @(Get-Content -LiteralPath $logPath -Tail 20) }
    [pscustomobject]@{
        Root = $root
        Installed = $installed
        Muted = $muted
        Hooks = [pscustomobject]$hooks
        Conflicts = @(Get-FleetNotifyConflicts $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment)
        Log = $log
    }
}

function Get-FleetNotifyOpenCodeEntry([string]$InstallRoot, [string]$PreferredPath = '') {
    $root = Get-FleetNotifyRoot $InstallRoot
    $entries = [Collections.Generic.List[object]]::new()
    $receipt = Read-FleetNotifyJson (Join-Path $root 'install.json')
    if ($null -ne $receipt -and $receipt['Files'] -is [Array]) {
        foreach ($entry in @($receipt['Files'])) {
            if ($entry -is [System.Collections.IDictionary] -and [string]$entry['Client'] -ceq 'OpenCode') { $entries.Add($entry) }
        }
    }
    $preferredKey = if ([string]::IsNullOrWhiteSpace($PreferredPath)) { '' } else { ConvertTo-FleetNotifyPathKey $PreferredPath }
    if (-not [string]::IsNullOrWhiteSpace($preferredKey)) {
        foreach ($entry in $entries) {
            if ((ConvertTo-FleetNotifyPathKey ([string]$entry['Path'])) -ieq $preferredKey) { return $entry }
        }
        $history = Read-FleetNotifyHistory $root
        if ($history.Files.ContainsKey($preferredKey)) {
            $historyEntry = $history.Files[$preferredKey]
            if ($historyEntry -is [System.Collections.IDictionary]) {
                return [ordered]@{
                    Path = $preferredKey
                    Client = 'OpenCode'
                    OriginalAttention = $historyEntry['OriginalAttention']
                    InstalledAttention = $historyEntry['InstalledAttention']
                }
            }
        }
    }
    if ($entries.Count -eq 0) {
        $history = Read-FleetNotifyHistory $root
        foreach ($key in @($history.Files.Keys)) {
            $entry = $history.Files[$key]
            if ($entry -is [System.Collections.IDictionary] -and [string]$entry['Client'] -ceq 'OpenCode') {
                $entries.Add([ordered]@{
                    Path = [string]$key
                    Client = 'OpenCode'
                    OriginalAttention = $entry['OriginalAttention']
                    InstalledAttention = $entry['InstalledAttention']
                })
            }
        }
    }
    if ($entries.Count -eq 0) { return $null }
    if (-not [string]::IsNullOrWhiteSpace($preferredKey)) {
        foreach ($entry in $entries) {
            if ((ConvertTo-FleetNotifyPathKey ([string]$entry['Path'])) -ieq $preferredKey) { return $entry }
        }
    }
    $entries[$entries.Count - 1]
}

function Clear-FleetNotifyOpenCodeMuteState($Local, [string]$LocalPath) {
    $changed = $false
    foreach ($key in @('OpenCodeMuted', 'OpenCodeMutedPath', 'OpenCodeMutedOriginal')) {
        if ($Local.Contains($key)) { $Local.Remove($key); $changed = $true }
    }
    if ($changed) { Write-FleetNotifyJson $LocalPath $Local }
}

function Set-FleetNotifyOpenCodeMuted([string]$InstallRoot, [bool]$Muted, [string]$ConfigRoot = '', [switch]$IgnoreEnvironment, [string]$PreferPath = '') {
    $root = Get-FleetNotifyRoot $InstallRoot
    $localPath = Join-Path $root 'notifications.local.json'
    $local = Read-FleetNotifyJson $localPath
    if ($null -ne $local -and $local -isnot [System.Collections.IDictionary]) { throw 'The notification local override must be a JSON object.' }
    if ($null -eq $local) { $local = [ordered]@{} }
    $wasMuted = $local.Contains('OpenCodeMuted') -and [bool]$local['OpenCodeMuted']
    $preferredPath = if (-not [string]::IsNullOrWhiteSpace($PreferPath)) {
        $PreferPath
    } elseif ($local.Contains('OpenCodeMutedPath')) {
        [string]$local['OpenCodeMutedPath']
    } else {
        Get-FleetNotifyOpenCodePath $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment
    }
    $entry = Get-FleetNotifyOpenCodeEntry $InstallRoot $preferredPath
    $path = if ($null -ne $entry -and -not [string]::IsNullOrWhiteSpace([string]$entry['Path'])) { [string]$entry['Path'] } else { $preferredPath }
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path -PathType Leaf)) {
        if (-not $Muted) { Clear-FleetNotifyOpenCodeMuteState $local $localPath }
        return 'not-installed'
    }
    $settings = Read-FleetNotifyJson $path
    if ($null -eq $settings -or $settings -isnot [System.Collections.IDictionary] -or
        -not $settings.Contains('attention') -or $settings['attention'] -isnot [System.Collections.IDictionary]) {
        if (-not $Muted) { Clear-FleetNotifyOpenCodeMuteState $local $localPath }
        return 'kept-changed'
    }
    $attention = $settings['attention']
    if ($Muted) {
        if ($attention.Contains('sound') -and [bool]$attention['sound']) {
            $attention['sound'] = $false
            $local['OpenCodeMuted'] = $true
            $local['OpenCodeMutedPath'] = $path
            $restore = $true
            if ($null -ne $entry -and $entry['OriginalAttention'] -is [System.Collections.IDictionary] -and $entry['OriginalAttention'].Contains('sound')) {
                $restore = [bool]$entry['OriginalAttention']['sound']
            }
            $local['OpenCodeMutedOriginal'] = $restore
            Write-FleetNotifyJson $path $settings
            Write-FleetNotifyJson $localPath $local
            return 'muted'
        }
        return 'already-muted'
    }
    if ($wasMuted -and $attention.Contains('sound') -and -not [bool]$attention['sound']) {
        $restore = $true
        if ($local.Contains('OpenCodeMutedOriginal')) {
            $restore = [bool]$local['OpenCodeMutedOriginal']
        } elseif ($null -ne $entry -and $entry['OriginalAttention'] -is [System.Collections.IDictionary] -and $entry['OriginalAttention'].Contains('sound')) {
            $restore = [bool]$entry['OriginalAttention']['sound']
        }
        $attention['sound'] = $restore
        Write-FleetNotifyJson $path $settings
    }
    Clear-FleetNotifyOpenCodeMuteState $local $localPath
    if ($wasMuted) { 'unmuted' } else { 'already-unmuted' }
}

function Set-FleetNotifyMuted([string]$InstallRoot, [bool]$Muted, [string]$ConfigRoot = '', [switch]$IgnoreEnvironment, [switch]$DryRun) {
    $root = Get-FleetNotifyRoot $InstallRoot
    $path = Join-Path $root 'notifications.local.json'
    $openCode = $null
    if (-not $DryRun) {
        $local = Read-FleetNotifyJson $path
        if ($null -ne $local -and $local -isnot [System.Collections.IDictionary]) { throw 'The notification local override must be a JSON object.' }
        if ($null -eq $local) { $local = [ordered]@{} }
        $local['muted'] = $Muted
        Write-FleetNotifyJson $path $local
        try { $openCode = Set-FleetNotifyOpenCodeMuted $InstallRoot $Muted -ConfigRoot $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment } catch { $openCode = 'error' }
    }
    [pscustomobject]@{ Muted = $Muted; Path = $path; Result = if ($DryRun) { 'planned' } else { 'written' }; OpenCode = $openCode }
}

function Test-FleetNotifySounds([string]$InstallRoot, [switch]$LogOnly) {
    $root = Get-FleetNotifyRoot $InstallRoot
    $notify = Join-Path $root 'FleetNotify.ps1'
    $logPath = Join-Path $root 'notify.log'
    $played = [Collections.Generic.List[object]]::new()
    $cases = @(
        @{ Client = 'Claude'; Events = @('done', 'permission', 'attention', 'error') }
        @{ Client = 'Codex'; Events = @('done', 'permission') }
        @{ Client = 'Antigravity'; Events = @('done', 'permission', 'question', 'attention', 'error') }
        @{ Client = 'OpenCode'; Events = @('done', 'permission', 'question', 'error', 'subagent_done') }
        @{ Client = 'Fleet'; Events = @('error') }
    )
    foreach ($case in $cases) {
        foreach ($event in $case.Events) {
            $arguments = @{ Client = $case.Client; Event = $event; Root = $root; Force = $true; NoJob = $true }
            if ($LogOnly) { $arguments['LogOnly'] = $true }
            & $notify @arguments | Out-Null
            $last = if (Test-Path -LiteralPath $logPath -PathType Leaf) { @(Get-Content -LiteralPath $logPath -Tail 1)[0] | ConvertFrom-Json } else { $null }
            $played.Add([pscustomobject]@{
                Client = $case.Client
                Event = $event
                Sound = if ($null -ne $last) { [string]$last.sound } else { '' }
                Tone = if ($null -ne $last) { [string]$last.tone } else { '' }
            })
        }
    }
    $played.ToArray()
}
