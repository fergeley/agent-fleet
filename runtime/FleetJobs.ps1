function Get-FleetJobProperty([string]$LockHash, [string]$Id) {
    "AgentFleet.$LockHash.Job.$Id"
}

function Get-FleetJobStatePath([string]$StateDirectory, [string]$Id, [string]$Kind) {
    Join-Path $StateDirectory "job-$Id.$Kind.json"
}

function Get-FleetStatusFileStamp([string[]]$Paths) {
    $stamps = [Collections.Generic.List[string]]::new()
    foreach ($path in @($Paths | Sort-Object -Unique)) {
        if ($path.StartsWith('@count|', [StringComparison]::Ordinal)) { $stamps.Add($path); continue }
        try {
            $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try {
                $length = $stream.Length
                if ([IO.Path]::GetFileName($path) -like 'invocation-*' -and $length -gt 8192) {
                    $buffer = [byte[]]::new(8192)
                    $read = $stream.Read($buffer, 0, $buffer.Length)
                    $digestBytes = if ($read -eq $buffer.Length) { $buffer } else { [byte[]]$buffer[0..($read - 1)] }
                    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]]$digestBytes))
                } else {
                    $hasher = [Security.Cryptography.SHA256]::Create()
                    try { $digest = [Convert]::ToHexString($hasher.ComputeHash($stream)) } finally { $hasher.Dispose() }
                }
                $stamps.Add("$path|$length|$digest")
            } finally { $stream.Dispose() }
        } catch {
            $stamps.Add("$path|unreadable|$($_.Exception.GetType().Name)")
        }
    }
    $stamps.ToArray()
}

function Get-FleetStatusFileSet([string]$InstallRoot, [string]$Profile = '') {
    $state = Get-FleetStateDirectory $InstallRoot $Profile
    $paths = [Collections.Generic.List[string]]::new()
    $paths.Add((Get-FleetManifestPath $InstallRoot $Profile))
    $paths.Add((Join-Path $InstallRoot 'installation.json'))
    # The status reads the saved launch choice into Launch, so a save while it collects is a change of its input.
    $paths.Add((Get-FleetLaunchPreferencesPath $InstallRoot $Profile))
    $bindings = @(Get-ChildItem -LiteralPath $state -Filter 'job-*.json' -File -ErrorAction Stop | Sort-Object Name)
    $paths.Add("@count|bindings|$($bindings.Count)")
    foreach ($file in @($bindings | Select-Object -First 128)) {
        $paths.Add($file.FullName)
        if ($file.Name -cnotmatch '^job-[a-z][a-z0-9-]{0,31}\.(?:pending|instance)\.json\z') { continue }
        try {
            $binding = Read-FleetSharedText $file.FullName | ConvertFrom-Json -ErrorAction Stop
            $nonce = Get-FleetEvidenceNonce $binding
            if (-not $nonce) { continue }
            $paths.Add((Join-Path $state "launch-context-$nonce.json"))
            # Get-FleetStatusBinding reads whether this marker exists, as RegistrationTimedOut.
            $paths.Add((Join-Path $state "registration-timeout-$nonce.json"))
            $invocations = @(Get-ChildItem -LiteralPath $state -Filter "invocation-$nonce-*.json" -File | Sort-Object Name)
            $paths.Add("@count|invocations|$nonce|$($invocations.Count)")
            foreach ($invocation in @($invocations | Select-Object -First 64)) {
                $paths.Add($invocation.FullName)
            }
        } catch { }
    }
    $paths.ToArray() | Sort-Object -Unique
}

function Add-FleetStatusDiagnostic($Diagnostics, [string]$Code, [string]$Message, [string]$Path = '', [string]$JobId = '') {
    $diagnostic = [pscustomobject]@{ Code = $Code; Message = $Message; Path = $Path }
    if ($JobId) { $diagnostic | Add-Member -NotePropertyName JobId -NotePropertyValue $JobId }
    $Diagnostics.Add($diagnostic)
}

function Get-FleetStatusShell($Invocation, $Diagnostics, [string]$Path, [bool]$WindowAbsent) {
    $observedAt = [DateTime]::UtcNow.ToString('o')
    $shell = [ordered]@{ State = 'unknown'; ObservedAtUtc = $observedAt; Pid = $Invocation.ShellPid; StartedAtUtc = $null; SessionId = $null }
    try {
        $process = [Diagnostics.Process]::GetProcessById([int]$Invocation.ShellPid)
        try {
            $shell.StartedAtUtc = $process.StartTime.ToUniversalTime().ToString('o')
            $shell.SessionId = $process.SessionId
            $expected = [DateTimeOffset]::Parse([string]$Invocation.ShellStartedAtUtc).UtcDateTime
            $actual = [DateTimeOffset]::Parse($shell.StartedAtUtc).UtcDateTime
            $bootMismatch = $false
            if ($Invocation.BootId -ne 'unknown') {
                $currentBoot = [string](Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters' -Name BootId -ErrorAction Stop)
                $bootMismatch = $currentBoot -cne $Invocation.BootId
            }
            if ($actual -ne $expected -or "$($shell.SessionId)" -cne "$($Invocation.SessionId)" -or $bootMismatch) {
                $shell.State = 'identity-mismatch'
                if (-not $WindowAbsent) { Add-FleetStatusDiagnostic $Diagnostics 'shell-identity-mismatch' 'The recorded shell PID now identifies another process or session.' $Path }
            } else { $shell.State = 'observed' }
        } finally { $process.Dispose() }
    } catch [ArgumentException] { $shell.State = 'absent' }
    catch {
        $shell.State = 'unknown'
        if (-not $WindowAbsent) { Add-FleetStatusDiagnostic $Diagnostics 'shell-query-failed' 'The recorded shell identity could not be queried.' $Path }
    }
    [pscustomobject]$shell
}

function Get-FleetStatusInvocations($Evidence, [string]$Nonce, [string]$StateDirectory, $Diagnostics, [bool]$WindowAbsent) {
    $state = $StateDirectory
    $files = @(Get-ChildItem -LiteralPath $state -Filter "invocation-$Nonce-*.json" -File | Sort-Object Name)
    if ($files.Count -gt 64) {
        Add-FleetStatusDiagnostic $Diagnostics 'invocations-truncated' 'More than 64 invocation records belong to this launch; the first 64 are shown.' $state
        $files = @($files | Select-Object -First 64)
    }
    $calls = [Collections.Generic.List[object]]::new()
    foreach ($file in $files) {
        try {
            if ($file.Name -cnotmatch "^invocation-$Nonce-(?<id>[a-f0-9]{32})\.json\z") { throw 'Invocation filename is invalid.' }
            $id = $Matches.id
            if ($file.Length -gt 8192) { throw 'Invocation record exceeds 8 KiB.' }
            $stream = [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try {
                if ($stream.Length -gt 8192) { throw 'Invocation record exceeds 8 KiB.' }
                $bytes = [byte[]]::new([int]$stream.Length)
                $read = $stream.Read($bytes, 0, $bytes.Length)
                if ($read -ne $bytes.Length) { throw 'Invocation record changed during read.' }
            } finally { $stream.Dispose() }
            $jsonOptions = @{ ErrorAction = 'Stop' }
            if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonOptions.DateKind = 'String' }
            $call = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json @jsonOptions
            foreach ($timeField in @('ShellStartedAtUtc','EnteredAtUtc','ReturnedAtUtc')) {
                if ($call.$timeField -is [DateTime]) { $call.$timeField = $call.$timeField.ToUniversalTime().ToString('o') }
            }
            if ($call.SchemaVersion -ne 1 -or $call.InvocationId -cne $id -or $call.LaunchNonce -cne $Nonce -or
                $call.InstallationTag -cne $Evidence.InstallationTag -or $call.JobId -cne $Evidence.Id -or
                $call.Client -cne $Evidence.Client -or $call.ContextPath -cne $Evidence.ContextPath -or
                ($call.ShellPid -isnot [long] -and $call.ShellPid -isnot [int]) -or $call.ShellPid -le 0 -or $call.ShellPid -gt [int]::MaxValue -or
                $call.ShellStartedAtUtc -isnot [string] -or ($call.SessionId -isnot [long] -and $call.SessionId -isnot [int]) -or
                $call.BootId -isnot [string] -or
                ($null -ne $call.RuntimeVersion -and $call.RuntimeVersion -isnot [string]) -or
                $call.RuntimeDirectory -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($call.RuntimeDirectory) -or
                $call.EnteredAtUtc -isnot [string] -or
                ($null -eq $call.ReturnedAtUtc -and $null -ne $call.ExitCode) -or
                ($null -ne $call.ReturnedAtUtc -and $call.ReturnedAtUtc -isnot [string]) -or
                ($null -ne $call.ExitCode -and ($call.ExitCode -isnot [int] -and $call.ExitCode -isnot [long] -or $call.ExitCode -lt [int]::MinValue -or $call.ExitCode -gt [int]::MaxValue))) {
                throw 'Invocation record is incomplete or conflicts with its launch binding.'
            }
            [void][DateTimeOffset]::Parse($call.EnteredAtUtc)
            [void][DateTimeOffset]::Parse($call.ShellStartedAtUtc)
            if ($null -ne $call.ReturnedAtUtc) { [void][DateTimeOffset]::Parse($call.ReturnedAtUtc) }
            $shell = Get-FleetStatusShell $call $Diagnostics $file.FullName $WindowAbsent
            $calls.Add([pscustomobject]@{
                InvocationId = $id; State = if ($null -eq $call.ReturnedAtUtc) { 'entry-recorded' } else { 'return-recorded' }
                EnteredAtUtc = $call.EnteredAtUtc; ReturnedAtUtc = $call.ReturnedAtUtc; ExitCode = $call.ExitCode
                RuntimeVersion = $call.RuntimeVersion; RuntimeDirectory = $call.RuntimeDirectory
                BootId = $call.BootId; Shell = $shell
            })
        } catch {
            Add-FleetStatusDiagnostic $Diagnostics 'invocation-invalid' $_.Exception.Message $file.FullName
        }
    }
    $calls.ToArray()
}

function Get-FleetStatusWindow($Evidence, $Diagnostics, [string]$Path) {
    $time = [DateTime]::UtcNow.ToString('o')
    $isSingleWindow = (Test-FleetProperty $Evidence 'Layout') -and $Evidence.Layout -ceq 'SingleWindow'
    try {
        $found = if ($isSingleWindow) {
            @([FleetWindow]::Observe($Evidence.Title, $Evidence.InstanceProperty, $Evidence.WindowProperty))
        } else {
            @([FleetWindow]::Observe($Evidence.Title, $Evidence.InstanceProperty))
        }
        $owned = @($found | Where-Object PropertyMatch)
        $candidates = @($found | Where-Object { $_.TitleMatch -or ($isSingleWindow -and $_.WindowPropertyMatch) })
        $state = if ($owned.Count -gt 1 -or ($owned.Count -eq 0 -and $candidates.Count -gt 1)) { 'ambiguous' }
            elseif ($owned.Count -eq 1) { 'observed' }
            elseif ($candidates.Count -eq 1) { 'pending-candidate' }
            else { 'absent' }
        if ($state -eq 'ambiguous') { Add-FleetStatusDiagnostic $Diagnostics 'window-ambiguous' 'Multiple windows match this binding.' $Path }
        if ($owned.Count -eq 1 -and @($candidates | Where-Object Handle -ne $owned[0].Handle).Count -gt 0) {
            $state = 'ambiguous'
            Add-FleetStatusDiagnostic $Diagnostics 'window-ambiguous' 'A registered window and a different candidate window both match this binding.' $Path
        }
        if (@($found | Where-Object CloakQuery -ne 'ok').Count) {
            Add-FleetStatusDiagnostic $Diagnostics 'window-cloak-query-failed' 'A matching window cloak state could not be queried.' $Path
        }
        $primary = if ($owned.Count -eq 1) { $owned[0] } elseif ($candidates.Count -eq 1) { $candidates[0] } else { $null }
        [pscustomobject]@{
            State = $state; ObservedAtUtc = $time
            Layout = if ($isSingleWindow) { 'SingleWindow' } else { 'JobWindows' }
            Handle = if ($primary) { [long]$primary.Handle } else { $null }
            Visibility = if (-not $primary) { 'absent' } elseif ($primary.Cloaked -eq $true) { 'hidden' } elseif ($primary.CloakQuery -ne 'ok') { 'unknown' } elseif (-not $primary.Visible) { 'hidden' } elseif ($primary.Minimized) { 'minimized' } else { 'visible' }
            Foreground = if ($primary) { [bool]$primary.Foreground } else { $null }
            TitleMatch = if ($primary) { [bool]$primary.TitleMatch } else { $null }
        }
    } catch {
        Add-FleetStatusDiagnostic $Diagnostics 'window-query-failed' $_.Exception.Message $Path
        [pscustomobject]@{
            State = 'unknown'; ObservedAtUtc = $time
            Layout = if ($isSingleWindow) { 'SingleWindow' } else { 'JobWindows' }
            Handle = $null; Visibility = 'unknown'; Foreground = $null; TitleMatch = $null
        }
    }
}

function Get-FleetStatusBinding($File, [string]$LockHash, [string]$InstallRoot, $Diagnostics, [string]$Profile = '') {
    $state = Get-FleetStateDirectory $InstallRoot $Profile
    try {
        $evidence = Read-FleetJobEvidence $File.FullName $LockHash $InstallRoot $Profile
        $nonce = Get-FleetEvidenceNonce $evidence
        $window = Get-FleetStatusWindow $evidence $Diagnostics $File.FullName
        $timeoutPath = Join-Path $state "registration-timeout-$nonce.json"
        [pscustomobject]@{
            Id = $evidence.Id; Valid = $true; Path = $File.FullName; Client = $evidence.Client
            Directory = $evidence.Directory; GitDirectory = $evidence.GitDirectory
            ObservedHead = $evidence.ObservedHead; Layout = if (Test-FleetProperty $evidence 'Layout') { $evidence.Layout } else { 'JobWindows' }
            WindowNonce = if (Test-FleetProperty $evidence 'WindowNonce') { $evidence.WindowNonce } else { $null }
            LaunchNonce = $nonce; Window = $window
            RegistrationTimedOut = (Test-Path -LiteralPath $timeoutPath -PathType Leaf)
            Invocations = @(Get-FleetStatusInvocations $evidence $nonce $state $Diagnostics ($window.State -ceq 'absent'))
        }
    } catch {
        Add-FleetStatusDiagnostic $Diagnostics 'binding-invalid' $_.Exception.Message $File.FullName
        $null
    }
}

function Get-FleetStatusLiveClient($Row) {
    if (-not $Row.Instance -or -not (Test-FleetProperty $Row.Instance 'Client')) { return $null }
    $window = if (Test-FleetProperty $Row.Instance 'Window') { $Row.Instance.Window } else { $null }
    $state = if ($window -and (Test-FleetProperty $window 'State')) { [string]$window.State } else { '' }
    if ($state -cnotin @('observed', 'pending-candidate')) { return $null }
    [string]$Row.Instance.Client
}

function Get-FleetStatusClientLabel($Row) {
    $configured = [string]$Row.Configured.Client
    $live = Get-FleetStatusLiveClient $Row
    if ($live -and $live -cne $configured) { return "$configured (live: $live)" }
    $configured
}

function Get-FleetStatusDriftHint($Jobs) {
    $ids = [Collections.Generic.List[string]]::new()
    foreach ($row in @($Jobs)) {
        $live = Get-FleetStatusLiveClient $row
        if ($live -and $live -cne $row.Configured.Client) { $ids.Add([string]$row.Id) }
    }
    if ($ids.Count -eq 0) { return $null }
    "Configured and live clients differ for $($ids -join ', '). Close the affected Fleet window(s), then relaunch to apply the manifest."
}

function Format-FleetStatusText($Snapshot) {
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("Fleet status: $($Snapshot.Result)")
    foreach ($row in @($Snapshot.Jobs)) {
        $tabName = if ((Test-FleetProperty $row.Configured 'Tab') -and $row.Configured.Tab) { "$($row.Configured.Tab) / " } else { '' }
        $git = if ($row.Git -and $row.Git.State -eq 'observed') {
            $dirtyText = if ($row.Git.DirtyCount -gt 0) { ", $($row.Git.DirtyCount) dirty" } else { ', clean' }
            "git $($row.Git.Branch)$dirtyText"
        } else {
            'git unavailable'
        }
        $win = if ($row.Instance) { $row.Instance.Window.State } elseif ($row.Pending) { "pending ($($row.Pending.Window.State))" } else { 'absent' }
        $client = Get-FleetStatusClientLabel $row
        $lines.Add("- $tabName$($row.Id) [$client] window: $win | $git | $($row.Configured.Directory)")
    }
    $driftHint = Get-FleetStatusDriftHint @($Snapshot.Jobs)
    if ($driftHint) { $lines.Add($driftHint) }
    if ($Snapshot.ProviderSessions -and $Snapshot.ProviderSessions.Claude -and $Snapshot.ProviderSessions.Claude.State -eq 'observed') {
        $lines.Add("Claude sessions: $(@($Snapshot.ProviderSessions.Claude.Sessions).Count)")
    }
    foreach ($line in @(Format-FleetLaunchStatusLines $Snapshot.Launch)) { $lines.Add($line) }
    $lines
}

function Format-FleetStatusWatchText($Snapshot, [string]$ProfileName) {
    $lines = [Collections.Generic.List[string]]::new()
    $profileTag = if ($ProfileName) { " [profile: $ProfileName]" } else { '' }
    $lines.Add("Agent Fleet status$profileTag | $($Snapshot.Result) | $([DateTime]::Now.ToString('HH:mm:ss'))")
    $lines.Add(('{0,-10} {1,-10} {2,-28} {3,-10} {4,-24} {5,-10}' -f 'TAB', 'JOB', 'CLIENT', 'WINDOW', 'BRANCH', 'DIRTY'))
    foreach ($row in @($Snapshot.Jobs)) {
        $tabName = if ((Test-FleetProperty $row.Configured 'Tab') -and $row.Configured.Tab) { [string]$row.Configured.Tab } else { 'fleet' }
        $win = if ($row.Instance) { $row.Instance.Window.State } elseif ($row.Pending) { "pending" } else { 'absent' }
        $branch = if ($row.Git -and $row.Git.State -eq 'observed' -and $row.Git.Branch) { [string]$row.Git.Branch } else { '-' }
        if ($branch.Length -gt 23) { $branch = $branch.Substring(0, 20) + '...' }
        $dirty = if ($row.Git -and $row.Git.State -eq 'observed') {
            $ab = if ($null -ne $row.Git.Ahead -and $null -ne $row.Git.Behind) { " +$($row.Git.Ahead)/-$($row.Git.Behind)" } else { '' }
            "$($row.Git.DirtyCount)$ab"
        } else { '-' }
        $client = Get-FleetStatusClientLabel $row
        $lines.Add(('{0,-10} {1,-10} {2,-28} {3,-10} {4,-24} {5,-10}' -f $tabName, $row.Id, $client, $win, $branch, $dirty))
    }
    $driftHint = Get-FleetStatusDriftHint @($Snapshot.Jobs)
    if ($driftHint) { $lines.Add($driftHint) }
    if ($Snapshot.ProviderSessions -and $Snapshot.ProviderSessions.Claude -and $Snapshot.ProviderSessions.Claude.State -eq 'observed') {
        $lines.Add("Claude sessions: $(@($Snapshot.ProviderSessions.Claude.Sessions).Count)")
    }
    foreach ($line in @(Format-FleetLaunchStatusLines $Snapshot.Launch)) { $lines.Add($line) }
    $lines -join [Environment]::NewLine
}

function Get-FleetStatusCollection([string]$InstallRoot, [string]$LockHash, [string]$JobId = '', [string]$Profile = '') {
    $manifestPath = Get-FleetManifestPath $InstallRoot $Profile
    $state = Get-FleetStateDirectory $InstallRoot $Profile
    $diagnostics = [Collections.Generic.List[object]]::new()
    $manifest = ConvertFrom-FleetManifestJson (Read-FleetSharedText $manifestPath)
    $ids = @(Get-FleetJobIds $manifest)
    if ($JobId -and -not (Test-FleetTextIn $JobId $ids)) { throw "The Jobs ID is not configured: $JobId" }
    $selectedIds = if ($JobId) { @($JobId) } else { $ids }
    $configuredById = @{}
    foreach ($entry in @($manifest.Jobs)) { $configuredById[$entry.Id] = $entry }

    $files = @(Get-ChildItem -LiteralPath $state -Filter 'job-*.json' -File -ErrorAction Stop | Sort-Object Name)
    if ($files.Count -gt 128) {
        Add-FleetStatusDiagnostic $Diagnostics 'bindings-truncated' 'More than 128 job state files exist; the first 128 are shown.' $state
        $files = @($files | Select-Object -First 128)
    }
    $pendingById = @{}
    $instanceById = @{}
    $extras = [Collections.Generic.List[object]]::new()
    foreach ($file in $files) {
        if ($file.Name -cnotmatch '^job-(?<id>[a-z][a-z0-9-]{0,31})\.(?<kind>pending|instance)\.json\z') {
            Add-FleetStatusDiagnostic $Diagnostics 'binding-unexpected-filename' 'Unexpected job state file name in Fleet state directory.' $file.FullName
            continue
        }
        $fid = $Matches.id
        $kind = $Matches.kind
        $binding = Get-FleetStatusBinding $file $LockHash $InstallRoot $diagnostics $Profile
        if ($null -eq $binding) { continue }
        if ($binding.Id -cne $fid) {
            Add-FleetStatusDiagnostic $Diagnostics 'binding-id-mismatch' 'The Jobs state file ID differs from its binding.' $file.FullName $fid
            continue
        }
        if ($fid -cnotin $ids) {
            if (-not $JobId -or [string]::Equals($fid, $JobId, [StringComparison]::Ordinal)) {
                $extras.Add([pscustomobject]@{ Id = $fid; Kind = $kind; Binding = $binding })
            }
            continue
        }
        if ($kind -eq 'pending') { $pendingById[$fid] = $binding } else { $instanceById[$fid] = $binding }
    }

    $accountedHandles = [Collections.Generic.HashSet[long]]::new()
    foreach ($b in (@($pendingById.Values) + @($instanceById.Values) + @($extras | ForEach-Object Binding))) {
        if ($b -and $b.Window.Handle) { [void]$accountedHandles.Add([long]$b.Window.Handle) }
    }
    foreach ($w in @([FleetWindow]::FindJobTitles($LockHash))) {
        if (-not $accountedHandles.Contains([long]$w)) {
            Add-FleetStatusDiagnostic $Diagnostics 'unaccounted-job-window' 'A live Agent Fleet window matches this installation without a matching binding.' $state
        }
    }

    $rows = [Collections.Generic.List[object]]::new()
    foreach ($id in $selectedIds) {
        $cfg = $configuredById[$id]
        $tabName = if ((Test-FleetProperty $cfg 'Tab') -and -not [string]::IsNullOrWhiteSpace([string]$cfg.Tab)) { ([string]$cfg.Tab).Trim() } else { 'fleet' }
        $git = Get-FleetGitStatus ([string]$cfg.Directory)
        $rows.Add([pscustomobject]@{
            Id = $id
            Configured = [pscustomobject]@{
                Client = $cfg.Client
                Tab = $tabName
                Directory = $cfg.Directory
            }
            Pending = if ($pendingById.ContainsKey($id)) { $pendingById[$id] } else { $null }
            Instance = if ($instanceById.ContainsKey($id)) { $instanceById[$id] } else { $null }
            Git = $git
        })
    }

    $claudeExe = if (Test-FleetProperty $manifest 'Claude') { [string]$manifest.Claude } else { '' }
    # An invalid preferences file is reported in Launch.Problem, not as a diagnostic: it does not degrade the status.
    $launchSelection = Get-FleetSavedLaunchSelection $manifest $InstallRoot $Profile
    [pscustomobject]@{
        Jobs = $rows.ToArray()
        UnconfiguredBindings = $extras.ToArray()
        ProviderSessions = [pscustomobject]@{
            Claude = Get-FleetClaudeSessions $claudeExe
        }
        Launch = New-FleetLaunchReport $launchSelection (Get-FleetOllamaState $manifest $launchSelection.Ollama)
        Diagnostics = $diagnostics.ToArray()
    }
}

function Get-FleetLifecycleStatus([string]$InstallRoot, [string]$LockHash, [string]$JobId = '', [string]$Profile = '') {
    $started = [DateTime]::UtcNow.ToString('o')
    $snapshot = $null
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $before = Get-FleetStatusFileStamp (Get-FleetStatusFileSet $InstallRoot $Profile)
        $collection = Get-FleetStatusCollection $InstallRoot $LockHash $JobId $Profile
        $after = Get-FleetStatusFileStamp (Get-FleetStatusFileSet $InstallRoot $Profile)
        $consistent = ($before -join "`n") -ceq ($after -join "`n")
        if ($consistent -or $attempt -eq 2) {
            $finished = [DateTime]::UtcNow.ToString('o')
            $diagList = [Collections.Generic.List[object]]::new()
            foreach ($d in @($collection.Diagnostics)) { $diagList.Add($d) }
            if (-not $consistent) {
                Add-FleetStatusDiagnostic $diagList 'snapshot-concurrent-change' 'State files changed concurrently while collecting status.' $InstallRoot
            }
            $hasErrors = @($diagList).Count -gt 0
            $snapshot = [ordered]@{
                SchemaVersion = 2
                CollectionStartedAtUtc = $started
                CollectionFinishedAtUtc = $finished
                Result = if ($hasErrors) { 'degraded' } else { 'observed' }
                Jobs = $collection.Jobs
                UnconfiguredBindings = $collection.UnconfiguredBindings
                ProviderSessions = $collection.ProviderSessions
                Launch = $collection.Launch
                Diagnostics = $diagList.ToArray()
                ExitCode = if ($hasErrors) { 1 } else { 0 }
            }
            break
        }
    }
    [pscustomobject]$snapshot
}

function Write-FleetJobState([string]$Path, $Value) {
    $directory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))
    [void][IO.Directory]::CreateDirectory($directory)
    $temporary = Join-Path $directory ('.' + [IO.Path]::GetFileName($Path) + '.' + [Guid]::NewGuid().ToString('n') + '.tmp')
    try {
        [IO.File]::WriteAllText($temporary, ($Value | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
        Move-FleetFileReplacing $temporary $Path
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary }
    }
}

function Read-FleetJobEvidence([string]$Path, [string]$LockHash, [string]$InstallRoot = $PSScriptRoot, [string]$Profile = '') {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "The Jobs state file is missing: $Path" }
    $evidence = Read-FleetSharedText $Path | ConvertFrom-Json -ErrorAction Stop
    foreach ($field in @('Id','Client','Directory','GitDirectory','ObservedHead','NativeExecutable','InstallationTag','Property','InstanceProperty','WindowName','Title','TitleMode','ContextPath')) {
        if (-not (Test-FleetProperty $evidence $field) -or $evidence.$field -isnot [string] -or [string]::IsNullOrWhiteSpace($evidence.$field)) {
            throw "The Jobs state binding is missing or invalid: $field in $Path"
        }
    }
    $layout = 'JobWindows'
    if (Test-FleetProperty $evidence 'Layout') {
        if ($evidence.Layout -isnot [string] -or $evidence.Layout -cnotin @('JobWindows', 'SingleWindow')) {
            throw "The Jobs state layout is invalid: $Path"
        }
        $layout = $evidence.Layout
    }
    if ($evidence.Id -isnot [string] -or $evidence.Id -cnotmatch '^[a-z][a-z0-9-]{0,31}\z' -or
        $evidence.Client -isnot [string] -or $evidence.Client -cnotin @('Codex','Claude','Antigravity','OpenCode') -or
        $evidence.GitDirectory -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($evidence.GitDirectory) -or
        $evidence.InstallationTag -cne $LockHash -or
        $evidence.Property -cne (Get-FleetJobProperty $LockHash $evidence.Id)) {
        throw "The Jobs state binding is incomplete or invalid: $Path"
    }
    if ($layout -ceq 'SingleWindow') {
        if ($evidence.TitleMode -cne 'Native' -or
            $evidence.LaunchNonce -isnot [string] -or $evidence.LaunchNonce -cnotmatch '^[a-f0-9]{32}\z' -or
            $evidence.WindowNonce -isnot [string] -or $evidence.WindowNonce -cnotmatch '^[a-f0-9]{32}\z' -or
            $evidence.WindowName -cne "AgentFleetJobs-$LockHash-$($evidence.WindowNonce)" -or
            $evidence.Title -cne "Agent Fleet Jobs | $LockHash/$($evidence.WindowNonce)" -or
            $evidence.WindowProperty -cne (Get-FleetWindowProperty $LockHash $evidence.WindowNonce)) {
            throw "The Jobs state binding is incomplete or invalid: $Path"
        }
        $nonce = $evidence.LaunchNonce
    } else {
        if ((Test-FleetProperty $evidence 'WindowNonce') -or (Test-FleetProperty $evidence 'WindowProperty') -or (Test-FleetProperty $evidence 'LaunchNonce')) {
            throw "The Jobs state binding is incomplete or invalid: $Path"
        }
        if ($evidence.WindowName -cnotmatch "^AgentFleetJob-$LockHash-$($evidence.Id)-(?<nonce>[a-f0-9]{32})\z") {
            throw "The Jobs state window name is invalid: $Path"
        }
        $nonce = $Matches.nonce
        if ($evidence.Title -cne "Agent Fleet Job [$($evidence.Id)] | $($evidence.Client) | $LockHash/$nonce") {
            throw "The Jobs state binding is incomplete or invalid: $Path"
        }
    }
    $expectedContextPath = Join-Path ([IO.Path]::GetDirectoryName($Path)) "launch-context-$nonce.json"
    if ($evidence.InstanceProperty -cne "AgentFleet.$LockHash.Instance.$nonce" -or
        $evidence.ContextPath -cne $expectedContextPath) {
        throw "The Jobs state binding is incomplete or invalid: $Path"
    }
    $context = Read-FleetLaunchContext $evidence.ContextPath $false $InstallRoot $Profile
    $contextLayout = if (Test-FleetProperty $context 'Layout') { $context.Layout } else { 'JobWindows' }
    if ($contextLayout -cne $layout -or
        $context.InstallationTag -cne $LockHash -or $context.Nonce -cne $nonce -or
        $context.Id -cne $evidence.Id -or $context.Client -cne $evidence.Client -or
        $context.Directory -cne $evidence.Directory -or $context.GitDirectory -cne $evidence.GitDirectory -or
        $context.ObservedHead -cne $evidence.ObservedHead -or
        $context.NativeExecutable -cne $evidence.NativeExecutable -or
        $context.WindowName -cne $evidence.WindowName -or $context.Title -cne $evidence.Title -or
        $context.TitleMode -cne $evidence.TitleMode -or
        ($layout -ceq 'SingleWindow' -and $context.WindowNonce -cne $evidence.WindowNonce)) {
        throw "The Jobs state differs from its launch context: $Path"
    }
    $evidence
}

function Confirm-FleetJobWindow($Evidence, [long]$Window, [string]$StateDirectory) {
    $isSingleWindow = (Test-FleetProperty $Evidence 'Layout') -and $Evidence.Layout -ceq 'SingleWindow'
    if (-not [FleetWindow]::Register($Window, $Evidence.Property) -or
        -not [FleetWindow]::Register($Window, $Evidence.InstanceProperty) -or
        -not [FleetWindow]::Register($Window, "AgentFleet.$($Evidence.InstallationTag).Jobs") -or
        ($isSingleWindow -and -not [FleetWindow]::Register($Window, $Evidence.WindowProperty))) {
        throw 'The Jobs window appeared but could not be registered for reuse.'
    }
    $instancePath = Get-FleetJobStatePath $StateDirectory $Evidence.Id 'instance'
    Write-FleetJobState $instancePath $Evidence
    $pendingPath = Get-FleetJobStatePath $StateDirectory $Evidence.Id 'pending'
    Remove-Item -LiteralPath $pendingPath
}

# Move a registered window to its tile of the work area. A shared Jobs window fills the area and stays maximized.
function Move-FleetWindowToTile([long]$Window, [string]$Property, [int[]]$Area, [int]$Count, [int]$Index, [bool]$Shared) {
    if ($Shared) { return [FleetWindow]::Fill($Window, $Property, $Area) }
    $bounds = [FleetWindow]::TileBounds($Area, $Count, $Index)
    [FleetWindow]::Place($Window, $Property, $bounds[0], $bounds[1], $bounds[2], $bounds[3])
}

# A restart ends every window and client, so a pending marker of an earlier boot can only block. Move it to
# state\retired. A marker without a boot ID, or of this boot, or whose window still exists, stays.
function Move-FleetEarlierBootPendingMarkers([string]$StateDirectory) {
    $currentBoot = Get-FleetBootId
    $moved = [Collections.Generic.List[string]]::new()
    if ($currentBoot -ceq 'unknown') { return @() }
    foreach ($file in @(Get-ChildItem -LiteralPath $StateDirectory -Filter 'job-*.pending.json' -File)) {
        if ($file.Name -cnotmatch '^job-(?<id>[a-z][a-z0-9-]{0,31})\.pending\.json\z') { continue }
        $id = $Matches.id
        try { $marker = Read-FleetSharedText $file.FullName | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if (-not (Test-FleetProperty $marker 'BootId') -or $marker.BootId -isnot [string] -or
            $marker.BootId -ceq 'unknown' -or $marker.BootId -ceq $currentBoot) { continue }
        $live = 0
        foreach ($name in @('InstanceProperty', 'WindowProperty')) {
            if ((Test-FleetProperty $marker $name) -and $marker.$name -is [string] -and $marker.$name) { $live += @([FleetWindow]::Find($marker.$name)).Count }
        }
        if ((Test-FleetProperty $marker 'Title') -and $marker.Title -is [string] -and $marker.Title) { $live += @([FleetWindow]::FindTitle($marker.Title)).Count }
        if ($live -gt 0) { continue }
        $retired = Join-Path $StateDirectory 'retired'
        [void][IO.Directory]::CreateDirectory($retired)
        $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
        # A marker that another program holds open stays, and the launch treats it as before.
        try { Move-Item -LiteralPath $file.FullName -Destination (Join-Path $retired "$([IO.Path]::GetFileNameWithoutExtension($file.Name)).$stamp.json") } catch { continue }
        $moved.Add($id)
    }
    $moved.ToArray()
}

# Each pane writes its invocation record once its window is registered. Returns the jobs whose pane wrote none in time.
function Wait-FleetPanesStarted([string]$StateDirectory, [object[]]$JobPlans, [int]$TimeoutMilliseconds = 20000) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        $waiting = @($JobPlans | Where-Object { @(Get-ChildItem -LiteralPath $StateDirectory -Filter "invocation-$($_.Nonce)-*.json" -File).Count -eq 0 })
        if ($waiting.Count -eq 0) { break }
        Start-Sleep -Milliseconds 100
    } while ($clock.ElapsedMilliseconds -lt $TimeoutMilliseconds)
    $waiting
}

function Get-FleetUnresponsiveMessage {
    'Windows Terminal stopped responding. When it does not recover within a minute, end it: closing a frozen window or ending WindowsTerminal.exe in Task Manager ends every Terminal window and the sessions in them, so first save what you need from the other Terminal windows. Then run agent-fleet again.'
}

# Why a pane of a registered window has not started: the window closed, a hung Terminal, or a pane that is only slow.
# A slow pane in a responsive window still opens, for example while a heavy PowerShell profile loads at sign-in.
function Get-FleetPaneDelay([long]$Window, [int]$Seconds) {
    if (-not [FleetWindow]::Exists($Window)) {
        return [pscustomobject]@{ Result = 'blocked'; Notice = $false; Message = 'Its window closed before its pane started. Run agent-fleet again.' }
    }
    if ([FleetWindow]::IsResponsive($Window)) {
        return [pscustomobject]@{ Result = 'launched'; Notice = $true; Message = "Its pane had not started after $Seconds seconds, so Fleet left the window where Windows Terminal opened it. When the pane has started, run agent-fleet -Arrange to place it." }
    }
    [pscustomobject]@{ Result = 'blocked'; Notice = $false; Message = 'Its pane did not start. ' + (Get-FleetUnresponsiveMessage) }
}

# The text of the notice that a quiet launch shows when a job could not open.
function Format-FleetLaunchNotice($Outcome, [string]$Profile = '') {
    $lines = @(@($Outcome.Jobs) | Where-Object { $_.Result -in @('blocked', 'error') } | ForEach-Object { "$($_.Id): $($_.Message)" })
    $text = "Agent Fleet could not open every job.`n`n" + ($lines -join "`n`n") + "`n`nRun agent-fleet -Status$(if ($Profile) { " -Profile $Profile" }) for details."
    # Fleet.ps1 encodes the text twice into one command line, which Windows limits to 32,767 characters.
    if ($text.Length -gt 2000) { $text = $text.Substring(0, 1997) + '...' }
    $text
}

function Resolve-FleetPendingWindow($Evidence, [string]$StateDirectory, [string]$LockHash, [string]$InstallRoot, [string]$Profile = '') {
    $instancePath = Get-FleetJobStatePath $StateDirectory $Evidence.Id 'instance'
    $pendingPath = Get-FleetJobStatePath $StateDirectory $Evidence.Id 'pending'
    $isSingleWindow = (Test-FleetProperty $Evidence 'Layout') -and $Evidence.Layout -ceq 'SingleWindow'
    $instanceWindows = @([FleetWindow]::Find($Evidence.InstanceProperty))
    $jobWindows = @([FleetWindow]::Find($Evidence.Property))
    $windowPropMatches = if ($isSingleWindow) { @([FleetWindow]::Find($Evidence.WindowProperty)) } else { @() }
    if (Test-Path -LiteralPath $instancePath -PathType Leaf) {
        $instance = Read-FleetJobEvidence $instancePath $LockHash $InstallRoot $Profile
        if ($instance.Id -cne $Evidence.Id) { throw 'The retained instance file belongs to another job. Inspect it before recovery.' }
        if ($instance.InstanceProperty -ceq $Evidence.InstanceProperty) {
            $instanceLayout = if (Test-FleetProperty $instance 'Layout') { $instance.Layout } else { 'JobWindows' }
            $evidenceLayout = if ($isSingleWindow) { 'SingleWindow' } else { 'JobWindows' }
            if ($instanceLayout -cne $evidenceLayout -or
                $instance.WindowName -cne $Evidence.WindowName -or
                $instance.ContextPath -cne $Evidence.ContextPath -or
                $instance.GitDirectory -cne $Evidence.GitDirectory -or
                $instance.NativeExecutable -cne $Evidence.NativeExecutable -or
                ($isSingleWindow -and ($instance.WindowNonce -cne $Evidence.WindowNonce -or $instance.WindowProperty -cne $Evidence.WindowProperty))) {
                throw 'The pending launch differs from the retained instance. Inspect both bindings before recovery.'
            }
            if ($instanceWindows.Count -ne 1 -or $jobWindows.Count -ne 1 -or $instanceWindows[0] -ne $jobWindows[0] -or
                ($isSingleWindow -and ($windowPropMatches.Count -ne 1 -or $windowPropMatches[0] -ne $instanceWindows[0]))) {
                throw 'The retained instance has no unique live owned window. Inspect it before recovery.'
            }
            Remove-Item -LiteralPath $pendingPath
            return [long]$instanceWindows[0]
        }
        if (@([FleetWindow]::Find($instance.InstanceProperty)).Count -gt 0) {
            throw 'The pending launch differs from a live retained instance. Inspect both bindings before recovery.'
        }
    }
    $titleMatches = @([FleetWindow]::FindTitle($Evidence.Title))
    if ($titleMatches.Count -gt 1) { throw "The pending launch has $($titleMatches.Count) exact window matches. Inspect it before resetting this job." }
    if ($windowPropMatches.Count -gt 1) { throw "The pending launch has $($windowPropMatches.Count) matching window property handles. Inspect it before resetting this job." }
    if ($titleMatches.Count -eq 1 -and $windowPropMatches.Count -eq 1 -and $titleMatches[0] -ne $windowPropMatches[0]) {
        throw 'The pending launch title and window property identify different windows. Inspect it before recovery.'
    }
    $matches = @(@($windowPropMatches) + @($titleMatches) | Select-Object -Unique)
    if ($matches.Count -ne 1) { throw "The pending launch has $($matches.Count) exact window matches. Inspect it before resetting this job." }
    if (($instanceWindows.Count -gt 0 -and ($instanceWindows.Count -ne 1 -or $instanceWindows[0] -ne $matches[0])) -or
        ($jobWindows.Count -gt 0 -and ($jobWindows.Count -ne 1 -or $jobWindows[0] -ne $matches[0]))) {
        throw 'The pending launch properties identify another window. Inspect it before recovery.'
    }
    Confirm-FleetJobWindow $Evidence ([long]$matches[0]) $StateDirectory
    return [long]$matches[0]
}

# $LaunchIds limits a full launch to the jobs of the launch selection; $null opens every job. -Job, -ResetPending and
# -Arrange ignore it. It must not be named SelectedIds: PowerShell names ignore case, and $selectedIds below is the
# list of jobs that this call acts on.
function Invoke-FleetJobBatch($Manifest, [string]$JobId, [bool]$ResetPending, [bool]$Arrange,
    [string]$StateDirectory, [string]$LockHash, [string]$InstallRoot = $PSScriptRoot, [string]$Profile = '', [string[]]$LaunchIds = $null) {
    $retainedPending = $ResetPending -and $JobId -cmatch '^[a-z][a-z0-9-]{0,31}\z' -and (Test-Path -LiteralPath (Get-FleetJobStatePath $StateDirectory $JobId 'pending') -PathType Leaf)
    $ids = @(try { Get-FleetJobIds $Manifest } catch { if (-not $retainedPending) { throw } })
    if ($JobId -and -not (Test-FleetTextIn $JobId $ids) -and -not $retainedPending) { throw "The Jobs ID is not configured: $JobId" }
    if ($ResetPending -and -not $JobId) { throw '-ResetPending requires -Job in Jobs mode.' }
    if ($Arrange -and $JobId) { throw '-Arrange applies to the configured Jobs layout; omit -Job.' }
    if ($Arrange -and $ResetPending) { throw '-Arrange cannot be combined with -ResetPending.' }
    $selectedIds = if ($JobId) { @($JobId) } else { $ids }
    $useSelection = $null -ne $LaunchIds -and -not $JobId -and -not $ResetPending -and -not $Arrange
    if ($useSelection) { $selectedIds = @($ids | Where-Object { $_ -cin $LaunchIds }) }
    $results = [Collections.Generic.List[object]]::new()
    $byId = @{}
    foreach ($id in $selectedIds) {
        $result = [pscustomobject]@{ Id = $id; Result = 'error'; Message = ''; Notice = $false; Window = $null; FocusGranted = $null; ObservedHead = $null }
        $results.Add($result)
        $byId[$id] = $result
    }
    if ($useSelection) {
        foreach ($id in @($ids | Where-Object { $_ -cnotin $selectedIds })) {
            $results.Add([pscustomobject]@{ Id = $id; Result = 'skipped'; Message = 'Not selected for this launch. Run agent-fleet -Select to change the selection.'; Notice = $false; Window = $null; FocusGranted = $null; ObservedHead = $null })
        }
        if ($selectedIds.Count -eq 0) { return [pscustomobject]@{ Result = 'skipped'; Jobs = $results.ToArray() } }
    }
    [void](Move-FleetEarlierBootPendingMarkers $StateDirectory)
    $bindings = [Collections.Generic.List[object]]::new()
    $accounted = [Collections.Generic.HashSet[long]]::new()
    $liveLayoutByHandle = @{}
    $uncertainState = $false
    foreach ($file in @(Get-ChildItem -LiteralPath $StateDirectory -Filter 'job-*.json')) {
        if ($file.Name -cnotmatch '^job-(?<id>[a-z][a-z0-9-]{0,31})\.(?<kind>pending|instance)\.json\z') {
            $uncertainState = $true
            continue
        }
        $fileId = $Matches.id
        $kind = $Matches.kind
        try {
            $evidence = Read-FleetJobEvidence $file.FullName $LockHash $InstallRoot $Profile
            if ($evidence.Id -cne $fileId) { throw 'The Jobs state file ID differs from its binding.' }
            $isEvidenceSingleWindow = (Test-FleetProperty $evidence 'Layout') -and $evidence.Layout -ceq 'SingleWindow'
            if ($kind -eq 'pending') {
                $bindings.Add($evidence)
                foreach ($window in @([FleetWindow]::FindTitle($evidence.Title))) { [void]$accounted.Add([long]$window) }
                if ($isEvidenceSingleWindow) {
                    foreach ($window in @([FleetWindow]::Find($evidence.WindowProperty))) {
                        [void]$accounted.Add([long]$window)
                        if ($fileId -cin $ids) { $liveLayoutByHandle[[long]$window] = 'SingleWindow' }
                    }
                }
            } else {
                $live = @([FleetWindow]::Find($evidence.InstanceProperty))
                if ($live.Count -gt 1) { $uncertainState = $true }
                if ($live.Count -gt 0) {
                    $bindings.Add($evidence)
                    foreach ($window in $live) {
                        [void]$accounted.Add([long]$window)
                        if ($isEvidenceSingleWindow -and $fileId -cin $ids) { $liveLayoutByHandle[[long]$window] = 'SingleWindow' }
                    }
                }
            }
        } catch { $uncertainState = $true }
    }
    foreach ($window in @([FleetWindow]::FindJobTitles($LockHash))) {
        if (-not $accounted.Contains([long]$window)) { $uncertainState = $true }
    }
    foreach ($window in @([FleetWindow]::Find("AgentFleet.$LockHash.Jobs"))) {
        if (-not $accounted.Contains([long]$window)) { $uncertainState = $true }
    }
    $focusedByHandle = @{}
    if (-not $ResetPending -and -not $Arrange) {
        foreach ($id in $selectedIds) {
            $pendingPath = Get-FleetJobStatePath $StateDirectory $id 'pending'
            if (-not (Test-Path -LiteralPath $pendingPath -PathType Leaf)) { continue }
            try {
                $evidence = Read-FleetJobEvidence $pendingPath $LockHash $InstallRoot $Profile
                $window = Resolve-FleetPendingWindow $evidence $StateDirectory $LockHash $InstallRoot $Profile
                $byId[$id].Window = $window
                if (-not [FleetWindow]::IsResponsive($window)) {
                    $byId[$id].Result = 'blocked'
                    $byId[$id].Message = 'The recovered window of this job is not responding. ' + (Get-FleetUnresponsiveMessage)
                    continue
                }
                $byId[$id].Result = 'recovered'
                $byId[$id].Message = 'The exact pending window was recovered.'
                if (-not $focusedByHandle.ContainsKey($window)) { $focusedByHandle[$window] = [FleetWindow]::Focus($window) }
                $focused = [bool]$focusedByHandle[$window]
                $byId[$id].FocusGranted = $focused
                if (-not $focused) {
                    $byId[$id].Message += ' Select it from the taskbar.'
                    $byId[$id].Notice = $true
                }
                $nonce = Get-FleetEvidenceNonce $evidence
                if ($nonce -and @(Get-ChildItem -LiteralPath $StateDirectory -Filter "invocation-$nonce-*.json").Count -eq 0) {
                    if (Test-Path -LiteralPath (Join-Path $StateDirectory "registration-timeout-$nonce.json") -PathType Leaf) {
                        $byId[$id].Message += ' No client call is recorded for it. If its shell shows the registration timeout, start the client there or close the window.'
                        $byId[$id].Notice = $true
                    } else {
                        $byId[$id].Message += ' If its shell is still waiting, its client starts now.'
                    }
                }
            } catch {
                # -ResetPending refuses while the state scan is uncertain, as after a state file it cannot read, so name it only after a clean scan.
                $byId[$id].Result = 'blocked'
                $byId[$id].Message = $_.Exception.Message + $(if (-not $uncertainState) { Get-FleetResetHint $id $Profile })
            }
        }
    }
    $existing = @{}
    $responsiveByHandle = @{}
    foreach ($id in $selectedIds) {
        if ($byId[$id].Result -ne 'error') { continue }
        $property = Get-FleetJobProperty $LockHash $id
        $windows = @([FleetWindow]::Find($property))
        if ($windows.Count -gt 1) {
            $byId[$id].Result = 'blocked'
            $byId[$id].Message = 'More than one owned window matches this job.'
        } elseif ($windows.Count -eq 1) {
            $existing[$id] = [long]$windows[0]
            $byId[$id].Window = $existing[$id]
            $byId[$id].Result = 'existing'
            $byId[$id].Message = 'The owned window is open. Its sessions and position are unchanged.'
            if (-not $Arrange -and -not $ResetPending -and -not $responsiveByHandle.ContainsKey($existing[$id])) {
                $responsiveByHandle[$existing[$id]] = [FleetWindow]::IsResponsive($existing[$id])
            }
            if (-not $Arrange -and -not $ResetPending -and -not $responsiveByHandle[$existing[$id]]) {
                $byId[$id].Result = 'blocked'
                $byId[$id].Message = 'The owned window of this job is not responding. ' + (Get-FleetUnresponsiveMessage)
            } elseif (-not $Arrange -and -not $ResetPending) {
                $hwnd = $existing[$id]
                if (-not $focusedByHandle.ContainsKey($hwnd)) { $focusedByHandle[$hwnd] = [FleetWindow]::Focus($hwnd) }
                $focused = [bool]$focusedByHandle[$hwnd]
                $byId[$id].FocusGranted = $focused
                if (-not $focused) {
                    $byId[$id].Message = 'The owned window is open, but focus was denied. Select it from the taskbar; its sessions are unchanged.'
                    $byId[$id].Notice = $true
                }
            }
            if (-not $accounted.Contains($existing[$id])) { $uncertainState = $true }
        }
    }
    if ($ResetPending) {
        $pendingPath = Get-FleetJobStatePath $StateDirectory $JobId 'pending'
        if ($byId[$JobId].Result -eq 'blocked') {
        } elseif ($existing.ContainsKey($JobId)) {
            $byId[$JobId].Result = 'blocked'
            $byId[$JobId].Message = 'An owned window is open. Close it before resetting this pending job.'
        } elseif ($uncertainState) {
            $byId[$JobId].Result = 'blocked'
            $byId[$JobId].Message = 'Jobs state or window identity is uncertain. Inspect it before resetting this job.'
        } elseif (Test-Path -LiteralPath $pendingPath) {
            try {
                $evidence = Read-FleetJobEvidence $pendingPath $LockHash $InstallRoot $Profile
                $matches = @(@([FleetWindow]::FindTitle($evidence.Title)) + $(if ((Test-FleetProperty $evidence 'Layout') -and $evidence.Layout -ceq 'SingleWindow') { @([FleetWindow]::Find($evidence.WindowProperty)) } else { @() }) | Select-Object -Unique)
                if ($matches.Count -ne 0) {
                    $byId[$JobId].Result = 'blocked'
                    $byId[$JobId].Message = "$($matches.Count) exact window matches remain. Close or inspect them before reset."
                } else {
                    Remove-Item -LiteralPath $pendingPath
                    $byId[$JobId].Result = 'reset'
                    $byId[$JobId].Message = 'The pending operation was cleared after operator inspection.'
                }
            } catch {
                $byId[$JobId].Result = 'blocked'
                $byId[$JobId].Message = $_.Exception.Message
            }
        } else {
            $byId[$JobId].Result = 'reset'
            $byId[$JobId].Message = 'No pending operation remains for this job.'
        }
        $overall = if ($byId[$JobId].Result -eq 'blocked') { 'partial' } else { 'reset' }
        return [pscustomobject]@{ Result = $overall; Jobs = $results.ToArray() }
    }
    if ($Arrange) {
        $area = [FleetWindow]::GetCurrentWorkArea()
        $handleJobCounts = @{}
        foreach ($hwnd in $existing.Values) {
            $key = [long]$hwnd
            $handleJobCounts[$key] = if ($handleJobCounts.ContainsKey($key)) { $handleJobCounts[$key] + 1 } else { 1 }
        }
        $placedByHandle = @{}
        for ($index = 0; $index -lt $ids.Count; $index++) {
            $id = $ids[$index]
            $result = $byId[$id]
            if ($result.Result -eq 'blocked') { continue }
            if (-not $existing.ContainsKey($id)) {
                $result.Result = 'skipped'
                $result.Message = 'No registered window is open for this job.'
                continue
            }
            $hwnd = [long]$existing[$id]
            if ($placedByHandle.ContainsKey($hwnd)) {
                $result.Result = 'arranged'
                $result.Message = $placedByHandle[$hwnd]
                continue
            }
            if (-not [FleetWindow]::IsResponsive($hwnd)) {
                $result.Result = 'blocked'
                $result.Message = 'The owned window of this job is not responding. ' + (Get-FleetUnresponsiveMessage)
                continue
            }
            $isShared = $handleJobCounts[$hwnd] -gt 1 -or ($liveLayoutByHandle.ContainsKey($hwnd) -and $liveLayoutByHandle[$hwnd] -ceq 'SingleWindow')
            $placed = try { Move-FleetWindowToTile $hwnd (Get-FleetJobProperty $LockHash $id) $area $ids.Count $index $isShared } catch { $false }
            if ($placed) {
                $msg = if ($isShared) { 'Placed the shared Jobs window to fill the current work area.' } else { 'Placed this job window in its tile.' }
                $placedByHandle[$hwnd] = $msg
                $result.Result = 'arranged'
                $result.Message = $msg
            } else {
                $result.Result = 'blocked'
                $result.Message = 'The window position could not be changed.'
            }
        }
        $overall = if (@($results | Where-Object { $_.Result -eq 'blocked' }).Count -gt 0) { 'partial' } else { 'arranged' }
        return [pscustomobject]@{ Result = $overall; Jobs = $results.ToArray() }
    }

    $openIds = @($selectedIds | Where-Object { $byId[$_].Result -eq 'error' })
    if ($openIds.Count -eq 0) {
        $overall = if (@($results | Where-Object { $_.Result -eq 'blocked' }).Count -gt 0) { 'partial' } else { 'focused' }
        return [pscustomobject]@{ Result = $overall; Jobs = $results.ToArray() }
    }
    if ($uncertainState) {
        foreach ($id in $openIds) {
            $byId[$id].Result = 'blocked'
            $byId[$id].Message = 'Jobs state or window identity is uncertain. Inspect before opening another window.'
        }
        return [pscustomobject]@{ Result = 'partial'; Jobs = $results.ToArray() }
    }

    $layout = Get-FleetJobsLayout $Manifest
    $tabColors = Get-FleetTabColors $Manifest
    $openFleetPath = Join-Path $PSScriptRoot 'Open-Fleet.ps1'
    $planIds = $null
    if ($useSelection) { $planIds = [string[]]$selectedIds }
    $allPlanned = @(Get-FleetJobs $Manifest $InstallRoot $openFleetPath '' $Profile $planIds)
    $byPlannedId = @{}
    foreach ($p in $allPlanned) { $byPlannedId[$p.Id] = $p }
    $toOpen = @($openIds | ForEach-Object { $byPlannedId[$_] })

    $area = [FleetWindow]::GetCurrentWorkArea()
    $bootId = Get-FleetBootId
    if ($layout -ceq 'SingleWindow' -and -not $JobId -and $toOpen.Count -gt 0) {
        # An open shared window takes no second one, also when it holds only jobs that the selection skips: the new jobs
        # then open in windows of their own, as they do when the selection grows. Only a window of a job that the manifest
        # still lists counts: the state file of a removed job keeps its window accounted for, but it stops no new shared window.
        $canShareOpen = $existing.Count -eq 0 -and $liveLayoutByHandle.Count -eq 0
        if ($canShareOpen) {
            $plan = New-FleetSingleWindowPlan $Manifest.PowerShell $openFleetPath $InstallRoot $LockHash $toOpen[0].WindowNonce $toOpen $tabColors $Profile
            foreach ($jobPlan in $toOpen) {
                $ctx = [ordered]@{
                    Nonce = $jobPlan.Nonce; InstallationTag = $LockHash; Id = $jobPlan.Id; Client = $jobPlan.Client
                    Tab = $jobPlan.Tab; Directory = $jobPlan.Directory; GitDirectory = $jobPlan.GitDirectory; ObservedHead = $jobPlan.ObservedHead
                    NativeExecutable = $jobPlan.NativeExecutable; NativeArguments = $jobPlan.NativeArguments; NativeEnv = $jobPlan.NativeEnv
                    WindowName = $jobPlan.WindowName; Title = $jobPlan.Title; TitleMode = 'Native'
                    Layout = 'SingleWindow'; WindowNonce = $plan.WindowNonce
                }
                Write-FleetJobState $jobPlan.ContextPath $ctx
                $ev = [ordered]@{
                    Id = $jobPlan.Id; Client = $jobPlan.Client; Directory = $jobPlan.Directory
                    GitDirectory = $jobPlan.GitDirectory; ObservedHead = $jobPlan.ObservedHead; NativeExecutable = $jobPlan.NativeExecutable
                    InstallationTag = $LockHash; Property = $jobPlan.Property; InstanceProperty = $jobPlan.InstanceProperty
                    WindowName = $plan.WindowName; Title = $plan.Title; TitleMode = 'Native'; ContextPath = $jobPlan.ContextPath
                    Layout = 'SingleWindow'; LaunchNonce = $jobPlan.Nonce; WindowNonce = $plan.WindowNonce; WindowProperty = $plan.WindowProperty
                    BootId = $bootId
                }
                Write-FleetJobState $jobPlan.StatePath $ev
            }
            try {
                Start-FleetTerminal $Manifest.Terminal $plan.Arguments
            } catch {
                foreach ($jobPlan in $toOpen) {
                    if (Test-Path -LiteralPath $jobPlan.StatePath) { Remove-Item -LiteralPath $jobPlan.StatePath }
                }
                throw
            }
            $deadline = [Diagnostics.Stopwatch]::StartNew()
            $foundHwnd = $null
            while ($deadline.ElapsedMilliseconds -lt 25000) {
                $titleWins = @([FleetWindow]::FindTitle($plan.Title))
                if ($titleWins.Count -gt 1) { throw 'Multiple windows match the newly opened SingleWindow title.' }
                if ($titleWins.Count -eq 1) { $foundHwnd = [long]$titleWins[0]; break }
                Start-Sleep -Milliseconds 150
            }
            if ($null -eq $foundHwnd) {
                foreach ($jobPlan in $toOpen) {
                    $byId[$jobPlan.Id].Result = 'blocked'
                    $byId[$jobPlan.Id].Message = 'Terminal was requested, but its window was not observed.' + (Get-FleetResetHint $jobPlan.Id $Profile)
                    $byId[$jobPlan.Id].ObservedHead = $jobPlan.ObservedHead
                }
                return [pscustomobject]@{ Result = 'partial'; Jobs = $results.ToArray() }
            }
            foreach ($jobPlan in $toOpen) {
                $ev = Read-FleetSharedText $jobPlan.StatePath | ConvertFrom-Json
                Confirm-FleetJobWindow $ev $foundHwnd $StateDirectory
                $byId[$jobPlan.Id].Window = $foundHwnd
                $byId[$jobPlan.Id].Result = 'launched'
                $byId[$jobPlan.Id].ObservedHead = $jobPlan.ObservedHead
                $byId[$jobPlan.Id].Message = 'Opened shared Agent Fleet Jobs window.'
            }
            # Move the window only after every pane started: a size change during pane creation can hang Terminal.
            $waiting = @(Wait-FleetPanesStarted $StateDirectory $toOpen 20000)
            if ($waiting.Count -eq 0) {
                $placed = try { Move-FleetWindowToTile $foundHwnd $plan.WindowProperty $area 1 0 $true } catch { $false }
                if (-not $placed) { foreach ($jobPlan in $toOpen) { $byId[$jobPlan.Id].Message += ' Its window could not be moved to the work area.' } }
            } else {
                $delay = Get-FleetPaneDelay $foundHwnd 20
                # A frozen or closed window holds every job in it, also the jobs whose pane started.
                $affected = if ($delay.Result -ceq 'blocked') { $toOpen } else { $waiting }
                foreach ($jobPlan in $affected) {
                    $byId[$jobPlan.Id].Result = $delay.Result
                    $byId[$jobPlan.Id].Notice = $delay.Notice
                    $byId[$jobPlan.Id].Message = $delay.Message
                }
            }
            $overall = if (@($results | Where-Object { $_.Result -eq 'blocked' }).Count -gt 0) { 'partial' } else { 'launched' }
            return [pscustomobject]@{ Result = $overall; Jobs = $results.ToArray() }
        }
    }

    for ($i = 0; $i -lt $toOpen.Count; $i++) {
        $jobPlan = $toOpen[$i]
        $slotIndex = [Array]::IndexOf($ids, $jobPlan.Id)
        $windowName = "AgentFleetJob-$LockHash-$($jobPlan.Id)-$($jobPlan.Nonce)"
        $title = "Agent Fleet Job [$($jobPlan.Id)] | $($jobPlan.Client) | $LockHash/$($jobPlan.Nonce)"
        $ctx = [ordered]@{
            Nonce = $jobPlan.Nonce; InstallationTag = $LockHash; Id = $jobPlan.Id; Client = $jobPlan.Client
            Tab = $jobPlan.Tab; Directory = $jobPlan.Directory; GitDirectory = $jobPlan.GitDirectory; ObservedHead = $jobPlan.ObservedHead
            NativeExecutable = $jobPlan.NativeExecutable; NativeArguments = $jobPlan.NativeArguments; NativeEnv = $jobPlan.NativeEnv
            WindowName = $windowName; Title = $title; TitleMode = 'Native'; Layout = 'JobWindows'
        }
        Write-FleetJobState $jobPlan.ContextPath $ctx
        $ev = [ordered]@{
            Id = $jobPlan.Id; Client = $jobPlan.Client; Directory = $jobPlan.Directory
            GitDirectory = $jobPlan.GitDirectory; ObservedHead = $jobPlan.ObservedHead; NativeExecutable = $jobPlan.NativeExecutable
            InstallationTag = $LockHash; Property = $jobPlan.Property; InstanceProperty = $jobPlan.InstanceProperty
            WindowName = $windowName; Title = $title; TitleMode = 'Native'; ContextPath = $jobPlan.ContextPath; Layout = 'JobWindows'
            BootId = $bootId
        }
        Write-FleetJobState $jobPlan.StatePath $ev
        $paneArgs = @('-w', $windowName, 'new-tab') + (New-FleetJobPaneArguments $Manifest.PowerShell $openFleetPath $InstallRoot $jobPlan $jobPlan.ContextPath $title $Profile $true)
        try {
            Start-FleetTerminal $Manifest.Terminal $paneArgs
        } catch {
            if (Test-Path -LiteralPath $jobPlan.StatePath) { Remove-Item -LiteralPath $jobPlan.StatePath }
            $byId[$jobPlan.Id].Result = 'blocked'
            $byId[$jobPlan.Id].Message = $_.Exception.Message
            continue
        }
        $deadline = [Diagnostics.Stopwatch]::StartNew()
        $foundHwnd = $null
        while ($deadline.ElapsedMilliseconds -lt 20000) {
            $titleWins = @([FleetWindow]::FindTitle($title))
            if ($titleWins.Count -gt 1) { break }
            if ($titleWins.Count -eq 1) { $foundHwnd = [long]$titleWins[0]; break }
            Start-Sleep -Milliseconds 150
        }
        if ($null -eq $foundHwnd) {
            $byId[$jobPlan.Id].Result = 'blocked'
            $byId[$jobPlan.Id].Message = 'Terminal was requested, but its window was not observed.' + (Get-FleetResetHint $jobPlan.Id $Profile)
            $byId[$jobPlan.Id].ObservedHead = $jobPlan.ObservedHead
            continue
        }
        Confirm-FleetJobWindow $ev $foundHwnd $StateDirectory
        if (@(Wait-FleetPanesStarted $StateDirectory @($jobPlan) 20000).Count -gt 0) {
            $delay = Get-FleetPaneDelay $foundHwnd 20
            $byId[$jobPlan.Id].Window = $foundHwnd
            $byId[$jobPlan.Id].Result = $delay.Result
            $byId[$jobPlan.Id].Notice = $delay.Notice
            $byId[$jobPlan.Id].ObservedHead = $jobPlan.ObservedHead
            $byId[$jobPlan.Id].Message = $delay.Message
            continue
        }
        $placed = try { Move-FleetWindowToTile $foundHwnd $jobPlan.Property $area $ids.Count $slotIndex $false } catch { $false }
        $byId[$jobPlan.Id].Window = $foundHwnd
        $byId[$jobPlan.Id].Result = 'launched'
        $byId[$jobPlan.Id].ObservedHead = $jobPlan.ObservedHead
        $byId[$jobPlan.Id].Message = 'Opened dedicated Agent Fleet job window.'
        if (-not $placed) { $byId[$jobPlan.Id].Message += ' Its window could not be moved to its tile.' }
    }
    $overall = if (@($results | Where-Object { $_.Result -eq 'blocked' }).Count -gt 0) { 'partial' } else { 'launched' }
    [pscustomobject]@{ Result = $overall; Jobs = $results.ToArray() }
}

function Get-FleetLaunchPreferencesPath([string]$InstallRoot, [string]$Profile = '') {
    Assert-FleetProfileName $Profile
    if ([string]::IsNullOrWhiteSpace($Profile)) { return (Join-Path $InstallRoot 'launch-preferences.json') }
    Join-Path (Join-Path (Join-Path $InstallRoot 'profiles') $Profile) 'launch-preferences.json'
}

# The saved launch choices, or $null when no file exists. A file that is not valid throws "{reason}: {path}", with the first
# reason that applies: the same reasons and order as the Unix launcher.
function Read-FleetLaunchPreferences([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $invalid = { param([string]$Reason) "${Reason}: $Path" }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw (& $invalid 'The launch preferences file cannot be read') }
    $text = try { Read-FleetSharedText $Path -Utf8Only } catch { throw (& $invalid 'The launch preferences file cannot be read') }
    # ConvertFrom-Json accepts comments, trailing commas, single quotes and NaN. The preferences are strict JSON, and a document
    # nested deeper than 64 levels is not valid, as in the Unix launcher (LAUNCH_PREFS_MAX_DEPTH): JsonDocument refuses it, and
    # the number is named here so that the limit does not hang on a default.
    $raw = try {
        [Text.Json.JsonDocument]::Parse($text, [Text.Json.JsonDocumentOptions]@{ MaxDepth = 64 }).Dispose()
        $text | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
    } catch { throw (& $invalid 'The launch preferences file is not valid JSON') }
    if ($raw -isnot [Collections.IDictionary]) { throw (& $invalid 'The launch preferences file must hold a JSON object') }
    if ($raw['SchemaVersion'] -isnot [long] -or $raw['SchemaVersion'] -ne 1) { throw (& $invalid 'The launch preferences SchemaVersion must be 1') }
    $dontAskAgain = $false
    if ($raw.Contains('DontAskAgain')) {
        if ($raw['DontAskAgain'] -isnot [bool]) { throw (& $invalid 'The launch preferences DontAskAgain value must be true or false') }
        $dontAskAgain = $raw['DontAskAgain']
    }
    $jobs = [ordered]@{}
    if ($raw.Contains('Jobs')) {
        if ($raw['Jobs'] -isnot [Collections.IDictionary]) { throw (& $invalid 'The launch preferences Jobs value must be an object') }
        foreach ($key in @($raw['Jobs'].Keys)) {
            if ($key -cnotmatch '^[a-z][a-z0-9-]{0,31}\z' -or $raw['Jobs'][$key] -isnot [bool]) {
                throw (& $invalid 'The launch preferences Jobs value must map job IDs to true or false')
            }
            $jobs[$key] = $raw['Jobs'][$key]
        }
    }
    $ollama = $false
    if ($raw.Contains('Services')) {
        if ($raw['Services'] -isnot [Collections.IDictionary]) { throw (& $invalid 'The launch preferences Services value must be an object') }
        if ($raw['Services'].Contains('Ollama')) {
            if ($raw['Services']['Ollama'] -isnot [bool]) { throw (& $invalid 'The launch preferences Services.Ollama value must be true or false') }
            $ollama = $raw['Services']['Ollama']
        }
    }
    [pscustomobject]@{ DontAskAgain = $dontAskAgain; Jobs = $jobs; Ollama = $ollama }
}

function Write-FleetLaunchPreferences([string]$Path, $Preferences) {
    $jobs = [ordered]@{}
    foreach ($key in @($Preferences.Jobs.Keys)) { $jobs[[string]$key] = [bool]$Preferences.Jobs[$key] }
    Write-FleetJobState $Path ([ordered]@{
        SchemaVersion = 1
        DontAskAgain = [bool]$Preferences.DontAskAgain
        Jobs = $jobs
        Services = [ordered]@{ Ollama = [bool]$Preferences.Ollama }
        SavedAtUtc = [DateTime]::UtcNow.ToString('o')
    })
}

# The jobs and services that a full launch starts. A job that the preferences do not name, such as a job added to the
# manifest after the last choice, is selected.
function Get-FleetLaunchSelection($Manifest, $Preferences) {
    $selected = [Collections.Generic.List[string]]::new()
    $skipped = [Collections.Generic.List[string]]::new()
    foreach ($id in @(Get-FleetJobIds $Manifest)) {
        if ($null -ne $Preferences -and $Preferences.Jobs.Contains($id) -and -not $Preferences.Jobs[$id]) { $skipped.Add($id) }
        else { $selected.Add($id) }
    }
    [pscustomobject]@{
        Selection = if ($null -ne $Preferences) { 'saved' } else { 'default' }
        DontAskAgain = ($null -ne $Preferences -and [bool]$Preferences.DontAskAgain)
        SelectedJobs = $selected.ToArray()
        SkippedJobs = $skipped.ToArray()
        Ollama = ($null -ne $Preferences -and [bool]$Preferences.Ollama)
    }
}

# The saved selection of an installation or profile. A preferences file that cannot be read counts as no choice,
# and Problem says why.
function Get-FleetSavedLaunchSelection($Manifest, [string]$InstallRoot, [string]$Profile = '') {
    $problem = ''
    $preferences = try { Read-FleetLaunchPreferences (Get-FleetLaunchPreferencesPath $InstallRoot $Profile) } catch { $problem = $_.Exception.Message; $null }
    $selection = Get-FleetLaunchSelection $Manifest $preferences
    $selection | Add-Member -NotePropertyName Problem -NotePropertyValue $problem
    $selection
}

# A CI run is one where CI is set to anything but empty, 0 or false, ignoring white space and case.
function Test-FleetCiRun([string]$Value) {
    $ci = "$Value".Trim()
    # Ordinal, as Python compares: -ne and -notin follow culture rules, which ignore control and format characters.
    $ci.Length -gt 0 -and -not [string]::Equals($ci, '0', [StringComparison]::Ordinal) -and
        -not [string]::Equals($ci, 'false', [StringComparison]::OrdinalIgnoreCase)
}

# True when -NonInteractive is among the parameters of pwsh itself. Both pwsh 7 and Windows PowerShell 5.1 trim each
# argument of white space (a line break, a tab, a no-break space) before they read it, so "-NonInteractive`n" is
# -NonInteractive and "-File`n" is -File. They read a parameter that starts with a dash or a slash, in any case, and by an unambiguous
# prefix of its name: -noni is the shortest for this one, and -non is refused. pwsh 7 also takes two dashes. -Command,
# -CommandWithArgs, -EncodedCommand and -File in every spelling, prefixes included, end the parameters of pwsh: what follows
# belongs to the command or the script.
# Limit: this reads the plain dash (U+002D) and the slash only. pwsh reads three more dashes as a dash (U+2013 en dash,
# U+2014 em dash and U+2015 horizontal bar, in CharExtensions.IsDash), so a parameter that starts with one of them is not
# recognized here: -NonInteractive written so counts as interactive, and a -File written so does not end the search.
# Also, a script path with no -File, which pwsh 7 also reads as the end of its parameters, is not looked for, so
# `pwsh script.ps1 -NonInteractive` counts as non-interactive. The session then uses the saved choice and shows no window.
function Test-FleetNonInteractiveArguments([string[]]$Arguments) {
    foreach ($argument in @($Arguments)) {
        if (([string]$argument).Trim() -cnotmatch '^(?:--?|/)([A-Za-z]+)\z') { continue }
        $name = $Matches[1].ToLowerInvariant()
        if ($name.Length -ge 4 -and 'noninteractive'.StartsWith($name, [StringComparison]::Ordinal)) { return $true }
        if ($name -ceq 'ec' -or $name -ceq 'cwa') { return $false }
        foreach ($ender in @('command', 'commandwithargs', 'encodedcommand', 'file')) {
            if ($ender.StartsWith($name, [StringComparison]::Ordinal)) { return $false }
        }
    }
    $false
}

# False for a service, a CI run, a shell started with -NonInteractive or one whose input is redirected, such as an
# agent's shell. The launch selector shows its window only in an interactive session. $Arguments is the command line of
# this shell, and a test passes its own. Limit: the agent-fleet and fleet command files start a new pwsh, so this shell's
# command line is not the caller's, and a -NonInteractive of the caller is not seen. Redirected input is, so a script
# redirects the input of the command, or uses -Job <id>.
function Test-FleetInteractiveSession([string[]]$Arguments = @([Environment]::GetCommandLineArgs() | Select-Object -Skip 1)) {
    if (-not [Environment]::UserInteractive) { return $false }
    if (Test-FleetCiRun $env:CI) { return $false }
    if (Test-FleetNonInteractiveArguments $Arguments) { return $false }
    try { if ([Console]::IsInputRedirected) { return $false } } catch { }
    $true
}

function New-FleetLaunchSelectorModel($Manifest, $Selection, [string]$Profile = '') {
    $ollama = Find-FleetOllamaExecutable $Manifest
    # An OllamaEnv that is not valid means that no server can start, so the box is unavailable with that reason.
    try { [void](Get-FleetOllamaEnv $Manifest) } catch { $ollama = [pscustomobject]@{ Path = $null; Source = $null; Note = $_.Exception.Message } }
    $jobs = foreach ($entry in @($Manifest.Jobs)) {
        [pscustomobject]@{
            Id = [string]$entry.Id
            Client = [string]$entry.Client
            Tab = if ((Test-FleetProperty $entry 'Tab') -and $entry.Tab -is [string] -and $entry.Tab.Trim()) { $entry.Tab.Trim() } else { 'fleet' }
            Checked = ([string]$entry.Id -cin $Selection.SelectedJobs)
        }
    }
    [pscustomobject]@{
        Title = if ($Profile) { "Agent Fleet ($Profile)" } else { 'Agent Fleet' }
        Jobs = @($jobs)
        Ollama = [pscustomobject]@{
            Available = ($null -ne $ollama.Path)
            # A saved "on" shows as checked while ollama cannot be found: the person can turn it off, but cannot turn it on.
            Checked = [bool]$Selection.Ollama
            Path = $ollama.Path
            Note = $ollama.Note
        }
        DontAskAgain = [bool]$Selection.DontAskAgain
    }
}

# Asks what a full launch starts, when it should ask, and saves the answer. Start-Fleet runs it before it takes the
# launch lock, so other Fleet commands do not wait for the person. $Selector receives the model and returns $null to
# cancel, or an object with Jobs (job ID to bool), Ollama and DontAskAgain. Without one, the Windows dialog asks.
function Invoke-FleetLaunchSelection($Manifest, [string]$InstallRoot, [string]$Profile = '', [bool]$ForceSelect = $false,
    [bool]$Interactive = $true, [scriptblock]$Selector = $null) {
    $saved = Get-FleetSavedLaunchSelection $Manifest $InstallRoot $Profile
    # The selector enforces one job or service, so a remembered choice that selects none, for example after the manifest
    # dropped the only selected job, is asked again instead of launching nothing for good.
    $selectsNothing = @($saved.SelectedJobs).Count -eq 0 -and -not $saved.Ollama
    if (-not $ForceSelect -and $saved.DontAskAgain -and -not $selectsNothing) {
        return [pscustomobject]@{ Result = 'launch'; Prompted = $false; Reason = 'remembered' }
    }
    if (-not $Interactive) {
        # A usage error, not a failure: Start-Fleet prints the message and exits 2 without a stack trace.
        if ($ForceSelect) { return [pscustomobject]@{ Result = 'error'; Prompted = $false; Reason = 'not-interactive'; Message = '-Select needs an interactive desktop session.' } }
        return [pscustomobject]@{ Result = 'launch'; Prompted = $false; Reason = 'non-interactive' }
    }
    if ($selectsNothing) { $saved.DontAskAgain = $false }
    $model = New-FleetLaunchSelectorModel $Manifest $saved $Profile
    $choice = if ($Selector) { & $Selector $model } else { Show-FleetLaunchSelector $model }
    if ($null -eq $choice) { return [pscustomobject]@{ Result = 'cancel'; Prompted = $true; Reason = 'cancelled' } }
    $jobs = [ordered]@{}
    foreach ($job in $model.Jobs) {
        $jobs[$job.Id] = (Test-FleetProperty $choice.Jobs $job.Id) -and [bool]$choice.Jobs.($job.Id)
    }
    # The file is the memory of later launches. This launch applies the choice itself (Start-Fleet passes it on), so a
    # save by another Fleet command after this one cannot change what opens. A choice that cannot be saved starts
    # nothing, so that the person is not given a launch that the next one would not repeat.
    $selection = [pscustomobject]@{
        DontAskAgain = [bool]$choice.DontAskAgain
        Jobs = $jobs
        # While ollama cannot be found, the box can only turn a saved "on" off: the saved value and the choice must both be on.
        Ollama = if ($model.Ollama.Available) { [bool]$choice.Ollama } else { [bool]$choice.Ollama -and [bool]$saved.Ollama }
    }
    try {
        Write-FleetLaunchPreferences (Get-FleetLaunchPreferencesPath $InstallRoot $Profile) $selection
    } catch {
        return [pscustomobject]@{ Result = 'error'; Prompted = $true; Reason = 'not-saved'; Message = "Agent Fleet could not save your launch choice, so it started nothing: $($_.Exception.Message)" }
    }
    [pscustomobject]@{ Result = 'launch'; Prompted = $true; Reason = 'selected'; Selection = $selection }
}

# The selection that the launch selector returned, from the JSON that Start-Fleet passes to the launch. It has the form
# of Get-FleetSavedLaunchSelection, and no saved file is read.
function Get-FleetChosenLaunchSelection($Manifest, [string]$ChoiceJson) {
    $choice = try { ConvertFrom-FleetManifestJson $ChoiceJson } catch { throw "The launch choice cannot be read: $($_.Exception.Message)" }
    $valid = $choice -is [pscustomobject] -and $choice.Jobs -is [pscustomobject] -and $choice.Ollama -is [bool] -and $choice.DontAskAgain -is [bool]
    if ($valid) { foreach ($property in $choice.Jobs.PSObject.Properties) { if ($property.Value -isnot [bool]) { $valid = $false } } }
    if (-not $valid) { throw 'The launch choice cannot be read: it must hold Jobs (job IDs to true or false), Ollama and DontAskAgain.' }
    $jobs = [ordered]@{}
    foreach ($property in $choice.Jobs.PSObject.Properties) { $jobs[$property.Name] = $property.Value }
    $selection = Get-FleetLaunchSelection $Manifest ([pscustomobject]@{ DontAskAgain = $choice.DontAskAgain; Jobs = $jobs; Ollama = $choice.Ollama })
    $selection | Add-Member -NotePropertyName Problem -NotePropertyValue ''
    $selection
}

# The text of a job in the selector, as the Unix prompt writes it: the tab shows unless it is exactly "fleet". Ordinal, because
# -cne follows culture rules, which ignore control and format characters such as U+00AD, and Python compares exactly.
function Get-FleetLaunchSelectorJobText($Job) {
    $text = "$($Job.Id) ($($Job.Client))"
    if (-not [string]::Equals([string]$Job.Tab, 'fleet', [StringComparison]::Ordinal)) { $text += ", tab $($Job.Tab)" }
    $text
}

# The launch selector window. Returns $null when the person cancels.
function Show-FleetLaunchSelector($Model) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()
    $grow = [Windows.Forms.AutoSizeMode]::GrowAndShrink
    $form = [Windows.Forms.Form]::new()
    try {
        $form.Text = $Model.Title
        $form.FormBorderStyle = [Windows.Forms.FormBorderStyle]::FixedDialog
        $form.MaximizeBox = $false
        $form.MinimizeBox = $false
        $form.StartPosition = [Windows.Forms.FormStartPosition]::CenterScreen
        # A Startup launch has no window of its own, so the dialog must come to the front by itself.
        $form.TopMost = $true
        $form.AutoScaleMode = [Windows.Forms.AutoScaleMode]::Dpi
        $form.Font = [Drawing.SystemFonts]::MessageBoxFont
        $form.AutoSize = $true
        $form.AutoSizeMode = $grow
        $form.Padding = [Windows.Forms.Padding]::new(12)

        $panel = [Windows.Forms.FlowLayoutPanel]@{ FlowDirection = 'TopDown'; WrapContents = $false; AutoSize = $true; AutoSizeMode = $grow }
        $form.Controls.Add($panel)
        $panel.Controls.Add([Windows.Forms.Label]@{ Text = 'Choose what Agent Fleet starts.'; AutoSize = $true; Margin = [Windows.Forms.Padding]::new(3, 0, 3, 8) })

        $jobsGroup = [Windows.Forms.GroupBox]@{ Text = 'Jobs'; AutoSize = $true; AutoSizeMode = $grow; Padding = [Windows.Forms.Padding]::new(8) }
        $jobsPanel = [Windows.Forms.FlowLayoutPanel]@{ FlowDirection = 'TopDown'; WrapContents = $false; AutoSize = $true; AutoSizeMode = $grow; Dock = 'Fill' }
        $jobBoxes = [Collections.Generic.List[Windows.Forms.CheckBox]]::new()
        foreach ($job in $Model.Jobs) {
            $box = [Windows.Forms.CheckBox]@{ Text = (Get-FleetLaunchSelectorJobText $job); AutoSize = $true; Checked = [bool]$job.Checked; Tag = $job.Id }
            $jobsPanel.Controls.Add($box)
            $jobBoxes.Add($box)
        }
        $jobsGroup.Controls.Add($jobsPanel)
        $panel.Controls.Add($jobsGroup)

        $servicesGroup = [Windows.Forms.GroupBox]@{ Text = 'Background services'; AutoSize = $true; AutoSizeMode = $grow; Padding = [Windows.Forms.Padding]::new(8) }
        $servicesPanel = [Windows.Forms.FlowLayoutPanel]@{ FlowDirection = 'TopDown'; WrapContents = $false; AutoSize = $true; AutoSizeMode = $grow; Dock = 'Fill' }
        # While ollama cannot be found, a saved "on" shows as checked and can be turned off, and then the box stays off.
        $ollamaAvailable = [bool]$Model.Ollama.Available
        $ollamaBox = [Windows.Forms.CheckBox]@{ Text = 'Start headless ollama serve'; AutoSize = $true; Checked = [bool]$Model.Ollama.Checked; Enabled = ($ollamaAvailable -or [bool]$Model.Ollama.Checked) }
        $servicesPanel.Controls.Add($ollamaBox)
        if (-not $Model.Ollama.Available) {
            $servicesPanel.Controls.Add([Windows.Forms.Label]@{
                Text = $Model.Ollama.Note; AutoSize = $true; MaximumSize = [Drawing.Size]::new(360, 0)
                ForeColor = [Drawing.SystemColors]::GrayText; Margin = [Windows.Forms.Padding]::new(20, 0, 3, 3)
            })
        }
        $servicesGroup.Controls.Add($servicesPanel)
        $panel.Controls.Add($servicesGroup)
        $groupWidth = [Math]::Max($jobsGroup.PreferredSize.Width, $servicesGroup.PreferredSize.Width)
        foreach ($group in @($jobsGroup, $servicesGroup)) { $group.MinimumSize = [Drawing.Size]::new($groupWidth, 0) }

        $dontAsk = [Windows.Forms.CheckBox]@{ Text = 'Do not ask again (remember my choices)'; AutoSize = $true; Checked = [bool]$Model.DontAskAgain; Margin = [Windows.Forms.Padding]::new(3, 8, 3, 0) }
        $panel.Controls.Add($dontAsk)
        $panel.Controls.Add([Windows.Forms.Label]@{ Text = 'Run agent-fleet -Select to show this window again.'; AutoSize = $true; ForeColor = [Drawing.SystemColors]::GrayText; Margin = [Windows.Forms.Padding]::new(20, 0, 3, 8) })

        $buttons = [Windows.Forms.FlowLayoutPanel]@{ FlowDirection = 'LeftToRight'; WrapContents = $false; AutoSize = $true; AutoSizeMode = $grow; Anchor = 'Right' }
        $launch = [Windows.Forms.Button]@{ Text = 'Launch'; DialogResult = 'OK'; AutoSize = $true; MinimumSize = [Drawing.Size]::new(88, 0) }
        $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; AutoSize = $true; MinimumSize = [Drawing.Size]::new(88, 0) }
        $buttons.Controls.Add($launch)
        $buttons.Controls.Add($cancel)
        $panel.Controls.Add($buttons)
        $form.AcceptButton = $launch
        $form.CancelButton = $cancel

        # Launch needs at least one job or service. Ollama that cannot be found starts nothing, so it does not count.
        $refresh = { $launch.Enabled = (@($jobBoxes | Where-Object Checked).Count -gt 0) -or ($ollamaAvailable -and $ollamaBox.Checked) }.GetNewClosure()
        foreach ($box in $jobBoxes) { $box.Add_CheckedChanged($refresh) }
        $ollamaBox.Add_CheckedChanged($refresh)
        $ollamaBox.Add_CheckedChanged({ if (-not $ollamaAvailable -and -not $ollamaBox.Checked) { $ollamaBox.Enabled = $false } }.GetNewClosure())
        & $refresh
        $form.Add_Shown({ $this.Activate() })

        if ($form.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { return $null }
        $jobs = [ordered]@{}
        foreach ($box in $jobBoxes) { $jobs[[string]$box.Tag] = $box.Checked }
        # The box as it stands. While ollama cannot be found, Invoke-FleetLaunchSelection keeps it on only when it was saved on.
        [pscustomobject]@{ Jobs = $jobs; Ollama = $ollamaBox.Checked; DontAskAgain = $dontAsk.Checked }
    } finally {
        $form.Dispose()
    }
}

# Tries each address of the host, IPv4 first, with its own timeout. localhost resolves to ::1 first, and a refused
# connect on Windows takes about 2 seconds (the SYN is retried), so each address gets its own limit and one connect
# by name misses a server that listens on 127.0.0.1 only.
function Test-FleetTcpListening([string]$HostName, [int]$Port, [int]$TimeoutMilliseconds = 500) {
    # The lookup has the same time limit as a connect, so a slow name server cannot hold the launch lock.
    $addresses = @()
    try {
        $lookup = [Net.Dns]::GetHostAddressesAsync($HostName)
        # An IPv6 socket cannot reach the IPv4 server that an IPv4-mapped address names, so connect to the IPv4 form.
        if ($lookup.Wait($TimeoutMilliseconds)) { $addresses = @($lookup.Result | ForEach-Object { if ($_.IsIPv4MappedToIPv6) { $_.MapToIPv4() } else { $_ } }) }
    } catch { }
    $ordered = @($addresses | Where-Object AddressFamily -eq 'InterNetwork') + @($addresses | Where-Object AddressFamily -ne 'InterNetwork')
    foreach ($address in $ordered) {
        $client = [Net.Sockets.TcpClient]::new($address.AddressFamily)
        try {
            $connect = $client.ConnectAsync($address, $Port)
            if ($connect.Wait($TimeoutMilliseconds) -and $client.Connected) { return $true }
        } catch { } finally { $client.Dispose() }
    }
    $false
}

# Everything that a launch needs for ollama serve, without throwing. Problem says why the service cannot work, as an
# OllamaEnv that is not valid (Endpoint is then $null) or port 0. Executable is always set: its Path is $null when
# there is no ollama.exe, and its Note says why.
function Get-FleetOllamaPlan($Manifest) {
    $plan = [ordered]@{ Executable = (Find-FleetOllamaExecutable $Manifest); Env = $null; Endpoint = $null; Problem = '' }
    try {
        $plan.Env = Get-FleetOllamaEnv $Manifest
        $hostValue = if ($plan.Env.Contains('OLLAMA_HOST')) { $plan.Env['OLLAMA_HOST'] } else { [Environment]::GetEnvironmentVariable('OLLAMA_HOST') }
        $plan.Endpoint = Get-FleetOllamaEndpoint $hostValue -AllowPortZero
        if ($plan.Endpoint.Port -eq 0) { $plan.Problem = Get-FleetOllamaPortZeroMessage $hostValue }
    } catch {
        $plan.Problem = $_.Exception.Message
    }
    [pscustomobject]$plan
}

# What a launch would find for ollama serve, without starting it: disabled, already-running, not-running or unavailable.
# A service that is not selected gets no TCP probe, so a launch without Ollama waits for no connection; Listening is
# then $null, as it is when the plan has a problem. The search for ollama.exe still runs, because the plan always has it.
function Get-FleetOllamaState($Manifest, [bool]$Selected) {
    $result = [ordered]@{ Selected = $Selected; State = 'unavailable'; Host = $null; Listening = $null; Executable = $null; Pid = $null; Message = '' }
    try {
        $plan = Get-FleetOllamaPlan $Manifest
        if ($plan.Endpoint) { $result.Host = $plan.Endpoint.Display }
        $result.Executable = $plan.Executable.Path
        if (-not $Selected) {
            $result.State = 'disabled'
            $result.Message = 'ollama serve is not selected.'
        } elseif ($plan.Problem) {
            $result.Message = $plan.Problem
        } else {
            $result.Listening = Test-FleetTcpListening $plan.Endpoint.Host $plan.Endpoint.Port
            if ($result.Listening) {
                $result.State = 'already-running'
                $result.Message = "A server listens on $($plan.Endpoint.Display)."
            } elseif (-not $plan.Executable.Path) {
                $result.Message = $plan.Executable.Note
            } else {
                $result.State = 'not-running'
                $result.Message = "Nothing listens on $($plan.Endpoint.Display). A launch starts ollama serve."
            }
        }
    } catch {
        $result.State = 'unavailable'
        $result.Message = $_.Exception.Message
    }
    [pscustomobject]$result
}

# The one call that starts ollama serve. A test replaces it, because Windows answers a file that is not a program,
# started through the shell, with a dialog on the desktop.
function Start-FleetServeProcess([Diagnostics.ProcessStartInfo]$StartInfo) {
    [Diagnostics.Process]::Start($StartInfo)
}

# Starts ollama serve without a window when nothing listens on its address yet, then waits a few seconds for it to
# listen, and up to $SettleMilliseconds more to see that it stays up. It never throws and never stops a server: the
# result says what happened.
function Start-FleetOllamaServer($Manifest, [int]$ReadyTimeoutMilliseconds = 5000, [int]$SettleMilliseconds = 1000) {
    $result = [ordered]@{ Selected = $true; State = 'unavailable'; Host = $null; Listening = $false; Executable = $null; Pid = $null; Message = '' }
    try {
        $plan = Get-FleetOllamaPlan $Manifest
        if ($plan.Endpoint) { $result.Host = $plan.Endpoint.Display }
        $result.Executable = $plan.Executable.Path
        if ($plan.Problem) {
            $result.Listening = $null
            $result.Message = $plan.Problem
            return [pscustomobject]$result
        }
        $address = $plan.Endpoint.Display
        if (Test-FleetTcpListening $plan.Endpoint.Host $plan.Endpoint.Port) {
            $result.State = 'already-running'
            $result.Listening = $true
            $result.Message = "A server already listens on $address. Fleet did not start another."
            return [pscustomobject]$result
        }
        if (-not $plan.Executable.Path) {
            $result.Message = $plan.Executable.Note
            return [pscustomobject]$result
        }
        $saved = [ordered]@{}
        try {
            # Each value is saved before it is set, so the finally block restores every variable that changed.
            foreach ($name in @($plan.Env.Keys)) {
                $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
                # An empty value removes the variable. .NET 8 and earlier (Windows PowerShell 5.1, pwsh 7.0 to 7.4) delete it for '',
                # but .NET 9 and later (pwsh 7.5 and later) set it to an empty string. [NullString]::Value deletes it on all of them.
                # Only a value with no characters removes it: -ceq '' follows culture rules, so it would also remove a value of U+00AD or U+200B.
                $setValue = if ($plan.Env[$name].Length -eq 0) { [NullString]::Value } else { $plan.Env[$name] }
                [Environment]::SetEnvironmentVariable($name, $setValue, 'Process')
            }
            # ShellExecute without redirection: the server gets its own hidden console, holds none of the handles of this
            # shell, and keeps running when this window closes. Its folder is the working directory, so it never holds a
            # worktree open. ProcessStartInfo takes the folder literally, where Start-Process reads [x] in it as a wildcard.
            $startInfo = [Diagnostics.ProcessStartInfo]::new($plan.Executable.Path, 'serve')
            $startInfo.UseShellExecute = $true
            $startInfo.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
            $startInfo.WorkingDirectory = [IO.Path]::GetDirectoryName($plan.Executable.Path)
            $process = Start-FleetServeProcess $startInfo
        } finally {
            # [NullString]::Value removes a variable that was not set; a plain $null would set it to an empty string.
            foreach ($entry in $saved.GetEnumerator()) {
                $value = if ($null -eq $entry.Value) { [NullString]::Value } else { [string]$entry.Value }
                [Environment]::SetEnvironmentVariable($entry.Key, $value, 'Process')
            }
        }
        $result.Pid = $process.Id
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            if (Test-FleetTcpListening $plan.Endpoint.Host $plan.Endpoint.Port 250) {
                $result.Listening = $true
                # The second server stops at once when the address is in use, so another one answers: give the process a moment to stop.
                if ($process.WaitForExit($SettleMilliseconds)) {
                    # The answer may have been Fleet's own server, which then stopped. Another server still listens only if a second probe finds one.
                    if (Test-FleetTcpListening $plan.Endpoint.Host $plan.Endpoint.Port 250) {
                        $result.State = 'already-running'
                        $result.Pid = $null
                        $result.Message = "A server already listens on $address. The ollama serve that Fleet started stopped."
                    } else {
                        $code = try { $process.ExitCode } catch { 'unknown' }
                        $result.Listening = $false
                        $result.Message = "ollama serve exited with code $code, and nothing listens on $address."
                    }
                } else {
                    $result.State = 'started'
                    $result.Message = "Started ollama serve on $address."
                }
                break
            }
            if ($process.HasExited) {
                $code = try { $process.ExitCode } catch { 'unknown' }
                $result.Message = "ollama serve exited with code $code before it listened on $address."
                break
            }
            if ($clock.ElapsedMilliseconds -ge $ReadyTimeoutMilliseconds) {
                $result.State = 'started'
                $result.Message = "Started ollama serve, but it did not listen on $address within $([int]($ReadyTimeoutMilliseconds / 1000)) seconds."
                break
            }
            Start-Sleep -Milliseconds 200
        }
    } catch {
        $result.State = 'unavailable'
        $result.Message = "ollama serve could not start: $($_.Exception.Message)"
    }
    [pscustomobject]$result
}

# The two or three text lines of -Status for the Launch section.
function Format-FleetLaunchStatusLines($Launch) {
    if ($null -eq $Launch) { return @() }
    $skipped = if (@($Launch.SkippedJobs).Count -gt 0) { "; skipped: $(@($Launch.SkippedJobs) -join ', ')" } else { '' }
    $selected = if (@($Launch.SelectedJobs).Count -gt 0) { @($Launch.SelectedJobs) -join ', ' } else { 'no jobs' }
    $remember = if ($Launch.DontAskAgain) { ', remembered' } else { '' }
    $ollama = $Launch.Services.Ollama
    $address = if ($ollama.Host) { " ($($ollama.Host))" } else { '' }
    $lines = @("Launch selection ($($Launch.Selection)$remember): $selected$skipped")
    if ($Launch.Problem) { $lines += "Launch preferences: $($Launch.Problem)" }
    $lines + @("ollama serve: $($ollama.State)$address")
}

# The Launch section of a plan, a status or a launch result.
function New-FleetLaunchReport($Selection, $Ollama) {
    [pscustomobject]@{
        Selection = $Selection.Selection
        DontAskAgain = [bool]$Selection.DontAskAgain
        SelectedJobs = @($Selection.SelectedJobs)
        SkippedJobs = @($Selection.SkippedJobs)
        # Why the saved choice could not be read, or ''. The selection is then every job.
        Problem = [string]$Selection.Problem
        Services = [pscustomobject]@{ Ollama = $Ollama }
    }
}
