[CmdletBinding()]
param(
    [string]$Job,
    [string]$Profile = '',
    [switch]$Status,
    [switch]$Json,
    [switch]$Watch,
    [ValidateRange(1, 60)][int]$IntervalSeconds = 3,
    [ValidateRange(0, 100000)][int]$MaxIterations = 0,
    [switch]$PrintPlan,
    [switch]$ResetPending,
    [switch]$Arrange,
    [switch]$Quiet,
    [string]$NewWorktree,
    [string]$CleanWorktree,
    [switch]$OpenTab,
    [string]$Repository = '',
    [string]$BaseRef = 'main',
    [string]$Branch = '',
    [switch]$Lock,
    [switch]$AllowWorktreeInclude,
    [switch]$DryRun,
    [switch]$Force,
    [switch]$Dispatch,
    [switch]$Queue,
    [string]$Client = '',
    [string]$Directory = '',
    [string]$TabTitle = '',
    [string]$TabColor = '',
    [string[]]$ClientArgs = $null,
    [string]$Prompt = '',
    [string]$Model = '',
    [string]$Name = '',
    [string]$Thread = '',
    [string]$Message = '',
    [switch]$Resume,
    [switch]$InstallNotifications,
    [switch]$UninstallNotifications,
    [switch]$TestNotifications,
    [switch]$StatusNotifications,
    [switch]$MuteNotifications,
    [switch]$UnmuteNotifications,
    [switch]$ProbeNotifications,
    [string]$ConfigRoot = '',
    [switch]$IgnoreEnvironment,
    [switch]$SelectLaunch,
    [switch]$Select,
    [scriptblock]$LaunchSelector = $null,
    [string]$LaunchChoice = '',
    [string]$InstallRoot = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'
if (($Select -or $LaunchSelector) -and -not $SelectLaunch) { Write-Error '-Select and -LaunchSelector require -SelectLaunch.' -ErrorAction Continue; exit 2 }
if ($Json -and -not $Status) { Write-Error '-Json requires -Status.' -ErrorAction Continue; exit 2 }
if ($Watch -and -not $Status) { Write-Error '-Watch requires -Status.' -ErrorAction Continue; exit 2 }
if ($Watch -and $Json) { Write-Error '-Watch cannot be combined with -Json.' -ErrorAction Continue; exit 2 }

. (Join-Path $PSScriptRoot 'FleetSources.ps1')
. (Join-Path $PSScriptRoot 'FleetDispatch.ps1')
. (Join-Path $PSScriptRoot 'FleetJobs.ps1')
Assert-FleetProfileName $Profile

$notificationCommands = @(
    [bool]$InstallNotifications, [bool]$UninstallNotifications, [bool]$TestNotifications,
    [bool]$StatusNotifications, [bool]$MuteNotifications, [bool]$UnmuteNotifications, [bool]$ProbeNotifications
) | Where-Object { $_ }
if ($notificationCommands.Count -gt 1) { throw 'Choose one notification command at a time.' }
if ($notificationCommands.Count -eq 1 -and $Status) { throw '-Status cannot be combined with a notification command.' }
if ($notificationCommands.Count -eq 1) {
    . (Join-Path $PSScriptRoot 'FleetNotifyInstall.ps1')
    $notifyRoot = Get-FleetNotifyRoot $InstallRoot
    if ($InstallNotifications) {
        $result = Install-FleetNotifyHooks -InstallRoot $InstallRoot -ConfigRoot $ConfigRoot -Profile $Profile -IgnoreEnvironment:$IgnoreEnvironment -DryRun:$DryRun
        $result | ConvertTo-Json -Depth 8
        exit 0
    }
    if ($UninstallNotifications) {
        $result = Uninstall-FleetNotifyHooks -InstallRoot $InstallRoot -ConfigRoot $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment -DryRun:$DryRun
        $result | ConvertTo-Json -Depth 8
        exit 0
    }
    if ($TestNotifications) {
        $result = Test-FleetNotifySounds -InstallRoot $InstallRoot -LogOnly:$DryRun
        foreach ($item in @($result)) { Write-Output "$($item.Client) $($item.Event): $($item.Sound)" }
        exit 0
    }
    if ($StatusNotifications) {
        $notificationStatus = Get-FleetNotifyStatus -InstallRoot $InstallRoot -ConfigRoot $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment
        Write-Output "Notifications: installed=$($notificationStatus.Installed), muted=$($notificationStatus.Muted), root=$($notificationStatus.Root)"
        foreach ($name in @('Claude', 'Codex', 'Antigravity', 'OpenCode')) {
            Write-Output "  $name hooks: $($notificationStatus.Hooks.$name)"
        }
        foreach ($conflict in @($notificationStatus.Conflicts)) {
            Write-Output "  conflict: $($conflict.Kind) on $($conflict.Client), $(@($conflict.Events) -join ', ')"
            if (-not [string]::IsNullOrWhiteSpace([string]$conflict.Message)) { Write-Output "  $($conflict.Message)" }
        }
        if (@($notificationStatus.Log).Count -gt 0) {
            Write-Output 'Recent events:'
            foreach ($line in @($notificationStatus.Log)) { Write-Output "  $line" }
        }
        exit 0
    }
    if ($MuteNotifications -or $UnmuteNotifications) {
        $result = Set-FleetNotifyMuted -InstallRoot $InstallRoot -Muted:([bool]$MuteNotifications) -ConfigRoot $ConfigRoot -IgnoreEnvironment:$IgnoreEnvironment -DryRun:$DryRun
        $result | ConvertTo-Json -Depth 3
        exit 0
    }
    if ($ProbeNotifications) {
        [void][IO.Directory]::CreateDirectory($notifyRoot)
        $probePath = Join-Path $notifyRoot 'notify-probe.jsonl'
        Write-Output "Raw hook payloads are appended to: $probePath"
        Write-Output 'Add a temporary hook that calls FleetNotify.ps1 with -Probe, trigger one approval, then inspect the file.'
        exit 0
    }
}

$manifestPath = Get-FleetManifestPath $InstallRoot $Profile
# -SelectLaunch reads the manifest itself, so that a manifest it cannot read does not stop it.
$manifestForOps = if (-not $SelectLaunch -and (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { ConvertFrom-FleetManifestJson (Get-Content -LiteralPath $manifestPath -Raw) } else { $null }

# Start-Fleet runs this before it takes the launch lock. It prints one JSON line: Result is launch, cancel or error. Without
# -Select, a manifest that cannot be read, or whose job list cannot launch, lets the launch go on with Reason 'manifest', so that
# the launch reports the real error once. Start-Fleet says nothing about it. Any other failure of the selector has Reason 'unavailable'.
if ($SelectLaunch) {
    $selectStage = 'manifest'
    try {
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw "The Fleet manifest is missing: $manifestPath" }
        $selectManifest = ConvertFrom-FleetManifestJson (Get-Content -LiteralPath $manifestPath -Raw)
        [void](Get-FleetJobIds $selectManifest)
        $selectStage = 'selector'
        $interactive = if ($LaunchSelector) { $true } else { Test-FleetInteractiveSession }
        $decision = Invoke-FleetLaunchSelection $selectManifest $InstallRoot $Profile ([bool]$Select) $interactive $LaunchSelector
    } catch {
        if ($Select) { throw }
        $decision = [pscustomobject]@{ Result = 'launch'; Prompted = $false; Reason = $(if ($selectStage -ceq 'manifest') { 'manifest' } else { 'unavailable' }); Message = $_.Exception.Message }
    }
    $decision | ConvertTo-Json -Compress -Depth 4
    exit 0
}

if ($NewWorktree) {
    $repo = if ([string]::IsNullOrWhiteSpace($Repository)) { (Get-Location).Path } else { $Repository }
    $created = New-FleetWorktree -Repository $repo -Path $NewWorktree -BaseRef $BaseRef -Branch $Branch -Lock:$Lock -Manifest $manifestForOps -AllowWorktreeInclude:$AllowWorktreeInclude
    $created | ConvertTo-Json -Depth 5
    exit 0
}

if ($CleanWorktree) {
    $cleanBase = if ($PSBoundParameters.ContainsKey('BaseRef')) { $BaseRef } else { '' }
    $cleaned = Remove-FleetWorktree -Path $CleanWorktree -BaseRef $cleanBase -InstallRoot $InstallRoot -DryRun:$DryRun -Force:$Force
    $cleaned | ConvertTo-Json -Depth 5
    exit 0
}

if ($null -eq $manifestForOps) {
    throw "The Fleet manifest is missing: $manifestPath"
}
$manifest = $manifestForOps

if ($OpenTab) {
    if (-not ('FleetWindow' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'FleetWindow.cs') }
    $opened = Invoke-FleetOpenTab -Manifest $manifest -InstallRoot $InstallRoot -Profile $Profile -Client $Client -Directory $Directory -Repository $Repository -Branch $Branch -BaseRef $BaseRef -TabTitle $TabTitle -TabColor $TabColor -ClientArgs $ClientArgs -Lock:$Lock -AllowWorktreeInclude:$AllowWorktreeInclude
    $opened | ConvertTo-Json -Depth 6
    exit 0
}

if ($Dispatch) {
    $res = Invoke-FleetDispatch -Manifest $manifest -Client $Client -Directory $Directory -Prompt $Prompt -Model $Model -Name $Name -InstallRoot $InstallRoot -Profile $Profile
    $res | ConvertTo-Json -Depth 4
    exit 0
}
if ($Queue) {
    $res = Invoke-FleetQueue -Manifest $manifest -Thread $Thread -Message $Message -Resume:$Resume
    $res | ConvertTo-Json -Depth 4
    exit 0
}

if (-not ('FleetWindow' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'FleetWindow.cs') }
$lockHash = Get-FleetLaunchLockHash $InstallRoot $Profile
$stateDirectory = Get-FleetStateDirectory $InstallRoot $Profile
[void][IO.Directory]::CreateDirectory($stateDirectory)

function Format-FleetStatusWatchText($Snapshot, [string]$ProfileName) {
    $lines = [Collections.Generic.List[string]]::new()
    $profileTag = if ($ProfileName) { " [profile: $ProfileName]" } else { '' }
    $lines.Add("Agent Fleet status$profileTag | $($Snapshot.Result) | $([DateTime]::Now.ToString('HH:mm:ss'))")
    $lines.Add(('{0,-10} {1,-10} {2,-12} {3,-10} {4,-24} {5,-10}' -f 'TAB', 'JOB', 'CLIENT', 'WINDOW', 'BRANCH', 'DIRTY'))
    foreach ($row in @($Snapshot.Jobs)) {
        $tabName = if ((Test-FleetProperty $row.Configured 'Tab') -and $row.Configured.Tab) { [string]$row.Configured.Tab } else { 'fleet' }
        $win = if ($row.Instance) { $row.Instance.Window.State } elseif ($row.Pending) { "pending" } else { 'absent' }
        $branch = if ($row.Git -and $row.Git.State -eq 'observed' -and $row.Git.Branch) { [string]$row.Git.Branch } else { '-' }
        if ($branch.Length -gt 23) { $branch = $branch.Substring(0, 20) + '...' }
        $dirty = if ($row.Git -and $row.Git.State -eq 'observed') {
            $ab = if ($null -ne $row.Git.Ahead -and $null -ne $row.Git.Behind) { " +$($row.Git.Ahead)/-$($row.Git.Behind)" } else { '' }
            "$($row.Git.DirtyCount)$ab"
        } else { '-' }
        $lines.Add(('{0,-10} {1,-10} {2,-12} {3,-10} {4,-24} {5,-10}' -f $tabName, $row.Id, $row.Configured.Client, $win, $branch, $dirty))
    }
    if ($Snapshot.ProviderSessions -and $Snapshot.ProviderSessions.Claude -and $Snapshot.ProviderSessions.Claude.State -eq 'observed') {
        $lines.Add("Claude sessions: $(@($Snapshot.ProviderSessions.Claude.Sessions).Count)")
    }
    foreach ($line in @(Format-FleetLaunchStatusLines $Snapshot.Launch)) { $lines.Add($line) }
    $lines -join [Environment]::NewLine
}

if ($Status) {
    if ($Watch) {
        $iteration = 0
        $lastCode = 0
        while ($true) {
            $iteration++
            $snapshot = Get-FleetLifecycleStatus $InstallRoot $lockHash $Job $Profile
            $lastCode = $snapshot.ExitCode
            if ($MaxIterations -eq 0 -and -not [Console]::IsOutputRedirected) { try { Clear-Host } catch { } }
            Write-Output (Format-FleetStatusWatchText $snapshot $Profile)
            if ($MaxIterations -gt 0 -and $iteration -ge $MaxIterations) { break }
            $deadline = [Diagnostics.Stopwatch]::StartNew()
            while ($deadline.Elapsed.TotalSeconds -lt $IntervalSeconds) {
                if (-not [Console]::IsInputRedirected) {
                    try {
                        if ([Console]::KeyAvailable) {
                            $key = [Console]::ReadKey($true)
                            if ($key.Key -eq [ConsoleKey]::Q) { exit $lastCode }
                        }
                    } catch { }
                }
                Start-Sleep -Milliseconds 150
            }
        }
        exit $lastCode
    }
    $snapshot = Get-FleetLifecycleStatus $InstallRoot $lockHash $Job $Profile
    if ($Json) {
        $snapshot | ConvertTo-Json -Depth 10
    } else {
        Write-Output "Fleet status: $($snapshot.Result)"
        foreach ($row in @($snapshot.Jobs)) {
            $tabName = if ((Test-FleetProperty $row.Configured 'Tab') -and $row.Configured.Tab) { "$($row.Configured.Tab) / " } else { '' }
            $git = if ($row.Git -and $row.Git.State -eq 'observed') {
                $dirtyText = if ($row.Git.DirtyCount -gt 0) { ", $($row.Git.DirtyCount) dirty" } else { ', clean' }
                "git $($row.Git.Branch)$dirtyText"
            } else {
                'git unavailable'
            }
            $win = if ($row.Instance) { $row.Instance.Window.State } elseif ($row.Pending) { "pending ($($row.Pending.Window.State))" } else { 'absent' }
            Write-Output "- $tabName$($row.Id) [$($row.Configured.Client)] window: $win | $git | $($row.Configured.Directory)"
        }
        if ($snapshot.ProviderSessions -and $snapshot.ProviderSessions.Claude -and $snapshot.ProviderSessions.Claude.State -eq 'observed') {
            Write-Output "Claude sessions: $(@($snapshot.ProviderSessions.Claude.Sessions).Count)"
        }
        foreach ($line in @(Format-FleetLaunchStatusLines $snapshot.Launch)) { Write-Output $line }
    }
    exit $snapshot.ExitCode
}

if ($PrintPlan) {
    & (Join-Path $PSScriptRoot 'Open-Fleet.ps1') -PrintPlan -Job $Job -Profile $Profile -InstallRoot $InstallRoot -ManifestSnapshot $manifest
    exit 0
}

# A full launch opens the jobs of the saved launch selection and starts the services that it selects. -Job,
# -ResetPending and -Arrange act on jobs only.
# Start-Fleet passes the choice that the selector returned in -LaunchChoice. Without it no selector ran, and the saved file decides.
$launchSelection = $null
if (-not $Job -and -not $ResetPending -and -not $Arrange) {
    $launchSelection = if ($LaunchChoice) { Get-FleetChosenLaunchSelection $manifest $LaunchChoice } else { Get-FleetSavedLaunchSelection $manifest $InstallRoot $Profile }
}
# Assigned directly: an if expression would turn an empty selection into $null, which means every job.
$launchIds = $null
if ($launchSelection) { $launchIds = [string[]]@($launchSelection.SelectedJobs) }
$outcome = $null
$ollama = $null
$batchError = $null
try {
    $outcome = Invoke-FleetJobBatch $manifest $Job ([bool]$ResetPending) ([bool]$Arrange) $stateDirectory $lockHash $InstallRoot $Profile -LaunchIds $launchIds
} catch {
    $batchError = $_
}
# After the windows, so that a missing or slow server never holds them back. A job that fails to launch, even with an
# exception, does not stop it: the two do not affect each other. This is not a finally block: Ctrl+C stops the pipeline,
# which runs a finally block but no catch block and no code after the try, and it must not start a hidden server.
if ($launchSelection) {
    $ollama = if ($launchSelection.Ollama) { Start-FleetOllamaServer $manifest } else { Get-FleetOllamaState $manifest $false }
    if ($null -eq $outcome -and $ollama.State -ceq 'unavailable' -and -not $Quiet) { Write-Warning "Agent Fleet could not start ollama serve. $($ollama.Message)" }
}
if ($batchError) {
    # A quiet launch shows one popup, so it names the ollama failure too. A terminal already printed it as a warning.
    if ($Quiet -and $ollama -and $ollama.State -ceq 'unavailable') {
        throw "$($batchError.Exception.Message)`n`nAgent Fleet could not start ollama serve. $($ollama.Message)"
    }
    throw $batchError
}
$sideNotice = ''
if ($launchSelection) {
    $outcome | Add-Member -NotePropertyName Launch -NotePropertyValue (New-FleetLaunchReport $launchSelection $ollama)
    if ($ollama.State -ceq 'unavailable') { $sideNotice = "Agent Fleet could not start ollama serve. $($ollama.Message)" }
    # The selector asks again when the choice selects nothing, so only a session that cannot ask gets here.
    if (@($launchSelection.SelectedJobs).Count -eq 0 -and -not $launchSelection.Ollama) {
        $sideNotice = 'Agent Fleet started nothing, because your saved choice selects no job and no service. Run agent-fleet -Select to choose again.'
    }
}
$outcome | ConvertTo-Json -Depth 8
$launchFailed = $outcome.Result -in @('partial', 'error')
if ($sideNotice -and -not $Quiet) { Write-Warning $sideNotice }
# A quiet launch shows one notice: when a job failed too, the job notice below carries this one.
if ($sideNotice -and $Quiet -and -not $launchFailed) {
    try {
        $text = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($sideNotice))
        $popup = "`$null = (New-Object -ComObject WScript.Shell).Popup([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$text')), 30, 'Agent Fleet', 48)"
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($popup))
        Start-Process -FilePath $manifest.PowerShell -ArgumentList "-NoLogo -NoProfile -WindowStyle Hidden -EncodedCommand $encoded" -WindowStyle Hidden
    } catch { }
}
if ($launchFailed) {
    $launchNotice = Format-FleetLaunchNotice $outcome $Profile
    if ($sideNotice) { $launchNotice += "`n`n$sideNotice" }
    try {
        $notifyScript = Join-Path $InstallRoot 'notifications/FleetNotify.ps1'
        $notifyReceipt = Join-Path $InstallRoot 'notifications/install.json'
        if ((Test-Path -LiteralPath $notifyScript -PathType Leaf) -and (Test-Path -LiteralPath $notifyReceipt -PathType Leaf)) {
            & $notifyScript -Client Fleet -Event error -Message $launchNotice -Root (Join-Path $InstallRoot 'notifications') | Out-Null
        }
    } catch { }
    if ($Quiet) {
        # A quiet launch, such as the Startup shortcut, has no console. A separate process shows the notice,
        # so that the launch lock is not held while it waits for the person to close it.
        try {
            $text = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($launchNotice))
            $popup = "`$null = (New-Object -ComObject WScript.Shell).Popup([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$text')), 0, 'Agent Fleet', 48)"
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($popup))
            Start-Process -FilePath $manifest.PowerShell -ArgumentList "-NoLogo -NoProfile -WindowStyle Hidden -EncodedCommand $encoded" -WindowStyle Hidden
        } catch { }
    }
    exit 1
}
# Without this, the caller reads the exit code of the last native command that this script ran.
exit 0
