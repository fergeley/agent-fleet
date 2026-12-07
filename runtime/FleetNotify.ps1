[CmdletBinding()]
param(
    [ValidateSet('Claude', 'Codex', 'Antigravity', 'OpenCode', 'Fleet', 'Custom')]
    [string]$Client = 'Custom',
    [ValidateSet('done', 'permission', 'question', 'attention', 'error', 'subagent_done')]
    [string]$Event = 'done',
    [string]$Job = '',
    [string]$Profile = '',
    [string]$Message = '',
    [string]$Root = $PSScriptRoot,
    [switch]$LogOnly,
    [switch]$Force,
    [switch]$Toast,
    [switch]$Probe,
    [switch]$Prepare,
    [switch]$PrepareAll,
    [switch]$PathOnly,
    [switch]$NoJob
)

$ErrorActionPreference = 'Stop'

function Initialize-FleetNotifySynth {
    try {
        if (-not ('FleetNotifySynth' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

public static class FleetNotifySynth
{
    private const int Rate = 44100;

    public static void Write(string path, double[] notes, string tone, double gain)
    {
        if (notes == null || notes.Length < 2 || notes.Length % 2 != 0) throw new ArgumentException("notes");
        if (gain <= 0) gain = 0.5;
        if (gain > 1) gain = 1;

        string[] names = { "bell", "pluck", "marimba", "glass", "neutral" };
        double[][] partials = {
            new double[] { 1.0, 2.0, 2.76, 5.40 },
            new double[] { 1.0, 2.0, 3.0 },
            new double[] { 1.0, 3.9, 9.2 },
            new double[] { 1.0, 2.0, 3.0, 4.2 },
            new double[] { 1.0, 2.0 }
        };
        double[][] amplitudes = {
            new double[] { 1.0, 0.32, 0.16, 0.06 },
            new double[] { 1.0, 0.45, 0.18 },
            new double[] { 1.0, 0.30, 0.10 },
            new double[] { 1.0, 0.30, 0.14, 0.08 },
            new double[] { 1.0, 0.18 }
        };
        double[] decay = { 1.6, 0.7, 0.9, 1.4, 1.0 };
        double[] lowpass = { 0.28, 0.55, 0.42, 0.34, 0.45 };
        int index = 0;
        for (int i = 0; i < names.Length; i++)
        {
            if (names[i] == tone) { index = i; break; }
        }

        var samples = new List<double>();
        int gap = (int)(Rate * 0.035);
        for (int n = 0; n < notes.Length; n += 2)
        {
            double frequency = notes[n];
            double milliseconds = notes[n + 1];
            if (frequency <= 0 || milliseconds <= 0) continue;
            int count = Math.Max(1, (int)(Rate * milliseconds / 1000.0));
            double duration = (double)count / Rate;
            double last = 0;
            for (int i = 0; i < count; i++)
            {
                double t = (double)i / Rate;
                double envelope = Math.Exp(-3.2 * decay[index] * t / duration);
                double attack = Math.Min(1.0, t / 0.006);
                double release = Math.Min(1.0, (duration - t) / 0.020);
                if (release < 0) release = 0;
                double value = 0;
                for (int p = 0; p < partials[index].Length; p++)
                {
                    value += amplitudes[index][p] * Math.Sin(2 * Math.PI * frequency * partials[index][p] * t);
                }
                last += lowpass[index] * (value - last);
                samples.Add(last * envelope * attack * release);
            }
            for (int i = 0; i < gap; i++) samples.Add(0);
        }

        double peak = 0;
        foreach (double sample in samples)
        {
            if (Math.Abs(sample) > peak) peak = Math.Abs(sample);
        }
        double scale = peak > 0 ? (0.90 * gain / peak) : 0;

        string directory = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(directory)) Directory.CreateDirectory(directory);
        string temporary = path + "." + Guid.NewGuid().ToString("n") + ".tmp";
        using (FileStream stream = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.None))
        using (BinaryWriter writer = new BinaryWriter(stream, Encoding.ASCII))
        {
            int dataBytes = samples.Count * 2;
            writer.Write(Encoding.ASCII.GetBytes("RIFF"));
            writer.Write(36 + dataBytes);
            writer.Write(Encoding.ASCII.GetBytes("WAVE"));
            writer.Write(Encoding.ASCII.GetBytes("fmt "));
            writer.Write(16);
            writer.Write((short)1);
            writer.Write((short)1);
            writer.Write(Rate);
            writer.Write(Rate * 2);
            writer.Write((short)2);
            writer.Write((short)16);
            writer.Write(Encoding.ASCII.GetBytes("data"));
            writer.Write(dataBytes);
            foreach (double sample in samples)
            {
                double value = sample * scale;
                if (value > 1) value = 1;
                if (value < -1) value = -1;
                writer.Write((short)Math.Round(value * 32767));
            }
        }
        try { File.Move(temporary, path, true); }
        catch { try { File.Delete(temporary); } catch { } throw; }
    }
}
'@
        }
    } catch { }
}

function Test-FleetNotifyProperty($Object, [string]$Name) {
    if ($null -eq $Object) { return $false }
    if ($Object -is [System.Collections.IDictionary]) { return $Object.Contains($Name) }
    $Object.PSObject.Properties.Match($Name).Count -gt 0
}

function Get-FleetNotifyProperty($Object, [string]$Name) {
    if (-not (Test-FleetNotifyProperty $Object $Name)) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return $Object[$Name] }
    $Object.$Name
}

function Read-FleetNotifyStdin {
    if (-not [Console]::IsInputRedirected) { return '' }
    try {
        $reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.Encoding]::UTF8)
        $task = $reader.ReadToEndAsync()
        if ($task.Wait(1500)) { return $task.Result }
    } catch { }
    ''
}

function Write-FleetNotifyLog([string]$Path, $Entry) {
    try {
        $directory = [IO.Path]::GetDirectoryName($Path)
        if ($directory) { [void][IO.Directory]::CreateDirectory($directory) }
        [IO.File]::AppendAllText($Path, (($Entry | ConvertTo-Json -Compress -Depth 6) + "`n"), [Text.UTF8Encoding]::new($false))
    } catch { }
}

function Test-FleetNotifyForegroundTerminal {
    try {
        if (-not ('FleetNotifyWindow' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class FleetNotifyWindow
{
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
}
'@
        }
        $processId = 0
        [void][FleetNotifyWindow]::GetWindowThreadProcessId([FleetNotifyWindow]::GetForegroundWindow(), [ref]$processId)
        if ($processId -eq 0) { return $false }
        $name = (Get-Process -Id $processId -ErrorAction SilentlyContinue).ProcessName
        return $name -match '^(WindowsTerminal|wt|OpenConsole|conhost|wezterm-gui|alacritty|Tabby|Hyper)\z'
    } catch {
        return $false
    }
}

function Show-FleetNotifyToast([string]$Title, [string]$Body) {
    try {
        $previousTitle = [Environment]::GetEnvironmentVariable('FLEET_NOTIFY_TOAST_TITLE', 'Process')
        $previousBody = [Environment]::GetEnvironmentVariable('FLEET_NOTIFY_TOAST_BODY', 'Process')
        try {
            [Environment]::SetEnvironmentVariable('FLEET_NOTIFY_TOAST_TITLE', $Title, 'Process')
            [Environment]::SetEnvironmentVariable('FLEET_NOTIFY_TOAST_BODY', $Body, 'Process')
            $script = @'
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] > $null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] > $null
$title = [Security.SecurityElement]::Escape([string]$env:FLEET_NOTIFY_TOAST_TITLE)
$body = [Security.SecurityElement]::Escape([string]$env:FLEET_NOTIFY_TOAST_BODY)
$x = New-Object Windows.Data.Xml.Dom.XmlDocument
$x.LoadXml("<toast><visual><binding template='ToastGeneric'><text>$title</text><text>$body</text></binding></visual><audio silent='true'/></toast>")
$id = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($id).Show([Windows.UI.Notifications.ToastNotification]::new($x))
'@
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
            Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-EncodedCommand', $encoded) -WindowStyle Hidden | Out-Null
        } finally {
            # [NullString]::Value removes a variable that was not set; a plain $null would set it to an empty string.
            [Environment]::SetEnvironmentVariable('FLEET_NOTIFY_TOAST_TITLE', $(if ($null -eq $previousTitle) { [NullString]::Value } else { $previousTitle }), 'Process')
            [Environment]::SetEnvironmentVariable('FLEET_NOTIFY_TOAST_BODY', $(if ($null -eq $previousBody) { [NullString]::Value } else { $previousBody }), 'Process')
        }
    } catch { }
}

function Get-FleetNotifyTone($Config, $Local, [string]$ClientName) {
    foreach ($node in @($Local, $Config)) {
        $tones = Get-FleetNotifyProperty $node 'Tones'
        if ($tones -isnot [System.Collections.IDictionary]) { continue }
        foreach ($name in @($ClientName, 'default')) {
            if ([string]::IsNullOrWhiteSpace([string]$name)) { continue }
            $value = Get-FleetNotifyProperty $tones $name
            if (-not [string]::IsNullOrWhiteSpace([string]$value)) { return [string]$value }
        }
    }
    'neutral'
}

function ConvertTo-FleetNotifyNotes($Value) {
    if ($Value -is [System.Collections.IDictionary]) {
        if (-not $Value.Contains('Notes')) { return $null }
        $Value = $Value['Notes']
    }
    if ($Value -isnot [Array] -or $Value.Count -lt 1) { return $null }
    $flat = [Collections.Generic.List[double]]::new()
    foreach ($pair in $Value) {
        if ($pair -isnot [Array] -or $pair.Count -ne 2) { return $null }
        $frequency = [double]$pair[0]
        $milliseconds = [double]$pair[1]
        if ($frequency -le 0 -or $milliseconds -le 0) { return $null }
        $flat.Add($frequency)
        $flat.Add($milliseconds)
    }
    ,$flat.ToArray()
}

function Get-FleetNotifyGain($Value) {
    $gain = 0.5
    if ($Value -is [System.Collections.IDictionary]) {
        $candidate = Get-FleetNotifyProperty $Value 'Gain'
        if ($null -ne $candidate) { $gain = [double]$candidate }
    }
    if ($gain -le 0) { $gain = 0.5 }
    if ($gain -gt 1) { $gain = 1 }
    $gain
}

function Get-FleetNotifyWavePath([string]$Root, [string]$ClientName, [string]$EventName, [string]$Tone, [double[]]$Notes, [double]$Gain) {
    $key = 'synth1|' + $ClientName + '|' + $EventName + '|' + $Tone + '|' + ($Notes -join ',') + '|' + $Gain.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = [Convert]::ToHexString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($key))).Substring(0, 12)
    } finally {
        $sha.Dispose()
    }
    $name = ($ClientName + '-' + $EventName + '-' + $hash + '.wav') -replace '[^A-Za-z0-9.\-]', '_'
    Join-Path (Join-Path $Root 'sounds') $name
}

function Get-FleetNotifyEventValue($Node, [string]$EventName) {
    if ($Node -isnot [System.Collections.IDictionary]) { return $null }
    if (-not $Node.Contains($EventName)) { return $null }
    $value = $Node[$EventName]
    if ($value -is [Array]) { return ,$value }
    $value
}

function Resolve-FleetNotifySound($Config, $Local, [string]$ClientName, [string]$EventName, [string]$JobName) {
    $tone = Get-FleetNotifyTone $Config $Local $ClientName
    $eventNames = switch ($EventName) {
        'permission' { @('permission', 'attention') }
        'question' { @('question', 'attention') }
        'subagent_done' { @('subagent_done', 'done') }
        default { @($EventName) }
    }
    $sources = @(
        @{ Node = $Local; Key = $JobName; Name = 'local' },
        @{ Node = $Local; Key = $ClientName; Name = 'local' },
        @{ Node = $Config; Key = $JobName; Name = 'config' },
        @{ Node = $Config; Key = $ClientName; Name = 'config' }
    )
    $eventValue = $null
    $source = ''
    foreach ($candidate in $sources) {
        if ([string]::IsNullOrWhiteSpace([string]$candidate.Key) -or $null -eq $candidate.Node) { continue }
        if (-not (Test-FleetNotifyProperty $candidate.Node $candidate.Key)) { continue }
        $entry = Get-FleetNotifyProperty $candidate.Node $candidate.Key
        if ($entry -is [string]) {
            if (-not [string]::IsNullOrWhiteSpace($entry)) {
                return [pscustomobject]@{ Sound = $entry; Notes = $null; Tone = $tone; Gain = 0.5; Source = $candidate.Name }
            }
            continue
        }
        if ($entry -is [System.Collections.IDictionary]) {
            $entryTone = [string](Get-FleetNotifyProperty $entry 'Tone')
            if (-not [string]::IsNullOrWhiteSpace($entryTone)) { $tone = $entryTone }
            foreach ($name in $eventNames) {
                $value = Get-FleetNotifyEventValue $entry $name
                if ($null -eq $value) { continue }
                $eventValue = $value
                $source = $candidate.Name
                break
            }
            if ($null -ne $eventValue) { break }
        }
    }

    if ($null -eq $eventValue) {
        foreach ($name in $eventNames) {
            foreach ($side in @(@{ Node = $Local; Name = 'local' }, @{ Node = $Config; Name = 'config' })) {
                $events = Get-FleetNotifyProperty $side.Node 'Events'
                if ($events -isnot [System.Collections.IDictionary] -or -not $events.Contains($name)) { continue }
                $eventValue = $events[$name]
                $source = $side.Name
                break
            }
            if ($null -ne $eventValue) { break }
        }
    }

    if ($null -eq $eventValue) {
        foreach ($name in $eventNames) {
            foreach ($side in @(@{ Node = $Local; Name = 'local' }, @{ Node = $Config; Name = 'config' })) {
                $fallback = Get-FleetNotifyProperty $side.Node 'Fallback'
                if ($fallback -isnot [System.Collections.IDictionary] -or -not $fallback.Contains($name)) { continue }
                return [pscustomobject]@{ Sound = [string]$fallback[$name]; Notes = $null; Tone = $tone; Gain = 0.5; Source = $side.Name }
            }
        }
        return $null
    }

    if ($eventValue -is [string]) {
        return [pscustomobject]@{ Sound = $eventValue; Notes = $null; Tone = $tone; Gain = 0.5; Source = $source }
    }
    if ($eventValue -is [System.Collections.IDictionary]) {
        $path = [string](Get-FleetNotifyProperty $eventValue 'Path')
        if (-not [string]::IsNullOrWhiteSpace($path)) {
            return [pscustomobject]@{ Sound = $path; Notes = $null; Tone = $tone; Gain = 0.5; Source = $source }
        }
    }
    $notes = ConvertTo-FleetNotifyNotes $eventValue
    if ($null -eq $notes) {
        return [pscustomobject]@{ Sound = ''; Notes = $null; Tone = $tone; Gain = 0.5; Source = $source; Invalid = $true }
    }
    [pscustomobject]@{ Sound = ''; Notes = $notes; Tone = $tone; Gain = (Get-FleetNotifyGain $eventValue); Source = $source }
}

function Get-FleetNotifyFocusPolicy($Config, $Local, [string]$EventName) {
    $eventNames = switch ($EventName) {
        'permission' { @('permission', 'attention') }
        'question' { @('question', 'attention') }
        'subagent_done' { @('subagent_done', 'done') }
        default { @($EventName) }
    }
    foreach ($node in @($Local, $Config)) {
        $focus = Get-FleetNotifyProperty $node 'Focus'
        if ($focus -isnot [System.Collections.IDictionary]) { continue }
        foreach ($name in $eventNames) {
            $value = [string](Get-FleetNotifyProperty $focus $name)
            if (-not [string]::IsNullOrWhiteSpace($value)) { return $value }
        }
    }
    'always'
}

function Get-FleetNotifyCoalesceSeconds($Config, $Local, [string]$EventName) {
    $eventNames = switch ($EventName) {
        'permission' { @('permission', 'attention') }
        'question' { @('question', 'attention') }
        'subagent_done' { @('subagent_done', 'done') }
        default { @($EventName) }
    }
    foreach ($node in @($Local, $Config)) {
        $coalesce = Get-FleetNotifyProperty $node 'Coalesce'
        if ($coalesce -isnot [System.Collections.IDictionary]) { continue }
        foreach ($name in $eventNames) {
            if ($coalesce.Contains($name)) { return [double]$coalesce[$name] }
        }
    }
    0
}

function Test-FleetNotifyCoalesce([string]$Root, [string]$EventName, [double]$Seconds) {
    if ($Seconds -le 0) { return $false }
    $path = Join-Path (Join-Path $Root 'state') ('last-' + ($EventName -replace '[^A-Za-z0-9_-]', '_') + '.ticks')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    try {
        $last = [long]([IO.File]::ReadAllText($path).Trim())
        $elapsed = ([DateTime]::UtcNow.Ticks - $last) / [TimeSpan]::TicksPerSecond
        return ($elapsed -ge 0 -and $elapsed -lt $Seconds)
    } catch {
        return $false
    }
}

function Set-FleetNotifyCoalesce([string]$Root, [string]$EventName) {
    try {
        $directory = Join-Path $Root 'state'
        [void][IO.Directory]::CreateDirectory($directory)
        $path = Join-Path $directory ('last-' + ($EventName -replace '[^A-Za-z0-9_-]', '_') + '.ticks')
        [IO.File]::WriteAllText($path, [DateTime]::UtcNow.Ticks.ToString(), [Text.UTF8Encoding]::new($false))
    } catch { }
}

$rootFull = [IO.Path]::GetFullPath($Root)
$configPath = Join-Path $rootFull 'notifications.json'
$localPath = Join-Path $rootFull 'notifications.local.json'
$logPath = Join-Path $rootFull 'notify.log'
$probePath = Join-Path $rootFull 'notify-probe.jsonl'
$mutePath = Join-Path $rootFull 'mute'

$raw = ''
$payload = $null
$result = 'logged'
$soundPath = ''
$source = ''
$tone = ''
$jobName = $Job
$profileName = $Profile
$clientName = $Client
$messageText = $Message

if ($Probe) {
    $raw = Read-FleetNotifyStdin
    try {
        $directory = [IO.Path]::GetDirectoryName($probePath)
        if ($directory) { [void][IO.Directory]::CreateDirectory($directory) }
        [IO.File]::AppendAllText($probePath, (($raw.Trim() + "`n")), [Text.UTF8Encoding]::new($false))
    } catch { }
    Write-FleetNotifyLog $logPath ([ordered]@{
        time = [DateTime]::UtcNow.ToString('o'); client = $Client; event = $Event; job = $Job; profile = $Profile; result = 'probe'; sound = ''; source = ''
    })
    exit 0
}

try {
    $raw = Read-FleetNotifyStdin
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
        try { $payload = $raw | ConvertFrom-Json -ErrorAction Stop } catch { $payload = $null }
    }

    if ($clientName -eq 'Custom') {
        $fromEnv = [Environment]::GetEnvironmentVariable('FLEET_CLIENT', 'Process')
        if (-not [string]::IsNullOrWhiteSpace($fromEnv)) { $clientName = $fromEnv }
    }
    if (-not $NoJob -and [string]::IsNullOrWhiteSpace($jobName)) { $jobName = [Environment]::GetEnvironmentVariable('FLEET_JOB_ID', 'Process') }
    if ([string]::IsNullOrWhiteSpace($profileName)) { $profileName = [Environment]::GetEnvironmentVariable('FLEET_PROFILE', 'Process') }
    if ([string]::IsNullOrWhiteSpace($messageText) -and $null -ne $payload) {
        foreach ($field in @('message', 'last_assistant_message', 'lastUserInput', 'error')) {
            $value = Get-FleetNotifyProperty $payload $field
            if ($null -ne $value -and -not [string]::IsNullOrWhiteSpace([string]$value)) { $messageText = [string]$value; break }
        }
    }
    if (-not $NoJob -and [string]::IsNullOrWhiteSpace($jobName) -and $null -ne $payload) {
        $cwd = [string](Get-FleetNotifyProperty $payload 'cwd')
        if ([string]::IsNullOrWhiteSpace($cwd)) {
            $workspacePaths = Get-FleetNotifyProperty $payload 'workspacePaths'
            if ($workspacePaths -is [Array] -and $workspacePaths.Count -gt 0) { $cwd = [string]$workspacePaths[0] }
        }
        if (-not [string]::IsNullOrWhiteSpace($cwd)) { $jobName = Split-Path -Leaf $cwd }
    }
    if ($messageText.Length -gt 200) { $messageText = $messageText.Substring(0, 200) }

    $config = $null
    $local = $null
    if (Test-Path -LiteralPath $configPath -PathType Leaf) { $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json -AsHashtable }
    if (Test-Path -LiteralPath $localPath -PathType Leaf) { $local = Get-Content -LiteralPath $localPath -Raw | ConvertFrom-Json -AsHashtable }

    if ($PrepareAll) {
        foreach ($prepareClient in @('Claude', 'Codex', 'Antigravity', 'OpenCode', 'Fleet')) {
            foreach ($prepareEvent in @('done', 'permission', 'question', 'attention', 'error', 'subagent_done')) {
                $item = Resolve-FleetNotifySound $config $local $prepareClient $prepareEvent ''
                if ($null -eq $item) { continue }
                $itemTone = [string]$item.Tone
                if (-not [string]::IsNullOrWhiteSpace([string]$item.Sound)) {
                    $itemPath = [Environment]::ExpandEnvironmentVariables([string]$item.Sound)
                } elseif ($null -ne $item.Notes) {
                    $itemPath = Get-FleetNotifyWavePath $rootFull $prepareClient $prepareEvent $itemTone $item.Notes ([double]$item.Gain)
                    if (-not (Test-Path -LiteralPath $itemPath -PathType Leaf)) {
                        Initialize-FleetNotifySynth
                        [FleetNotifySynth]::Write($itemPath, [double[]]$item.Notes, $itemTone, [double]$item.Gain)
                    }
                } else {
                    continue
                }
                Write-Output $itemPath
            }
        }
        $result = 'prepared-all'
    } else {
    $resolved = Resolve-FleetNotifySound $config $local $clientName $Event $jobName
    if ($null -ne $resolved) { $tone = [string]$resolved.Tone; $source = [string]$resolved.Source }
    if ($null -ne $resolved -and -not [string]::IsNullOrWhiteSpace([string]$resolved.Sound)) {
        $soundPath = [Environment]::ExpandEnvironmentVariables([string]$resolved.Sound)
    } elseif ($null -ne $resolved -and $null -ne $resolved.Notes) {
        $soundPath = Get-FleetNotifyWavePath $rootFull $clientName $Event $tone $resolved.Notes ([double]$resolved.Gain)
    }

    if ($Prepare -or $PathOnly) {
        if ([string]::IsNullOrWhiteSpace($soundPath)) {
            $result = 'missing'
        } elseif ($PathOnly) {
            $result = 'prepared'
        } else {
            if (-not (Test-Path -LiteralPath $soundPath -PathType Leaf)) {
                if ($null -eq $resolved.Notes) {
                    $result = 'missing'
                } else {
                    Initialize-FleetNotifySynth
                    [FleetNotifySynth]::Write($soundPath, [double[]]$resolved.Notes, $tone, [double]$resolved.Gain)
                    $result = 'prepared'
                }
            } else {
                $result = if ($resolved.Notes) { 'prepared' } else { 'prepared-path' }
            }
        }
    } else {
        $muted = (Test-Path -LiteralPath $mutePath) -or ([bool](Get-FleetNotifyProperty $local 'muted'))
        if ($muted -and -not $Force) {
            $result = 'skipped-muted'
        } else {
            $focusPolicy = Get-FleetNotifyFocusPolicy $config $local $Event
            if ($focusPolicy -eq 'unfocused' -and -not $Force -and (Test-FleetNotifyForegroundTerminal)) {
                $result = 'skipped-focus'
            } elseif ([string]::IsNullOrWhiteSpace($soundPath)) {
                $result = 'missing'
                if (-not $LogOnly) { try { [console]::Beep(880, 120) } catch { } }
            } elseif (-not [string]::IsNullOrWhiteSpace([string]$resolved.Sound) -and -not (Test-Path -LiteralPath $soundPath -PathType Leaf)) {
                $result = 'missing'
                if (-not $LogOnly) { try { [console]::Beep(880, 120) } catch { } }
            } elseif ($LogOnly) {
                $result = 'logged'
            } else {
                $coalesce = Get-FleetNotifyCoalesceSeconds $config $local $Event
                $mutex = [Threading.Mutex]::new($false, 'Local\AgentFleetNotify')
                $acquired = $false
                try {
                    try { $acquired = $mutex.WaitOne(3000) } catch [Threading.AbandonedMutexException] { $acquired = $true }
                    if (-not $acquired) {
                        $result = 'skipped-busy'
                    } elseif (-not $Force -and (Test-FleetNotifyCoalesce $rootFull $Event $coalesce)) {
                        $result = 'skipped-coalesce'
                    } else {
                        try {
                            if (-not (Test-Path -LiteralPath $soundPath -PathType Leaf)) {
                                Initialize-FleetNotifySynth
                                [FleetNotifySynth]::Write($soundPath, [double[]]$resolved.Notes, $tone, [double]$resolved.Gain)
                            }
                            $player = New-Object -TypeName System.Media.SoundPlayer -ArgumentList $soundPath
                            try {
                                $player.PlaySync()
                            } finally {
                                $player.Dispose()
                            }
                            Set-FleetNotifyCoalesce $rootFull $Event
                            $result = 'played'
                        } catch {
                            $result = 'error'
                            try { [console]::Beep(880, 120) } catch { }
                        }
                    }
                } finally {
                    if ($acquired) { $mutex.ReleaseMutex() }
                    $mutex.Dispose()
                }
            }

            if (-not $LogOnly -and $Toast -and $result -notin @('skipped-muted', 'skipped-focus')) {
                $title = 'Agent Fleet'
                $parts = @($clientName)
                if (-not [string]::IsNullOrWhiteSpace($jobName)) { $parts += $jobName }
                if (-not [string]::IsNullOrWhiteSpace($profileName)) { $parts += $profileName }
                $parts += $Event
                $body = $parts -join ' | '
                if (-not [string]::IsNullOrWhiteSpace($messageText)) { $body += "`n$messageText" }
                Show-FleetNotifyToast $title $body
            }
        }
    }
    }
} catch {
    $result = 'error'
} finally {
    if (-not $PathOnly) {
        Write-FleetNotifyLog $logPath ([ordered]@{
            time = [DateTime]::UtcNow.ToString('o')
            client = $clientName
            event = $Event
            job = $jobName
            profile = $profileName
            sound = $soundPath
            source = $source
            tone = $tone
            result = $result
        })
    }
}

if (($Prepare -or $PathOnly) -and $result -in @('prepared', 'prepared-path') -and -not [string]::IsNullOrWhiteSpace($soundPath)) {
    Write-Output $soundPath
}
exit 0
