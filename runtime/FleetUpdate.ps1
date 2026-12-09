$ErrorActionPreference = 'Stop'

function Get-FleetUpdateFiles([int]$Protocol = 3) {
    if ($Protocol -eq 2) {
        return @('Fleet.ps1', 'FleetJobs.ps1', 'FleetDispatch.ps1', 'FleetWindow.cs', 'FleetSources.ps1', 'Open-Fleet.ps1', 'README.md')
    }
    if ($Protocol -eq 3) {
        return @(
            'Fleet.ps1', 'FleetJobs.ps1', 'FleetDispatch.ps1', 'FleetWindow.cs', 'FleetSources.ps1', 'Open-Fleet.ps1',
            'FleetNotify.ps1', 'FleetNotifyInstall.ps1', 'FleetNotifyAntigravity.ps1', 'notifications.json', 'README.md'
        )
    }
    throw "The Fleet update protocol is incompatible: $Protocol"
}

function Get-FleetEntryLockHash([string]$InstallRoot, [string]$Profile = '') {
    if ($Profile -and $Profile -cnotmatch '^[a-z][a-z0-9-]{0,31}\z') {
        throw "The Fleet profile name is invalid (use 1-32 lowercase letters, digits, or hyphens): $Profile"
    }
    if (-not ('FleetStartFolder' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class FleetStartFolder
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern uint GetFinalPathNameByHandleW(IntPtr file, StringBuilder path, uint size, uint flags);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);

    public static string FinalPath(string folder)
    {
        IntPtr handle = CreateFileW(folder, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        if (handle == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error());
        try {
            var path = new StringBuilder(2048);
            uint length = GetFinalPathNameByHandleW(handle, path, (uint)path.Capacity, 0);
            if (length == 0 || length >= path.Capacity) throw new Win32Exception(Marshal.GetLastWin32Error());
            string text = path.ToString();
            if (text.StartsWith(@"\\?\UNC\", StringComparison.Ordinal)) return @"\\" + text.Substring(8);
            if (text.StartsWith(@"\\?\", StringComparison.Ordinal)) return text.Substring(4);
            return text;
        } finally { CloseHandle(handle); }
    }
}
'@
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $installKey = $identity + '|' + [FleetStartFolder]::FinalPath($InstallRoot).ToUpperInvariant()
    if ($Profile) { $installKey += '|' + $Profile }
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($installKey))).Substring(0, 16)
}

function Get-FleetReleaseBytes([string]$Path) {
    $encoding = [Text.UTF8Encoding]::new($false, $true)
    $content = $encoding.GetString([IO.File]::ReadAllBytes($Path))
    if ($content.Length -gt 0 -and [int]$content[0] -eq 0xFEFF) { $content = $content.Substring(1) }
    if ($content.Replace("`r`n", '').Contains("`r")) {
        throw 'The Fleet release file is not valid UTF-8 text with CRLF or LF line endings.'
    }
    return ,$encoding.GetBytes($content.Replace("`r`n", "`n"))
}

function Get-FleetReleaseHash([string]$Path) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]](Get-FleetReleaseBytes $Path)))
}

function Remove-FleetPackageFiles([string]$Directory, [int]$Protocol = 3) {
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return }
    foreach ($name in (@(Get-FleetUpdateFiles $Protocol) + 'release.json')) {
        $path = Join-Path $Directory $name
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
    [IO.Directory]::Delete($Directory)
}

function Read-FleetRelease([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'The Fleet release manifest is missing.' }
    if ((Get-Item -LiteralPath $Path).Length -gt 16384) { throw 'The Fleet release manifest is too large.' }
    $release = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    if ($release -isnot [System.Collections.IDictionary] -or @($release.Keys).Count -ne 3 -or
        @($release.Keys | Where-Object { $_ -cnotin @('Protocol', 'Version', 'Files') }).Count -ne 0) {
        throw 'The Fleet release manifest has invalid fields.'
    }
    if ($release.Protocol -isnot [long] -or $release.Protocol -notin @(2, 3)) { throw 'The Fleet update protocol is incompatible.' }
    if ($release.Version -isnot [string] -or $release.Version -cnotmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z') {
        throw 'The Fleet release version is invalid.'
    }
    if ($release.Files -isnot [System.Collections.IDictionary]) { throw 'The Fleet release file list is invalid.' }
    $expected = @(Get-FleetUpdateFiles ([int]$release.Protocol))
    if (@($release.Files.Keys).Count -ne $expected.Count) { throw 'The Fleet release file list is incomplete.' }
    foreach ($name in $expected) {
        if (-not $release.Files.Contains($name) -or $release.Files[$name] -isnot [string] -or
            $release.Files[$name] -cnotmatch '^[A-F0-9]{64}\z') {
            throw "The Fleet release digest is invalid: $name"
        }
    }
    if (@($release.Files.Keys | Where-Object { $_ -cnotin $expected }).Count -ne 0) {
        throw 'The Fleet release contains an unexpected filename.'
    }
    return $release
}

function Assert-FleetReleaseFiles([string]$Directory, [System.Collections.IDictionary]$Release) {
    if ((Get-Item -LiteralPath $Directory).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'The Fleet package directory cannot be a link.'
    }
    $manifest = Read-FleetRelease (Join-Path $Directory 'release.json')
    if ($manifest.Version -cne $Release.Version -or $manifest.Protocol -ne $Release.Protocol) {
        throw 'The Fleet package metadata differs from the release.'
    }
    $expectedFiles = @(Get-FleetUpdateFiles ([int]$Release.Protocol))
    foreach ($name in $expectedFiles) {
        if ($manifest.Files[$name] -cne $Release.Files[$name]) { throw "The Fleet package digest differs: $name" }
        $path = Join-Path $Directory $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "The Fleet package file is missing: $name" }
        if ((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "The Fleet package file cannot be a link: $name" }
        $hash = Get-FleetReleaseHash $path
        if ($hash -cne $Release.Files[$name]) { throw "The Fleet package file digest differs: $name" }
        if ($name.EndsWith('.ps1', [StringComparison]::Ordinal)) {
            $tokens = $null
            $errors = $null
            [void][Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            if ($errors.Count -gt 0) { throw "The Fleet package PowerShell syntax is invalid: $name" }
        }
    }
    $actual = @(Get-ChildItem -LiteralPath $Directory -File | ForEach-Object Name)
    if (@($actual | Where-Object { $_ -cnotin ($expectedFiles + 'release.json') }).Count -ne 0) {
        throw 'The Fleet package has an unexpected file.'
    }
}

function Write-FleetUpdateJson([string]$Path, $Value) {
    $directory = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path))
    [void][IO.Directory]::CreateDirectory($directory)
    $temporary = Join-Path $directory ('.' + [IO.Path]::GetFileName($Path) + '.' + [Guid]::NewGuid().ToString('n') + '.tmp')
    try {
        [IO.File]::WriteAllText($temporary, ($Value | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
        for ($attempt = 1; ; $attempt++) {
            try {
                [IO.File]::Move($temporary, $Path, $true)
                break
            } catch [UnauthorizedAccessException], [IO.IOException] {
                if ($attempt -ge 40) { throw }
                Start-Sleep -Milliseconds 25
            }
        }
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary }
    }
}

function Publish-FleetGeneration([string]$InstallRoot, [string]$SourceRoot, [System.Collections.IDictionary]$Release) {
    $versions = Join-Path $InstallRoot 'versions'
    [void][IO.Directory]::CreateDirectory($versions)
    $name = $Release.Version + '-' + [Guid]::NewGuid().ToString('n')
    $relative = 'versions/' + $name
    $destination = Join-Path $versions $name
    [void][IO.Directory]::CreateDirectory($destination)
    try {
        foreach ($file in Get-FleetUpdateFiles ([int]$Release.Protocol)) {
            [IO.File]::WriteAllBytes((Join-Path $destination $file), [byte[]](Get-FleetReleaseBytes (Join-Path $SourceRoot $file)))
        }
        Write-FleetUpdateJson (Join-Path $destination 'release.json') $Release
        Assert-FleetReleaseFiles $destination $Release
        return $relative
    } catch {
        Remove-FleetPackageFiles $destination
        throw
    }
}

function Publish-FleetNotifyFiles([string]$InstallRoot, [string]$SourceRoot, [System.Collections.IDictionary]$Release) {
    $destination = Join-Path $InstallRoot 'notifications'
    [void][IO.Directory]::CreateDirectory($destination)
    foreach ($file in @('FleetNotify.ps1', 'FleetNotifyInstall.ps1', 'FleetNotifyAntigravity.ps1', 'notifications.json')) {
        if (-not $Release.Files.Contains($file)) { throw "The Fleet release manifest is missing $file." }
        $bytes = [byte[]](Get-FleetReleaseBytes (Join-Path $SourceRoot $file))
        $temporary = Join-Path $destination ('.' + $file + '.' + [Guid]::NewGuid().ToString('n') + '.tmp')
        try {
            [IO.File]::WriteAllBytes($temporary, $bytes)
            for ($attempt = 1; ; $attempt++) {
                try {
                    [IO.File]::Move($temporary, (Join-Path $destination $file), $true)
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
}

function Resolve-FleetRuntime([string]$InstallRoot, $Receipt) {
    $relative = [string]$Receipt.RuntimeDirectory
    if ($relative -cnotmatch '^versions/[0-9]+\.[0-9]+\.[0-9]+-[a-f0-9]{32}\z') {
        throw 'The Fleet runtime pointer is invalid.'
    }
    if ($Receipt.UpdateProtocol -notin @(2, 3) -or $Receipt.ReleaseVersion -cnotmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z') {
        throw 'The Fleet installation receipt is incompatible.'
    }
    $runtime = Join-Path $InstallRoot $relative
    $versions = [IO.Path]::GetFullPath((Join-Path $InstallRoot 'versions'))
    if ((Get-Item -LiteralPath $versions).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'The Fleet versions directory cannot be a link.'
    }
    $full = [IO.Path]::GetFullPath($runtime)
    if (-not $full.StartsWith($versions + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The Fleet runtime pointer leaves the installation.'
    }
    if ((Get-Item -LiteralPath $runtime).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'The Fleet runtime directory cannot be a link.'
    }
    $release = Read-FleetRelease (Join-Path $runtime 'release.json')
    if ($release.Version -cne $Receipt.ReleaseVersion) { throw 'The Fleet receipt version differs from its package.' }
    Assert-FleetReleaseFiles $runtime $release
    return $runtime
}

function Invoke-FleetPublicGitHubApi([string]$Endpoint, [string]$Accept, [Diagnostics.Stopwatch]$Clock) {
    $remaining = 20000 - [int]$Clock.ElapsedMilliseconds
    if ($remaining -le 0) { throw 'Fleet update check timed out.' }
    $handler = [Net.Http.HttpClientHandler]::new()
    $client = [Net.Http.HttpClient]::new($handler)
    $cancel = [Threading.CancellationTokenSource]::new($remaining)
    try {
        $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, "https://api.github.com/$Endpoint")
        [void]$request.Headers.UserAgent.ParseAdd('AgentFleet/2.0')
        if ($Accept) { [void]$request.Headers.Accept.ParseAdd($Accept) }
        $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancel.Token).GetAwaiter().GetResult()
        if ([int]$response.StatusCode -eq 404) {
            $missing = [Exception]::new('Fleet update check could not reach the release.')
            $missing.Data['HttpStatus'] = 404
            throw $missing
        }
        if (-not $response.IsSuccessStatusCode) {
            $failure = [Exception]::new('Fleet update check could not reach the release.')
            $failure.Data['HttpStatus'] = [int]$response.StatusCode
            throw $failure
        }
        $stream = $response.Content.ReadAsStreamAsync($cancel.Token).GetAwaiter().GetResult()
        $memory = [IO.MemoryStream]::new()
        try {
            $buffer = [byte[]]::new(8192)
            while ($true) {
                $count = $stream.ReadAsync($buffer, 0, $buffer.Length, $cancel.Token).GetAwaiter().GetResult()
                if ($count -eq 0) { break }
                if ($memory.Length + $count -gt 2097152) { throw 'The Fleet update response is too large.' }
                $memory.Write($buffer, 0, $count)
            }
            return [Text.UTF8Encoding]::new($false, $true).GetString($memory.ToArray())
        } finally {
            $memory.Dispose()
            $stream.Dispose()
        }
    } catch [OperationCanceledException] {
        throw 'Fleet update check timed out.'
    } finally {
        $cancel.Dispose()
        $client.Dispose()
    }
}

function Invoke-FleetGhApi([string[]]$Arguments, [Diagnostics.Stopwatch]$Clock) {
    $remaining = 20000 - [int]$Clock.ElapsedMilliseconds
    if ($remaining -le 0) { throw 'Fleet update check timed out.' }
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = 'gh'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.Environment['GH_PROMPT_DISABLED'] = '1'
    foreach ($arg in $Arguments) { [void]$start.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    $cancel = [Threading.CancellationTokenSource]::new($remaining)
    $response = [IO.MemoryStream]::new()
    $started = $false
    try {
        [void]$process.Start()
        $started = $true
        $errorOutput = $process.StandardError.ReadToEndAsync()
        $buffer = [byte[]]::new(8192)
        while ($true) {
            $count = $process.StandardOutput.BaseStream.ReadAsync($buffer, 0, $buffer.Length, $cancel.Token).GetAwaiter().GetResult()
            if ($count -eq 0) { break }
            if ($response.Length + $count -gt 2097152) { throw 'The Fleet update response is too large.' }
            $response.Write($buffer, 0, $count)
        }
        $remaining = 20000 - [int]$Clock.ElapsedMilliseconds
        if ($remaining -le 0 -or -not $process.WaitForExit($remaining)) { throw 'Fleet update check timed out.' }
        $errorText = $errorOutput.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) {
            $failure = [Exception]::new('Fleet update check could not reach the release.')
            if ($errorText -match '\(HTTP (?<status>[0-9]{3})\)') { $failure.Data['HttpStatus'] = [int]$Matches.status }
            throw $failure
        }
        return [Text.UTF8Encoding]::new($false, $true).GetString($response.ToArray())
    } catch [OperationCanceledException] {
        throw 'Fleet update check timed out.'
    } finally {
        if ($started -and -not $process.HasExited) { $process.Kill($true) }
        $cancel.Dispose()
        $response.Dispose()
        $process.Dispose()
    }
}

function Get-FleetUpdateSource([string]$InstallRoot) {
    $repo = 'fergeley/agent-fleet'
    $transport = 'https'
    $manifestPath = Join-Path $InstallRoot 'manifest.json'
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        try {
            $manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($manifest.PSObject.Properties.Match('UpdateRepo').Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$manifest.UpdateRepo)) {
                $candidateRepo = ([string]$manifest.UpdateRepo).Trim()
                if ($candidateRepo -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z') { throw 'The UpdateRepo manifest field is invalid.' }
                $repo = $candidateRepo
            }
            if ($manifest.PSObject.Properties.Match('UpdateTransport').Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$manifest.UpdateTransport)) {
                $candidateTransport = ([string]$manifest.UpdateTransport).Trim()
                if (-not ([string]::Equals($candidateTransport, 'https', [StringComparison]::Ordinal) -or [string]::Equals($candidateTransport, 'gh', [StringComparison]::Ordinal))) { throw 'The UpdateTransport manifest field is invalid.' }
                $transport = $candidateTransport
            }
        } catch {
            if ($_.Exception.Message -match '^The Update') { throw }
        }
    }
    [pscustomobject]@{ Repo = $repo; Transport = $transport; PathPrefix = '' }
}

# One lock for the whole installation, around each read and write of installation.json and status.json that decides a
# change: the update check, -Rollback, -AutoUpdate and the installer. A launch and -UpdateStatus read the files without
# it, so they can see the provisional status of a check that is still running. The launch lock of each profile does not cover them, because every
# profile shares those files. Take it after the launch lock, and never wait for a launch lock while holding it.
# Returns the held mutex, or $null when another process holds it for longer than the timeout.
function Enter-FleetUpdateLock([string]$InstallRoot, [int]$TimeoutMilliseconds) {
    $mutex = [Threading.Mutex]::new($false, "Local\AgentFleet.$(Get-FleetEntryLockHash $InstallRoot).Update")
    $acquired = $false
    try { $acquired = $mutex.WaitOne($TimeoutMilliseconds) }
    catch [Threading.AbandonedMutexException] { $acquired = $true }
    if ($acquired) { return $mutex }
    $mutex.Dispose()
    $null
}

# The message of an exception that a .NET method threw, without the "Exception calling" wrapper of PowerShell.
function Get-FleetInnerMessage($ErrorRecord) {
    $exception = $ErrorRecord.Exception
    if ($exception -is [Management.Automation.MethodInvocationException] -and $exception.InnerException) { $exception = $exception.InnerException }
    $exception.Message
}

function Exit-FleetUpdateLock($Mutex) {
    if (-not $Mutex) { return }
    try { $Mutex.ReleaseMutex() }
    finally { $Mutex.Dispose() }
}

# The error of a state or profiles folder that cannot be listed. The update check defers on it, and reports any other
# error of the listing as an error.
function New-FleetStateReadError([string]$Message) {
    $exception = [InvalidOperationException]::new($Message)
    $exception.Data['FleetStateUnreadable'] = $true
    $exception
}

# The pending launches of the installation and of its profiles that can still be running. Every profile runs the runtime
# that an update replaces. A marker that records another known boot comes from before a restart, which ended its window,
# so it does not hold back an update. A marker without a boot record, or one that cannot be read, still does.
# Each profile has its own launch lock, so a launch of another profile can write its marker just after this check. That
# launch keeps running: an update only adds a folder under versions, which nothing removes, and the panes of a launch load
# the files of the folder that started them. What changes under it is installation.json and the shared notifications folder.
# A state or profiles folder that cannot be listed stops the listing with the error of New-FleetStateReadError, because a
# marker in it can be live. A folder that does not exist, or a file in its place, is skipped. Test-Path cannot tell a
# folder that it cannot read from a missing one: it answers no, or raises an error that does not name the folder, so the
# listing itself decides.
function Get-FleetLivePendingLaunch([string]$InstallRoot) {
    $currentBoot = try {
        [string](Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters' -Name BootId -ErrorAction Stop)
    } catch { '' }
    $stateDirectories = [Collections.Generic.List[object]]::new()
    $stateDirectories.Add([pscustomobject]@{ Profile = ''; Root = $InstallRoot })
    $profiles = Join-Path $InstallRoot 'profiles'
    $profileDirectories = @()
    try { $profileDirectories = [IO.DirectoryInfo]::new($profiles).GetDirectories() } catch [IO.DirectoryNotFoundException] {
    } catch {
        if ([IO.File]::Exists($profiles)) { $profileDirectories = @() } else { throw (New-FleetStateReadError "Fleet cannot read the profiles folder $profiles, so it cannot tell whether a launch is still running there: $(Get-FleetInnerMessage $_) Fix the permissions of the folder.") }
    }
    foreach ($profileDirectory in $profileDirectories) {
        $stateDirectories.Add([pscustomobject]@{ Profile = $profileDirectory.Name; Root = $profileDirectory.FullName })
    }
    $live = [Collections.Generic.List[object]]::new()
    foreach ($stateDirectory in $stateDirectories) {
        $statePath = Join-Path $stateDirectory.Root 'state'
        $files = $null
        try { $files = [IO.DirectoryInfo]::new($statePath).GetFiles('job-*.pending.json') } catch [IO.DirectoryNotFoundException] {
        } catch {
            if (-not [IO.File]::Exists($statePath)) { throw (New-FleetStateReadError "Fleet cannot read the launch state in $statePath, so it cannot tell whether a launch is still running: $(Get-FleetInnerMessage $_) Fix the permissions of the folder, or remove the folder of a profile that you no longer use.") }
        }
        if ($null -eq $files) { continue }
        # -ResetPending reads the manifest of its profile first, so it cannot clear a launch of a profile whose manifest is gone.
        $resettable = (Test-Path -LiteralPath (Join-Path $stateDirectory.Root 'manifest.json') -PathType Leaf) -and
            (-not $stateDirectory.Profile -or $stateDirectory.Profile -cmatch '^[a-z][a-z0-9-]{0,31}\z')
        foreach ($file in $files) {
            # A marker that its launch removed after the listing holds nothing back. One that cannot be read counts as live.
            $markerText = $null
            try { $markerText = [IO.File]::ReadAllText($file.FullName) } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { continue } catch { }
            $marker = try { $markerText | ConvertFrom-Json -ErrorAction Stop } catch { $null }
            $bootId = if ($marker -is [Management.Automation.PSCustomObject]) { [string]$marker.BootId } else { '' }
            if ([string]::IsNullOrWhiteSpace($currentBoot) -or [string]::IsNullOrWhiteSpace($bootId) -or $bootId -ceq 'unknown' -or $bootId -ceq $currentBoot) {
                $jobId = if ($file.Name -cmatch '^job-(?<id>[a-z][a-z0-9-]{0,31})\.pending\.json\z') { $Matches.id } else { '' }
                # -ResetPending cannot clear a marker that does not parse, so only a marker that parses gets the command. It can
                # still refuse one that parses, for example one with an incomplete record, so each step also names the file.
                $live.Add([pscustomobject]@{
                    Profile = $stateDirectory.Profile; JobId = $jobId; Path = $file.FullName
                    Resettable = ($resettable -and [bool]$jobId -and $marker -is [Management.Automation.PSCustomObject])
                })
            }
        }
    }
    $live.ToArray()
}

# The message of a deferred update: for each pending launch, the command that clears it and the file to delete if the
# command refuses, or only the file when no command can clear it. -ResetPending also refuses a marker with an incomplete
# record, and while any state file of its profile is uncertain, which this check does not test. A refusal because a window
# of the launch is still open is not a reason to delete the file.
function Format-FleetDeferredUpdateMessage([object[]]$Pending) {
    $steps = foreach ($launch in $Pending) {
        if ($launch.Resettable) {
            $profileArgument = if ($launch.Profile) { " -Profile $($launch.Profile)" } else { '' }
            "agent-fleet -Job $($launch.JobId) -ResetPending$profileArgument, or if that refuses for a reason other than an open window, delete `"$($launch.Path)`""
        } else {
            "delete `"$($launch.Path)`""
        }
    }
    'Fleet update waits for pending launches to finish. When no window or client of a launch is still running, clear it: ' + ($steps -join '; ') + '.'
}

# The result of a daily check that does not run, because automatic updates are off or the check is not due, or $null.
# A deferred check is due again after an hour, not a day, so that an update follows within an hour after the pending
# launch is cleared, without a GitHub request at every launch while a marker stays behind. -Force always runs.
function Get-FleetUpdateSkip([string]$InstallRoot, [switch]$Force) {
    if ($Force) { return $null }
    $receipt = Get-Content -LiteralPath (Join-Path $InstallRoot 'installation.json') -Raw | ConvertFrom-Json
    if (-not $receipt.AutoUpdateEnabled) {
        return [pscustomobject]@{ Result = 'disabled'; Message = 'Automatic Fleet updates are off.' }
    }
    $statusPath = Join-Path $InstallRoot 'status.json'
    if (Test-Path -LiteralPath $statusPath) {
        try {
            $now = [DateTime]::UtcNow
            $previous = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
            $last = if ($previous.LastAttemptUtc -is [DateTime]) {
                $previous.LastAttemptUtc.ToUniversalTime()
            } else {
                [DateTimeOffset]::Parse([string]$previous.LastAttemptUtc, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime
            }
            $dueHours = if ([string]$previous.Result -ceq 'deferred') { 1 } else { 24 }
            if ($last -le $now -and ($now - $last).TotalHours -lt $dueHours) {
                return [pscustomobject]@{ Result = 'not-due'; Message = 'The daily Fleet update check is not due.' }
            }
        } catch { }
    }
    $null
}

# The update check holds the update lock, and decides under it whether it is due. It does not ask before the lock: a
# check that holds the lock first writes a status of now, so a check that asked first would answer 'not-due' while an
# update runs. The daily check does not wait for the lock: while another process updates, rolls back or installs, it
# returns 'busy' and leaves status.json alone, so the next launch checks again. -Update (-Force) waits up to a minute.
# When the lock cannot be taken at all, the check returns 'error' and also leaves status.json alone, because only the
# holder of the lock writes it.
function Invoke-FleetUpdate([string]$InstallRoot, [switch]$Force) {
    try { $lock = Enter-FleetUpdateLock $InstallRoot $(if ($Force) { 60000 } else { 0 }) }
    catch {
        return [pscustomobject]@{ Result = 'error'; Message = "Fleet could not take the update lock of $InstallRoot`: $(Get-FleetInnerMessage $_)" }
    }
    if (-not $lock) {
        return [pscustomobject]@{ Result = 'busy'; Message = 'Another Fleet update, rollback or installation is running, so this update check did not run.' }
    }
    try { Invoke-FleetUpdateLocked $InstallRoot -Force:$Force }
    finally { Exit-FleetUpdateLock $lock }
}

function Invoke-FleetUpdateLocked([string]$InstallRoot, [switch]$Force) {
    $receiptPath = Join-Path $InstallRoot 'installation.json'
    $statusPath = Join-Path $InstallRoot 'status.json'
    $skip = Get-FleetUpdateSkip $InstallRoot -Force:$Force
    if ($skip) { return $skip }
    $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
    $now = [DateTime]::UtcNow
    $status = [ordered]@{ LastAttemptUtc = $now.ToString('o'); Result = 'error'; Message = 'Fleet update check failed.'; SourceCommit = $null }
    Write-FleetUpdateJson $statusPath $status
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $download = $null
    try {
        $updateSource = Get-FleetUpdateSource $InstallRoot
        if ($updateSource.Transport -ceq 'gh') {
            $head = (Invoke-FleetGhApi @('api', '--hostname', 'github.com', "repos/$($updateSource.Repo)/commits/main", '--jq', '.sha') $clock).Trim()
        } else {
            $commitInfo = Invoke-FleetPublicGitHubApi "repos/$($updateSource.Repo)/commits/main" 'application/vnd.github+json' $clock | ConvertFrom-Json -ErrorAction Stop
            $head = ([string]$commitInfo.sha).Trim()
        }
        if ($head -cnotmatch '^[0-9a-f]{40}\z') { throw 'The Fleet source commit is invalid.' }
        $status.SourceCommit = $head
        $prefix = "repos/$($updateSource.Repo)/contents/$($updateSource.PathPrefix)"
        try {
            if ($updateSource.Transport -ceq 'gh') {
                $releaseText = Invoke-FleetGhApi @('api', '--hostname', 'github.com', ($prefix + 'release.json?ref=' + $head), '-H', 'Accept:application/vnd.github.raw+json') $clock
            } else {
                $releaseText = Invoke-FleetPublicGitHubApi ($prefix + 'release.json?ref=' + $head) 'application/vnd.github.raw+json' $clock
            }
        } catch {
            if ($_.Exception.Data['HttpStatus'] -ne 404) { throw }
            $status.Result = 'unpublished'
            $status.Message = 'No Fleet release is published on main yet.'
            return [pscustomobject]$status
        }
        $download = Join-Path $InstallRoot ('versions/.download-' + [Guid]::NewGuid().ToString('n'))
        [void][IO.Directory]::CreateDirectory($download)
        [IO.File]::WriteAllText((Join-Path $download 'release.json'), $releaseText, [Text.UTF8Encoding]::new($false))
        $release = Read-FleetRelease (Join-Path $download 'release.json')
        $current = [Version]$receipt.ReleaseVersion
        $candidate = [Version]$release.Version
        # A state or profiles folder that cannot be listed defers the update as a pending launch does, because a marker in
        # it can be live, so the check is due again after an hour. Any other error of the listing ends the check as an error.
        $pending = @()
        $pendingUnreadable = $false
        $pendingError = ''
        if ($candidate -gt $current) {
            try { $pending = @(Get-FleetLivePendingLaunch $InstallRoot) } catch {
                if (-not $_.Exception.Data['FleetStateUnreadable']) { throw }
                $pendingUnreadable = $true
                $pendingError = $_.Exception.Message
            }
        }
        if ($candidate -le $current) {
            $status.Result = 'current'
            $status.Message = 'Fleet is current; no newer compatible release is available.'
        } elseif ($pendingUnreadable) {
            $status.Result = 'deferred'
            $status.Message = "Fleet update waits. $pendingError"
        } elseif ($pending.Count -gt 0) {
            $status.Result = 'deferred'
            $status.Message = Format-FleetDeferredUpdateMessage $pending
        } else {
            foreach ($file in Get-FleetUpdateFiles ([int]$release.Protocol)) {
                if ($updateSource.Transport -ceq 'gh') {
                    $content = Invoke-FleetGhApi @('api', '--hostname', 'github.com', ($prefix + 'runtime/' + $file + '?ref=' + $head), '-H', 'Accept:application/vnd.github.raw+json') $clock
                } else {
                    $content = Invoke-FleetPublicGitHubApi ($prefix + 'runtime/' + $file + '?ref=' + $head) 'application/vnd.github.raw+json' $clock
                }
                [IO.File]::WriteAllText((Join-Path $download $file), $content, [Text.UTF8Encoding]::new($false))
            }
            Assert-FleetReleaseFiles $download $release
            $relative = Publish-FleetGeneration $InstallRoot $download $release
            if ([int]$release.Protocol -ge 3) {
                Publish-FleetNotifyFiles -InstallRoot $InstallRoot -SourceRoot $download -Release $release
            }
            $previousRuntime = [ordered]@{
                UpdateProtocol = $receipt.UpdateProtocol
                RuntimeDirectory = $receipt.RuntimeDirectory
                ReleaseVersion = $receipt.ReleaseVersion
                SourceCommit = $receipt.SourceCommit
            }
            if ($receipt.PSObject.Properties.Name -contains 'PreviousRuntime') { $receipt.PreviousRuntime = $previousRuntime }
            else { $receipt | Add-Member -NotePropertyName PreviousRuntime -NotePropertyValue $previousRuntime }
            $receipt.UpdateProtocol = [int]$release.Protocol
            $receipt.ReleaseVersion = $release.Version
            $receipt.RuntimeDirectory = $relative
            $receipt.SourceCommit = $head
            Write-FleetUpdateJson $receiptPath $receipt
            $status.Result = 'updated'
            $status.Message = "Fleet updated to $($release.Version)."
        }
    } catch {
        $status.Result = 'error'
        $status.Message = $_.Exception.Message
    } finally {
        # A download folder that cannot be removed does not change the result: the receipt can already name the new version,
        # and nothing reads that folder. The status names it, and is written in any case.
        try { if ($download -and (Test-Path -LiteralPath $download)) { Remove-FleetPackageFiles $download } } catch {
            $status.Message = "$($status.Message) Fleet could not remove the download folder $download`: $(Get-FleetInnerMessage $_)"
        }
        Write-FleetUpdateJson $statusPath $status
    }
    return [pscustomobject]$status
}
