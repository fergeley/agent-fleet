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
    [ValidateSet('On', 'Off')][string]$AutoUpdate,
    [switch]$Update,
    [switch]$UpdateStatus,
    [switch]$NoUpdate,
    [switch]$Rollback,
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
    [switch]$Select,
    # For tests and other PowerShell callers: replaces the launch selector window. A command line cannot pass it.
    [scriptblock]$LaunchSelector = $null
)

$ErrorActionPreference = 'Stop'
$installRoot = $PSScriptRoot
if ($Profile -and $Profile -cnotmatch '^[a-z][a-z0-9-]{0,31}\z') {
    Write-Error "Invalid profile name: $Profile" -ErrorAction Continue
    exit 2
}
if ($Json -and -not $Status) { Write-Error '-Json requires -Status.' -ErrorAction Continue; exit 2 }
if ($Watch -and -not $Status) { Write-Error '-Watch requires -Status.' -ErrorAction Continue; exit 2 }
if ($Watch -and $Json) { Write-Error '-Watch cannot be combined with -Json.' -ErrorAction Continue; exit 2 }

# -Select opens the launch selector for a full launch, so it cannot go with a command that is not one. The flags are
# named in the order that the Unix launcher uses, then the Windows-only ones.
$selectConflicts = @(
    $(if ($PrintPlan) { '-PrintPlan' }), $(if ($Status) { '-Status' }), $(if ($Job) { '-Job' }), $(if ($NewWorktree) { '-NewWorktree' }),
    $(if ($CleanWorktree) { '-CleanWorktree' }), $(if ($Rollback) { '-Rollback' }), $(if ($OpenTab) { '-OpenTab' }), $(if ($Update) { '-Update' }),
    $(if ($Dispatch) { '-Dispatch' }), $(if ($Queue) { '-Queue' }), $(if ($ResetPending) { '-ResetPending' }), $(if ($Arrange) { '-Arrange' }),
    $(if ($UpdateStatus) { '-UpdateStatus' }), $(if ($AutoUpdate) { '-AutoUpdate' }), $(if ($InstallNotifications) { '-InstallNotifications' }),
    $(if ($UninstallNotifications) { '-UninstallNotifications' }), $(if ($TestNotifications) { '-TestNotifications' }),
    $(if ($StatusNotifications) { '-StatusNotifications' }), $(if ($MuteNotifications) { '-MuteNotifications' }),
    $(if ($UnmuteNotifications) { '-UnmuteNotifications' }), $(if ($ProbeNotifications) { '-ProbeNotifications' })
) | Where-Object { $_ }
if (($Select -or $LaunchSelector) -and $selectConflicts) {
    Write-Error "-Select only applies to a full launch and cannot be combined with $($selectConflicts -join ', ')." -ErrorAction Continue
    exit 2
}

if ($Status) {
    $started = [DateTime]::UtcNow.ToString('o')
    try {
        if ($PrintPlan -or $ResetPending -or $Arrange -or $AutoUpdate -or $Update -or $UpdateStatus -or $NoUpdate -or $Rollback -or
            $InstallNotifications -or $UninstallNotifications -or $TestNotifications -or $StatusNotifications -or
            $MuteNotifications -or $UnmuteNotifications -or $ProbeNotifications) {
            throw '-Status accepts only -Job, -Profile, -Json, -Watch, -IntervalSeconds, -MaxIterations, and -Quiet. It cannot be combined with a notification command.'
        }
        . (Join-Path $installRoot 'FleetUpdate.ps1')
        $receipt = Get-Content -LiteralPath (Join-Path $installRoot 'installation.json') -Raw | ConvertFrom-Json
        if ($receipt.InstallRoot -ne $installRoot) { throw 'The Fleet receipt identifies another installation.' }
        $runtime = Resolve-FleetRuntime $installRoot $receipt
        $options = @{ Status = $true; InstallRoot = $installRoot }
        if ($Job) { $options.Job = $Job }
        if ($Profile) { $options.Profile = $Profile }
        if ($Json) { $options.Json = $true }
        if ($Watch) { $options.Watch = $true; $options.IntervalSeconds = $IntervalSeconds; $options.MaxIterations = $MaxIterations }
        & (Join-Path $runtime 'Fleet.ps1') @options
        exit $LASTEXITCODE
    } catch {
        $failure = [ordered]@{ SchemaVersion = 2; CollectionStartedAtUtc = $started; CollectionFinishedAtUtc = [DateTime]::UtcNow.ToString('o'); Result = 'unavailable'; Jobs = @(); Diagnostics = @([ordered]@{ Code = 'status-unavailable'; Message = $_.Exception.Message; Path = $installRoot }); ExitCode = 2 }
        if ($Json) { $failure | ConvertTo-Json -Depth 4 } else { Write-Output "Fleet status unavailable: $($_.Exception.Message)" }
        exit 2
    }
}

# Only a full launch asks what to start. Every targeted or maintenance command skips the launch selector.
$fullLaunch = -not $selectConflicts

$notice = $null
$noticeExitCode = 1
$rollbackHint = $true
# The advice of the notice after a launch that stopped with an error, when another runtime was selected while it ran.
$updatedNotice = ''
$updateLock = $null
$launchChoice = $null
try {
    . (Join-Path $installRoot 'FleetUpdate.ps1')
    if ($fullLaunch) {
        # The selector runs before the launch lock: the person can take as long as they like, and -Status, -Dispatch
        # or -Arrange in another shell do not wait for them. The launch then applies the choice that the selector
        # returned, not the file that it saved to, so a save by another Fleet command in between changes nothing.
        $selectorScript = $null
        try {
            $preReceipt = Get-Content -LiteralPath (Join-Path $installRoot 'installation.json') -Raw | ConvertFrom-Json
            if ($preReceipt.InstallRoot -ne $installRoot) { throw 'The Fleet receipt identifies another installation.' }
            $candidate = Join-Path (Resolve-FleetRuntime $installRoot $preReceipt) 'Fleet.ps1'
            # A runtime from before 2.4.0, such as one that -Rollback selected, has no selector.
            if ((Get-Command -Name $candidate -CommandType ExternalScript).Parameters.ContainsKey('SelectLaunch')) { $selectorScript = $candidate }
        } catch {
            # The locked launch below reads the receipt and runtime again and reports the failure.
            if ($Select) { throw }
        }
        if ($selectorScript) {
            $selectArgs = @{ InstallRoot = $installRoot; SelectLaunch = $true }
            if ($Profile) { $selectArgs.Profile = $Profile }
            if ($Select) { $selectArgs.Select = $true }
            if ($LaunchSelector) { $selectArgs.LaunchSelector = $LaunchSelector }
            $decision = (& $selectorScript @selectArgs | Out-String) | ConvertFrom-Json
            if ($decision.Result -ceq 'cancel') {
                if (-not $Quiet) { Write-Output 'Launch cancelled. Nothing was started.' }
                exit 0
            }
            if ($decision.Result -ceq 'error' -and $decision.Reason -ceq 'not-interactive') {
                # A usage error: -Select was asked where no one can answer. A quiet launch shows it as the popup, without the -Rollback hint.
                if (-not $Quiet) { Write-Error $decision.Message -ErrorAction Continue; exit 2 }
                $rollbackHint = $false
                $noticeExitCode = 2
                throw $decision.Message
            }
            if ($decision.Result -ceq 'error') {
                # For example, the choice could not be saved: -Rollback would not help.
                $rollbackHint = $false
                throw $decision.Message
            }
            if ($decision.Prompted -and $null -ne $decision.Selection) { $launchChoice = $decision.Selection | ConvertTo-Json -Compress -Depth 4 }
            # The selector threw before anyone chose, for example because WinForms could not load: the launch uses the saved
            # choice. A session without a desktop does not get here: it answers 'non-interactive'. A manifest that cannot be read
            # or launched has Reason 'manifest' and no warning here, because the locked launch below reports that error.
            if ($decision.Reason -ceq 'unavailable' -and $decision.Message -and -not $Quiet) {
                Write-Warning "The launch selector could not run, so Fleet uses the saved choice: $($decision.Message)"
            }
        } elseif ($Select) {
            throw 'This Fleet runtime has no launch selector. Run agent-fleet -Update, or install Agent Fleet again.'
        }
    }
    $lockHash = Get-FleetEntryLockHash $installRoot $Profile
    $mutex = [Threading.Mutex]::new($false, "Local\AgentFleet.$lockHash.Launch")
    $acquired = $false
    try {
        try { $acquired = $mutex.WaitOne(90000) }
        catch [Threading.AbandonedMutexException] { $acquired = $true }
        if (-not $acquired) { throw 'Another Fleet launch or update is still running. Wait before trying again.' }
        # -AutoUpdate and -Rollback rewrite installation.json, which every profile shares, so they wait for an update of
        # another profile to finish instead of being overwritten by it.
        if ($AutoUpdate -or $Rollback) {
            $updateLock = Enter-FleetUpdateLock $installRoot 60000
            if (-not $updateLock) { throw 'Another Fleet update, rollback or installation is still running. Wait before trying again.' }
        }
        $receiptPath = Join-Path $installRoot 'installation.json'
        $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
        if ($receipt.InstallRoot -ne $installRoot) { throw 'The Fleet receipt identifies another installation.' }
        if ($AutoUpdate) {
            $receipt.AutoUpdateEnabled = $AutoUpdate -eq 'On'
            Write-FleetUpdateJson $receiptPath $receipt
            Write-Output "Automatic Fleet updates are $($AutoUpdate.ToLowerInvariant())."
            return
        }
        if ($UpdateStatus) {
            $statusPath = Join-Path $installRoot 'status.json'
            if (Test-Path -LiteralPath $statusPath) { Get-Content -LiteralPath $statusPath -Raw }
            else { [pscustomobject]@{ LastAttemptUtc = $null; Result = 'never'; Message = 'No Fleet update check has run.' } | ConvertTo-Json }
            return
        }
        if ($Rollback) {
            if ($null -eq $receipt.PreviousRuntime) { throw 'No previous Fleet runtime is available for rollback.' }
            $prevProtocol = if ($receipt.PreviousRuntime.PSObject.Properties.Match('UpdateProtocol').Count -gt 0 -and $receipt.PreviousRuntime.UpdateProtocol) { [int]$receipt.PreviousRuntime.UpdateProtocol } else { 2 }
            $previous = [pscustomobject]@{
                UpdateProtocol = $prevProtocol
                RuntimeDirectory = $receipt.PreviousRuntime.RuntimeDirectory
                ReleaseVersion = $receipt.PreviousRuntime.ReleaseVersion
            }
            [void](Resolve-FleetRuntime $installRoot $previous)
            $current = [ordered]@{
                UpdateProtocol = $receipt.UpdateProtocol
                RuntimeDirectory = $receipt.RuntimeDirectory
                ReleaseVersion = $receipt.ReleaseVersion
                SourceCommit = $receipt.SourceCommit
            }
            $receipt.UpdateProtocol = $prevProtocol
            $receipt.RuntimeDirectory = $receipt.PreviousRuntime.RuntimeDirectory
            $receipt.ReleaseVersion = $receipt.PreviousRuntime.ReleaseVersion
            $receipt.SourceCommit = $receipt.PreviousRuntime.SourceCommit
            $receipt.PreviousRuntime = $current
            $receipt.AutoUpdateEnabled = $false
            Write-FleetUpdateJson $receiptPath $receipt
            Write-Output "Fleet selected retained version $($receipt.ReleaseVersion). Automatic updates are off."
            return
        }
        $runtime = Resolve-FleetRuntime $installRoot $receipt
        if ($Update) {
            $result = Invoke-FleetUpdate $installRoot -Force
            $result | ConvertTo-Json -Depth 4
            if ($result.Result -eq 'error' -or $result.Result -eq 'busy') { exit 1 }
            return
        }
        $notificationArgs = @{}
        if ($InstallNotifications) { $notificationArgs.InstallNotifications = $true }
        if ($UninstallNotifications) { $notificationArgs.UninstallNotifications = $true }
        if ($TestNotifications) { $notificationArgs.TestNotifications = $true }
        if ($StatusNotifications) { $notificationArgs.StatusNotifications = $true }
        if ($MuteNotifications) { $notificationArgs.MuteNotifications = $true }
        if ($UnmuteNotifications) { $notificationArgs.UnmuteNotifications = $true }
        if ($ProbeNotifications) { $notificationArgs.ProbeNotifications = $true }
        if ($notificationArgs.Count -gt 0) {
            if ([int]$receipt.UpdateProtocol -lt 3) {
                throw 'Notification commands need the current runtime. Run agent-fleet -Rollback to select the newer runtime or reinstall Agent Fleet.'
            }
            if ($ConfigRoot) { $notificationArgs.ConfigRoot = $ConfigRoot }
            if ($Profile) { $notificationArgs.Profile = $Profile }
            if ($IgnoreEnvironment) { $notificationArgs.IgnoreEnvironment = $true }
            if ($DryRun) { $notificationArgs.DryRun = $true }
            & (Join-Path $runtime 'Fleet.ps1') -InstallRoot $installRoot @notificationArgs
            exit $LASTEXITCODE
        }
        if ($NewWorktree -or $CleanWorktree -or $OpenTab -or $Dispatch -or $Queue) {
            $opArgs = @{}
            if ($Profile) { $opArgs.Profile = $Profile }
            if ($NewWorktree) {
                $opArgs.NewWorktree = $NewWorktree
                if ($Repository) { $opArgs.Repository = $Repository }
                if ($BaseRef) { $opArgs.BaseRef = $BaseRef }
                if ($Branch) { $opArgs.Branch = $Branch }
                if ($Lock) { $opArgs.Lock = $true }
                if ($AllowWorktreeInclude) { $opArgs.AllowWorktreeInclude = $true }
            }
            if ($CleanWorktree) {
                $opArgs.CleanWorktree = $CleanWorktree
                if ($PSBoundParameters.ContainsKey('BaseRef')) { $opArgs.BaseRef = $BaseRef }
                if ($DryRun) { $opArgs.DryRun = $true }
                if ($Force) { $opArgs.Force = $true }
            }
            if ($OpenTab) {
                $opArgs.OpenTab = $true
                $opArgs.Client = $Client
                if ($Directory) { $opArgs.Directory = $Directory }
                if ($Repository) { $opArgs.Repository = $Repository }
                if ($Branch) { $opArgs.Branch = $Branch }
                if ($BaseRef) { $opArgs.BaseRef = $BaseRef }
                if ($TabTitle) { $opArgs.TabTitle = $TabTitle }
                if ($TabColor) { $opArgs.TabColor = $TabColor }
                if ($null -ne $ClientArgs) { $opArgs.ClientArgs = $ClientArgs }
                if ($Lock) { $opArgs.Lock = $true }
                if ($AllowWorktreeInclude) { $opArgs.AllowWorktreeInclude = $true }
            }
            if ($Dispatch) {
                $opArgs.Dispatch = $true
                $opArgs.Client = $Client
                $opArgs.Directory = $Directory
                $opArgs.Prompt = $Prompt
                if ($Model) { $opArgs.Model = $Model }
                if ($Name) { $opArgs.Name = $Name }
            }
            if ($Queue) {
                $opArgs.Queue = $true
                $opArgs.Thread = $Thread
                $opArgs.Message = $Message
                if ($Resume) { $opArgs.Resume = $true }
            }
            & (Join-Path $runtime 'Fleet.ps1') -InstallRoot $installRoot @opArgs
            exit $LASTEXITCODE
        }
        $launch = @{}
        if ($Job) { $launch.Job = $Job }
        if ($Profile) { $launch.Profile = $Profile }
        if ($PrintPlan) { $launch.PrintPlan = $true }
        if ($ResetPending) { $launch.ResetPending = $true }
        if ($Arrange) { $launch.Arrange = $true }
        if ($Quiet) { $launch.Quiet = $true }
        # Only an older runtime that -Rollback chose can lack -LaunchChoice. It has no launch selection either, so it opens every job.
        if ($launchChoice -and (Get-Command -Name (Join-Path $runtime 'Fleet.ps1') -CommandType ExternalScript).Parameters.ContainsKey('LaunchChoice')) { $launch.LaunchChoice = $launchChoice }
        $global:LASTEXITCODE = 0
        # A partial launch, and a launch that stops with an error, run the daily check too, so that a launch that fails every
        # day can still receive its fix. A launch that stopped after it recorded a pending launch holds that update back
        # until the pending launch is cleared, as the deferred message says. The error of the launch is reported after the check.
        $launchError = $null
        $updateResult = ''
        try { & (Join-Path $runtime 'Fleet.ps1') -InstallRoot $installRoot @launch } catch { $launchError = $_ }
        $fleetExitCode = $LASTEXITCODE
        if (-not ($PrintPlan -or $ResetPending -or $Arrange -or $NoUpdate)) {
            try {
                $result = Invoke-FleetUpdate $installRoot
                $updateResult = [string]$result.Result
                if ($result.Result -eq 'updated') {
                    if (-not $Quiet -and -not $launchError) { Write-Host $result.Message }
                } elseif (($result.Result -eq 'error' -or $result.Result -eq 'deferred') -and -not $Quiet) {
                    Write-Warning $result.Message
                }
            } catch {
                if (-not $Quiet) { Write-Warning 'The automatic Fleet update check could not finish.' }
            }
        }
        if ($launchError) {
            # When the selected runtime changed while this launch ran, by this check or by an update or rollback of another
            # profile, -Rollback would select the runtime that just failed. The notice asks for another launch instead. The
            # receipt is read again because an update can write it and still fail afterwards. When the check did not run
            # because another process held the update lock, that process can still select another version, so the notice
            # asks for another launch after it instead of a rollback.
            $receiptNow = try { Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json -ErrorAction Stop } catch { $null }
            $profileArgument = if ($Profile) { " -Profile $Profile" } else { '' }
            if ($receiptNow -and [string]$receiptNow.RuntimeDirectory -cne [string]$receipt.RuntimeDirectory) {
                $rollbackHint = $false
                $updatedNotice = "Fleet now uses version $($receiptNow.ReleaseVersion). Run agent-fleet$profileArgument again to use it."
                if (-not $Quiet) { Write-Host $updatedNotice }
            } elseif ($updateResult -ceq 'busy') {
                $rollbackHint = $false
                $updatedNotice = "Another Fleet update, rollback or installation was running. Run agent-fleet$profileArgument again when it has finished."
                if (-not $Quiet) { Write-Host $updatedNotice }
            }
            throw $launchError
        }
        if ($fleetExitCode) { exit $fleetExitCode }
    } finally {
        try { Exit-FleetUpdateLock $updateLock }
        finally {
            if ($acquired) { $mutex.ReleaseMutex() }
            $mutex.Dispose()
        }
    }
} catch {
    if (-not $Quiet) { throw }
    $notice = "Agent Fleet could not start: $($_.Exception.Message)"
    if ($updatedNotice) { $notice += "`n`n$updatedNotice" }
    elseif ($rollbackHint) { $notice += "`n`nIf an update damaged this version, run agent-fleet -Rollback." }
}
if ($notice) {
    $shell = New-Object -ComObject WScript.Shell
    [void]$shell.Popup($notice, 15, 'Agent Fleet', 48)
    exit $noticeExitCode
}
