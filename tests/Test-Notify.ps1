$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$runtimeRoot = Join-Path $repoRoot 'runtime'
. (Join-Path $runtimeRoot 'FleetNotifyInstall.ps1')

$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ('agent-fleet-notify-test-' + [Guid]::NewGuid().ToString('n'))
[void][IO.Directory]::CreateDirectory($tmpRoot)
$oldFleetClient = $env:FLEET_CLIENT
$oldFleetJob = $env:FLEET_JOB_ID
$oldFleetProfile = $env:FLEET_PROFILE
$env:FLEET_CLIENT = ''
$env:FLEET_JOB_ID = ''
$env:FLEET_PROFILE = ''

function Read-NotifyLog([string]$Path) {
    @(Get-Content -LiteralPath $Path | ForEach-Object { $_ | ConvertFrom-Json })
}

function Get-NotifyHandlerCount([string]$Path, [string]$Event) {
    $settings = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    $count = 0
    if (-not $settings.Contains('hooks') -or -not $settings['hooks'].Contains($Event)) { return 0 }
    foreach ($group in @($settings['hooks'][$Event])) {
        foreach ($handler in @($group['hooks'])) {
            if ([string]$handler['command'] -match 'FleetNotify\.ps1') { $count++ }
        }
    }
    $count
}

try {
    $notifyRoot = Join-Path $tmpRoot 'notifications'
    [void][IO.Directory]::CreateDirectory($notifyRoot)
    foreach ($file in @('FleetNotify.ps1', 'FleetNotifyInstall.ps1', 'FleetNotifyAntigravity.ps1', 'notifications.json')) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $notifyRoot $file) -Force
    }
    $notify = Join-Path $notifyRoot 'FleetNotify.ps1'
    $wrapper = Join-Path $notifyRoot 'FleetNotifyAntigravity.ps1'
    $logPath = Join-Path $notifyRoot 'notify.log'
    $overrideSounds = [ordered]@{
        done = [string](& $notify -Client Claude -Event done -Root $notifyRoot -Prepare | Select-Object -Last 1)
        attention = [string](& $notify -Client Claude -Event question -Root $notifyRoot -Prepare | Select-Object -Last 1)
        error = [string](& $notify -Client Claude -Event error -Root $notifyRoot -Prepare | Select-Object -Last 1)
    }
    Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue

    # 1. The matrix resolves the provider tone and event motif, and -LogOnly never plays audio.
    & $notify -Client Claude -Event done -Root $notifyRoot -LogOnly
    & $notify -Client Codex -Event permission -Root $notifyRoot -LogOnly
    $log = Read-NotifyLog $logPath
    if (@($log).Count -ne 2) { throw 'The notifier did not write one log line per event.' }
    if ($log[0].client -cne 'Claude' -or $log[0].event -cne 'done' -or $log[0].sound -notmatch 'Claude-done-' -or $log[0].tone -cne 'bell') {
        throw 'Claude done did not resolve to the expected bell motif.'
    }
    if ($log[1].client -cne 'Codex' -or $log[1].event -cne 'permission' -or $log[1].sound -notmatch 'Codex-permission-' -or $log[1].tone -cne 'pluck') {
        throw 'Codex permission did not resolve to the expected pluck motif.'
    }

    # 1b. Permission and question are distinct, and each provider keeps its own tone.
    & $notify -Client Claude -Event permission -Root $notifyRoot -LogOnly
    $permissionLog = @(Read-NotifyLog $logPath)[-1]
    & $notify -Client Claude -Event question -Root $notifyRoot -LogOnly
    $questionLog = @(Read-NotifyLog $logPath)[-1]
    if ($permissionLog.sound -ceq $questionLog.sound) { throw 'Permission and question resolved to the same sound.' }
    if ($permissionLog.tone -cne 'bell' -or $questionLog.tone -cne 'bell') { throw 'Claude did not use the bell tone for both events.' }
    & $notify -Client Codex -Event done -Root $notifyRoot -LogOnly
    $codexDone = @(Read-NotifyLog $logPath)[-1]
    if ($codexDone.tone -cne 'pluck') { throw 'Codex did not use the pluck tone.' }

    # 2. Mute skips a sound, and -Force bypasses the mute.
    '{"muted":true}' | Set-Content -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -NoNewline
    & $notify -Client Claude -Event done -Root $notifyRoot -LogOnly
    $last = @(Read-NotifyLog $logPath)[-1]
    if ($last.result -cne 'skipped-muted') { throw 'Mute did not skip the sound.' }
    & $notify -Client Claude -Event done -Root $notifyRoot -LogOnly -Force
    $last = @(Read-NotifyLog $logPath)[-1]
    if ($last.result -cne 'logged') { throw '-Force did not bypass the mute.' }

    # 3. A missing sound is logged and falls back without failing the hook.
    '{"Custom":{"done":"C:\\does-not-exist\\missing.wav"}}' | Set-Content -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -NoNewline
    & $notify -Client Custom -Event done -Root $notifyRoot -LogOnly -Force
    $last = @(Read-NotifyLog $logPath)[-1]
    if ($last.result -cne 'missing') { throw 'A missing sound did not produce the missing result.' }
    $missingPrepared = @(& $notify -Client Custom -Event done -Root $notifyRoot -Prepare)
    if (@($missingPrepared | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }).Count -ne 0) {
        throw '-Prepare printed a missing user path.'
    }
    $last = @(Read-NotifyLog $logPath)[-1]
    if ($last.result -cne 'missing') { throw 'A missing user path did not produce the missing result in -Prepare.' }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force

    # 4. The installer merges hooks, preserves unrelated hooks, is idempotent, and restores on uninstall.
    $configHome = Join-Path $tmpRoot 'home'
    $claudePath = Join-Path $configHome '.claude/settings.json'
    $codexPath = Join-Path $configHome '.codex/hooks.json'
    $antigravityPath = Join-Path $configHome '.gemini/config/hooks.json'
    $openCodePath = Join-Path $configHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $claudePath))
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $codexPath))
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $antigravityPath))
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $openCodePath))
    $claudeOriginal = '{"model":"opus","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo existing"}]}]}}'
    $codexOriginal = '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo existing"}]}]}}'
    $antigravityOriginal = '{"existing":{"Stop":[{"type":"command","command":"echo existing"}]}}'
    $openCodeOriginal = '{"$schema":"https://opencode.ai/v2/cli.json","theme":{"name":"one-dark"}}'
    $claudeOriginal | Set-Content -LiteralPath $claudePath -NoNewline
    $codexOriginal | Set-Content -LiteralPath $codexPath -NoNewline
    $antigravityOriginal | Set-Content -LiteralPath $antigravityPath -NoNewline
    $openCodeOriginal | Set-Content -LiteralPath $openCodePath -NoNewline

    $first = Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $configHome -IgnoreEnvironment
    if ($first.Result -cne 'installed') { throw 'The installer did not report installed.' }
    if ((Get-NotifyHandlerCount $claudePath 'Stop') -ne 1) { throw 'Claude Stop was not installed exactly once.' }
    if ((Get-NotifyHandlerCount $claudePath 'Notification') -ne 2) { throw 'Claude Notification was not installed exactly twice.' }
    if ((Get-NotifyHandlerCount $claudePath 'StopFailure') -ne 1) { throw 'Claude StopFailure was not installed exactly once.' }
    if ((Get-NotifyHandlerCount $codexPath 'Stop') -ne 1) { throw 'Codex Stop was not installed exactly once.' }
    if ((Get-NotifyHandlerCount $codexPath 'PermissionRequest') -ne 1) { throw 'Codex PermissionRequest was not installed exactly once.' }
    $codexInstalled = Get-Content -LiteralPath $codexPath -Raw | ConvertFrom-Json -AsHashtable
    if ([string]$codexInstalled['hooks']['PermissionRequest'][0]['hooks'][0]['command'] -notmatch 'permission') {
        throw 'Codex PermissionRequest did not use the permission event.'
    }
    $claude = Get-Content -LiteralPath $claudePath -Raw | ConvertFrom-Json -AsHashtable
    if (@($claude['hooks']['Stop'][0]['hooks']).Count -ne 1 -or [string]$claude['hooks']['Stop'][0]['hooks'][0]['command'] -notmatch 'echo existing') {
        throw 'Claude installer removed an unrelated hook.'
    }
    $claudeFleetHandlers = [Collections.Generic.List[object]]::new()
    foreach ($eventName in $claude['hooks'].Keys) {
        foreach ($group in @($claude['hooks'][$eventName])) {
            foreach ($handler in @($group['hooks'])) {
                if ($null -ne $handler -and [string]$handler['command'] -match 'FleetNotify') { $claudeFleetHandlers.Add($handler) }
            }
        }
    }
    if (@($claudeFleetHandlers | Where-Object { $_.Contains('_id') }).Count -gt 0) { throw 'Claude hooks still include _id.' }
    $antigravity = Get-Content -LiteralPath $antigravityPath -Raw | ConvertFrom-Json -AsHashtable
    if (-not $antigravity.Contains('existing') -or -not $antigravity.Contains('fleet-notify')) {
        throw 'Antigravity installer did not preserve the existing hook or add the Fleet hook.'
    }
    $openCode = Get-Content -LiteralPath $openCodePath -Raw | ConvertFrom-Json -AsHashtable
    if ($openCode['theme']['name'] -cne 'one-dark' -or -not $openCode['attention']['enabled']) {
        throw 'OpenCode installer did not preserve the theme or enable attention.'
    }

    $second = Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $configHome -IgnoreEnvironment
    if ((Get-NotifyHandlerCount $claudePath 'Stop') -ne 1) { throw 'The second install duplicated the Claude Stop hook.' }
    if ((Get-NotifyHandlerCount $codexPath 'Stop') -ne 1) { throw 'The second install duplicated the Codex Stop hook.' }
    $secondReceipt = Get-Content -LiteralPath (Join-Path $notifyRoot 'install.json') -Raw | ConvertFrom-Json -AsHashtable
    $secondOpen = @($secondReceipt['Files'] | Where-Object { [string]$_['Client'] -ceq 'OpenCode' })[0]
    if ($null -ne $secondOpen -and $secondOpen['OriginalAttention'] -is [System.Collections.IDictionary] -and
        $secondOpen['OriginalAttention'].Contains('sounds')) {
        throw 'A reinstall added an empty original sounds object.'
    }

    $status = Get-FleetNotifyStatus -InstallRoot $tmpRoot -ConfigRoot $configHome -IgnoreEnvironment
    if (-not $status.Installed -or -not $status.Hooks.Claude -or -not $status.Hooks.Codex -or -not $status.Hooks.Antigravity -or -not $status.Hooks.OpenCode) {
        throw 'The status did not report every installed hook.'
    }

    # 4b. A media-only user config is not reported as a Fleet hook.
    $mediaStatusHome = Join-Path $tmpRoot 'media-status-home'
    $mediaStatusPath = Join-Path $mediaStatusHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $mediaStatusPath))
    '{"attention":{"sounds":{"done":"C:\\Windows\\Media\\chimes.wav"}}}' | Set-Content -LiteralPath $mediaStatusPath -NoNewline
    $mediaStatus = Get-FleetNotifyStatus -InstallRoot $tmpRoot -ConfigRoot $mediaStatusHome -IgnoreEnvironment
    if ($mediaStatus.Hooks.OpenCode) { throw 'A media-only user config was reported as a Fleet hook.' }

    $removed = Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $configHome
    if ($removed.Result -cne 'uninstalled') { throw 'The uninstaller did not report uninstalled.' }
    if ((Get-Content -LiteralPath $claudePath -Raw).Trim() -cne $claudeOriginal) { throw 'Claude settings were not restored.' }
    if ((Get-Content -LiteralPath $codexPath -Raw).Trim() -cne $codexOriginal) { throw 'Codex hooks were not restored.' }
    if ((Get-Content -LiteralPath $antigravityPath -Raw).Trim() -cne $antigravityOriginal) { throw 'Antigravity hooks were not restored.' }
    if ((Get-Content -LiteralPath $openCodePath -Raw).Trim() -cne $openCodeOriginal) { throw 'OpenCode settings were not restored.' }

    # 4c. A local override install is reported as installed.
    $overrideHome = Join-Path $tmpRoot 'override-status-home'
    $overrideLocal = Join-Path $notifyRoot 'notifications.local.json'
    (@{ OpenCode = @{ done = $overrideSounds.done; attention = $overrideSounds.attention; error = $overrideSounds.error } } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $overrideLocal -NoNewline
    try {
        [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $overrideHome -IgnoreEnvironment)
        $overrideStatus = Get-FleetNotifyStatus -InstallRoot $tmpRoot -ConfigRoot $overrideHome -IgnoreEnvironment
        if (-not $overrideStatus.Hooks.OpenCode) { throw 'A local override install was not reported as installed.' }
    } finally {
        Remove-Item -LiteralPath $overrideLocal -Force
        Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    }

    # 4d. A single user sound is not reported as installed.
    $singleHome = Join-Path $tmpRoot 'single-status-home'
    $singlePath = Join-Path $singleHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $singlePath))
    '{"attention":{"sounds":{"done":"C:\\sounds\\user-done.wav"}}}' | Set-Content -LiteralPath $singlePath -NoNewline
    $singleStatus = Get-FleetNotifyStatus -InstallRoot $tmpRoot -ConfigRoot $singleHome -IgnoreEnvironment
    if ($singleStatus.Hooks.OpenCode) { throw 'A single user sound was reported as an installed Fleet hook.' }

    # 4e. Three user sounds are not reported as installed.
    $threeHome = Join-Path $tmpRoot 'three-status-home'
    $threePath = Join-Path $threeHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $threePath))
    '{"attention":{"sounds":{"done":"C:\\sounds\\user-done.wav","permission":"C:\\sounds\\user-permission.wav","question":"C:\\sounds\\user-question.wav"}}}' | Set-Content -LiteralPath $threePath -NoNewline
    $threeStatus = Get-FleetNotifyStatus -InstallRoot $tmpRoot -ConfigRoot $threeHome -IgnoreEnvironment
    if ($threeStatus.Hooks.OpenCode) { throw 'Three user sounds were reported as an installed Fleet hook.' }

    # 5. The Antigravity wrapper returns the decision that each hook expects and maps the tool name.
    $payload = '{"error":"boom","workspacePaths":["C:\\work\\job-3"]}'
    $stopOutput = $payload | pwsh.exe -NoLogo -NoProfile -File $wrapper -Event done -Root $notifyRoot -LogOnly
    if ($stopOutput -notmatch '"decision":"stop"') { throw 'The Antigravity Stop wrapper did not return the stop decision.' }
    $attentionOutput = $payload | pwsh.exe -NoLogo -NoProfile -File $wrapper -Event attention -Root $notifyRoot -LogOnly
    if ($attentionOutput -notmatch '"decision":"allow"') { throw 'The Antigravity PreToolUse wrapper did not return the allow decision.' }
    $permissionPayload = '{"tool_name":"ask_permission"}'
    $permissionOutput = $permissionPayload | pwsh.exe -NoLogo -NoProfile -File $wrapper -Event attention -Root $notifyRoot -LogOnly
    if ($permissionOutput -notmatch '"decision":"allow"') { throw 'The Antigravity permission wrapper did not allow the prompt.' }
    $questionPayload = '{"tool_name":"ask_question"}'
    $questionOutput = $questionPayload | pwsh.exe -NoLogo -NoProfile -File $wrapper -Event attention -Root $notifyRoot -LogOnly
    if ($questionOutput -notmatch '"decision":"allow"') { throw 'The Antigravity question wrapper did not allow the prompt.' }
    $lastEvents = @(Read-NotifyLog $logPath)[-2..-1] | ForEach-Object { $_.event }
    if ($lastEvents -notcontains 'permission' -or $lastEvents -notcontains 'question') { throw 'The Antigravity wrapper did not distinguish a permission from a question.' }

    # 6. The test command resolves every supported provider and event without playing audio.
    $sounds = @(Test-FleetNotifySounds -InstallRoot $tmpRoot -LogOnly)
    if ($sounds.Count -ne 17) { throw "Expected 17 provider/event sounds, found $($sounds.Count)." }
    if (@($sounds | Where-Object { $_.Tone -eq '' }).Count -ne 0) { throw 'A test sound did not resolve a provider tone.' }
    if (@($sounds | Where-Object { $_.Client -ceq 'OpenCode' -and $_.Event -ceq 'subagent_done' }).Count -ne 1) { throw 'The test command omitted the OpenCode subagent completion sound.' }
    if (@($sounds | Where-Object { $_.Client -ceq 'Fleet' -and $_.Event -ceq 'error' }).Count -ne 1) { throw 'The test command omitted the Fleet error sound.' }

    # 6b. The default focus policy keeps completion quiet while the terminal is focused.
    $matrix = Get-Content -LiteralPath (Join-Path $notifyRoot 'notifications.json') -Raw | ConvertFrom-Json -AsHashtable
    if ([string]$matrix['Focus']['done'] -cne 'unfocused') { throw 'The default done focus policy is not unfocused.' }

    # 6c. -Prepare writes a PCM WAV and -PathOnly leaves the cache alone.
    $pathOnlyRoot = Join-Path $tmpRoot 'path-only'
    [void][IO.Directory]::CreateDirectory($pathOnlyRoot)
    Copy-Item -LiteralPath (Join-Path $notifyRoot 'FleetNotify.ps1'), (Join-Path $notifyRoot 'notifications.json') -Destination $pathOnlyRoot -Force
    $prepared = [string](& (Join-Path $pathOnlyRoot 'FleetNotify.ps1') -Client Claude -Event done -Root $pathOnlyRoot -Prepare | Select-Object -Last 1)
    if (-not (Test-Path -LiteralPath $prepared -PathType Leaf)) { throw 'The prepared sound was not written.' }
    $header = [IO.File]::ReadAllBytes($prepared)
    if ($header.Length -lt 44 -or [Text.Encoding]::ASCII.GetString($header, 0, 4) -cne 'RIFF' -or [Text.Encoding]::ASCII.GetString($header, 8, 4) -cne 'WAVE') {
        throw 'The prepared sound is not a RIFF WAVE file.'
    }
    $pathOnly = [string](& (Join-Path $pathOnlyRoot 'FleetNotify.ps1') -Client Claude -Event subagent_done -Root $pathOnlyRoot -PathOnly | Select-Object -Last 1)
    if (Test-Path -LiteralPath $pathOnly -PathType Leaf) { throw '-PathOnly wrote a sound file.' }

    # 7. A toast message is data, not PowerShell code.
    $marker = Join-Path $tmpRoot 'toast-injection-marker.txt'
    $malicious = "`$(Set-Content -LiteralPath '$marker' -Value pwned)"
    & $notify -Client Claude -Event done -Root $notifyRoot -Message $malicious -Toast -Force | Out-Null
    Start-Sleep -Seconds 2
    if (Test-Path -LiteralPath $marker) { throw 'A toast message executed PowerShell code.' }

    # 8. Reinstall after an edit keeps the user's edit and removes only Fleet hooks on uninstall.
    $editHome = Join-Path $tmpRoot 'edit-home'
    $editClaude = Join-Path $editHome '.claude/settings.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $editClaude))
    '{"model":"opus"}' | Set-Content -LiteralPath $editClaude -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $editHome -IgnoreEnvironment)
    $edited = Get-Content -LiteralPath $editClaude -Raw | ConvertFrom-Json -AsHashtable
    $edited['hooks']['SessionStart'] = @([ordered]@{ hooks = @([ordered]@{ type = 'command'; command = 'echo user' }) })
    Write-FleetNotifyJson $editClaude $edited
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $editHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $editHome)
    $editedAfter = Get-Content -LiteralPath $editClaude -Raw | ConvertFrom-Json -AsHashtable
    if (-not $editedAfter['hooks'].Contains('SessionStart')) { throw 'The user SessionStart hook was lost.' }
    if ((Get-NotifyHandlerCount $editClaude 'Stop') -ne 0) { throw 'Fleet hooks remained after an edited-file uninstall.' }
    if ($editedAfter['hooks'].Contains('Stop') -or $editedAfter['hooks'].Contains('Notification') -or $editedAfter['hooks'].Contains('StopFailure')) {
        throw 'Empty Fleet event arrays remained after uninstall.'
    }

    # 9. A missing backup removes Fleet hooks instead of deleting the settings file.
    $missingHome = Join-Path $tmpRoot 'missing-backup-home'
    $missingClaude = Join-Path $missingHome '.claude/settings.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $missingClaude))
    '{"model":"opus"}' | Set-Content -LiteralPath $missingClaude -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $missingHome -IgnoreEnvironment)
    $missingReceipt = Get-Content -LiteralPath (Join-Path $notifyRoot 'install.json') -Raw | ConvertFrom-Json -AsHashtable
    foreach ($entry in @($missingReceipt['Files'])) {
        $backup = [string]$entry['Backup']
        if (-not [string]::IsNullOrWhiteSpace($backup)) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
    }
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $missingHome)
    if (-not (Test-Path -LiteralPath $missingClaude -PathType Leaf)) { throw 'A missing backup deleted the settings file.' }
    if ((Get-NotifyHandlerCount $missingClaude 'Stop') -ne 0) { throw 'Fleet hooks remained after a missing-backup uninstall.' }
    $missingAfter = Get-Content -LiteralPath $missingClaude -Raw | ConvertFrom-Json -AsHashtable
    if ($missingAfter.Contains('hooks')) { throw 'An empty hooks container remained after uninstall.' }

    # 9a. A corrupt backup is not copied over the live settings.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $staleHome = Join-Path $tmpRoot 'stale-backup-home'
    $staleClaude = Join-Path $staleHome '.claude/settings.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $staleClaude))
    '{"model":"old"}' | Set-Content -LiteralPath $staleClaude -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $staleHome -IgnoreEnvironment)
    $corruptHome = Join-Path $tmpRoot 'corrupt-backup-home'
    $corruptClaude = Join-Path $corruptHome '.claude/settings.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $corruptClaude))
    '{"model":"opus"}' | Set-Content -LiteralPath $corruptClaude -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $corruptHome -IgnoreEnvironment)
    $corruptReceipt = Get-Content -LiteralPath (Join-Path $notifyRoot 'install.json') -Raw | ConvertFrom-Json -AsHashtable
    $corruptEntry = @($corruptReceipt['Files'] | Where-Object { [string]$_['Path'] -ceq $corruptClaude })[0]
    if ($null -eq $corruptEntry) { throw 'The corrupt-backup receipt entry was not found.' }
    if ([string]$corruptEntry['Path'] -cne $corruptClaude) { throw 'The corrupt-backup test selected another path.' }
    '{' | Set-Content -LiteralPath ([string]$corruptEntry['Backup']) -NoNewline
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $corruptHome)
    if ((Get-Content -LiteralPath $corruptClaude -Raw).Trim() -eq '{') { throw 'A corrupt backup replaced the live settings.' }
    if ((Get-NotifyHandlerCount $corruptClaude 'Stop') -ne 0) { throw 'Fleet hooks remained after a corrupt-backup uninstall.' }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue

    # 9a2. A valid scalar backup is not restored over the live settings.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $scalarHome = Join-Path $tmpRoot 'scalar-backup-home'
    $scalarClaude = Join-Path $scalarHome '.claude/settings.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $scalarClaude))
    '{"model":"opus"}' | Set-Content -LiteralPath $scalarClaude -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $scalarHome -IgnoreEnvironment)
    $scalarReceipt = Get-Content -LiteralPath (Join-Path $notifyRoot 'install.json') -Raw | ConvertFrom-Json -AsHashtable
    $scalarEntry = @($scalarReceipt['Files'] | Where-Object { [string]$_['Path'] -ceq $scalarClaude })[0]
    if ($null -eq $scalarEntry) { throw 'The scalar-backup receipt entry was not found.' }
    '42' | Set-Content -LiteralPath ([string]$scalarEntry['Backup']) -NoNewline
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $scalarHome)
    if ((Get-Content -LiteralPath $scalarClaude -Raw).Trim() -eq '42') { throw 'A scalar backup replaced the live settings.' }
    if ((Get-NotifyHandlerCount $scalarClaude 'Stop') -ne 0) { throw 'Fleet hooks remained after a scalar-backup uninstall.' }

    # 9b. Uninstall does not throw when hooks is null.
    $nullHome = Join-Path $tmpRoot 'null-hooks-home'
    $nullClaude = Join-Path $nullHome '.claude/settings.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $nullClaude))
    '{"model":"opus"}' | Set-Content -LiteralPath $nullClaude -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $nullHome -IgnoreEnvironment)
    '{"model":"opus","hooks":null}' | Set-Content -LiteralPath $nullClaude -NoNewline
    try { [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $nullHome) } catch { throw "Uninstall threw on null hooks: $($_.Exception.Message)" }
    if ((Get-Content -LiteralPath $nullClaude -Raw).Trim() -cne '{"model":"opus","hooks":null}') { throw 'Null-hooks uninstall changed the file unexpectedly.' }

    # 9c. A missing matrix fails before any config is modified.
    $guardHome = Join-Path $tmpRoot 'guard-home'
    $guardClaude = Join-Path $guardHome '.claude/settings.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $guardClaude))
    $matrixPath = Join-Path $notifyRoot 'notifications.json'
    $matrixOff = Join-Path $notifyRoot 'notifications.json.off'
    Move-Item -LiteralPath $matrixPath -Destination $matrixOff
    try {
        $threw = $false
        try { [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $guardHome -IgnoreEnvironment) } catch { $threw = $true }
        if (-not $threw) { throw 'Install accepted a missing notification matrix.' }
        if (Test-Path -LiteralPath $guardClaude) { throw 'Install modified a config before validating the matrix.' }
    } finally {
        Move-Item -LiteralPath $matrixOff -Destination $matrixPath
    }

    # 9c2. A flat note array fails before any config is modified.
    $flatHome = Join-Path $tmpRoot 'flat-note-home'
    $flatClaude = Join-Path $flatHome '.claude/settings.json'
    $matrixText = Get-Content -LiteralPath $matrixPath -Raw
    try {
        $flatMatrix = Read-FleetNotifyJson $matrixPath
        $flatMatrix['Events']['done'] = @(523.25, 110)
        Write-FleetNotifyJson $matrixPath $flatMatrix
        $threw = $false
        try { [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $flatHome -IgnoreEnvironment) } catch { $threw = $true }
        if (-not $threw) { throw 'Install accepted a flat note array.' }
        if (Test-Path -LiteralPath $flatClaude) { throw 'Install modified a config before rejecting a flat note array.' }
    } finally {
        Set-Content -LiteralPath $matrixPath -Value $matrixText -NoNewline
    }

    # 9d. A malformed local override fails before any config is modified.
    $badLocal = Join-Path $notifyRoot 'notifications.local.json'
    $badHome = Join-Path $tmpRoot 'bad-local-home'
    $badClaude = Join-Path $badHome '.claude/settings.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $badClaude))
    '{bad json' | Set-Content -LiteralPath $badLocal -NoNewline
    try {
        $threw = $false
        try { [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $badHome -IgnoreEnvironment) } catch { $threw = $true }
        if (-not $threw) { throw 'Install accepted a malformed local override.' }
        if (Test-Path -LiteralPath $badClaude) { throw 'Install modified a config before validating the local override.' }
    } finally {
        Remove-Item -LiteralPath $badLocal -Force
    }

    # 9e. A valid scalar local override fails before any config is modified.
    $scalarLocal = Join-Path $notifyRoot 'notifications.local.json'
    $scalarLocalHome = Join-Path $tmpRoot 'scalar-local-home'
    $scalarLocalClaude = Join-Path $scalarLocalHome '.claude/settings.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $scalarLocalClaude))
    '42' | Set-Content -LiteralPath $scalarLocal -NoNewline
    try {
        $threw = $false
        try { [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $scalarLocalHome -IgnoreEnvironment) } catch { $threw = $true }
        if (-not $threw) { throw 'Install accepted a scalar local override.' }
        if (Test-Path -LiteralPath $scalarLocalClaude) { throw 'Install modified a config before validating the scalar local override.' }
        $statusThrew = $false
        try { [void](Get-FleetNotifyStatus -InstallRoot $tmpRoot -ConfigRoot $scalarLocalHome -IgnoreEnvironment) } catch { $statusThrew = $true }
        if (-not $statusThrew) { throw 'Status accepted a scalar local override.' }
        $muteThrew = $false
        try { [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true) } catch { $muteThrew = $true }
        if (-not $muteThrew) { throw 'Mute accepted a scalar local override.' }
    } finally {
        Remove-Item -LiteralPath $scalarLocal -Force
    }

    # 9f. A malformed later config fails before any client is modified.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $partialHome = Join-Path $tmpRoot 'partial-home'
    $partialClaude = Join-Path $partialHome '.claude/settings.json'
    $partialCodex = Join-Path $partialHome '.codex/hooks.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $partialClaude))
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $partialCodex))
    '{"model":"opus"}' | Set-Content -LiteralPath $partialClaude -NoNewline
    '{bad' | Set-Content -LiteralPath $partialCodex -NoNewline
    $threw = $false
    try { [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $partialHome -IgnoreEnvironment) } catch { $threw = $true }
    if (-not $threw) { throw 'Install accepted a malformed Codex config.' }
    if ((Get-Content -LiteralPath $partialClaude -Raw).Trim() -cne '{"model":"opus"}') { throw 'Claude was modified before the malformed Codex config failed.' }
    if (Test-Path -LiteralPath (Join-Path $notifyRoot 'install.json')) { throw 'A partial install wrote a receipt.' }

    # 9g. A locked later config fails before any client is modified.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $lockedHome = Join-Path $tmpRoot 'locked-home'
    $lockedClaude = Join-Path $lockedHome '.claude/settings.json'
    $lockedCodex = Join-Path $lockedHome '.codex/hooks.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $lockedClaude))
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $lockedCodex))
    '{"model":"opus"}' | Set-Content -LiteralPath $lockedClaude -NoNewline
    '{"hooks":{}}' | Set-Content -LiteralPath $lockedCodex -NoNewline
    $lockStream = [IO.File]::Open($lockedCodex, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        $threw = $false
        try { [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $lockedHome -IgnoreEnvironment) } catch { $threw = $true }
        if (-not $threw) { throw 'Install accepted a locked Codex config.' }
        if ((Get-Content -LiteralPath $lockedClaude -Raw).Trim() -cne '{"model":"opus"}') { throw 'Claude was modified before the locked Codex config failed.' }
        if (Test-Path -LiteralPath (Join-Path $notifyRoot 'install.json')) { throw 'A locked-config install wrote a receipt.' }
    } finally {
        $lockStream.Dispose()
    }

    # 10. OpenCode uninstall removes Fleet attention settings after an unrelated edit.
    $openHome = Join-Path $tmpRoot 'open-home'
    $openPath = Join-Path $openHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $openPath))
    '{"$schema":"https://opencode.ai/v2/cli.json","theme":{"name":"one-dark"},"attention":{"volume":0.9}}' | Set-Content -LiteralPath $openPath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $openHome -IgnoreEnvironment)
    $openSettings = Get-Content -LiteralPath $openPath -Raw | ConvertFrom-Json -AsHashtable
    $openSettings['theme']['name'] = 'light'
    $openSettings['attention']['volume'] = 0.5
    Write-FleetNotifyJson $openPath $openSettings
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $openHome)
    $openAfter = Get-Content -LiteralPath $openPath -Raw | ConvertFrom-Json -AsHashtable
    if ($openAfter['theme']['name'] -cne 'light') { throw 'The OpenCode edit was lost.' }
    if (-not $openAfter.Contains('attention') -or $openAfter['attention']['volume'] -ne 0.5) { throw 'The post-install OpenCode volume edit was lost.' }
    if ($openAfter['attention'].Contains('sounds')) { throw 'The Fleet OpenCode sounds remained after uninstall.' }

    # 10b. A user-owned Media sound survives uninstall.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $mediaHome = Join-Path $tmpRoot 'media-home'
    $mediaPath = Join-Path $mediaHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $mediaPath))
    '{"attention":{"sounds":{"done":"C:\\Windows\\Media\\chimes.wav"}}}' | Set-Content -LiteralPath $mediaPath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $mediaHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $mediaHome)
    $mediaAfter = Get-Content -LiteralPath $mediaPath -Raw | ConvertFrom-Json -AsHashtable
    if (-not $mediaAfter.Contains('attention') -or -not $mediaAfter['attention'].Contains('sounds') -or
        [string]$mediaAfter['attention']['sounds']['done'] -cne 'C:\Windows\Media\chimes.wav') {
        throw 'A user-owned Media sound was deleted.'
    }

    # 10b2. A five-key user sound map survives install and uninstall.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $fiveHome = Join-Path $tmpRoot 'five-user-sounds-home'
    $fivePath = Join-Path $fiveHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $fivePath))
    $fiveUserSounds = [ordered]@{
        done = 'C:\user-sounds\done.wav'
        permission = 'C:\user-sounds\permission.wav'
        question = 'C:\user-sounds\question.wav'
        error = 'C:\user-sounds\error.wav'
        subagent_done = 'C:\user-sounds\subagent.wav'
    }
    (@{ attention = @{ sounds = $fiveUserSounds } } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $fivePath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $fiveHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $fiveHome)
    $fiveAfter = Get-Content -LiteralPath $fivePath -Raw | ConvertFrom-Json -AsHashtable
    foreach ($key in @('done', 'permission', 'question', 'error', 'subagent_done')) {
        if ([string]$fiveAfter['attention']['sounds'][$key] -cne [string]$fiveUserSounds[$key]) {
            throw "A five-key user sound was deleted: $key"
        }
    }

    # 10c. A Fleet generated sound in the original is contamination and is removed.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $fleetDone = [string](& $notify -Client OpenCode -Event done -Root $notifyRoot -Prepare | Select-Object -Last 1)
    $fleetPermission = [string](& $notify -Client OpenCode -Event permission -Root $notifyRoot -Prepare | Select-Object -Last 1)
    $contamHome = Join-Path $tmpRoot 'contam-home'
    $contamPath = Join-Path $contamHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $contamPath))
    (@{ attention = @{ sounds = @{ done = $fleetPermission } } } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $contamPath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $contamHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $contamHome)
    $contamAfter = Get-Content -LiteralPath $contamPath -Raw | ConvertFrom-Json -AsHashtable
    if ($contamAfter.Contains('attention') -and $contamAfter['attention'].Contains('sounds') -and $contamAfter['attention']['sounds'].Contains('done')) {
        throw 'A Fleet generated sound remained after uninstall.'
    }

    # 10d. A reinstall after a volume edit keeps the edited volume on uninstall.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $reinstallHome = Join-Path $tmpRoot 'reinstall-home'
    $reinstallPath = Join-Path $reinstallHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $reinstallPath))
    '{"attention":{"volume":0.9}}' | Set-Content -LiteralPath $reinstallPath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $reinstallHome -IgnoreEnvironment)
    $reinstallSettings = Get-Content -LiteralPath $reinstallPath -Raw | ConvertFrom-Json -AsHashtable
    $reinstallSettings['attention']['volume'] = 0.5
    Write-FleetNotifyJson $reinstallPath $reinstallSettings
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $reinstallHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $reinstallHome)
    $reinstallAfter = Get-Content -LiteralPath $reinstallPath -Raw | ConvertFrom-Json -AsHashtable
    if (-not $reinstallAfter.Contains('attention') -or $reinstallAfter['attention']['volume'] -ne 0.5) {
        throw 'A reinstall reverted the user volume edit.'
    }

    # 10e. A user sound outside the Fleet cache is restored under the same key.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $sameHome = Join-Path $tmpRoot 'same-sound-home'
    $samePath = Join-Path $sameHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $samePath))
    (@{ attention = @{ sounds = @{ done = 'C:\user-sounds\done.wav' } } } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $samePath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $sameHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $sameHome)
    $sameAfter = Get-Content -LiteralPath $samePath -Raw | ConvertFrom-Json -AsHashtable
    if (-not $sameAfter.Contains('attention') -or -not $sameAfter['attention'].Contains('sounds') -or
        [string]$sameAfter['attention']['sounds']['done'] -ine 'C:\user-sounds\done.wav') {
        throw 'A same-key user sound was deleted.'
    }

    # 10f. An empty Fleet-created attention object is removed.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $emptyHome = Join-Path $tmpRoot 'empty-attention-home'
    $emptyPath = Join-Path $emptyHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $emptyPath))
    '{"$schema":"https://opencode.ai/v2/cli.json","theme":{"name":"one-dark"}}' | Set-Content -LiteralPath $emptyPath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $emptyHome -IgnoreEnvironment)
    $emptySettings = Get-Content -LiteralPath $emptyPath -Raw | ConvertFrom-Json -AsHashtable
    $emptySettings['theme']['name'] = 'light'
    Write-FleetNotifyJson $emptyPath $emptySettings
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $emptyHome)
    $emptyAfter = Get-Content -LiteralPath $emptyPath -Raw | ConvertFrom-Json -AsHashtable
    if ($emptyAfter.Contains('attention')) { throw 'An empty attention container remained.' }

    # 10g. A lost receipt reinstall cleans Fleet settings instead of treating them as original.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $lostHome = Join-Path $tmpRoot 'lost-receipt-home'
    $lostPath = Join-Path $lostHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $lostPath))
    '{"$schema":"https://opencode.ai/v2/cli.json","theme":{"name":"one-dark"}}' | Set-Content -LiteralPath $lostPath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $lostHome -IgnoreEnvironment)
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $lostHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $lostHome)
    $lostAfter = Get-Content -LiteralPath $lostPath -Raw | ConvertFrom-Json -AsHashtable
    if ($lostAfter.Contains('attention')) { throw 'A lost-receipt reinstall left Fleet attention settings.' }
    $lostClaude = Join-Path $lostHome '.claude/settings.json'
    if ((Test-Path -LiteralPath $lostClaude -PathType Leaf) -and (Get-NotifyHandlerCount $lostClaude 'Stop') -ne 0) {
        throw 'A lost-receipt reinstall left Fleet Claude hooks.'
    }

    # 10j. A lost receipt with a removed local override still cleans the old Fleet state.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $oldOverride = Join-Path $notifyRoot 'notifications.local.json'
    (@{ OpenCode = @{ done = $overrideSounds.done; attention = $overrideSounds.attention; error = $overrideSounds.error } } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $oldOverride -NoNewline
    $oldHome = Join-Path $tmpRoot 'old-override-home'
    $oldPath = Join-Path $oldHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $oldPath))
    '{"$schema":"https://opencode.ai/v2/cli.json","theme":{"name":"one-dark"},"attention":{"volume":0.9}}' | Set-Content -LiteralPath $oldPath -NoNewline
    try {
        [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $oldHome -IgnoreEnvironment)
        Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force
        Remove-Item -LiteralPath $oldOverride -Force
        [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $oldHome -IgnoreEnvironment)
        [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $oldHome)
    } finally {
        if (Test-Path -LiteralPath $oldOverride) { Remove-Item -LiteralPath $oldOverride -Force }
    }
    $oldAfter = Get-Content -LiteralPath $oldPath -Raw | ConvertFrom-Json -AsHashtable
    if ($oldAfter.Contains('attention') -and $oldAfter['attention'].Contains('sounds')) {
        throw 'A lost-receipt override install left Fleet OpenCode sounds.'
    }
    if (-not $oldAfter.Contains('attention') -or $oldAfter['attention']['volume'] -ne 0.9) {
        throw 'A lost-receipt override install lost the user OpenCode volume.'
    }

    # 10h. A .. path alias reuses the receipt entry.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $aliasHome = Join-Path $tmpRoot 'alias-home'
    $aliasPath = Join-Path $aliasHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $aliasPath))
    '{"attention":{"volume":0.8}}' | Set-Content -LiteralPath $aliasPath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $aliasHome -IgnoreEnvironment)
    $aliasSpelling = Join-Path (Join-Path $aliasHome '..') (Split-Path -Leaf $aliasHome)
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $aliasSpelling -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $aliasHome)
    $aliasAfter = Get-Content -LiteralPath $aliasPath -Raw | ConvertFrom-Json -AsHashtable
    if ($aliasAfter.Contains('attention') -and $aliasAfter['attention'].Contains('sounds')) {
        throw 'A path alias left Fleet OpenCode sounds after uninstall.'
    }

    # 10k. A junction alias reuses the receipt entry.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $realHome = Join-Path $tmpRoot 'real-home'
    $realPath = Join-Path $realHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $realPath))
    '{"attention":{"volume":0.9}}' | Set-Content -LiteralPath $realPath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $realHome -IgnoreEnvironment)
    $linkHome = Join-Path $tmpRoot 'link-home'
    New-Item -ItemType Junction -Path $linkHome -Target $realHome | Out-Null
    try {
        [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $linkHome -IgnoreEnvironment)
        [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $realHome)
        $realAfter = Get-Content -LiteralPath $realPath -Raw | ConvertFrom-Json -AsHashtable
        if ($realAfter.Contains('attention') -and $realAfter['attention'].Contains('sounds')) {
            throw 'A junction alias left Fleet OpenCode sounds after uninstall.'
        }
        if (-not $realAfter.Contains('attention') -or $realAfter['attention']['volume'] -ne 0.9) {
            throw 'A junction alias lost the user OpenCode volume.'
        }
    } finally {
        try { [IO.Directory]::Delete($linkHome) } catch { }
    }

    # 10l. A junction removed before uninstall does not hide the real config.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $goneHome = Join-Path $tmpRoot 'junction-gone-home'
    $gonePath = Join-Path $goneHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $gonePath))
    '{"attention":{"volume":0.7}}' | Set-Content -LiteralPath $gonePath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $goneHome -IgnoreEnvironment)
    $goneLink = Join-Path $tmpRoot 'junction-gone-link'
    New-Item -ItemType Junction -Path $goneLink -Target $goneHome | Out-Null
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $goneLink -IgnoreEnvironment)
    [IO.Directory]::Delete($goneLink)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $goneHome)
    $goneAfter = Get-Content -LiteralPath $gonePath -Raw | ConvertFrom-Json -AsHashtable
    if ($goneAfter.Contains('attention') -and $goneAfter['attention'].Contains('sounds')) {
        throw 'A removed junction left Fleet OpenCode sounds after uninstall.'
    }
    if (-not $goneAfter.Contains('attention') -or $goneAfter['attention']['volume'] -ne 0.7) {
        throw 'A removed junction lost the user OpenCode volume.'
    }

    # 10m. A lost receipt with one Fleet sound removed still cleans the old override.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $fourOverride = Join-Path $notifyRoot 'notifications.local.json'
    (@{ OpenCode = @{ done = $overrideSounds.done; attention = $overrideSounds.attention; error = $overrideSounds.error } } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $fourOverride -NoNewline
    $fourHome = Join-Path $tmpRoot 'four-sound-home'
    $fourPath = Join-Path $fourHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $fourPath))
    '{"attention":{"volume":0.6}}' | Set-Content -LiteralPath $fourPath -NoNewline
    try {
        [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $fourHome -IgnoreEnvironment)
        $fourSettings = Get-Content -LiteralPath $fourPath -Raw | ConvertFrom-Json -AsHashtable
        $fourSettings['attention']['enabled'] = $false
        $fourSettings['attention']['sounds'].Remove('subagent_done')
        Write-FleetNotifyJson $fourPath $fourSettings
        Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force
        Remove-Item -LiteralPath $fourOverride -Force
        [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $fourHome -IgnoreEnvironment)
        [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $fourHome)
    } finally {
        if (Test-Path -LiteralPath $fourOverride) { Remove-Item -LiteralPath $fourOverride -Force }
    }
    $fourAfter = Get-Content -LiteralPath $fourPath -Raw | ConvertFrom-Json -AsHashtable
    if ($fourAfter.Contains('attention') -and $fourAfter['attention'].Contains('sounds')) {
        throw 'A four-key lost-receipt install left Fleet OpenCode sounds.'
    }
    if ($fourAfter.Contains('attention') -and $fourAfter['attention'].Contains('enabled') -and [bool]$fourAfter['attention']['enabled']) {
        throw 'A four-key lost-receipt install lost the user disabled state.'
    }
    if (-not $fourAfter.Contains('attention') -or $fourAfter['attention']['volume'] -ne 0.6) {
        throw 'A four-key lost-receipt install lost the user OpenCode volume.'
    }

    # 10i. A different-key Fleet sound with forward slashes is removed.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $slashHome = Join-Path $tmpRoot 'slash-home'
    $slashPath = Join-Path $slashHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $slashPath))
    $slashSound = $fleetPermission -replace '\\', '/'
    (@{ attention = @{ sounds = @{ done = $slashSound } } } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $slashPath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $slashHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $slashHome)
    $slashAfter = Get-Content -LiteralPath $slashPath -Raw | ConvertFrom-Json -AsHashtable
    if ($slashAfter.Contains('attention') -and $slashAfter['attention'].Contains('sounds') -and $slashAfter['attention']['sounds'].Contains('done')) {
        throw 'A forward-slash Fleet sound remained after uninstall.'
    }

    # 11. A dry-run mute does not write the local settings file.
    $dryLocal = Join-Path $notifyRoot 'notifications.local.json'
    if (Test-Path -LiteralPath $dryLocal) { Remove-Item -LiteralPath $dryLocal -Force }
    $dryResult = Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -DryRun
    if ($dryResult.Result -cne 'planned' -or (Test-Path -LiteralPath $dryLocal)) { throw 'A dry-run mute wrote the local settings file.' }

    # 11b. A dry-run install leaves no target directories behind and writes no log.
    $dryInstallHome = Join-Path $tmpRoot 'dry-install-home'
    $logBefore = if (Test-Path -LiteralPath $logPath) { @(Get-Content -LiteralPath $logPath).Count } else { 0 }
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $dryInstallHome -IgnoreEnvironment -DryRun)
    $logAfter = if (Test-Path -LiteralPath $logPath) { @(Get-Content -LiteralPath $logPath).Count } else { 0 }
    if (Test-Path -LiteralPath $dryInstallHome) { throw 'A dry-run install created target directories.' }
    if ($logAfter -ne $logBefore) { throw 'A dry-run install wrote notification log entries.' }

    # 12. The path helpers honor config-directory variables; -ConfigRoot is the fallback home.
    $envHome = Join-Path $tmpRoot 'env-home'
    $claudeEnv = Join-Path $tmpRoot 'claude-env'
    $codexEnv = Join-Path $tmpRoot 'codex-env'
    $xdgEnv = Join-Path $tmpRoot 'xdg-env'
    [void][IO.Directory]::CreateDirectory($envHome)
    [void][IO.Directory]::CreateDirectory($claudeEnv)
    [void][IO.Directory]::CreateDirectory($codexEnv)
    [void][IO.Directory]::CreateDirectory($xdgEnv)
    $oldClaude = $env:CLAUDE_CONFIG_DIR
    $oldCodex = $env:CODEX_HOME
    $oldXdg = $env:XDG_CONFIG_HOME
    try {
        $env:CLAUDE_CONFIG_DIR = $claudeEnv
        $env:CODEX_HOME = $codexEnv
        $env:XDG_CONFIG_HOME = $xdgEnv
        if ((Get-FleetNotifyClaudePath '') -cne (Join-Path $claudeEnv 'settings.json')) { throw 'CLAUDE_CONFIG_DIR was ignored.' }
        if ((Get-FleetNotifyCodexPath '') -cne (Join-Path $codexEnv 'hooks.json')) { throw 'CODEX_HOME was ignored.' }
        if ((Get-FleetNotifyOpenCodePath '') -cne (Join-Path $xdgEnv 'opencode/cli.json')) { throw 'XDG_CONFIG_HOME was ignored.' }
        [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $envHome)
        if (-not (Test-Path -LiteralPath (Join-Path $claudeEnv 'settings.json') -PathType Leaf)) { throw 'CLAUDE_CONFIG_DIR was ignored by the installer.' }
        if (-not (Test-Path -LiteralPath (Join-Path $codexEnv 'hooks.json') -PathType Leaf)) { throw 'CODEX_HOME was ignored by the installer.' }
        if (-not (Test-Path -LiteralPath (Join-Path $xdgEnv 'opencode/cli.json') -PathType Leaf)) { throw 'XDG_CONFIG_HOME was ignored by the installer.' }
        if (Test-Path -LiteralPath (Join-Path $envHome '.claude/settings.json') -PathType Leaf) { throw 'CLAUDE_CONFIG_DIR did not override the home root.' }
        if (-not (Test-Path -LiteralPath (Join-Path $envHome '.gemini/config/hooks.json') -PathType Leaf)) { throw 'The Antigravity hook did not use the home root.' }
    } finally {
        $env:CLAUDE_CONFIG_DIR = $oldClaude
        $env:CODEX_HOME = $oldCodex
        $env:XDG_CONFIG_HOME = $oldXdg
    }

    # 12b. Changing a config-directory variable keeps the old receipt entry for uninstall.
    $orphanBase = Join-Path $tmpRoot 'orphan-base'
    $claudeA = Join-Path $tmpRoot 'claude-a'
    $claudeB = Join-Path $tmpRoot 'claude-b'
    $codexA = Join-Path $tmpRoot 'codex-a'
    $xdgA = Join-Path $tmpRoot 'xdg-a'
    foreach ($dir in @($orphanBase, $claudeA, $claudeB, $codexA, $xdgA)) { [void][IO.Directory]::CreateDirectory($dir) }
    $oldClaude = $env:CLAUDE_CONFIG_DIR
    $oldCodex = $env:CODEX_HOME
    $oldXdg = $env:XDG_CONFIG_HOME
    try {
        $env:CODEX_HOME = $codexA
        $env:XDG_CONFIG_HOME = $xdgA
        $env:CLAUDE_CONFIG_DIR = $claudeA
        [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $orphanBase)
        $env:CLAUDE_CONFIG_DIR = $claudeB
        [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $orphanBase)
        [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $orphanBase)
        $oldClaudeFile = Join-Path $claudeA 'settings.json'
        if ((Test-Path -LiteralPath $oldClaudeFile -PathType Leaf) -and (Get-NotifyHandlerCount $oldClaudeFile 'Stop') -ne 0) {
            throw 'The old Claude config kept Fleet hooks after uninstall.'
        }
    } finally {
        $env:CLAUDE_CONFIG_DIR = $oldClaude
        $env:CODEX_HOME = $oldCodex
        $env:XDG_CONFIG_HOME = $oldXdg
    }

    # 12c. A profile manifest supplies the PowerShell path.
    $profileRoot = Join-Path $tmpRoot 'profile-install'
    [void][IO.Directory]::CreateDirectory((Join-Path $profileRoot 'profiles/work'))
    '{"PowerShell":"C:\\profile-pwsh.exe"}' | Set-Content -LiteralPath (Join-Path $profileRoot 'profiles/work/manifest.json') -NoNewline
    if ((Get-FleetNotifyPowerShellPath $profileRoot 'work') -cne 'C:\profile-pwsh.exe') { throw 'The profile manifest PowerShell path was ignored.' }

    # 13. The Fleet error entry resolves.
    & $notify -Client Fleet -Event error -Root $notifyRoot -LogOnly -Force | Out-Null
    $fleetLog = @(Read-NotifyLog $logPath)[-1]
    if ($fleetLog.client -cne 'Fleet' -or $fleetLog.sound -notmatch 'Fleet-error-' -or $fleetLog.tone -cne 'neutral') { throw 'The Fleet error sound did not resolve.' }

    # 14. An Antigravity Stop payload with an error plays the error sound.
    $errorPayload = '{"error":"boom","workspacePaths":["C:\\work\\job-3"]}'
    $errorOutput = $errorPayload | pwsh.exe -NoLogo -NoProfile -File $wrapper -Event done -Root $notifyRoot -LogOnly
    if ($errorOutput -notmatch '"decision":"stop"') { throw 'The Antigravity error wrapper did not return the stop decision.' }
    $errorLog = @(Read-NotifyLog $logPath)[-1]
    if ($errorLog.client -cne 'Antigravity' -or $errorLog.event -cne 'error') { throw 'The Antigravity wrapper did not select the error event.' }

    # 15. Mute and unmute also update the installed OpenCode attention sound.
    $muteHome = Join-Path $tmpRoot 'mute-home'
    $mutePath = Join-Path $muteHome '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $muteHome -IgnoreEnvironment)
    $muteResult = Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $muteHome -IgnoreEnvironment
    if ($muteResult.OpenCode -cne 'muted') { throw "OpenCode was not muted: $($muteResult.OpenCode)" }
    $mutedSettings = Get-Content -LiteralPath $mutePath -Raw | ConvertFrom-Json -AsHashtable
    if ([bool]$mutedSettings['attention']['sound']) { throw 'Mute left the OpenCode sound enabled.' }
    $unmuteResult = Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $false -ConfigRoot $muteHome -IgnoreEnvironment
    if ($unmuteResult.OpenCode -cne 'unmuted') { throw "OpenCode was not unmuted: $($unmuteResult.OpenCode)" }
    $unmutedSettings = Get-Content -LiteralPath $mutePath -Raw | ConvertFrom-Json -AsHashtable
    if (-not [bool]$unmutedSettings['attention']['sound']) { throw 'Unmute did not restore the OpenCode sound.' }
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $muteHome -IgnoreEnvironment)
    $mutedBeforeReinstall = Get-Content -LiteralPath $mutePath -Raw | ConvertFrom-Json -AsHashtable
    if ([bool]$mutedBeforeReinstall['attention']['sound']) { throw 'The second mute did not disable the OpenCode sound.' }
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $muteHome -IgnoreEnvironment)
    $muteReceipt = Get-Content -LiteralPath (Join-Path $notifyRoot 'install.json') -Raw | ConvertFrom-Json -AsHashtable
    $muteEntry = @($muteReceipt['Files'] | Where-Object { [string]$_['Client'] -ceq 'OpenCode' })[0]
    $muteOriginal = $muteEntry['OriginalAttention']
    if ($muteOriginal -is [System.Collections.IDictionary] -and $muteOriginal.Contains('sound') -and -not [bool]$muteOriginal['sound']) {
        throw 'A reinstall while muted recorded a false original OpenCode sound.'
    }
    $mutedInstall = Get-Content -LiteralPath $mutePath -Raw | ConvertFrom-Json -AsHashtable
    if ([bool]$mutedInstall['attention']['sound']) { throw 'A reinstall while muted left the OpenCode sound enabled.' }
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $false -ConfigRoot $muteHome -IgnoreEnvironment)
    $unmutedInstall = Get-Content -LiteralPath $mutePath -Raw | ConvertFrom-Json -AsHashtable
    if (-not [bool]$unmutedInstall['attention']['sound']) { throw 'Unmute after a muted reinstall did not restore the OpenCode sound.' }
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $muteHome)
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15b. Uninstall while muted restores the OpenCode sound instead of keeping the mute.
    $uninstallMuteHome = Join-Path $tmpRoot 'uninstall-mute-home'
    $uninstallMutePath = Join-Path $uninstallMuteHome '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $uninstallMuteHome -IgnoreEnvironment)
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $uninstallMuteHome -IgnoreEnvironment)
    $mutedForUninstall = Get-Content -LiteralPath $uninstallMutePath -Raw | ConvertFrom-Json -AsHashtable
    if ([bool]$mutedForUninstall['attention']['sound']) { throw 'The uninstall mute setup did not disable the OpenCode sound.' }
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $uninstallMuteHome -IgnoreEnvironment)
    if (Test-Path -LiteralPath $uninstallMutePath -PathType Leaf) {
        $afterUninstallMute = Get-Content -LiteralPath $uninstallMutePath -Raw | ConvertFrom-Json -AsHashtable
        if ($afterUninstallMute.Contains('attention') -and $afterUninstallMute['attention'].Contains('sound') -and -not [bool]$afterUninstallMute['attention']['sound']) {
            throw 'Uninstall left the OpenCode sound muted.'
        }
    }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15c. Mute and unmute follow the installed path when the config root changes.
    $changedA = Join-Path $tmpRoot 'mute-root-a'
    $changedB = Join-Path $tmpRoot 'mute-root-b'
    $changedPath = Join-Path $changedA '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $changedA -IgnoreEnvironment)
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $changedA -IgnoreEnvironment)
    $changedMuted = Get-Content -LiteralPath $changedPath -Raw | ConvertFrom-Json -AsHashtable
    if ([bool]$changedMuted['attention']['sound']) { throw 'The changed-root mute did not disable the installed OpenCode sound.' }
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $false -ConfigRoot $changedB -IgnoreEnvironment)
    $changedUnmuted = Get-Content -LiteralPath $changedPath -Raw | ConvertFrom-Json -AsHashtable
    if (-not [bool]$changedUnmuted['attention']['sound']) { throw 'Unmute from another config root did not restore the installed OpenCode sound.' }
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $changedB -IgnoreEnvironment)
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15d. Unmute still restores the installed file after the receipt and history are lost.
    $lostMuteHome = Join-Path $tmpRoot 'lost-mute-home'
    $lostMutePath = Join-Path $lostMuteHome '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $lostMuteHome -IgnoreEnvironment)
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $lostMuteHome -IgnoreEnvironment)
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'history.json') -Force -ErrorAction SilentlyContinue
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $false -ConfigRoot $lostMuteHome -IgnoreEnvironment)
    $lostMuteAfter = Get-Content -LiteralPath $lostMutePath -Raw | ConvertFrom-Json -AsHashtable
    if (-not [bool]$lostMuteAfter['attention']['sound']) { throw 'Unmute after a lost receipt did not restore the OpenCode sound.' }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15e. Reinstall at a new config root while muted restores the old file and mutes the new one.
    $moveA = Join-Path $tmpRoot 'mute-move-a'
    $moveB = Join-Path $tmpRoot 'mute-move-b'
    $movePathA = Join-Path $moveA '.config/opencode/cli.json'
    $movePathB = Join-Path $moveB '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $moveA -IgnoreEnvironment)
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $moveA -IgnoreEnvironment)
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $moveB -IgnoreEnvironment)
    $moveAfterA = Get-Content -LiteralPath $movePathA -Raw | ConvertFrom-Json -AsHashtable
    $moveAfterB = Get-Content -LiteralPath $movePathB -Raw | ConvertFrom-Json -AsHashtable
    if (-not [bool]$moveAfterA['attention']['sound']) { throw 'The old OpenCode root stayed muted after the install moved.' }
    if ([bool]$moveAfterB['attention']['sound']) { throw 'The new OpenCode root was not muted after the install moved.' }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15f. Five stale Fleet paths are treated as Fleet state, not user sounds.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'history.json') -Force -ErrorAction SilentlyContinue
    $staleHome = Join-Path $tmpRoot 'stale-fleet-home'
    $stalePath = Join-Path $staleHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $stalePath))
    $staleSounds = [ordered]@{
        done = $overrideSounds.done
        permission = $overrideSounds.done
        question = $overrideSounds.done
        error = $overrideSounds.done
        subagent_done = $overrideSounds.done
    }
    (@{ attention = @{ sounds = $staleSounds } } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $stalePath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $staleHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $staleHome -IgnoreEnvironment)
    $staleAfter = Get-Content -LiteralPath $stalePath -Raw | ConvertFrom-Json -AsHashtable
    if ($staleAfter.Contains('attention') -and $staleAfter['attention'].Contains('sounds')) {
        throw 'Stale Fleet OpenCode paths were restored as user sounds.'
    }

    # 15g. Uninstall after a lost receipt unmutes from the local record.
    $lostUninstallHome = Join-Path $tmpRoot 'lost-uninstall-home'
    $lostUninstallPath = Join-Path $lostUninstallHome '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $lostUninstallHome -IgnoreEnvironment)
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $lostUninstallHome -IgnoreEnvironment)
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $lostUninstallHome -IgnoreEnvironment)
    if (Test-Path -LiteralPath $lostUninstallPath -PathType Leaf) {
        $lostUninstallAfter = Get-Content -LiteralPath $lostUninstallPath -Raw | ConvertFrom-Json -AsHashtable
        if ($lostUninstallAfter.Contains('attention') -and $lostUninstallAfter['attention'].Contains('sound') -and -not [bool]$lostUninstallAfter['attention']['sound']) {
            throw 'Uninstall after a lost receipt left the OpenCode sound muted.'
        }
    }
    $lostLocal = Get-Content -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -AsHashtable
    if ($null -ne $lostLocal -and ($lostLocal.Contains('OpenCodeMuted') -or $lostLocal.Contains('OpenCodeMutedPath') -or $lostLocal.Contains('OpenCodeMutedOriginal'))) {
        throw 'Uninstall after a lost receipt left stale mute markers.'
    }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15h. Uninstall deletes an installer-created OpenCode file that is left with only the schema.
    $createdHome = Join-Path $tmpRoot 'created-file-home'
    $createdPath = Join-Path $createdHome '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $createdHome -IgnoreEnvironment)
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $createdHome -IgnoreEnvironment)
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $createdHome -IgnoreEnvironment)
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $false -ConfigRoot $createdHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $createdHome -IgnoreEnvironment)
    if (Test-Path -LiteralPath $createdPath -PathType Leaf) { throw 'Uninstall left an installer-created OpenCode file.' }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15i. A failed unmute clears the local mute markers.
    $failedUnmuteHome = Join-Path $tmpRoot 'failed-unmute-home'
    $failedUnmutePath = Join-Path $failedUnmuteHome '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $failedUnmuteHome -IgnoreEnvironment)
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $failedUnmuteHome -IgnoreEnvironment)
    Remove-Item -LiteralPath $failedUnmutePath -Force
    $failedUnmute = Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $false -ConfigRoot $failedUnmuteHome -IgnoreEnvironment
    if ($failedUnmute.OpenCode -cne 'not-installed') { throw "A failed unmute returned $($failedUnmute.OpenCode)." }
    $failedLocal = Get-Content -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Raw | ConvertFrom-Json -AsHashtable
    if ($failedLocal.Contains('OpenCodeMuted') -or $failedLocal.Contains('OpenCodeMutedPath') -or $failedLocal.Contains('OpenCodeMutedOriginal')) {
        throw 'A failed unmute left stale mute markers.'
    }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15j. A lost receipt plus a moved config root restores the old file and mutes the new one.
    $lostMoveA = Join-Path $tmpRoot 'lost-move-a'
    $lostMoveB = Join-Path $tmpRoot 'lost-move-b'
    $lostMovePathA = Join-Path $lostMoveA '.config/opencode/cli.json'
    $lostMovePathB = Join-Path $lostMoveB '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $lostMoveA -IgnoreEnvironment)
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $lostMoveA -IgnoreEnvironment)
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $lostMoveB -IgnoreEnvironment)
    $lostMoveAfterA = Get-Content -LiteralPath $lostMovePathA -Raw | ConvertFrom-Json -AsHashtable
    $lostMoveAfterB = Get-Content -LiteralPath $lostMovePathB -Raw | ConvertFrom-Json -AsHashtable
    if (-not [bool]$lostMoveAfterA['attention']['sound']) { throw 'A lost receipt and moved root left the old OpenCode file muted.' }
    if ([bool]$lostMoveAfterB['attention']['sound']) { throw 'A lost receipt and moved root left the new OpenCode file unmuted.' }
    $lostMoveClaudeA = Join-Path $lostMoveA '.claude/settings.json'
    $lostMoveResult = Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $lostMoveB -IgnoreEnvironment
    if ($lostMoveResult.Result -cne 'uninstalled') { throw "A moved-root uninstall returned $($lostMoveResult.Result)." }
    if ((Get-NotifyHandlerCount $lostMoveClaudeA 'Stop') -ne 0) { throw 'A moved-root uninstall left the old Claude hook.' }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15k. Uninstall with a lost receipt uses history to remove Fleet state.
    $historyHome = Join-Path $tmpRoot 'history-uninstall-home'
    $historyClaude = Join-Path $historyHome '.claude/settings.json'
    $historyOpencode = Join-Path $historyHome '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $historyHome -IgnoreEnvironment)
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    $historyResult = Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $historyHome -IgnoreEnvironment
    if ($historyResult.Result -cne 'uninstalled') { throw "A history-only uninstall returned $($historyResult.Result)." }
    if ((Get-NotifyHandlerCount $historyClaude 'Stop') -ne 0) { throw 'A history-only uninstall left a Claude hook.' }
    if (Test-Path -LiteralPath $historyOpencode -PathType Leaf) {
        $historyOpen = Get-Content -LiteralPath $historyOpencode -Raw | ConvertFrom-Json -AsHashtable
        if ($historyOpen.Contains('attention') -and $historyOpen['attention'].Contains('sounds')) {
            throw 'A history-only uninstall left OpenCode sounds.'
        }
    }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15l. A mixed OpenCode map keeps the user key and drops generated keys after uninstall.
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'install.json') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'history.json') -Force -ErrorAction SilentlyContinue
    $mixedHome = Join-Path $tmpRoot 'mixed-sounds-home'
    $mixedPath = Join-Path $mixedHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $mixedPath))
    $mixedSounds = [ordered]@{
        done = 'C:\user-sounds\done.wav'
        permission = $overrideSounds.done
        question = $overrideSounds.done
        error = $overrideSounds.done
        subagent_done = $overrideSounds.done
    }
    (@{ attention = @{ sounds = $mixedSounds } } | ConvertTo-Json -Compress) | Set-Content -LiteralPath $mixedPath -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $mixedHome -IgnoreEnvironment)
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $mixedHome -IgnoreEnvironment)
    $mixedAfter = Get-Content -LiteralPath $mixedPath -Raw | ConvertFrom-Json -AsHashtable
    if ([string]$mixedAfter['attention']['sounds']['done'] -cne 'C:\user-sounds\done.wav') {
        throw 'A mixed OpenCode map lost the user sound.'
    }
    foreach ($key in @('permission', 'question', 'error', 'subagent_done')) {
        if ($mixedAfter['attention']['sounds'].Contains($key)) {
            throw "A mixed OpenCode map kept the generated $key sound."
        }
    }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15m. A mute before the first install keeps the true original sound.
    $muteFirstHome = Join-Path $tmpRoot 'mute-first-home'
    $muteFirstPath = Join-Path $muteFirstHome '.config/opencode/cli.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $muteFirstPath))
    '{"attention":{"enabled":true,"sound":true}}' | Set-Content -LiteralPath $muteFirstPath -NoNewline
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $muteFirstHome -IgnoreEnvironment)
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $muteFirstHome -IgnoreEnvironment)
    $muteFirstReceipt = Get-Content -LiteralPath (Join-Path $notifyRoot 'install.json') -Raw | ConvertFrom-Json -AsHashtable
    $muteFirstEntry = @($muteFirstReceipt['Files'] | Where-Object { [string]$_['Client'] -ceq 'OpenCode' })[0]
    if (-not [bool]$muteFirstEntry['OriginalAttention']['sound']) { throw 'A mute before install lost the true original sound.' }
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $false -ConfigRoot $muteFirstHome -IgnoreEnvironment)
    $muteFirstAfter = Get-Content -LiteralPath $muteFirstPath -Raw | ConvertFrom-Json -AsHashtable
    if (-not [bool]$muteFirstAfter['attention']['sound']) { throw 'Unmute after a mute-before-install left the OpenCode sound disabled.' }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15n. A marker from another root does not overwrite the new root's user mute.
    $markerA = Join-Path $tmpRoot 'marker-root-a'
    $markerB = Join-Path $tmpRoot 'marker-root-b'
    $markerPathA = Join-Path $markerA '.config/opencode/cli.json'
    $markerPathB = Join-Path $markerB '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $markerA -IgnoreEnvironment)
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $true -ConfigRoot $markerA -IgnoreEnvironment)
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $markerPathB))
    '{"attention":{"enabled":true,"sound":false}}' | Set-Content -LiteralPath $markerPathB -NoNewline
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $markerB -IgnoreEnvironment)
    $markerReceipt = Get-Content -LiteralPath (Join-Path $notifyRoot 'install.json') -Raw | ConvertFrom-Json -AsHashtable
    $markerEntry = @($markerReceipt['Files'] | Where-Object { [string]$_['Client'] -ceq 'OpenCode' -and (ConvertTo-FleetNotifyPathKey ([string]$_['Path'])) -ieq (ConvertTo-FleetNotifyPathKey $markerPathB) })[0]
    if ([bool]$markerEntry['OriginalAttention']['sound']) { throw 'A marker from another root overwrote the new root original.' }
    [void](Set-FleetNotifyMuted -InstallRoot $tmpRoot -Muted $false -ConfigRoot $markerB -IgnoreEnvironment)
    $markerAfterB = Get-Content -LiteralPath $markerPathB -Raw | ConvertFrom-Json -AsHashtable
    if ([bool]$markerAfterB['attention']['sound']) { throw 'Unmute overwrote the new root user mute.' }
    $markerAfterA = Get-Content -LiteralPath $markerPathA -Raw | ConvertFrom-Json -AsHashtable
    if (-not [bool]$markerAfterA['attention']['sound']) { throw 'The old root was not restored after the move.' }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15o. Uninstall removes Fleet sounds when only the path case changes.
    $caseHome = Join-Path $tmpRoot 'case-sound-home'
    $casePath = Join-Path $caseHome '.config/opencode/cli.json'
    [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $caseHome -IgnoreEnvironment)
    $caseSettings = Get-Content -LiteralPath $casePath -Raw | ConvertFrom-Json -AsHashtable
    foreach ($key in @('done', 'permission', 'question', 'error', 'subagent_done')) {
        $caseSettings['attention']['sounds'][$key] = ([string]$caseSettings['attention']['sounds'][$key]).ToLowerInvariant()
    }
    Write-FleetNotifyJson $casePath $caseSettings
    [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $caseHome -IgnoreEnvironment)
    if (Test-Path -LiteralPath $casePath -PathType Leaf) {
        $caseAfter = Get-Content -LiteralPath $casePath -Raw | ConvertFrom-Json -AsHashtable
        if ($caseAfter.Contains('attention') -and $caseAfter['attention'].Contains('sounds')) {
            throw 'A case-only path change left Fleet OpenCode sounds.'
        }
    }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 15p. A symlinked OpenCode config stays a symlink.
    $symlinkHome = Join-Path $tmpRoot 'symlink-home'
    $symlinkPath = Join-Path $symlinkHome '.config/opencode/cli.json'
    $symlinkTarget = Join-Path $tmpRoot 'symlink-target.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $symlinkPath))
    '{"$schema":"https://opencode.ai/v2/cli.json","theme":{"name":"one-dark"}}' | Set-Content -LiteralPath $symlinkTarget -NoNewline
    $symlinkCreated = $false
    try {
        New-Item -ItemType SymbolicLink -Path $symlinkPath -Target $symlinkTarget -ErrorAction Stop | Out-Null
        $symlinkCreated = $true
    } catch { }
    if ($symlinkCreated) {
        [void](Install-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $symlinkHome -IgnoreEnvironment)
        if ($null -eq (Get-Item -LiteralPath $symlinkPath -Force).LinkTarget) { throw 'Install replaced the config symlink.' }
        [void](Uninstall-FleetNotifyHooks -InstallRoot $tmpRoot -ConfigRoot $symlinkHome -IgnoreEnvironment)
        if ($null -eq (Get-Item -LiteralPath $symlinkPath -Force).LinkTarget) { throw 'Uninstall replaced the config symlink.' }
        $symlinkAfter = Get-Content -LiteralPath $symlinkTarget -Raw | ConvertFrom-Json -AsHashtable
        if ($symlinkAfter['theme']['name'] -cne 'one-dark') { throw 'The symlink target lost its content.' }
    } else {
        Write-Output 'SKIP: a file symlink needs privilege that is not available here.'
    }
    Remove-Item -LiteralPath (Join-Path $notifyRoot 'notifications.local.json') -Force -ErrorAction SilentlyContinue

    # 16. Claude Watch hooks are reported as a conflict instead of being removed.
    $conflictHome = Join-Path $tmpRoot 'conflict-home'
    $conflictClaude = Join-Path $conflictHome '.claude/settings.json'
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $conflictClaude))
    $conflictSettings = @{
        hooks = @{
            Stop = @(@{ hooks = @(@{ type = 'command'; command = 'curl -sf http://127.0.0.1:19879/stop'; _id = 'claude-ping-stop-hook' }) })
        }
    }
    Write-FleetNotifyJson $conflictClaude $conflictSettings
    $conflictStatus = Get-FleetNotifyStatus -InstallRoot $tmpRoot -ConfigRoot $conflictHome -IgnoreEnvironment
    if (@($conflictStatus.Conflicts).Count -eq 0) { throw 'Claude Watch was not reported as a conflict.' }
    if ((Get-Content -LiteralPath $conflictClaude -Raw | ConvertFrom-Json -AsHashtable)['hooks']['Stop'][0]['hooks'][0]['_id'] -cne 'claude-ping-stop-hook') {
        throw 'Conflict detection changed the Claude Watch hook.'
    }

    # 17. A second completion inside the coalesce window is skipped.
    $coalesceRoot = Join-Path $tmpRoot 'coalesce'
    [void][IO.Directory]::CreateDirectory($coalesceRoot)
    Copy-Item -LiteralPath (Join-Path $notifyRoot 'FleetNotify.ps1'), (Join-Path $notifyRoot 'notifications.json') -Destination $coalesceRoot -Force
    '{"Focus":{"done":"always"},"Coalesce":{"done":2}}' | Set-Content -LiteralPath (Join-Path $coalesceRoot 'notifications.local.json') -NoNewline
    & (Join-Path $coalesceRoot 'FleetNotify.ps1') -Client Claude -Event done -Root $coalesceRoot -Force | Out-Null
    & (Join-Path $coalesceRoot 'FleetNotify.ps1') -Client Claude -Event done -Root $coalesceRoot | Out-Null
    $coalesceLog = @(Read-NotifyLog (Join-Path $coalesceRoot 'notify.log'))
    if ($coalesceLog[0].result -cne 'played') { throw "The first coalesced event was not played: $($coalesceLog[0].result)" }
    if ($coalesceLog[1].result -cne 'skipped-coalesce') { throw "The second coalesced event was not skipped: $($coalesceLog[1].result)" }
    '{"Focus":{"attention":"always"},"Coalesce":{"attention":2}}' | Set-Content -LiteralPath (Join-Path $coalesceRoot 'notifications.local.json') -NoNewline
    & (Join-Path $coalesceRoot 'FleetNotify.ps1') -Client Claude -Event permission -Root $coalesceRoot -Force | Out-Null
    & (Join-Path $coalesceRoot 'FleetNotify.ps1') -Client Claude -Event permission -Root $coalesceRoot | Out-Null
    $fallbackLog = @(Read-NotifyLog (Join-Path $coalesceRoot 'notify.log'))
    if ($fallbackLog[-2].result -cne 'played') { throw 'The attention coalesce fallback did not play the first permission.' }
    if ($fallbackLog[-1].result -cne 'skipped-coalesce') { throw 'The attention coalesce fallback did not skip the second permission.' }

    # 18. A Fleet pane job override does not leak into OpenCode's global install.
    $noJobRoot = Join-Path $tmpRoot 'no-job'
    [void][IO.Directory]::CreateDirectory($noJobRoot)
    Copy-Item -LiteralPath (Join-Path $notifyRoot 'FleetNotify.ps1'), (Join-Path $notifyRoot 'notifications.json') -Destination $noJobRoot -Force
    (@{ 'job-9' = @{ done = 'C:\custom\job9.wav' } } | ConvertTo-Json -Compress) | Set-Content -LiteralPath (Join-Path $noJobRoot 'notifications.local.json') -NoNewline
    $oldJob = $env:FLEET_JOB_ID
    try {
        $env:FLEET_JOB_ID = 'job-9'
        $noJobSounds = Get-FleetNotifyOpenCodeSounds $noJobRoot -DryRun
        if ([string]$noJobSounds['done'] -match 'job9') { throw 'A job override leaked into the global OpenCode sound.' }
        if ([string]$noJobSounds['done'] -notmatch 'OpenCode-done-') { throw 'The global OpenCode sound did not resolve.' }
    } finally {
        $env:FLEET_JOB_ID = $oldJob
    }

    # 19. D-1: the toast variables are removed again when they were not set. A plain $null reaches SetEnvironmentVariable as '', which
    # .NET 9 and later (pwsh 7.5 and later) sets instead of removing. FleetNotify.ps1 is a script with parameters, so the function is
    # read from its syntax tree, and Start-Process is replaced by a recorder so that no toast shows. One variable is read at a time.
    $toastTree = [Management.Automation.Language.Parser]::ParseFile($notify, [ref]$null, [ref]$null)
    $toastFunction = $toastTree.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Show-FleetNotifyToast' }, $true)
    if (-not $toastFunction) { throw 'Show-FleetNotifyToast was not found in FleetNotify.ps1.' }
    . ([scriptblock]::Create($toastFunction.Extent.Text))
    $global:FleetToastSeen = $null
    function Start-Process { param($FilePath, $ArgumentList, $WindowStyle) $global:FleetToastSeen = [Environment]::GetEnvironmentVariable('FLEET_NOTIFY_TOAST_TITLE', 'Process') }
    $oldToastTitle = [Environment]::GetEnvironmentVariable('FLEET_NOTIFY_TOAST_TITLE', 'Process')
    $oldToastBody = [Environment]::GetEnvironmentVariable('FLEET_NOTIFY_TOAST_BODY', 'Process')
    try {
        foreach ($toastBefore in @($null, 'kept title')) {
            [Environment]::SetEnvironmentVariable('FLEET_NOTIFY_TOAST_TITLE', $(if ($null -eq $toastBefore) { [NullString]::Value } else { $toastBefore }), 'Process')
            [Environment]::SetEnvironmentVariable('FLEET_NOTIFY_TOAST_BODY', [NullString]::Value, 'Process')
            $global:FleetToastSeen = $null
            Show-FleetNotifyToast 'toast title' 'toast body'
            if ($global:FleetToastSeen -cne 'toast title') { throw "D-1: the toast process did not see the title: '$($global:FleetToastSeen)'." }
            $toastTitleAfter = [Environment]::GetEnvironmentVariable('FLEET_NOTIFY_TOAST_TITLE', 'Process')
            $toastBodyAfter = [Environment]::GetEnvironmentVariable('FLEET_NOTIFY_TOAST_BODY', 'Process')
            if ($null -eq $toastBefore -and ($null -ne $toastTitleAfter -or $null -ne $toastBodyAfter)) {
                throw "D-1: the toast variables were left set after the toast, title empty: $($toastTitleAfter -ceq ''), body empty: $($toastBodyAfter -ceq '')."
            }
            if ($null -ne $toastBefore -and $toastTitleAfter -cne $toastBefore) { throw 'D-1: the toast title was not restored.' }
            if ($null -ne $toastBodyAfter) { throw 'D-1: the toast body was left set after the toast.' }
        }
    } finally {
        Remove-Item Function:Start-Process -ErrorAction SilentlyContinue
        [Environment]::SetEnvironmentVariable('FLEET_NOTIFY_TOAST_TITLE', $(if ($null -eq $oldToastTitle) { [NullString]::Value } else { $oldToastTitle }), 'Process')
        [Environment]::SetEnvironmentVariable('FLEET_NOTIFY_TOAST_BODY', $(if ($null -eq $oldToastBody) { [NullString]::Value } else { $oldToastBody }), 'Process')
    }

    Write-Output 'PASS: notification sounds, event-first motifs, mute, installer merge, idempotence, uninstall, toast safety, config variables, Antigravity decisions, OpenCode mute, conflicts, and coalescing.'
} finally {
    $env:FLEET_CLIENT = $oldFleetClient
    $env:FLEET_JOB_ID = $oldFleetJob
    $env:FLEET_PROFILE = $oldFleetProfile
    if (Test-Path -LiteralPath $tmpRoot) { Remove-Item -LiteralPath $tmpRoot -Recurse -Force }
}
