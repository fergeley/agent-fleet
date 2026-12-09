$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$runtimeRoot = Join-Path $repoRoot 'runtime'
. (Join-Path $runtimeRoot 'FleetSources.ps1')
. (Join-Path $runtimeRoot 'FleetDispatch.ps1')
. (Join-Path $runtimeRoot 'FleetJobs.ps1')
. (Join-Path $runtimeRoot 'FleetUpdate.ps1')
if (-not ('FleetWindow' -as [type])) { Add-Type -Path (Join-Path $runtimeRoot 'FleetWindow.cs') }

function Clear-TestStubRun([string]$StubExe) {
    $record = Join-Path (Split-Path -Parent $StubExe) 'last-run.json'
    if (Test-Path -LiteralPath $record) { Remove-Item -LiteralPath $record }
}

# The record that the stub wrote for its next run after Clear-TestStubRun.
function Wait-TestStubRun([string]$StubExe) {
    $record = Join-Path (Split-Path -Parent $StubExe) 'last-run.json'
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    while ($deadline.ElapsedMilliseconds -lt 15000) {
        # The stub can still be writing the file, so read it again until it parses.
        $parsed = try { [IO.File]::ReadAllText($record) | ConvertFrom-Json } catch { $null }
        if ($parsed) { return $parsed }
        Start-Sleep -Milliseconds 100
    }
    throw "The stub wrote no record: $record"
}

# Returns when the process has ended, or at once when it is gone already. The process of a dispatch ends by itself.
function Wait-TestProcessEnd([int]$ProcessId, [int]$TimeoutMilliseconds = 30000) {
    $process = try { [Diagnostics.Process]::GetProcessById($ProcessId) } catch { $null }
    if (-not $process) { return }
    try {
        if (-not $process.WaitForExit($TimeoutMilliseconds)) { throw "The process $ProcessId did not end within $TimeoutMilliseconds ms." }
    } finally { $process.Dispose() }
}

# The text of a file that a started process may still hold open, as its redirected input or output. The file is opened with
# sharing, so that the read does not fail with "being used by another process".
function Read-TestSharedText([string]$Path) {
    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try {
        $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false))
        $reader.ReadToEnd()
    } finally { $stream.Dispose() }
}

# A free loopback port: the listener is stopped at once, so that a stub server can bind the port.
function Get-TestFreePort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { ([Net.IPEndPoint]$listener.LocalEndpoint).Port } finally { $listener.Stop() }
}

# The process IDs that the stub recorded in serve mode, in the order that the runs started.
function Get-TestServeRuns([string]$StubExe) {
    $record = Join-Path (Split-Path -Parent $StubExe) 'serve-runs.txt'
    if (-not (Test-Path -LiteralPath $record)) { return @() }
    @([IO.File]::ReadAllLines($record) | Where-Object { $_ })
}

# Ends every serve run of the stub. A recorded ID can belong to another program by now, so this stops only a process
# that runs the stub.
function Stop-TestServeRuns([string]$StubExe) {
    $stubPath = [IO.Path]::GetFullPath($StubExe)
    foreach ($recorded in @(Get-TestServeRuns $StubExe)) {
        try {
            $process = Get-Process -Id ([int]$recorded) -ErrorAction SilentlyContinue
            if ($process -and $process.Path -ieq $stubPath) {
                $process.Kill()
                [void]$process.WaitForExit(10000)
            }
        } catch { }
    }
}

$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ('agent-fleet-test-' + [Guid]::NewGuid().ToString('n'))
[void][IO.Directory]::CreateDirectory($tmpRoot)

try {
    # Prepare bare-minimum Git repo + 6 worktrees.
    $gitRepo = Join-Path $tmpRoot 'repo'
    & git init -q -b main $gitRepo
    if ($LASTEXITCODE -ne 0) { throw 'git init failed.' }
    & git -C $gitRepo -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m 'init'
    if ($LASTEXITCODE -ne 0) { throw 'git commit failed.' }

    $workers = [Collections.Generic.List[string]]::new()
    for ($i = 1; $i -le 6; $i++) {
        $wt = Join-Path $tmpRoot "wt-$i"
        & git -C $gitRepo worktree add -q --detach $wt
        if ($LASTEXITCODE -ne 0) { throw "git worktree add failed for $wt" }
        $workers.Add($wt)
    }

    # Build a small stub CLI supporting args/env capture and `claude agents --json --all`.
    $stubRoot = Join-Path $tmpRoot 'stub'
    [void][IO.Directory]::CreateDirectory($stubRoot)
    [IO.File]::WriteAllText((Join-Path $stubRoot 'stub.csproj'), '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>')
    [IO.File]::WriteAllText((Join-Path $stubRoot 'Program.cs'), @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading;
class Program {
    static int Main(string[] args) {
        if (args.Length == 1 && args[0] == "serve") {
            // Stands in for ollama serve: records its process ID, listens on OLLAMA_HOST, and ends after two minutes.
            var address = Environment.GetEnvironmentVariable("OLLAMA_HOST") ?? "";
            File.AppendAllText(Path.Combine(AppContext.BaseDirectory, "serve-runs.txt"), Environment.ProcessId + "\n");
            File.WriteAllText(Path.Combine(AppContext.BaseDirectory, "serve-cwd.txt"), Directory.GetCurrentDirectory());
            var probe = Environment.GetEnvironmentVariable("STUB_PROBE");
            File.WriteAllText(Path.Combine(AppContext.BaseDirectory, "serve-env.txt"), probe == null ? "unset" : "set:" + probe);
            var listener = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, int.Parse(address.Substring(address.LastIndexOf(':') + 1)));
            listener.Start();
            System.Threading.Thread.Sleep(120000);
            return 0;
        }
        if (args.Length >= 2 && args[0] == "window") {
            // Stands in for a Windows Terminal window: Fleet accepts the window of a copy of this program named WindowsTerminal.exe.
            // The window is hidden and carries the window properties that follow the title, and it closes after two minutes.
            var window = StubWindow.Create(args[1], args[2..]);
            File.WriteAllText(Path.Combine(AppContext.BaseDirectory, "window.txt"), window.ToString());
            new Thread(() => { Thread.Sleep(120000); Environment.Exit(0); }) { IsBackground = true }.Start();
            StubWindow.Pump();
            return 0;
        }
        // Written on every run, beside the stub, so that a run with the sign-in environment also leaves a record.
        File.WriteAllText(Path.Combine(AppContext.BaseDirectory, "last-run.json"), JsonSerializer.Serialize(new {
            Args = args,
            CallerOnly = Environment.GetEnvironmentVariable("FLEET_CALLER_ONLY"),
            UserProfile = Environment.GetEnvironmentVariable("USERPROFILE"),
            FleetClient = Environment.GetEnvironmentVariable("FLEET_CLIENT"),
            FleetJobId = Environment.GetEnvironmentVariable("FLEET_JOB_ID"),
            FleetNotify = Environment.GetEnvironmentVariable("FLEET_NOTIFY"),
            StubKeep = Environment.GetEnvironmentVariable("STUB_KEEP"),
            StubNew = Environment.GetEnvironmentVariable("STUB_NEW"),
            StubAdded = Environment.GetEnvironmentVariable("STUB_ADDED")
        }));
        if (args.Length == 3 && args[0] == "agents" && args[1] == "--json" && args[2] == "--all") {
            Console.WriteLine("[{\"id\":\"bg-1\",\"status\":\"working\",\"cwd\":\"C:\\\\work\"}]");
            return 0;
        }
        var outPath = Environment.GetEnvironmentVariable("FLEET_PUBLIC_RECEIPT");
        if (!string.IsNullOrEmpty(outPath)) {
            File.WriteAllText(outPath, Directory.GetCurrentDirectory() + "\n" + string.Join("|", args) + "\n" + (Environment.GetEnvironmentVariable("CUSTOM_PUBLIC_VAR") ?? ""));
        }
        Console.WriteLine("stub-ok:" + string.Join(" ", args));
        return 0;
    }
}
static class StubWindow {
    [StructLayout(LayoutKind.Sequential)] struct Message { public IntPtr Window; public uint Id; public IntPtr WParam; public IntPtr LParam; public uint Time; public int X; public int Y; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateWindowEx(int ex, string cls, string title, int style, int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool SetProp(IntPtr window, string name, IntPtr value);
    [DllImport("user32.dll")] static extern int GetMessage(out Message message, IntPtr window, uint min, uint max);
    [DllImport("user32.dll")] static extern IntPtr DispatchMessage(ref Message message);
    public static IntPtr Create(string title, string[] properties) {
        var window = CreateWindowEx(0, "STATIC", title, 0, 0, 0, 10, 10, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
        foreach (var property in properties) SetProp(window, property, new IntPtr(1));
        return window;
    }
    public static void Pump() {
        Message message;
        while (GetMessage(out message, IntPtr.Zero, 0, 0) > 0) DispatchMessage(ref message);
    }
}
'@)
    & dotnet build (Join-Path $stubRoot 'stub.csproj') -nologo -v:q
    if ($LASTEXITCODE -ne 0) { throw 'Could not build stub executable.' }
    $stubExe = Join-Path $stubRoot 'bin/Debug/net10.0/stub.exe'

    # 1. SingleWindow default + JobWindows -PrintPlan, per-job Args/Env, GIT_DIR rejection.
    $installRoot = Join-Path $tmpRoot 'install'
    $stateDir = Join-Path $installRoot 'state'
    [void][IO.Directory]::CreateDirectory($stateDir)
    foreach ($file in Get-FleetUpdateFiles 3) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $installRoot $file) -Force
    }
    $pwshExe = (Get-Command pwsh.exe).Source
    $manifest = [ordered]@{
        DefaultMode = 'Jobs'
        PowerShell = $pwshExe
        Terminal = $stubExe
        Codex = $stubExe
        Claude = $stubExe
        Antigravity = $stubExe
        OpenCode = $stubExe
        Jobs = @(
            @{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0]; Args = @('agents', '--no-daemon'); Env = @{ CUSTOM_PUBLIC_VAR = 'val-200' } },
            @{ Id = 'job-2'; Client = 'Claude'; Directory = $workers[1] },
            @{ Id = 'job-3'; Client = 'Antigravity'; Directory = $workers[2] },
            @{ Id = 'job-4'; Client = 'OpenCode'; Directory = $workers[3] }
        )
    }
    [IO.File]::WriteAllText((Join-Path $installRoot 'manifest.json'), ($manifest | ConvertTo-Json -Depth 7))

    $planSingle = (& (Join-Path $installRoot 'Open-Fleet.ps1') -PrintPlan -InstallRoot $installRoot) | ConvertFrom-Json
    if ($planSingle.Layout -cne 'SingleWindow' -or $planSingle.Windows[0].Jobs.Count -ne 4) {
        throw 'Default PrintPlan did not produce 4-pane SingleWindow layout.'
    }
    if ((@($planSingle.Windows[0].Jobs[0].NativeArguments) -join ' ') -cne 'agents --no-daemon' -or
        $planSingle.Windows[0].Jobs[0].NativeEnv.CUSTOM_PUBLIC_VAR -cne 'val-200') {
        throw 'SingleWindow PrintPlan did not preserve per-job Args/Env.'
    }
    if ($planSingle.Windows[0].Jobs[0].NativeEnv.FLEET_CLIENT -cne 'Codex' -or
        $planSingle.Windows[0].Jobs[0].NativeEnv.FLEET_JOB_ID -cne 'job-1' -or
        [string]::IsNullOrWhiteSpace([string]$planSingle.Windows[0].Jobs[0].NativeEnv.FLEET_NOTIFY)) {
        throw 'SingleWindow PrintPlan did not add the Fleet notification environment.'
    }

    $manifestWin = [ordered]@{} + $manifest
    $manifestWin.JobsLayout = 'JobWindows'
    [IO.File]::WriteAllText((Join-Path $installRoot 'manifest.json'), ($manifestWin | ConvertTo-Json -Depth 7))
    $planWin = (& (Join-Path $installRoot 'Open-Fleet.ps1') -PrintPlan -InstallRoot $installRoot) | ConvertFrom-Json
    if ($planWin.Layout -cne 'JobWindows' -or $planWin.Windows.Count -ne 4) {
        throw 'JobWindows PrintPlan did not produce 4 separate windows.'
    }

    $badEnvManifest = [ordered]@{} + $manifest
    $badEnvManifest.Jobs = @(@{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0]; Env = @{ GIT_DIR = 'C:\bad' } })
    $rejected = $false
    try { [void](Get-FleetJobDefinitions $badEnvManifest) } catch { if ($_.Exception.Message -match 'Git source') { $rejected = $true } }
    if (-not $rejected) { throw 'Jobs Env failed to reject GIT_DIR override.' }
    foreach ($eqValue in @('', 'x')) {
        $badEnvManifest.Jobs = @(@{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0]; Env = @{ 'A=B' = $eqValue } })
        $rejected = $false
        try { [void](Get-FleetJobDefinitions $badEnvManifest) } catch { if ($_.Exception.Message -match "cannot contain '='") { $rejected = $true } }
        if (-not $rejected) { throw "Jobs Env failed to reject a key with '=' (value '$eqValue')." }
    }
    # The Unix launcher refuses an Env key that starts with '-' or ends with ';', because env and tmux read them. Nothing reads a
    # name that way on Windows, where SetEnvironmentVariable takes it as it is, so these keys stay valid here.
    foreach ($keptKey in @('-x', '-', 'K;', ';', 'A B')) {
        foreach ($keptValue in @('', 'v')) {
            $badEnvManifest.Jobs = @(@{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0]; Env = @{ $keptKey = $keptValue } })
            $keptJob = @(Get-FleetJobDefinitions $badEnvManifest)[0]
            if (@($keptJob.NativeEnv.Keys) -cnotcontains $keptKey -or $keptJob.NativeEnv[$keptKey] -cne $keptValue) { throw "Jobs Env did not keep the key '$keptKey' (value '$keptValue')." }
        }
    }
    # SetEnvironmentVariable cuts a name or a value at the first NUL, so the client would get another environment. A NUL in an
    # Args entry ends that argument. The Unix launcher refuses both with the same text.
    $nul = [string][char]0
    foreach ($nulCase in @(
        @{ Entry = @{ Env = @{ "K$nul" = 'v' } }; Message = 'The Jobs Env for job-1 cannot contain a NUL character in a key or value.' },
        @{ Entry = @{ Env = @{ K = "a${nul}b" } }; Message = 'The Jobs Env for job-1 cannot contain a NUL character in a key or value.' },
        @{ Entry = @{ Args = @('--a', "a${nul}b") }; Message = 'A Jobs Args entry for job-1 cannot contain a NUL character.' })) {
        $badEnvManifest.Jobs = @(@{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0] } + $nulCase.Entry)
        $nulMessage = ''
        try { [void](Get-FleetJobDefinitions $badEnvManifest) } catch { $nulMessage = $_.Exception.Message }
        if ($nulMessage -cne $nulCase.Message) { throw "A NUL in a job was not refused with '$($nulCase.Message)': '$nulMessage'" }
    }
    # A JobWindows job is otherwise valid here, so only the semicolon check can refuse it before launch.
    $semiDir = Join-Path $tmpRoot 'wt;semi'
    & git -C $gitRepo worktree add -q --detach $semiDir
    if ($LASTEXITCODE -ne 0) { throw "git worktree add failed for $semiDir" }
    $semiManifest = [ordered]@{} + $manifestWin
    $semiManifest.Jobs = @(@{ Id = 'job-semi'; Client = 'Codex'; Directory = $semiDir })
    $semiRejected = $false
    try { [void](Get-FleetJobDefinitions $semiManifest) } catch { if ($_.Exception.Message -match 'job-semi cannot contain a semicolon') { $semiRejected = $true } }
    if (-not $semiRejected) { throw 'JobWindows validation accepted a job directory with a semicolon.' }
    # The PowerShell path, the Open-Fleet path and the install root reach Windows Terminal in every pane command. The plan
    # refuses them, so that a launch writes no launch context or pending marker that Start-FleetTerminal then refuses.
    $paneOpenFleet = Join-Path $installRoot 'Open-Fleet.ps1'
    foreach ($paneCase in @(
        @{ Name = 'PowerShell path'; PowerShell = 'C:\Program Files\Power;Shell\pwsh.exe'; OpenFleet = $paneOpenFleet; Root = $installRoot },
        @{ Name = 'Open-Fleet path'; PowerShell = $pwshExe; OpenFleet = 'C:\Fleet;x\Open-Fleet.ps1'; Root = $installRoot },
        @{ Name = 'install root'; PowerShell = $pwshExe; OpenFleet = $paneOpenFleet; Root = 'C:\Fleet;x' },
        @{ Name = 'quoted PowerShell path'; PowerShell = 'C:\Power"Shell\pwsh.exe'; OpenFleet = $paneOpenFleet; Root = $installRoot })) {
        $paneManifest = [ordered]@{} + $manifestWin
        $paneManifest.PowerShell = $paneCase.PowerShell
        $paneMessage = ''
        try { [void](Get-FleetJobs $paneManifest $paneCase.Root $paneCase.OpenFleet) } catch { $paneMessage = $_.Exception.Message }
        if ($paneMessage -notmatch '^A Windows Terminal argument cannot contain a (semicolon|double quote)') { throw "The launch plan accepted a $($paneCase.Name) that Windows Terminal cannot take: '$paneMessage'" }
    }
    # The whole launch, in both layouts: the refusal comes before any launch context or pending marker is written.
    foreach ($paneLayout in @('JobWindows', 'SingleWindow')) {
        $paneRoot = Join-Path $tmpRoot "pane-refused-$paneLayout"
        $paneState = Join-Path $paneRoot 'state'
        [void][IO.Directory]::CreateDirectory($paneState)
        $paneManifest = [ordered]@{} + $manifestWin
        $paneManifest.JobsLayout = $paneLayout
        $paneManifest.PowerShell = 'C:\Program Files\Power;Shell\pwsh.exe'
        $paneMessage = ''
        try { [void](Invoke-FleetJobBatch $paneManifest '' $false $false $paneState (Get-FleetLaunchLockHash $paneRoot) $paneRoot) } catch { $paneMessage = $_.Exception.Message }
        $paneLeft = @(Get-ChildItem -LiteralPath $paneState -File -Force | ForEach-Object Name)
        if ($paneMessage -notmatch '^A Windows Terminal argument cannot contain a semicolon' -or $paneLeft.Count -ne 0) {
            throw "A $paneLayout launch with a PowerShell path that Windows Terminal cannot take was not refused before it wrote state: '$paneMessage'; left: $($paneLeft -join ', ')"
        }
    }
    Write-Output 'PASS: SingleWindow default, JobWindows PrintPlan, per-job Args/Env, GIT_* and semicolon directory rejection.'

    # 2. Open-Fleet pane execution with custom Args/Env and 1-arg array splat fallback.
    $nonce = [Guid]::NewGuid().ToString('n')
    $lockHash = Get-FleetLaunchLockHash $installRoot
    $contextPath = Join-Path $stateDir "launch-context-$nonce.json"
    $gitDir = Get-FleetFinalDirectoryPath ((& git -C $workers[0] rev-parse --absolute-git-dir).Trim())
    $head0 = (& git -C $workers[0] rev-parse HEAD).Trim()
    $ctx = [ordered]@{
        Nonce = $nonce; InstallationTag = $lockHash; Id = 'job-1'; Client = 'Codex'
        Directory = $workers[0]; GitDirectory = $gitDir; ObservedHead = $head0
        NativeExecutable = $stubExe; NativeArguments = @('agents', '--no-daemon')
        NativeEnv = @{
            CUSTOM_PUBLIC_VAR = 'val-200'; FLEET_CLIENT = 'Codex'; FLEET_JOB_ID = 'job-1'
            FLEET_NOTIFY = (Join-Path $installRoot 'notifications/FleetNotify.ps1')
        }
        WindowName = "AgentFleetJob-$lockHash-job-1-$nonce"
        Title = "Agent Fleet Job [job-1] | Codex | $lockHash/$nonce"
        TitleMode = 'Console'
    }
    [IO.File]::WriteAllText($contextPath, ($ctx | ConvertTo-Json -Depth 6))
    $env:FLEET_PUBLIC_RECEIPT = Join-Path $tmpRoot 'pane-receipt.txt'
    try {
        & $pwshExe -NoLogo -NoProfile -File (Join-Path $installRoot 'Open-Fleet.ps1') -Job job-1 -Pane Codex -Directory $workers[0] -LaunchContext $contextPath -InstallRoot $installRoot
        if ($LASTEXITCODE -ne 0) { throw 'Open-Fleet custom Args/Env execution failed.' }
        $lines = Get-Content -LiteralPath $env:FLEET_PUBLIC_RECEIPT
        if ($lines[0] -ne $workers[0] -or $lines[1] -cne 'agents|--no-daemon' -or $lines[2] -cne 'val-200') {
            throw "Unexpected pane receipt: $($lines -join ' / ')"
        }
        $run = Wait-TestStubRun $stubExe
        if ($run.FleetClient -cne 'Codex' -or $run.FleetJobId -cne 'job-1' -or
            $run.FleetNotify -cne (Join-Path $installRoot 'notifications/FleetNotify.ps1')) {
            throw "The pane did not receive the Fleet notification environment: $($run | ConvertTo-Json -Compress)"
        }
    } finally {
        Remove-Item Env:FLEET_PUBLIC_RECEIPT -ErrorAction SilentlyContinue
    }
    Write-Output 'PASS: Open-Fleet pane execution with custom Args/Env.'

    # D-1: a job Env value of "" removes the variable for the client on every PowerShell version, whatever the shell of the pane has
    # set (.NET 9 and later set it empty for '', and for the $null that removes the names that the pane added). After the client
    # exits, a variable that the pane shell had keeps its value and the added names are gone, not empty. Each variable is read as
    # one value: the process environment is never printed.
    $d1Ctx = [ordered]@{} + $ctx
    # Pass 21: STUB_ADDED holds one zero width space (U+200B). -ceq '' follows culture rules, which ignore it, so Open-Fleet.ps1
    # removed a value like that as if it were empty, where the Unix launcher sets it.
    $d1Zw = [string][char]0x200B
    $d1Ctx.NativeEnv = @{ STUB_KEEP = ''; STUB_NEW = ''; STUB_ADDED = $d1Zw }
    [IO.File]::WriteAllText($contextPath, ($d1Ctx | ConvertTo-Json -Depth 6))
    $d1After = Join-Path $tmpRoot 'pane-after.ps1'
    [IO.File]::WriteAllText($d1After, @'
param([string]$OpenFleet, [string]$Directory, [string]$Context, [string]$Root)
$null = & $OpenFleet -Job job-1 -Pane Codex -Directory $Directory -LaunchContext $Context -InstallRoot $Root
foreach ($name in 'STUB_KEEP', 'STUB_NEW', 'STUB_ADDED') {
    $value = [Environment]::GetEnvironmentVariable($name, 'Process')
    "$name=$(if ($null -eq $value) { 'unset' } elseif ($value -ceq '') { 'empty' } else { "set:$value" })"
}
'@)
    try {
        [Environment]::SetEnvironmentVariable('STUB_KEEP', 'from the shell', 'Process')
        [Environment]::SetEnvironmentVariable('STUB_NEW', [NullString]::Value, 'Process')
        [Environment]::SetEnvironmentVariable('STUB_ADDED', [NullString]::Value, 'Process')
        Clear-TestStubRun $stubExe
        $d1Lines = @(& $pwshExe -NoLogo -NoProfile -File $d1After -OpenFleet (Join-Path $installRoot 'Open-Fleet.ps1') -Directory $workers[0] -Context $contextPath -Root $installRoot)
        if ($LASTEXITCODE -ne 0) { throw 'D-1: the pane with an empty Env value failed.' }
        $d1Run = Wait-TestStubRun $stubExe
        if ($null -ne $d1Run.StubKeep -or $null -ne $d1Run.StubNew -or -not [string]::Equals([string]$d1Run.StubAdded, $d1Zw, [StringComparison]::Ordinal)) {
            throw "D-1: the client saw STUB_KEEP '$($d1Run.StubKeep)', STUB_NEW '$($d1Run.StubNew)' and STUB_ADDED of $([string]$d1Run.StubAdded.Length) characters, not unset, unset and one zero width space."
        }
        $d1Shell = (@($d1Lines | Where-Object { $_ -match '^STUB_' }) -join ' ')
        if ($d1Shell -cne 'STUB_KEEP=set:from the shell STUB_NEW=unset STUB_ADDED=unset') { throw "D-1: after the client exited the pane shell holds: $d1Shell" }
    } finally {
        foreach ($d1Name in @('STUB_KEEP', 'STUB_NEW', 'STUB_ADDED')) { [Environment]::SetEnvironmentVariable($d1Name, [NullString]::Value, 'Process') }
    }
    Write-Output "PASS: D-1 an empty job Env value removes the variable for the client, and the pane leaves its shell as it was (PowerShell $($PSVersionTable.PSVersion))."

    # P4-3: a job Env value and Args entry that look like a date pass the manifest checks as strings, so the pane reads them as
    # strings too. Only PowerShell 7.5 or later has ConvertFrom-Json -DateKind; before that the manifest check refuses them first.
    if (-not (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) {
        Write-Output 'SKIP: P4-3: this PowerShell has no ConvertFrom-Json -DateKind (7.5 or later), so a date-like Env value or Args entry is read as a date.'
    } else {
        $dateText = '2025-01-01T10:00:00'
        $dkManifest = [ordered]@{} + $manifest
        $dkManifest.Jobs = @(@{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0]; Args = @($dateText); Env = @{ RELEASE = $dateText } })
        $dkRead = ConvertFrom-FleetManifestJson ($dkManifest | ConvertTo-Json -Depth 7)
        $dkPlan = @(Get-FleetJobs $dkRead $installRoot (Join-Path $installRoot 'Open-Fleet.ps1'))[0]
        $dkContextPath = $dkPlan.ContextPath
        [IO.File]::WriteAllText($dkContextPath, ([ordered]@{
            Nonce = $dkPlan.Nonce; InstallationTag = $lockHash; Id = $dkPlan.Id; Client = $dkPlan.Client
            Directory = $dkPlan.Directory; GitDirectory = $dkPlan.GitDirectory; ObservedHead = $dkPlan.ObservedHead
            NativeExecutable = $dkPlan.NativeExecutable; NativeArguments = @($dkPlan.NativeArguments); NativeEnv = $dkPlan.NativeEnv
            WindowName = $dkPlan.WindowName; Title = $dkPlan.Title; TitleMode = 'Console'
        } | ConvertTo-Json -Depth 6))
        $dkContext = Read-FleetLaunchContext $dkContextPath $true $installRoot
        if ($dkContext.NativeEnv.RELEASE -isnot [string] -or $dkContext.NativeEnv.RELEASE -cne $dateText -or
            @($dkContext.NativeArguments).Count -ne 1 -or @($dkContext.NativeArguments)[0] -isnot [string] -or @($dkContext.NativeArguments)[0] -cne $dateText) {
            throw "P4-3: the launch context changed a date-like Env value or Args entry: $($dkContext | ConvertTo-Json -Compress -Depth 4)"
        }
        Clear-TestStubRun $stubExe
        & $pwshExe -NoLogo -NoProfile -File (Join-Path $installRoot 'Open-Fleet.ps1') -Job job-1 -Pane Codex -Directory $workers[0] -LaunchContext $dkContextPath -InstallRoot $installRoot
        if ($LASTEXITCODE -ne 0) { throw 'P4-3: the pane refused a date-like Env value or Args entry.' }
        $dkRun = Wait-TestStubRun $stubExe
        if (@($dkRun.Args).Count -ne 1 -or @($dkRun.Args)[0] -cne $dateText) { throw "P4-3: the client got '$(@($dkRun.Args) -join '|')', not the Args entry as written." }
        Write-Output 'PASS: P4-3 a date-like Env value and Args entry reach the pane as strings.'
    }

    # P5-5: a hand-written context whose Tab and NativeEnv are null. `Test-FleetProperty $context 'Tab' -and $null -ne $context.Tab`
    # passed -and as an argument, so a property that exists was read whatever its value, and null failed the type check.
    $p55Plan = @(Get-FleetJobs $manifest $installRoot (Join-Path $installRoot 'Open-Fleet.ps1'))[0]
    $p55Fields = [ordered]@{
        Nonce = $p55Plan.Nonce; InstallationTag = $lockHash; Id = $p55Plan.Id; Client = $p55Plan.Client
        Directory = $p55Plan.Directory; GitDirectory = $p55Plan.GitDirectory; ObservedHead = $p55Plan.ObservedHead
        NativeExecutable = $p55Plan.NativeExecutable; WindowName = $p55Plan.WindowName; Title = $p55Plan.Title; TitleMode = 'Console'
        Tab = $null; NativeArguments = @(); NativeEnv = $null
    }
    [IO.File]::WriteAllText($p55Plan.ContextPath, ($p55Fields | ConvertTo-Json -Depth 6))
    try { $p55Context = Read-FleetLaunchContext $p55Plan.ContextPath $true $installRoot }
    catch { throw "P5-5: a launch context with a null Tab and a null NativeEnv was refused: $($_.Exception.Message)" }
    if ($null -ne $p55Context.Tab -or $null -ne $p55Context.NativeEnv) { throw 'P5-5: the null Tab or NativeEnv of the launch context changed.' }
    # A value that is not null is still checked.
    # P7-1: a Tab that ends with a newline is refused too, because $ also matches before a final newline.
    foreach ($p55Bad in @(@{ Tab = 5 }, @{ NativeEnv = 'x' }, @{ Tab = "hub`n" })) {
        $p55Copy = [ordered]@{}
        foreach ($p55Key in $p55Fields.Keys) { $p55Copy[$p55Key] = $p55Fields[$p55Key] }
        foreach ($p55Key in $p55Bad.Keys) { $p55Copy[$p55Key] = $p55Bad[$p55Key] }
        [IO.File]::WriteAllText($p55Plan.ContextPath, ($p55Copy | ConvertTo-Json -Depth 6))
        $p55Refused = $false
        try { [void](Read-FleetLaunchContext $p55Plan.ContextPath $true $installRoot) } catch { $p55Refused = $_.Exception.Message -match 'Tab field is invalid|NativeEnv field is invalid' }
        if (-not $p55Refused) { throw "P5-5: a launch context with $($p55Bad.Keys -join '') set to a bad value was accepted." }
    }
    Write-Output 'PASS: P5-5 a launch context with a null Tab and a null NativeEnv is read.'

    # 3. Get-FleetLifecycleStatus with Git dirty state + Claude JSON stub, plus New-FleetWorktree / Dispatch / Queue.
    [IO.File]::WriteAllText((Join-Path $workers[0] 'dirty.txt'), 'x')
    $status = Get-FleetLifecycleStatus $installRoot $lockHash ''
    if ($status.SchemaVersion -ne 2 -or $status.Jobs[0].Git.State -cne 'observed' -or $status.Jobs[0].Git.DirtyCount -lt 1 -or
        $status.ProviderSessions.Claude.State -cne 'observed' -or $status.ProviderSessions.Claude.Sessions[0].id -cne 'bg-1') {
        throw 'Get-FleetLifecycleStatus did not capture Git dirty state and Claude sessions.'
    }

    # 3b. Status names a live client only while its recorded window is still observed.
    $driftRoot = Join-Path $tmpRoot 'install-drift'
    $driftState = Join-Path $driftRoot 'state'
    [void][IO.Directory]::CreateDirectory($driftState)
    foreach ($file in Get-FleetUpdateFiles 3) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $driftRoot $file) -Force
    }
    $driftManifest = [ordered]@{} + $manifest
    $driftManifest.Jobs = @(
        @{ Id = 'job-1'; Client = 'Claude'; Directory = $workers[0] },
        @{ Id = 'job-2'; Client = 'Codex'; Directory = $workers[1] }
    )
    [IO.File]::WriteAllText((Join-Path $driftRoot 'manifest.json'), ($driftManifest | ConvertTo-Json -Depth 7))
    $driftHash = Get-FleetLaunchLockHash $driftRoot
    $driftNonce = [Guid]::NewGuid().ToString('n')
    $driftContext = [ordered]@{} + $ctx
    $driftContext.InstallationTag = $driftHash
    $driftContext.Nonce = $driftNonce
    $driftContext.WindowName = "AgentFleetJob-$driftHash-job-1-$driftNonce"
    $driftContext.Title = "Agent Fleet Job [job-1] | Codex | $driftHash/$driftNonce"
    $driftContextPath = Join-Path $driftState "launch-context-$driftNonce.json"
    [IO.File]::WriteAllText($driftContextPath, ($driftContext | ConvertTo-Json -Depth 6))
    $driftInstance = [ordered]@{
        Id = 'job-1'; Client = 'Codex'; Directory = $workers[0]; GitDirectory = $gitDir; ObservedHead = $head0
        NativeExecutable = $stubExe; InstallationTag = $driftHash
        Property = (Get-FleetJobProperty $driftHash 'job-1')
        InstanceProperty = "AgentFleet.$driftHash.Instance.$driftNonce"
        WindowName = $driftContext.WindowName; Title = $driftContext.Title; TitleMode = 'Console'
        ContextPath = $driftContextPath
    }
    [IO.File]::WriteAllText((Get-FleetJobStatePath $driftState 'job-1' 'instance'), ($driftInstance | ConvertTo-Json))
    $driftOut = (& $pwshExe -NoLogo -NoProfile -File (Join-Path $driftRoot 'Fleet.ps1') -Status -InstallRoot $driftRoot 2>&1) | Out-String
    if ($LASTEXITCODE -ne 0 -or $driftOut -match '\(live:' -or $driftOut -match 'Configured and live clients differ') {
        throw "Status named a live client although the recorded window is absent: $driftOut"
    }
    $driftManifest.Jobs[0].Client = 'Codex'
    [IO.File]::WriteAllText((Join-Path $driftRoot 'manifest.json'), ($driftManifest | ConvertTo-Json -Depth 7))
    $sameOut = (& $pwshExe -NoLogo -NoProfile -File (Join-Path $driftRoot 'Fleet.ps1') -Status -InstallRoot $driftRoot 2>&1) | Out-String
    if ($LASTEXITCODE -ne 0 -or $sameOut -match '\(live:' -or $sameOut -match 'Configured and live clients differ') {
        throw "Status named a live client although the manifest matches: $sameOut"
    }

    $observedRow = [pscustomobject]@{
        Id = 'job-1'
        Configured = [pscustomobject]@{ Client = 'Claude'; Tab = 'fleet'; Directory = $workers[0] }
        Instance = [pscustomobject]@{ Client = 'Codex'; Window = [pscustomobject]@{ State = 'observed' } }
        Pending = $null
        Git = [pscustomobject]@{ State = 'observed'; Branch = 'main'; DirtyCount = 0; Ahead = 0; Behind = 0 }
    }
    $absentRow = [pscustomobject]@{
        Id = 'job-1'
        Configured = [pscustomobject]@{ Client = 'Claude'; Tab = 'fleet'; Directory = $workers[0] }
        Instance = [pscustomobject]@{ Client = 'Codex'; Window = [pscustomobject]@{ State = 'absent' } }
        Pending = $null
        Git = [pscustomobject]@{ State = 'observed'; Branch = 'main'; DirtyCount = 0; Ahead = 0; Behind = 0 }
    }
    if ((Get-FleetStatusClientLabel $observedRow) -cne 'Claude (live: Codex)') { throw 'The live client label is wrong.' }
    if ((Get-FleetStatusClientLabel $absentRow) -cne 'Claude') { throw 'A closed window was reported as live.' }
    if ((Get-FleetStatusDriftHint @($observedRow)) -notmatch 'job-1.*relaunch') { throw 'The drift hint is wrong.' }
    if ($null -ne (Get-FleetStatusDriftHint @($absentRow))) { throw 'A closed window produced a drift hint.' }
    $observedText = (Format-FleetStatusText ([pscustomobject]@{ Result = 'observed'; Jobs = @($observedRow); ProviderSessions = $null })) -join "`n"
    if ($observedText -notmatch 'job-1 \[Claude \(live: Codex\)\]' -or $observedText -notmatch 'Configured and live clients differ for job-1') {
        throw "The status text did not name the live client: $observedText"
    }
    $absentText = (Format-FleetStatusText ([pscustomobject]@{ Result = 'observed'; Jobs = @($absentRow); ProviderSessions = $null })) -join "`n"
    if ($absentText -match '\(live:' -or $absentText -match 'Configured and live clients differ') {
        throw "The status text named a live client for a closed window: $absentText"
    }
    $watchText = Format-FleetStatusWatchText ([pscustomobject]@{ Result = 'observed'; Jobs = @($observedRow); ProviderSessions = $null }) ''
    if ($watchText -notmatch 'Claude \(live: Codex\)' -or $watchText -notmatch 'Configured and live clients differ for job-1') {
        throw "The watch status did not name the live client: $watchText"
    }
    $watchAbsent = Format-FleetStatusWatchText ([pscustomobject]@{ Result = 'observed'; Jobs = @($absentRow); ProviderSessions = $null }) ''
    if ($watchAbsent -match '\(live:' -or $watchAbsent -match 'Configured and live clients differ') {
        throw "The watch status named a live client for a closed window: $watchAbsent"
    }
    Write-Output 'PASS: Status names a live client only while its window is observed.'

    $wt5 = Join-Path $tmpRoot 'wt-new-5'
    $wtUnlocked = Join-Path $tmpRoot 'wt-new-unlocked'
    $hooks = Join-Path $tmpRoot 'checkout-hooks'
    [void][IO.Directory]::CreateDirectory($hooks)
    $checkoutHook = @'
#!/bin/sh
if test -f "$(git rev-parse --git-path locked)"; then
    printf locked >lock-at-checkout
else
    printf unlocked >lock-at-checkout
fi
'@
    [IO.File]::WriteAllText((Join-Path $hooks 'post-checkout'), $checkoutHook.Replace("`r`n", "`n") + "`n")
    & git -C $gitRepo config core.hooksPath $hooks
    if ($LASTEXITCODE -ne 0) { throw 'Could not configure the fixture checkout hook.' }
    try {
        $wtRes = New-FleetWorktree -Repository $gitRepo -Path $wt5 -BaseRef HEAD -Branch 'feat/public-test' -Lock
        $unlockedRes = New-FleetWorktree -Repository $gitRepo -Path $wtUnlocked -BaseRef HEAD
    } finally {
        & git -C $gitRepo config --unset core.hooksPath
    }
    if ($wtRes.Result -cne 'created' -or -not $wtRes.Locked -or -not (Test-Path -LiteralPath $wt5)) {
        throw 'New-FleetWorktree failed.'
    }
    if ((Get-Content -LiteralPath (Join-Path $wt5 'lock-at-checkout') -Raw) -cne 'locked') {
        throw 'The new worktree was unlocked at checkout despite -Lock.'
    }
    if ($unlockedRes.Locked -or (Get-Content -LiteralPath (Join-Path $wtUnlocked 'lock-at-checkout') -Raw) -cne 'unlocked') {
        throw 'The new worktree was locked without -Lock.'
    }
    $cDisp = Invoke-FleetDispatch -Manifest $manifest -Client Claude -Directory $workers[1] -Prompt 'fix tests' -Model 'sonnet' -Name 's1' -InstallRoot $installRoot
    if ($cDisp.Result -cne 'dispatched' -or $cDisp.Output -notmatch '--bg --model sonnet --name s1 fix tests') {
        throw 'Invoke-FleetDispatch Claude failed.'
    }
    Clear-TestStubRun $stubExe
    $codexPrompt = 'audit the "login" flow in C:\src\ and report'
    $xDisp = Invoke-FleetDispatch -Manifest $manifest -Client Codex -Directory $workers[0] -Prompt $codexPrompt -Model 'gpt-5' -InstallRoot $installRoot
    $codexRun = Wait-TestStubRun $stubExe
    if ($xDisp.Result -cne 'dispatched' -or -not (Test-Path -LiteralPath $xDisp.LogPath)) {
        throw 'Invoke-FleetDispatch Codex failed.'
    }
    # The prompt goes to Codex on standard input, so it needs no quoting and cannot be read as an option or a subcommand.
    $expectedCodexArgs = @('exec', '-C', $workers[0], '--json', '-m', 'gpt-5', '-')
    if ((@($codexRun.Args) -join '|') -cne ($expectedCodexArgs -join '|') -or @($codexRun.Args).Count -ne $expectedCodexArgs.Count) {
        throw "Invoke-FleetDispatch Codex changed its arguments: $(@($codexRun.Args) -join '|')"
    }
    # The prompt file is the standard input of the stub, which holds it until the stub ends. Reading it too early failed once in CI
    # ("being used by another process"), so wait for the stub to end, and then open the file with sharing anyway.
    Wait-TestProcessEnd $xDisp.Pid
    if ((Read-TestSharedText "$($xDisp.LogPath).prompt.txt") -cne $codexPrompt) { throw 'Invoke-FleetDispatch Codex did not pass the prompt unchanged.' }

    # Dispatch and Queue start only a program file: cmd.exe would parse a prompt again for a .cmd shim.
    $shim = Join-Path $tmpRoot 'codex.cmd'
    [IO.File]::WriteAllText($shim, '@echo off')
    $shimManifest = [ordered]@{} + $manifest
    $shimManifest.Codex = $shim
    $shimManifest.Claude = $shim
    foreach ($attempt in @(
        { Invoke-FleetDispatch -Manifest $shimManifest -Client Codex -Directory $workers[0] -Prompt 'x & whoami' -InstallRoot $installRoot },
        { Invoke-FleetDispatch -Manifest $shimManifest -Client Claude -Directory $workers[1] -Prompt 'x & whoami' -InstallRoot $installRoot },
        { Invoke-FleetQueue -Manifest $shimManifest -Thread 't-1' -Message 'x & whoami' })) {
        $refusedShim = $false
        try { [void](& $attempt) } catch { if ($_.Exception.Message -match 'program file') { $refusedShim = $true } }
        if (-not $refusedShim) { throw 'Dispatch or Queue started a .cmd shim.' }
    }
    $refusedDash = $false
    try { [void](Invoke-FleetDispatch -Manifest $manifest -Client Claude -Directory $workers[1] -Prompt '--fix tests' -InstallRoot $installRoot) } catch { if ($_.Exception.Message -match 'cannot start with -') { $refusedDash = $true } }
    if (-not $refusedDash) { throw 'A Claude dispatch prompt that starts with - was passed on as an option.' }

    # Fleet.ps1 exits 0 on success, so a caller does not read the exit code of an earlier native command.
    & cmd.exe /c exit 7
    $null = & (Join-Path $installRoot 'Fleet.ps1') -InstallRoot $installRoot -Queue -Thread 't-1' -Message 'continue'
    if ($LASTEXITCODE -ne 0) { throw "Fleet.ps1 left the exit code $LASTEXITCODE of an earlier command after a successful -Queue." }
    $qRes = Invoke-FleetQueue -Manifest $manifest -Thread 't-1' -Message 'continue' -Resume
    if ($qRes.Result -cne 'queued' -or $qRes.Output -notmatch 'queue --thread t-1 --message continue --resume') {
        throw 'Invoke-FleetQueue failed.'
    }
    Write-Output 'PASS: Lifecycle status Git+Claude, New-FleetWorktree, Dispatch, and Queue.'

    # 4. Install-AgentFleet.ps1 (-Init, zero-arg reinstall, -DisableAutoUpdate, -ImportManifest, -ForceTakeover).
    $fakeProfile = Join-Path $tmpRoot 'userprofile'
    $fakeLocal = Join-Path $tmpRoot 'localappdata'
    $fakeDesktop = Join-Path $tmpRoot 'desktop'
    $fakeStartup = Join-Path $tmpRoot 'startup'
    foreach ($d in @($fakeProfile, $fakeLocal, $fakeDesktop, $fakeStartup)) { [void][IO.Directory]::CreateDirectory($d) }
    $installer = Join-Path $repoRoot 'Install-AgentFleet.ps1'

    $oldProfile = $env:USERPROFILE; $oldLocal = $env:LOCALAPPDATA; $oldPath = $env:PATH
    try {
        $env:USERPROFILE = $fakeProfile
        $env:LOCALAPPDATA = $fakeLocal
        $binTools = Join-Path $tmpRoot 'cli-tools'
        [void][IO.Directory]::CreateDirectory($binTools)
        foreach ($exeName in @('codex.exe', 'claude.exe', 'agy.exe', 'opencode.exe', 'wt.exe', 'ollama.exe')) {
            Copy-Item -LiteralPath $stubExe -Destination (Join-Path $binTools $exeName) -Force
        }
        $env:PATH = "$binTools;$oldPath"

        # Seed unrelated command + shortcut to verify refusal without -ForceTakeover, then success with -ForceTakeover.
        $cmdDir = Join-Path $fakeProfile '.local/bin'
        [void][IO.Directory]::CreateDirectory($cmdDir)
        [IO.File]::WriteAllText((Join-Path $cmdDir 'agent-fleet.cmd'), "@echo off`r`necho old`r`n")
        $threwTakeover = $false
        try {
            $null = & $installer -Init -WorktreeDirectories @($workers[0], $workers[1]) -DesktopDirectory $fakeDesktop -StartupDirectory $fakeStartup 2>&1
            if ($LASTEXITCODE -ne 0) { $threwTakeover = $true }
        } catch { $threwTakeover = $true }
        if (-not $threwTakeover) { throw 'Installer replaced unrelated command without -ForceTakeover.' }

        $initOut = & $installer -Init -WorktreeDirectories @($workers[0], $workers[1]) -DesktopDirectory $fakeDesktop -StartupDirectory $fakeStartup -DisableAutoUpdate -ForceTakeover
        if ($LASTEXITCODE -ne 0) { throw "Install -Init -ForceTakeover failed: $initOut" }
        $receiptFile = Join-Path $fakeLocal 'AgentFleet/installation.json'
        $initManifestFile = Join-Path $fakeLocal 'AgentFleet/manifest.json'
        # A33: -Init records the ollama.exe that it found.
        $initOllama = (Get-Content -LiteralPath $initManifestFile -Raw | ConvertFrom-Json).Ollama
        if ($initOllama -cne (Join-Path $binTools 'ollama.exe')) { throw "A33: -Init did not record the detected ollama.exe: '$initOllama'" }
        $rec = Get-Content -LiteralPath $receiptFile -Raw | ConvertFrom-Json
        $releaseVersion = (Get-Content -LiteralPath (Join-Path $repoRoot 'release.json') -Raw | ConvertFrom-Json).Version
        if ($rec.ReleaseVersion -cne $releaseVersion -or $rec.UpdateProtocol -ne 3 -or $rec.AutoUpdateEnabled -ne $false) {
            throw "Install -Init receipt unexpected: $($rec | ConvertTo-Json)"
        }
        if (-not (Test-Path -LiteralPath (Join-Path $fakeLocal 'AgentFleet/notifications/FleetNotify.ps1') -PathType Leaf)) {
            throw 'The installer did not publish the notification files.'
        }

        $reOut = & $installer -DesktopDirectory $fakeDesktop -StartupDirectory $fakeStartup
        if ($LASTEXITCODE -ne 0) { throw "Zero-arg reinstall failed: $reOut" }

        $recKeep = Get-Content -LiteralPath $receiptFile -Raw | ConvertFrom-Json
        $recKeep | Add-Member -NotePropertyName PreviousRuntime -NotePropertyValue ([pscustomobject]@{
            UpdateProtocol = 3; RuntimeDirectory = 'versions/2.1.0-00000000000000000000000000000000'
            ReleaseVersion = '2.1.0'; SourceCommit = ''
        }) -Force
        [IO.File]::WriteAllText($receiptFile, ($recKeep | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        $reOutKeep = & $installer -DesktopDirectory $fakeDesktop -StartupDirectory $fakeStartup
        if ($LASTEXITCODE -ne 0) { throw "Reinstall with PreviousRuntime failed: $reOutKeep" }
        $recKeepAfter = Get-Content -LiteralPath $receiptFile -Raw | ConvertFrom-Json
        if (-not $recKeepAfter.PSObject.Properties.Match('PreviousRuntime').Count -or $recKeepAfter.PreviousRuntime.ReleaseVersion -cne '2.1.0') {
            throw 'Reinstall dropped PreviousRuntime.'
        }

        $hasDateKind = (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')
        $legacyManifest = Join-Path $tmpRoot 'legacy-manifest.json'
        # A29: an OllamaEnv value that looks like a date stays the exact string through the import (PowerShell 7.5 or later).
        # Before that the import refuses such a value, so there the manifest holds a plain string and only the date check is skipped.
        $legacyContent = [ordered]@{} + $manifest
        $legacyContent.OllamaEnv = @{ OLLAMA_KEEP_ALIVE = $(if ($hasDateKind) { '2025-01-01T10:00:00' } else { 'plain' }) }
        [IO.File]::WriteAllText($legacyManifest, ($legacyContent | ConvertTo-Json -Depth 7))
        $impOut = & $installer -ImportManifest $legacyManifest -DesktopDirectory $fakeDesktop -StartupDirectory $fakeStartup
        if ($LASTEXITCODE -ne 0) { throw "Install -ImportManifest failed: $impOut" }
        if (-not $hasDateKind) {
            Write-Output 'SKIP: A29 import: this PowerShell has no ConvertFrom-Json -DateKind (7.5 or later), so a date-like OllamaEnv value is read as a date.'
        } elseif ((ConvertFrom-FleetManifestJson (Get-Content -LiteralPath $initManifestFile -Raw)).OllamaEnv.OLLAMA_KEEP_ALIVE -cne '2025-01-01T10:00:00') {
            throw 'A29: the import changed an OllamaEnv value that looks like a date.'
        }

        # Profile manifest install leaves root manifest untouched.
        $profInit = & $installer -Profile 'work' -Init -WorktreeDirectories @($workers[2]) -DesktopDirectory $fakeDesktop -StartupDirectory $fakeStartup
        if ($LASTEXITCODE -ne 0) { throw "Profile install failed: $profInit" }
        $profManifest = Join-Path $fakeLocal 'AgentFleet/profiles/work/manifest.json'
        if (-not (Test-Path -LiteralPath $profManifest -PathType Leaf)) { throw 'Profile manifest was not written.' }
        $rootJobs = (Get-Content -LiteralPath $initManifestFile -Raw | ConvertFrom-Json).Jobs.Count
        if ($rootJobs -ne 4) { throw 'Profile install clobbered root manifest.' }

        $notifyConfig = Join-Path $tmpRoot 'notify-home'
        [void][IO.Directory]::CreateDirectory($notifyConfig)
        $notifyStatus = & $pwshExe -NoLogo -NoProfile -File (Join-Path $fakeLocal 'AgentFleet/Start-Fleet.ps1') -StatusNotifications -ConfigRoot $notifyConfig -IgnoreEnvironment 2>&1
        if ($LASTEXITCODE -ne 0 -or (($notifyStatus | Out-String) -notmatch 'Notifications: installed=')) {
            throw "Start-Fleet -StatusNotifications failed: $notifyStatus"
        }
        $seedClaude = Join-Path $tmpRoot 'seed-claude'
        $seedCodex = Join-Path $tmpRoot 'seed-codex'
        $seedXdg = Join-Path $tmpRoot 'seed-xdg'
        [void][IO.Directory]::CreateDirectory($seedClaude)
        [void][IO.Directory]::CreateDirectory($seedCodex)
        [void][IO.Directory]::CreateDirectory((Join-Path $seedXdg 'opencode'))
        '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"FleetNotify.ps1"}]}]}}' | Set-Content -LiteralPath (Join-Path $seedClaude 'settings.json') -NoNewline
        '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"FleetNotify.ps1"}]}]}}' | Set-Content -LiteralPath (Join-Path $seedCodex 'hooks.json') -NoNewline
        '{"attention":{"sounds":{"done":"C:\\Windows\\Media\\Windows Notify System Generic.wav"}}}' | Set-Content -LiteralPath (Join-Path $seedXdg 'opencode\cli.json') -NoNewline
        $oldEnvClaude = $env:CLAUDE_CONFIG_DIR
        $oldEnvCodex = $env:CODEX_HOME
        $oldEnvXdg = $env:XDG_CONFIG_HOME
        try {
            $env:CLAUDE_CONFIG_DIR = $seedClaude
            $env:CODEX_HOME = $seedCodex
            $env:XDG_CONFIG_HOME = $seedXdg
            $isolatedStatus = (& $pwshExe -NoLogo -NoProfile -File (Join-Path $fakeLocal 'AgentFleet/Start-Fleet.ps1') -StatusNotifications -ConfigRoot $notifyConfig -IgnoreEnvironment 2>&1) | Out-String
            if ($isolatedStatus -notmatch 'Claude hooks: False' -or $isolatedStatus -notmatch 'Codex hooks: False' -or $isolatedStatus -notmatch 'OpenCode hooks: False') {
                throw '-IgnoreEnvironment read a real client config.'
            }
        } finally {
            $env:CLAUDE_CONFIG_DIR = $oldEnvClaude
            $env:CODEX_HOME = $oldEnvCodex
            $env:XDG_CONFIG_HOME = $oldEnvXdg
        }

        # P11-1: the command file that the installer wrote starts a new pwsh, so a -NonInteractive of the calling shell is not on the
        # command line that Fleet reads. The way for a script is to redirect the input of the command. The redirection only proves
        # itself when the plain call is not redirected already, and when CI is not set: both make a session non-interactive too, as
        # they do in a CI run and in an agent's shell. So CI is cleared, and a copy of the command file that points at a probe script
        # first reads the input of a plain call. If that is redirected or not a user's session, the forms are skipped. Otherwise each
        # form must read as redirected, and one -Select run shows end to end that no dialog opens.
        $shimPath = Join-Path $cmdDir 'agent-fleet.cmd'
        $shimLine = ([IO.File]::ReadAllText($shimPath) -split '\r?\n')[1]
        $shimWritten = '"' + (Get-Content -LiteralPath $initManifestFile -Raw | ConvertFrom-Json).PowerShell + '" -NoLogo -NoProfile -File "%LOCALAPPDATA%\AgentFleet\Start-Fleet.ps1" %*'
        if ($shimLine -cne $shimWritten) { throw "P11-1: the installed command file is not the one that this test documents: $shimLine" }
        $inputProbe = Join-Path $tmpRoot 'input-probe.ps1'
        [IO.File]::WriteAllText($inputProbe, 'Write-Output "IR=$([Console]::IsInputRedirected) UI=$([Environment]::UserInteractive)"')
        $inputProbeCmd = Join-Path $tmpRoot 'input-probe.cmd'
        [IO.File]::WriteAllText($inputProbeCmd, ([IO.File]::ReadAllText($shimPath).Replace('%LOCALAPPDATA%\AgentFleet\Start-Fleet.ps1', $inputProbe)))
        $shimOldCi = $env:CI
        try {
            $env:CI = ''
            $shimPlain = (& $pwshExe -NoLogo -NoProfile -NonInteractive -Command "& '$inputProbeCmd'" 2>&1 | Out-String).Trim()
            if ($shimPlain -cne 'IR=False UI=True') {
                Write-Output "SKIP: P11-1 redirected-input forms: a plain call of the installed command reads '$shimPlain' in this session (expected 'IR=False UI=True'), so the redirection forms are not tested here."
            } else {
                foreach ($shimForm in @('$null | & ''{0}''{1}', '[string]::Empty | & ''{0}''{1}', 'cmd /c "`"{0}`"{1} < NUL"')) {
                    $shimRead = (& $pwshExe -NoLogo -NoProfile -NonInteractive -Command ($shimForm -f $inputProbeCmd, '') 2>&1 | Out-String).Trim()
                    if ($shimRead -cne 'IR=True UI=True') { throw "P11-1: the installed command with redirected input ($shimForm) did not read as redirected: '$shimRead'" }
                }
                $shimText = (& $pwshExe -NoLogo -NoProfile -NonInteractive -Command (('$null | & ''{0}'' -Select' -f $shimPath) + '; exit $LASTEXITCODE') 2>&1 | Out-String)
                if ($LASTEXITCODE -ne 2 -or -not $shimText.Contains('-Select needs an interactive desktop session.')) {
                    throw "P11-1: the installed command with redirected input did not find the session non-interactive: exit $LASTEXITCODE, $shimText"
                }
            }
        } finally {
            [Environment]::SetEnvironmentVariable('CI', $(if ($null -eq $shimOldCi) { [NullString]::Value } else { $shimOldCi }), 'Process')
        }
        # The limit: the inner shell never carries the -NonInteractive of the caller, so the command line alone does not say so.
        $shimProbe = Join-Path $tmpRoot 'shim-probe.ps1'
        [IO.File]::WriteAllText($shimProbe, ". '$(Join-Path $runtimeRoot 'FleetJobs.ps1')'`r`n" + 'Write-Output "NI=$(Test-FleetNonInteractiveArguments @([Environment]::GetCommandLineArgs() | Select-Object -Skip 1))"')
        $shimProbeCmd = Join-Path $tmpRoot 'shim-probe.cmd'
        [IO.File]::WriteAllText($shimProbeCmd, ([IO.File]::ReadAllText($shimPath).Replace('%LOCALAPPDATA%\AgentFleet\Start-Fleet.ps1', $shimProbe)))
        $shimLimit = (& $pwshExe -NoLogo -NoProfile -NonInteractive -Command "& '$shimProbeCmd'" 2>&1 | Out-String).Trim()
        if ($shimLimit -cne 'NI=False') { throw "P11-1: through the command file the shell read as '$shimLimit', not NI=False, so the documented limit is out of date." }
    } finally {
        $env:USERPROFILE = $oldProfile; $env:LOCALAPPDATA = $oldLocal; $env:PATH = $oldPath
    }
    Write-Output 'PASS: Install-AgentFleet -Init, -ForceTakeover, -ImportManifest, zero-arg reinstall, and -Profile.'

    # 5. Protocol 3 public HTTPS Invoke-FleetUpdate + -Rollback using mocked Invoke-FleetPublicGitHubApi.
    $updRoot = Join-Path $tmpRoot 'upd-install'
    [void][IO.Directory]::CreateDirectory($updRoot)
    [IO.File]::WriteAllText((Join-Path $updRoot 'manifest.json'), (@{ UpdateRepo = 'fergeley/agent-fleet' } | ConvertTo-Json))
    $pkg1 = Join-Path $tmpRoot 'pkg-210'
    $pkg2 = Join-Path $tmpRoot 'pkg-220'
    foreach ($dir in @($pkg1, $pkg2)) {
        [void][IO.Directory]::CreateDirectory($dir)
        foreach ($file in Get-FleetUpdateFiles 3) {
            Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $dir $file) -Force
        }
    }
    $h1 = [ordered]@{}; foreach ($f in Get-FleetUpdateFiles 3) { $h1[$f] = Get-FleetReleaseHash (Join-Path $pkg1 $f) }
    Write-FleetUpdateJson (Join-Path $pkg1 'release.json') @{ Protocol = 3; Version = '2.1.0'; Files = $h1 }
    $h2 = [ordered]@{}; foreach ($f in Get-FleetUpdateFiles 3) { $h2[$f] = Get-FleetReleaseHash (Join-Path $pkg2 $f) }
    Write-FleetUpdateJson (Join-Path $pkg2 'release.json') @{ Protocol = 3; Version = '2.2.0'; Files = $h2 }

    $ptr210 = Publish-FleetGeneration $updRoot $pkg1 (Read-FleetRelease (Join-Path $pkg1 'release.json'))
    Write-FleetUpdateJson (Join-Path $updRoot 'installation.json') @{
        InstallRoot = $updRoot; UpdateProtocol = 3; ReleaseVersion = '2.1.0'
        RuntimeDirectory = $ptr210; SourceCommit = ''; AutoUpdateEnabled = $true; InstalledAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    $script:mockCalls = 0
    $script:fakeSha = 'c' * 40
    function Invoke-FleetPublicGitHubApi([string]$Endpoint, [string]$Accept, [Diagnostics.Stopwatch]$Clock) {
        $script:mockCalls++
        if ($Endpoint -eq 'repos/fergeley/agent-fleet/commits/main') { return (@{ sha = $script:fakeSha } | ConvertTo-Json) }
        if ($Endpoint -like 'repos/fergeley/agent-fleet/contents/release.json?*') { return Get-Content -LiteralPath (Join-Path $pkg2 'release.json') -Raw }
        $name = [IO.Path]::GetFileName(($Endpoint -split '\?')[0])
        return Get-Content -LiteralPath (Join-Path $pkg2 $name) -Raw
    }
    $updRes = Invoke-FleetUpdate $updRoot -Force
    $expectedUpdateCalls = 2 + @(Get-FleetUpdateFiles 3).Count
    if ($updRes.Result -cne 'updated' -or $script:mockCalls -ne $expectedUpdateCalls) {
        throw "Public HTTPS update failed (mockCalls=$($script:mockCalls), expected=$expectedUpdateCalls): $($updRes | ConvertTo-Json)"
    }
    foreach ($notifyFile in @('FleetNotify.ps1', 'FleetNotifyInstall.ps1', 'FleetNotifyAntigravity.ps1', 'notifications.json')) {
        if (-not (Test-Path -LiteralPath (Join-Path $updRoot "notifications/$notifyFile") -PathType Leaf)) {
            throw "The updater did not publish $notifyFile."
        }
    }
    foreach ($f in @('Start-Fleet.ps1', 'FleetUpdate.ps1')) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $f) -Destination (Join-Path $updRoot $f) -Force
    }
    $rbOut = & $pwshExe -NoLogo -NoProfile -File (Join-Path $updRoot 'Start-Fleet.ps1') -Rollback 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Rollback failed: $rbOut" }
    $rbRec = Get-Content -LiteralPath (Join-Path $updRoot 'installation.json') -Raw | ConvertFrom-Json
    if ($rbRec.ReleaseVersion -cne '2.1.0') { throw 'Rollback did not restore 2.1.0.' }
    Write-Output 'PASS: Public HTTPS Protocol 3 update and -Rollback.'

    # 5a. A retained Protocol 2 runtime still resolves for rollback.
    $pkgOld = Join-Path $tmpRoot 'pkg-211'
    [void][IO.Directory]::CreateDirectory($pkgOld)
    foreach ($file in Get-FleetUpdateFiles 2) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $pkgOld $file) -Force
    }
    $hOld = [ordered]@{}; foreach ($f in Get-FleetUpdateFiles 2) { $hOld[$f] = Get-FleetReleaseHash (Join-Path $pkgOld $f) }
    Write-FleetUpdateJson (Join-Path $pkgOld 'release.json') @{ Protocol = 2; Version = '2.1.1'; Files = $hOld }
    $ptrOld = Publish-FleetGeneration $updRoot $pkgOld (Read-FleetRelease (Join-Path $pkgOld 'release.json'))
    $oldReceipt = [pscustomobject]@{ UpdateProtocol = 2; RuntimeDirectory = $ptrOld; ReleaseVersion = '2.1.1' }
    $resolvedOld = Resolve-FleetRuntime $updRoot $oldReceipt
    if (-not (Test-Path -LiteralPath (Join-Path $resolvedOld 'Fleet.ps1') -PathType Leaf)) {
        throw 'A Protocol 2 runtime did not resolve for rollback.'
    }
    Write-Output 'PASS: A retained Protocol 2 runtime resolves for rollback.'

    $updReceiptPath = Join-Path $updRoot 'installation.json'
    $updReceipt = Get-Content -LiteralPath $updReceiptPath -Raw | ConvertFrom-Json
    $updReceipt.UpdateProtocol = 2
    $updReceipt.ReleaseVersion = '2.1.1'
    $updReceipt.RuntimeDirectory = $ptrOld
    [IO.File]::WriteAllText($updReceiptPath, ($updReceipt | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    $refused = & $pwshExe -NoLogo -NoProfile -File (Join-Path $updRoot 'Start-Fleet.ps1') -StatusNotifications 2>&1
    if ($LASTEXITCODE -eq 0 -or (($refused | Out-String) -notmatch 'Notification commands need the current runtime')) {
        throw "A Protocol 2 notification command was not refused: $refused"
    }
    Write-Output 'PASS: A Protocol 2 runtime refuses notification commands with a clear message.'

    # 5b. A partial launch (Fleet.ps1 exits 1) still runs the daily update check, then returns the launch code.
    $partRoot = Join-Path $tmpRoot 'partial-install'
    $partPkg = Join-Path $tmpRoot 'pkg-partial'
    [void][IO.Directory]::CreateDirectory($partRoot)
    [void][IO.Directory]::CreateDirectory($partPkg)
    # An invalid UpdateRepo stops the check before any network call, after it records its attempt in status.json.
    [IO.File]::WriteAllText((Join-Path $partRoot 'manifest.json'), (@{ UpdateRepo = 'not a repository' } | ConvertTo-Json))
    foreach ($file in Get-FleetUpdateFiles 3) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $partPkg $file) -Force
    }
    [IO.File]::WriteAllText((Join-Path $partPkg 'Fleet.ps1'), "exit 1`n")
    $hPart = [ordered]@{}; foreach ($f in Get-FleetUpdateFiles 3) { $hPart[$f] = Get-FleetReleaseHash (Join-Path $partPkg $f) }
    Write-FleetUpdateJson (Join-Path $partPkg 'release.json') @{ Protocol = 3; Version = '2.1.0'; Files = $hPart }
    $ptrPart = Publish-FleetGeneration $partRoot $partPkg (Read-FleetRelease (Join-Path $partPkg 'release.json'))
    Write-FleetUpdateJson (Join-Path $partRoot 'installation.json') @{
        InstallRoot = $partRoot; UpdateProtocol = 3; ReleaseVersion = '2.1.0'
        RuntimeDirectory = $ptrPart; SourceCommit = ''; AutoUpdateEnabled = $true; InstalledAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    foreach ($f in @('Start-Fleet.ps1', 'FleetUpdate.ps1')) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $f) -Destination (Join-Path $partRoot $f) -Force
    }
    $partOut = & $pwshExe -NoLogo -NoProfile -File (Join-Path $partRoot 'Start-Fleet.ps1') -Quiet 2>&1
    if ($LASTEXITCODE -ne 1) { throw "A partial launch returned $LASTEXITCODE instead of 1: $partOut" }
    $partStatusPath = Join-Path $partRoot 'status.json'
    if (-not (Test-Path -LiteralPath $partStatusPath)) { throw 'A partial launch skipped the daily update check.' }
    $partStatus = Get-Content -LiteralPath $partStatusPath -Raw | ConvertFrom-Json
    if ($partStatus.Message -cne 'The UpdateRepo manifest field is invalid.') { throw "The update check did not run as set up: $($partStatus | ConvertTo-Json)" }
    Write-Output 'PASS: A partial launch still runs the daily update check.'

    # 5b2. A launch that stops with an error runs the daily update check too, then reports its error. Without -Quiet, so that
    # no popup opens. The stub has no -SelectLaunch, so no launch selector opens either.
    $throwRoot = Join-Path $tmpRoot 'throw-install'
    $throwPkg = Join-Path $tmpRoot 'pkg-throw'
    [void][IO.Directory]::CreateDirectory($throwRoot)
    [void][IO.Directory]::CreateDirectory($throwPkg)
    [IO.File]::WriteAllText((Join-Path $throwRoot 'manifest.json'), (@{ UpdateRepo = 'not a repository' } | ConvertTo-Json))
    foreach ($file in Get-FleetUpdateFiles 3) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $throwPkg $file) -Force
    }
    [IO.File]::WriteAllText((Join-Path $throwPkg 'Fleet.ps1'), "throw 'The test launch failed.'`n")
    $hThrow = [ordered]@{}; foreach ($f in Get-FleetUpdateFiles 3) { $hThrow[$f] = Get-FleetReleaseHash (Join-Path $throwPkg $f) }
    Write-FleetUpdateJson (Join-Path $throwPkg 'release.json') @{ Protocol = 3; Version = '2.1.0'; Files = $hThrow }
    $ptrThrow = Publish-FleetGeneration $throwRoot $throwPkg (Read-FleetRelease (Join-Path $throwPkg 'release.json'))
    Write-FleetUpdateJson (Join-Path $throwRoot 'installation.json') @{
        InstallRoot = $throwRoot; UpdateProtocol = 3; ReleaseVersion = '2.1.0'
        RuntimeDirectory = $ptrThrow; SourceCommit = ''; AutoUpdateEnabled = $true; InstalledAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    foreach ($f in @('Start-Fleet.ps1', 'FleetUpdate.ps1')) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $f) -Destination (Join-Path $throwRoot $f) -Force
    }
    $throwOut = ($null | & $pwshExe -NoLogo -NoProfile -File (Join-Path $throwRoot 'Start-Fleet.ps1') 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0 -or -not $throwOut.Contains('The test launch failed.')) { throw "A launch that stopped with an error did not report it: exit $LASTEXITCODE, $throwOut" }
    $throwStatusPath = Join-Path $throwRoot 'status.json'
    if (-not (Test-Path -LiteralPath $throwStatusPath)) { throw 'A launch that stopped with an error skipped the daily update check.' }
    $throwStatus = Get-Content -LiteralPath $throwStatusPath -Raw | ConvertFrom-Json
    if ($throwStatus.Message -cne 'The UpdateRepo manifest field is invalid.') { throw "The update check did not run as set up: $($throwStatus | ConvertTo-Json)" }
    if (-not $throwOut.Contains('The UpdateRepo manifest field is invalid.')) { throw "A launch that is not quiet did not warn about the failed update check: $throwOut" }
    Write-Output 'PASS: A launch that stops with an error still runs the daily update check, then reports its error.'

    # 5b3. An update waits for a pending launch of the installation and of every profile. A deferred check is due again
    # after an hour, not a day. Each install starts at 2.1.0, and the mocked API of section 5 offers 2.2.0.
    function New-TestUpdateInstall([string]$Name) {
        $root = Join-Path $tmpRoot $Name
        [void][IO.Directory]::CreateDirectory($root)
        [IO.File]::WriteAllText((Join-Path $root 'manifest.json'), (@{ UpdateRepo = 'fergeley/agent-fleet' } | ConvertTo-Json))
        $pointer = Publish-FleetGeneration $root $pkg1 (Read-FleetRelease (Join-Path $pkg1 'release.json'))
        Write-FleetUpdateJson (Join-Path $root 'installation.json') @{
            InstallRoot = $root; UpdateProtocol = 3; ReleaseVersion = '2.1.0'
            RuntimeDirectory = $pointer; SourceCommit = ''; AutoUpdateEnabled = $true; InstalledAtUtc = [DateTime]::UtcNow.ToString('o')
        }
        $root
    }
    $profileRoot = New-TestUpdateInstall 'defer-profile-install'
    $profileState = Join-Path $profileRoot 'profiles\work\state'
    [void][IO.Directory]::CreateDirectory($profileState)
    [IO.File]::WriteAllText((Join-Path $profileState 'job-job-1.pending.json'), (@{ Id = 'job-1' } | ConvertTo-Json))
    # Without its manifest, -ResetPending -Profile work cannot run, so the message names the file instead.
    $profileUpdate = Invoke-FleetUpdate $profileRoot -Force
    if ($profileUpdate.Result -cne 'deferred') { throw "A pending launch of a profile did not hold back the update: $($profileUpdate | ConvertTo-Json -Compress)" }
    if (-not $profileUpdate.Message.Contains("delete `"$(Join-Path $profileState 'job-job-1.pending.json')`".") -or $profileUpdate.Message.Contains('-ResetPending')) { throw "The deferred update of a profile without a manifest does not name the file: $($profileUpdate.Message)" }
    [IO.File]::WriteAllText((Join-Path $profileRoot 'profiles\work\manifest.json'), '{}')
    $profileUpdate = Invoke-FleetUpdate $profileRoot -Force
    if ($profileUpdate.Result -cne 'deferred' -or -not $profileUpdate.Message.Contains('agent-fleet -Job job-1 -ResetPending -Profile work, or if that refuses for a reason other than an open window, delete "')) {
        throw "The deferred update does not name the command that clears it: $($profileUpdate.Message)"
    }
    # A deferred check is due again after an hour, not a day: the daily check just after it waits, and one an hour later
    # runs again. A check that is not deferred keeps the day.
    $profileStatusPath = Join-Path $profileRoot 'status.json'
    $profileStatus = Get-Content -LiteralPath $profileStatusPath -Raw | ConvertFrom-Json
    if ($profileStatus.Result -cne 'deferred' -or $null -eq $profileStatus.LastAttemptUtc) { throw "A deferred -Update was not recorded: $($profileStatus | ConvertTo-Json -Compress)" }
    $profileDaily = Invoke-FleetUpdate $profileRoot
    if ($profileDaily.Result -cne 'not-due') { throw "The daily check just after a deferred check ran again: $($profileDaily.Result)" }
    Write-FleetUpdateJson $profileStatusPath @{ LastAttemptUtc = [DateTime]::UtcNow.AddMinutes(-61).ToString('o'); Result = 'deferred'; Message = 'x'; SourceCommit = $null }
    $profileDaily = Invoke-FleetUpdate $profileRoot
    if ($profileDaily.Result -cne 'deferred') { throw "The daily check an hour after a deferred check did not run: $($profileDaily.Result)" }
    Write-FleetUpdateJson $profileStatusPath @{ LastAttemptUtc = [DateTime]::UtcNow.AddMinutes(-61).ToString('o'); Result = 'current'; Message = 'x'; SourceCommit = $null }
    $profileDaily = Invoke-FleetUpdate $profileRoot
    if ($profileDaily.Result -cne 'not-due') { throw "The daily check an hour after a check that was not deferred ran: $($profileDaily.Result)" }
    # A download folder that cannot be removed is named in the result and in status.json, without the wrapper of PowerShell,
    # and does not change the result.
    $savedCleanup = ${function:Remove-FleetPackageFiles}
    ${function:Remove-FleetPackageFiles} = { param([string]$Directory, [int]$Protocol = 3) [IO.Directory]::Delete((Join-Path $Directory 'no-such-folder'), $true) }
    try { $cleanupUpdate = Invoke-FleetUpdate $profileRoot -Force } finally { ${function:Remove-FleetPackageFiles} = $savedCleanup }
    $cleanupStatus = Get-Content -LiteralPath $profileStatusPath -Raw | ConvertFrom-Json
    foreach ($cleanupMessage in @($cleanupUpdate.Message, $cleanupStatus.Message)) {
        if ($cleanupUpdate.Result -cne 'deferred' -or $cleanupStatus.Result -cne 'deferred' -or -not $cleanupMessage.Contains('Fleet could not remove the download folder') -or $cleanupMessage.Contains('Exception calling')) {
            throw "A download folder that could not be removed was not reported as a note: $($cleanupUpdate | ConvertTo-Json -Compress), status $($cleanupStatus | ConvertTo-Json -Compress)"
        }
    }
    # A lock that cannot be taken gives the result 'error' with the reason, and does not write status.json.
    $statusBeforeLockError = [IO.File]::ReadAllText($profileStatusPath)
    $savedLockHash = ${function:Get-FleetEntryLockHash}
    ${function:Get-FleetEntryLockHash} = { param([string]$InstallRoot, [string]$Profile = '') [IO.File]::ReadAllText((Join-Path $InstallRoot 'no-such-file')) }
    try { $lockErrorUpdate = Invoke-FleetUpdate $profileRoot -Force } finally { ${function:Get-FleetEntryLockHash} = $savedLockHash }
    if ($lockErrorUpdate.Result -cne 'error' -or -not $lockErrorUpdate.Message.Contains('Fleet could not take the update lock') -or -not $lockErrorUpdate.Message.Contains('no-such-file') -or $lockErrorUpdate.Message.Contains('Exception calling') -or [IO.File]::ReadAllText($profileStatusPath) -cne $statusBeforeLockError) {
        throw "An update lock that could not be taken was not reported as an error: $($lockErrorUpdate | ConvertTo-Json -Compress)"
    }
    # A state folder that cannot be listed defers the update, so the check is due again after an hour, and names the folder.
    $savedLive = ${function:Get-FleetLivePendingLaunch}
    ${function:Get-FleetLivePendingLaunch} = { param([string]$InstallRoot) throw (New-FleetStateReadError 'Fleet cannot read the launch state in C:\x\state, so it cannot tell whether a launch is still running.') }
    try { $unlistedUpdate = Invoke-FleetUpdate $profileRoot -Force } finally { ${function:Get-FleetLivePendingLaunch} = $savedLive }
    $unlistedStatus = Get-Content -LiteralPath $profileStatusPath -Raw | ConvertFrom-Json
    if ($unlistedUpdate.Result -cne 'deferred' -or $unlistedStatus.Result -cne 'deferred' -or $unlistedUpdate.Message -cne 'Fleet update waits. Fleet cannot read the launch state in C:\x\state, so it cannot tell whether a launch is still running.') {
        throw "A state folder that could not be listed did not defer the update: $($unlistedUpdate | ConvertTo-Json -Compress)"
    }
    # Any other error of the listing is an error, not a deferral.
    ${function:Get-FleetLivePendingLaunch} = { param([string]$InstallRoot) throw 'An unexpected test error.' }
    try { $unexpectedUpdate = Invoke-FleetUpdate $profileRoot -Force } finally { ${function:Get-FleetLivePendingLaunch} = $savedLive }
    if ($unexpectedUpdate.Result -cne 'error' -or $unexpectedUpdate.Message -cne 'An unexpected test error.') {
        throw "An unexpected error of the pending-launch listing was not reported as an error: $($unexpectedUpdate | ConvertTo-Json -Compress)"
    }
    # Releasing the lock disposes it even when the release throws, as it does for a mutex that this thread does not hold.
    $unheldLock = [Threading.Mutex]::new($false)
    $unheldHandle = $unheldLock.SafeWaitHandle
    $releaseError = $null
    try { Exit-FleetUpdateLock $unheldLock } catch { $releaseError = $_ }
    if (-not $releaseError -or -not $unheldHandle.IsClosed) { throw "A lock whose release failed was not disposed: error '$releaseError', closed $($unheldHandle.IsClosed)" }

    $dueRoot = New-TestUpdateInstall 'defer-due-install'
    $dueState = Join-Path $dueRoot 'state'
    [void][IO.Directory]::CreateDirectory($dueState)
    $duePending = Join-Path $dueState 'job-job-1.pending.json'
    [IO.File]::WriteAllText($duePending, (@{ Id = 'job-1' } | ConvertTo-Json))
    $dueStatusPath = Join-Path $dueRoot 'status.json'
    foreach ($earlier in @([DateTime]::UtcNow.AddHours(-30).ToString('o'), $null)) {
        if ($earlier) { Write-FleetUpdateJson $dueStatusPath @{ LastAttemptUtc = $earlier; Result = 'current'; Message = 'x'; SourceCommit = $null } }
        elseif (Test-Path -LiteralPath $dueStatusPath) { Remove-Item -LiteralPath $dueStatusPath }
        $dueFirst = Invoke-FleetUpdate $dueRoot
        $dueSecond = Invoke-FleetUpdate $dueRoot
        if ($dueFirst.Result -cne 'deferred' -or $dueSecond.Result -cne 'not-due') {
            throw "A deferred update check was not due again after an hour (earlier check '$earlier'): $($dueFirst.Result), then $($dueSecond.Result)."
        }
    }
    # A check that is not deferred still counts as the daily check.
    Write-FleetUpdateJson $dueStatusPath @{ LastAttemptUtc = [DateTime]::UtcNow.AddMinutes(-61).ToString('o'); Result = 'deferred'; Message = 'x'; SourceCommit = $null }
    Remove-Item -LiteralPath $duePending
    $dueUpdated = Invoke-FleetUpdate $dueRoot
    $dueAfter = Invoke-FleetUpdate $dueRoot
    if ($dueUpdated.Result -cne 'updated' -or $dueAfter.Result -cne 'not-due') { throw "The daily check after a deferral did not count: $($dueUpdated.Result), then $($dueAfter.Result)." }
    Write-Output 'PASS: An update waits for pending launches of every profile, and a deferred check is due again after an hour.'

    # 5b4. What Start-Fleet tells the user after its daily check. The installation runs a stub Fleet.ps1 at 2.1.0. Its
    # FleetUpdate.ps1 is the real one with the mocked API of section 5 appended, so that the check finds 2.2.0 without a network.
    function New-TestStartInstall([string]$Name, [string]$FleetScript, [string]$UpdateRepo = 'fergeley/agent-fleet', [string[]]$MoreMock = @()) {
        $root = Join-Path $tmpRoot $Name
        $package = Join-Path $tmpRoot "pkg-$Name"
        [void][IO.Directory]::CreateDirectory($root)
        [void][IO.Directory]::CreateDirectory($package)
        [IO.File]::WriteAllText((Join-Path $root 'manifest.json'), (@{ UpdateRepo = $UpdateRepo } | ConvertTo-Json))
        foreach ($file in Get-FleetUpdateFiles 3) { Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $package $file) -Force }
        [IO.File]::WriteAllText((Join-Path $package 'Fleet.ps1'), $FleetScript)
        $hashes = [ordered]@{}; foreach ($f in Get-FleetUpdateFiles 3) { $hashes[$f] = Get-FleetReleaseHash (Join-Path $package $f) }
        Write-FleetUpdateJson (Join-Path $package 'release.json') @{ Protocol = 3; Version = '2.1.0'; Files = $hashes }
        $pointer = Publish-FleetGeneration $root $package (Read-FleetRelease (Join-Path $package 'release.json'))
        Write-FleetUpdateJson (Join-Path $root 'installation.json') @{
            InstallRoot = $root; UpdateProtocol = 3; ReleaseVersion = '2.1.0'
            RuntimeDirectory = $pointer; SourceCommit = ''; AutoUpdateEnabled = $true; InstalledAtUtc = [DateTime]::UtcNow.ToString('o')
        }
        Copy-Item -LiteralPath (Join-Path $runtimeRoot 'Start-Fleet.ps1') -Destination (Join-Path $root 'Start-Fleet.ps1') -Force
        # With FLEET_TEST_GATE set, the first call records <gate>.started and waits for <gate>.go, so that a test can act while
        # the update holds its lock.
        $mock = (@(
            'function Invoke-FleetPublicGitHubApi([string]$Endpoint, [string]$Accept, [Diagnostics.Stopwatch]$Clock) {',
            ("    `$package = '" + $pkg2 + "'"),
            '    if ($env:FLEET_TEST_GATE) { [IO.File]::WriteAllText("$env:FLEET_TEST_GATE.started", ''x''); while (-not (Test-Path -LiteralPath "$env:FLEET_TEST_GATE.go")) { Start-Sleep -Milliseconds 100 } }',
            '    if ($Endpoint -eq ''repos/fergeley/agent-fleet/commits/main'') { return (@{ sha = (''c'' * 40) } | ConvertTo-Json) }',
            '    if ($Endpoint -like ''repos/fergeley/agent-fleet/contents/release.json?*'') { return Get-Content -LiteralPath (Join-Path $package ''release.json'') -Raw }',
            '    return Get-Content -LiteralPath (Join-Path $package ([IO.Path]::GetFileName(($Endpoint -split ''\?'')[0]))) -Raw',
            '}') + $MoreMock) -join "`r`n"
        [IO.File]::WriteAllText((Join-Path $root 'FleetUpdate.ps1'), ([IO.File]::ReadAllText((Join-Path $runtimeRoot 'FleetUpdate.ps1')) + "`r`n" + $mock + "`r`n"))
        $root
    }
    # Runs Start-Fleet -Quiet with the popup recorded instead of shown, as the quiet-popup script of the selector tests does, but
    # with the daily check on.
    $quietUpdateScript = Join-Path $tmpRoot 'quiet-update-popup.ps1'
    [IO.File]::WriteAllLines($quietUpdateScript, @(
        'param([string]$StartCommand, [string]$Record, [string]$Profile = '''')',
        '$global:PopupRecord = $Record',
        'function New-Object {',
        '    param([string]$ComObject)',
        '    $popup = [pscustomobject]@{}',
        '    $popup | Add-Member -MemberType ScriptMethod -Name Popup -Value { param($Text) [IO.File]::WriteAllText($global:PopupRecord, [string]$Text); 0 }',
        '    $popup',
        '}',
        'if ($Profile) { & $StartCommand -Quiet -Profile $Profile } else { & $StartCommand -Quiet }',
        'exit $LASTEXITCODE'))
    $throwingFleet = "throw 'The test launch failed.'`n"
    # The second case writes the new receipt and then fails in the cleanup of the update. The notice follows the receipt,
    # and the status still records the update.
    $failingCleanup = @('function Remove-FleetPackageFiles([string]$Directory, [int]$Protocol = 3) { throw ''The test cleanup failed.'' }')
    # The busy case: another process holds the update lock, so the check does not run and the receipt does not change yet.
    $busyCheck = @('function Invoke-FleetUpdate([string]$InstallRoot, [switch]$Force) { [pscustomobject]@{ Result = ''busy''; Message = ''busy'' } }')
    foreach ($quietCase in @(
        @{ Name = 'quiet-updated'; Repo = 'fergeley/agent-fleet'; Updated = $true; MoreMock = @() },
        @{ Name = 'quiet-updated-then-failed'; Repo = 'fergeley/agent-fleet'; Updated = $true; MoreMock = $failingCleanup },
        @{ Name = 'quiet-updated-profile'; Repo = 'fergeley/agent-fleet'; Updated = $true; MoreMock = @(); Profile = 'work' },
        @{ Name = 'quiet-not-updated'; Repo = 'not a repository'; Updated = $false; MoreMock = @() },
        @{ Name = 'quiet-busy'; Repo = 'fergeley/agent-fleet'; Updated = $false; Busy = $true; MoreMock = $busyCheck; Profile = 'work' })) {
        $quietRoot = New-TestStartInstall $quietCase.Name $throwingFleet $quietCase.Repo $quietCase.MoreMock
        $quietProfile = [string]$quietCase.Profile
        if ($quietProfile) {
            [void][IO.Directory]::CreateDirectory((Join-Path $quietRoot "profiles\$quietProfile"))
            Copy-Item -LiteralPath (Join-Path $quietRoot 'manifest.json') -Destination (Join-Path $quietRoot "profiles\$quietProfile\manifest.json")
        }
        $quietRecord = Join-Path $tmpRoot "$($quietCase.Name).popup.txt"
        $null | & $pwshExe -NoLogo -NoProfile -NonInteractive -File $quietUpdateScript (Join-Path $quietRoot 'Start-Fleet.ps1') $quietRecord $quietProfile 2>&1 | Out-Null
        $quietCode = $LASTEXITCODE
        $quietNotice = if (Test-Path -LiteralPath $quietRecord) { [IO.File]::ReadAllText($quietRecord) } else { '' }
        $quietVersion = (Get-Content -LiteralPath (Join-Path $quietRoot 'installation.json') -Raw | ConvertFrom-Json).ReleaseVersion
        if ($quietCode -ne 1 -or -not $quietNotice.StartsWith('Agent Fleet could not start: The test launch failed.', [StringComparison]::Ordinal)) {
            throw "A quiet launch that failed did not show its error ($($quietCase.Name)): exit $quietCode, '$quietNotice'"
        }
        if ($quietCase.Updated) {
            # -Rollback would now select the runtime that just failed, so the notice asks for another launch instead.
            $quietCommand = if ($quietProfile) { "agent-fleet -Profile $quietProfile" } else { 'agent-fleet' }
            if ($quietVersion -cne '2.2.0' -or $quietNotice.Contains('-Rollback') -or -not $quietNotice.Contains("Fleet now uses version 2.2.0. Run $quietCommand again to use it.")) {
                throw "A quiet launch that failed and then updated gave the wrong advice ($($quietCase.Name), version $quietVersion): '$quietNotice'"
            }
            # A cleanup that fails after the receipt names the new version still records the update, or -UpdateStatus would
            # report an error and the next check would wait a day.
            $quietStatus = Get-Content -LiteralPath (Join-Path $quietRoot 'status.json') -Raw | ConvertFrom-Json
            if ($quietStatus.Result -cne 'updated') { throw "The status of an update did not record it ($($quietCase.Name)): $($quietStatus | ConvertTo-Json -Compress)" }
        } elseif ($quietCase.Busy) {
            # The process that holds the lock can still select another version, and -Rollback would then select this one.
            if ($quietNotice.Contains('-Rollback') -or -not $quietNotice.Contains('Another Fleet update, rollback or installation was running. Run agent-fleet -Profile work again when it has finished.')) {
                throw "A quiet launch that failed while another update ran gave the wrong advice: '$quietNotice'"
            }
        } elseif ($quietVersion -cne '2.1.0' -or -not $quietNotice.Contains('If an update damaged this version, run agent-fleet -Rollback.')) {
            throw "A quiet launch that failed without an update lost its rollback advice (version $quietVersion): '$quietNotice'"
        }
    }
    # A launch that is not quiet says why the update waits, and how to clear the launch that holds it.
    $deferRoot = New-TestStartInstall 'defer-warning' "exit 0`n"
    [void][IO.Directory]::CreateDirectory((Join-Path $deferRoot 'state'))
    [IO.File]::WriteAllText((Join-Path $deferRoot 'state\job-job-1.pending.json'), (@{ Id = 'job-1' } | ConvertTo-Json))
    $deferOut = ($null | & $pwshExe -NoLogo -NoProfile -File (Join-Path $deferRoot 'Start-Fleet.ps1') 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0 -or -not $deferOut.Contains('agent-fleet -Job job-1 -ResetPending')) { throw "A deferred update was not reported: exit $LASTEXITCODE, $deferOut" }
    Write-Output 'PASS: After a failed quiet launch the notice advises a rollback only when no update ran or could run, and a deferred update is reported.'

    # 5b5. One lock for the whole installation. An -Update holds it while its download waits on a gate. Meanwhile the daily
    # check of another process returns 'busy' without touching status.json, and a -Rollback waits for the update instead of
    # running first and being overwritten by it. Without the lock, the rollback found no previous runtime and failed, or a
    # rollback after it would be undone, with automatic updates on again.
    $lockRoot = New-TestStartInstall 'update-lock' "exit 0`n"
    $lockGate = Join-Path $tmpRoot 'update-lock-gate'
    $lockUpdateOut = Join-Path $tmpRoot 'update-lock-update.txt'
    $lockRollbackOut = Join-Path $tmpRoot 'update-lock-rollback.txt'
    $lockUpdateScript = Join-Path $tmpRoot 'update-lock-update.ps1'
    [IO.File]::WriteAllLines($lockUpdateScript, @(
        'param([string]$Root)',
        '. (Join-Path $Root ''FleetUpdate.ps1'')',
        '(Invoke-FleetUpdate $Root -Force).Result'))
    $env:FLEET_TEST_GATE = $lockGate
    try {
        $lockUpdate = Start-Process -FilePath $pwshExe -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $lockUpdateScript, $lockRoot) -NoNewWindow -PassThru -RedirectStandardOutput $lockUpdateOut
    } finally { Remove-Item -LiteralPath Env:FLEET_TEST_GATE }
    $lockRollback = $null
    try {
        $lockWait = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-Path -LiteralPath "$lockGate.started")) {
            if ($lockUpdate.HasExited -or $lockWait.ElapsedMilliseconds -gt 30000) { throw "The gated update did not start: $([IO.File]::ReadAllText($lockUpdateOut))" }
            Start-Sleep -Milliseconds 100
        }
        # While the update runs, its provisional status says that a check ran just now. The daily check of another profile
        # still reports 'busy', so a launch that failed meanwhile is not told to roll back.
        $lockStatusPath = Join-Path $lockRoot 'status.json'
        $lockProvisional = Get-Content -LiteralPath $lockStatusPath -Raw | ConvertFrom-Json
        $lockFresh = Invoke-FleetUpdate $lockRoot
        if ($lockProvisional.Result -cne 'error' -or $lockFresh.Result -cne 'busy') {
            throw "A daily check did not report a running update as busy: status $($lockProvisional | ConvertTo-Json -Compress), result $($lockFresh | ConvertTo-Json -Compress)"
        }
        # An attempt two days ago makes the daily check due, so only the lock keeps it from running.
        $lockStatusText = [ordered]@{ LastAttemptUtc = [DateTime]::UtcNow.AddDays(-2).ToString('o'); Result = 'current'; Message = 'x'; SourceCommit = $null } | ConvertTo-Json
        [IO.File]::WriteAllText($lockStatusPath, $lockStatusText)
        $lockDailyWait = [Diagnostics.Stopwatch]::StartNew()
        $lockDaily = Invoke-FleetUpdate $lockRoot
        $lockDailyWait.Stop()
        if ($lockDaily.Result -cne 'busy') { throw "A daily check ran while another process updated: $($lockDaily | ConvertTo-Json -Compress)" }
        if ($lockDailyWait.ElapsedMilliseconds -gt 5000) { throw "A daily check waited $($lockDailyWait.ElapsedMilliseconds) ms for the update lock." }
        if ([IO.File]::ReadAllText($lockStatusPath) -cne $lockStatusText) { throw "A busy daily check changed status.json: $([IO.File]::ReadAllText($lockStatusPath))" }
        $lockRollback = Start-Process -FilePath $pwshExe -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', (Join-Path $lockRoot 'Start-Fleet.ps1'), '-Rollback') -NoNewWindow -PassThru -RedirectStandardOutput $lockRollbackOut -RedirectStandardError "$lockRollbackOut.err"
        # Start-Fleet takes the update lock just after its launch lock, so once the rollback holds the launch lock it is
        # at the update lock or past it.
        $lockLaunch = [Threading.Mutex]::new($false, "Local\AgentFleet.$(Get-FleetEntryLockHash $lockRoot).Launch")
        try {
            $lockWait.Restart()
            while ($true) {
                $lockFree = try { $lockLaunch.WaitOne(0) } catch [Threading.AbandonedMutexException] { $true }
                if (-not $lockFree) { break }
                $lockLaunch.ReleaseMutex()
                if ($lockRollback.HasExited -or $lockWait.ElapsedMilliseconds -gt 30000) { break }
                Start-Sleep -Milliseconds 100
            }
        } finally { $lockLaunch.Dispose() }
        Start-Sleep -Seconds 2
        if ($lockRollback.HasExited) { throw "A rollback did not wait for the running update: exit $($lockRollback.ExitCode), $([IO.File]::ReadAllText($lockRollbackOut)) $([IO.File]::ReadAllText("$lockRollbackOut.err"))" }
    } finally {
        [IO.File]::WriteAllText("$lockGate.go", 'x')
        if (-not $lockUpdate.WaitForExit(60000)) { $lockUpdate.Kill() }
        if ($lockRollback -and -not $lockRollback.WaitForExit(60000)) { $lockRollback.Kill() }
    }
    $lockUpdate.WaitForExit()
    $lockRollback.WaitForExit()
    $lockUpdateResult = [IO.File]::ReadAllText($lockUpdateOut).Trim()
    $lockReceipt = Get-Content -LiteralPath (Join-Path $lockRoot 'installation.json') -Raw | ConvertFrom-Json
    if ($lockUpdateResult -cne 'updated' -or $lockRollback.ExitCode -ne 0 -or $lockReceipt.ReleaseVersion -cne '2.1.0' -or
        $lockReceipt.PreviousRuntime.ReleaseVersion -cne '2.2.0' -or $lockReceipt.AutoUpdateEnabled) {
        throw "A rollback during an update was lost or failed: update '$lockUpdateResult', rollback exit $($lockRollback.ExitCode) '$([IO.File]::ReadAllText($lockRollbackOut)) $([IO.File]::ReadAllText("$lockRollbackOut.err"))', receipt $($lockReceipt | ConvertTo-Json -Compress -Depth 4)"
    }
    Write-Output 'PASS: One update lock for the installation: a daily check during an update is busy, and a rollback waits for it.'

    # 5c. The Fleet error gate notifies only with a receipt.
    $gateRoot = Join-Path $tmpRoot 'gate-install'
    $gateState = Join-Path $gateRoot 'state'
    [void][IO.Directory]::CreateDirectory($gateState)
    foreach ($file in Get-FleetUpdateFiles 3) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $gateRoot $file) -Force
    }
    $gateManifest = [ordered]@{
        DefaultMode = 'Jobs'
        PowerShell = $pwshExe
        Terminal = $stubExe
        Codex = $stubExe
        Claude = $stubExe
        Antigravity = $stubExe
        OpenCode = $stubExe
        Jobs = @(@{ Id = 'gate-job'; Client = 'Codex'; Directory = $workers[0] })
    }
    [IO.File]::WriteAllText((Join-Path $gateRoot 'manifest.json'), ($gateManifest | ConvertTo-Json -Depth 7))
    '{bad' | Set-Content -LiteralPath (Join-Path $gateState 'job-gate-job.pending.json') -NoNewline
    $gateNotify = Join-Path $gateRoot 'notifications'
    [void][IO.Directory]::CreateDirectory($gateNotify)
    @'
param([string]$Client, [string]$Event, [string]$Message, [string]$Root)
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'played.txt'), "$Client|$Event`n")
'@ | Set-Content -LiteralPath (Join-Path $gateNotify 'FleetNotify.ps1') -NoNewline
    '{}' | Set-Content -LiteralPath (Join-Path $gateNotify 'install.json') -NoNewline
    $gateOut = & $pwshExe -NoLogo -NoProfile -File (Join-Path $gateRoot 'Fleet.ps1') -Job gate-job 2>&1
    if ($LASTEXITCODE -ne 1) { throw "The gate scenario did not return a partial launch: $gateOut" }
    $gatePlayed = if (Test-Path -LiteralPath (Join-Path $gateNotify 'played.txt')) { Get-Content -LiteralPath (Join-Path $gateNotify 'played.txt') -Raw } else { '' }
    if ($gatePlayed -notmatch 'Fleet\|error') { throw 'The Fleet error gate did not call the notifier with a receipt.' }
    Remove-Item -LiteralPath (Join-Path $gateNotify 'install.json') -Force
    Remove-Item -LiteralPath (Join-Path $gateNotify 'played.txt') -Force
    $gateOutNoReceipt = & $pwshExe -NoLogo -NoProfile -File (Join-Path $gateRoot 'Fleet.ps1') -Job gate-job 2>&1
    if ($LASTEXITCODE -ne 1) { throw "The gate scenario without a receipt returned ${LASTEXITCODE}: $gateOutNoReceipt" }
    if (Test-Path -LiteralPath (Join-Path $gateNotify 'played.txt')) { throw 'The Fleet error gate called the notifier without a receipt.' }
    Write-Output 'PASS: The Fleet error gate requires the notification receipt.'

    # 5d. Start-Fleet forwards every notification command and the profile manifest.
    $startPkg = Join-Path $tmpRoot 'pkg-start'
    $startRoot = Join-Path $tmpRoot 'start-install'
    [void][IO.Directory]::CreateDirectory($startPkg)
    [void][IO.Directory]::CreateDirectory($startRoot)
    foreach ($file in Get-FleetUpdateFiles 3) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $startPkg $file) -Force
    }
    $hStart = [ordered]@{}; foreach ($f in Get-FleetUpdateFiles 3) { $hStart[$f] = Get-FleetReleaseHash (Join-Path $startPkg $f) }
    Write-FleetUpdateJson (Join-Path $startPkg 'release.json') @{ Protocol = 3; Version = '2.2.0'; Files = $hStart }
    $ptrStart = Publish-FleetGeneration $startRoot $startPkg (Read-FleetRelease (Join-Path $startPkg 'release.json'))
    Write-FleetUpdateJson (Join-Path $startRoot 'installation.json') @{
        InstallRoot = $startRoot; UpdateProtocol = 3; ReleaseVersion = '2.2.0'
        RuntimeDirectory = $ptrStart; SourceCommit = ''; AutoUpdateEnabled = $false; InstalledAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    foreach ($f in @('Start-Fleet.ps1', 'FleetUpdate.ps1')) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $f) -Destination (Join-Path $startRoot $f) -Force
    }
    $startNotify = Join-Path $startRoot 'notifications'
    [void][IO.Directory]::CreateDirectory($startNotify)
    foreach ($file in @('FleetNotify.ps1', 'FleetNotifyInstall.ps1', 'FleetNotifyAntigravity.ps1', 'notifications.json')) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $startNotify $file) -Force
    }
    $startConfig = Join-Path $tmpRoot 'start-config'
    [void][IO.Directory]::CreateDirectory($startConfig)
    $startCommand = Join-Path $startRoot 'Start-Fleet.ps1'
    $startInstall = & $pwshExe -NoLogo -NoProfile -File $startCommand -InstallNotifications -ConfigRoot $startConfig -IgnoreEnvironment -DryRun 2>&1
    if ($LASTEXITCODE -ne 0 -or (($startInstall | Out-String) -notmatch '"Result": "planned"')) { throw "Start-Fleet did not forward -InstallNotifications: $startInstall" }
    $startUninstall = & $pwshExe -NoLogo -NoProfile -File $startCommand -UninstallNotifications -ConfigRoot $startConfig -IgnoreEnvironment -DryRun 2>&1
    if ($LASTEXITCODE -ne 0 -or (($startUninstall | Out-String) -notmatch 'not-installed')) { throw "Start-Fleet did not forward -UninstallNotifications: $startUninstall" }
    $startStatus = & $pwshExe -NoLogo -NoProfile -File $startCommand -StatusNotifications -ConfigRoot $startConfig -IgnoreEnvironment 2>&1
    if ($LASTEXITCODE -ne 0 -or (($startStatus | Out-String) -notmatch 'Notifications: installed=False')) { throw "Start-Fleet did not forward -StatusNotifications: $startStatus" }
    $startMute = & $pwshExe -NoLogo -NoProfile -File $startCommand -MuteNotifications -DryRun 2>&1
    if ($LASTEXITCODE -ne 0 -or (($startMute | Out-String) -notmatch '"Result": "planned"')) { throw "Start-Fleet did not forward -MuteNotifications: $startMute" }
    $startUnmute = & $pwshExe -NoLogo -NoProfile -File $startCommand -UnmuteNotifications -DryRun 2>&1
    if ($LASTEXITCODE -ne 0 -or (($startUnmute | Out-String) -notmatch '"Result": "planned"')) { throw "Start-Fleet did not forward -UnmuteNotifications: $startUnmute" }
    $startTest = & $pwshExe -NoLogo -NoProfile -File $startCommand -TestNotifications -DryRun 2>&1
    if ($LASTEXITCODE -ne 0 -or (($startTest | Out-String) -notmatch 'Claude done:')) { throw "Start-Fleet did not forward -TestNotifications: $startTest" }
    $startProbe = & $pwshExe -NoLogo -NoProfile -File $startCommand -ProbeNotifications 2>&1
    if ($LASTEXITCODE -ne 0 -or (($startProbe | Out-String) -notmatch 'notify-probe\.jsonl')) { throw "Start-Fleet did not forward -ProbeNotifications: $startProbe" }
    $profileRoot = Join-Path $startRoot 'profiles/work'
    [void][IO.Directory]::CreateDirectory($profileRoot)
    '{"PowerShell":"C:\\profile-pwsh.exe"}' | Set-Content -LiteralPath (Join-Path $profileRoot 'manifest.json') -NoNewline
    $profileConfig = Join-Path $tmpRoot 'profile-config'
    [void][IO.Directory]::CreateDirectory($profileConfig)
    $profileInstall = & $pwshExe -NoLogo -NoProfile -File $startCommand -InstallNotifications -Profile work -ConfigRoot $profileConfig -IgnoreEnvironment 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Start-Fleet did not forward -Profile for notifications: $profileInstall" }
    $profileClaude = Join-Path $profileConfig '.claude/settings.json'
    if (-not (Test-Path -LiteralPath $profileClaude -PathType Leaf) -or
        (Get-Content -LiteralPath $profileClaude -Raw) -notmatch 'profile-pwsh\.exe') {
        throw 'Start-Fleet did not use the profile manifest PowerShell path.'
    }
    [void](& $pwshExe -NoLogo -NoProfile -File $startCommand -UninstallNotifications -ConfigRoot $profileConfig 2>&1)
    Write-Output 'PASS: Start-Fleet forwards notification commands and the profile manifest.'

    # 6. Multi-tab SingleWindow planning + TabColors + limit validation.
    $multiManifest = [ordered]@{} + $manifest
    $multiManifest.TabColors = @{ hub = '#1e66f5'; agy = '#40a02b' }
    $multiManifest.Jobs = @(
        @{ Id = 'job-1'; Tab = 'hub'; Client = 'Codex'; Directory = $workers[0] },
        @{ Id = 'job-2'; Tab = 'hub'; Client = 'Claude'; Directory = $workers[1] },
        @{ Id = 'job-3'; Tab = 'hub'; Client = 'OpenCode'; Directory = $workers[2] },
        @{ Id = 'job-4'; Tab = 'hub'; Client = 'Antigravity'; Directory = $workers[3] },
        @{ Id = 'job-5'; Tab = 'agy'; Client = 'Antigravity'; Directory = $workers[4] },
        @{ Id = 'job-6'; Tab = 'agy'; Client = 'Antigravity'; Directory = $workers[5] }
    )
    [IO.File]::WriteAllText((Join-Path $installRoot 'manifest.json'), ($multiManifest | ConvertTo-Json -Depth 7))
    $multiPlan = (& (Join-Path $installRoot 'Open-Fleet.ps1') -PrintPlan -InstallRoot $installRoot) | ConvertFrom-Json
    if ($multiPlan.Windows[0].Tabs.Count -ne 2 -or $multiPlan.Windows[0].Jobs.Count -ne 6) {
        throw 'Multi-tab SingleWindow plan did not produce 2 tabs / 6 jobs.'
    }
    $argsJoined = $multiPlan.Windows[0].Arguments -join ' '
    if ($argsJoined -notmatch '--tabColor #1e66f5' -or $argsJoined -notmatch '--tabColor #40a02b' -or $argsJoined -notmatch '--useApplicationTitle') {
        throw 'Multi-tab SingleWindow arguments missing tab colors or --useApplicationTitle.'
    }

    $badColor = [ordered]@{} + $multiManifest; $badColor.TabColors = @{ hub = 'green' }
    $colorRejected = $false
    try { [void](Get-FleetJobDefinitions $badColor) } catch { if ($_.Exception.Message -match 'RRGGBB') { $colorRejected = $true } }
    if (-not $colorRejected) { throw 'Invalid TabColor hex was accepted.' }
    # P7-1: a color or a tab name that ends with a newline was accepted, because $ also matches before a final newline.
    foreach ($p71Case in @(@{ Colors = @{ hub = "#40a02b`n" }; Message = 'RRGGBB' }, @{ Colors = @{ "hub`n" = '#40a02b' }; Message = 'tab name is invalid' })) {
        $p71Colors = $p71Case.Colors
        $p71Manifest = [ordered]@{} + $multiManifest; $p71Manifest.TabColors = $p71Colors
        $p71Rejected = $false
        try { [void](Get-FleetJobDefinitions $p71Manifest) } catch { if ($_.Exception.Message -match $p71Case.Message) { $p71Rejected = $true } }
        if (-not $p71Rejected) { throw "P7-1: TabColors $($p71Colors.Keys -join ',') with a final newline was accepted." }
    }

    $overTab = [ordered]@{} + $multiManifest
    $wt7 = Join-Path $tmpRoot 'wt-7'
    & git -C $gitRepo worktree add -q --detach $wt7
    $overTab.Jobs += @{ Id = 'job-7'; Tab = 'hub'; Client = 'Antigravity'; Directory = $wt7 }
    $paneRejected = $false
    try { [void](Get-FleetJobDefinitions $overTab) } catch { if ($_.Exception.Message -match '4 panes per tab') { $paneRejected = $true } }
    if (-not $paneRejected) { throw '5 panes in one tab was accepted.' }
    Write-Output 'PASS: Multi-tab SingleWindow planning, TabColors, and pane limits.'

    # 7. WorktreeCopyFiles and .worktreeinclude security guards.
    [IO.File]::WriteAllText((Join-Path $gitRepo '.env'), "APP_ENV=test`n")
    [IO.File]::WriteAllText((Join-Path $gitRepo '.worktreeinclude'), ".env`n# comment`n")

    $wtNoOpt = Join-Path $tmpRoot 'wt-copy-noopt'
    $rNo = New-FleetWorktree -Repository $gitRepo -Path $wtNoOpt -BaseRef HEAD -Branch 'feat/copy-noopt'
    if ($rNo.CopiedFiles.Count -ne 0 -or (Test-Path -LiteralPath (Join-Path $wtNoOpt '.env'))) {
        throw '.worktreeinclude ran without opt-in.'
    }

    $wtOpt = Join-Path $tmpRoot 'wt-copy-opt'
    $rYes = New-FleetWorktree -Repository $gitRepo -Path $wtOpt -BaseRef HEAD -Branch 'feat/copy-opt' -AllowWorktreeInclude
    if ($rYes.CopiedFiles -notcontains '.env' -or -not (Test-Path -LiteralPath (Join-Path $wtOpt '.env'))) {
        throw 'Opted-in .worktreeinclude did not copy .env.'
    }

    # Existing file is never overwritten by Copy-FleetWorktreeFiles.
    [IO.File]::WriteAllText((Join-Path $wtOpt '.env'), "KEEP_ME=1`n")
    $dupCopy = Copy-FleetWorktreeFiles $gitRepo $wtOpt @('.env')
    if ($dupCopy.Skipped.Count -ne 1 -or (Get-Content -LiteralPath (Join-Path $wtOpt '.env') -Raw) -notmatch 'KEEP_ME=1') {
        throw 'Copy-FleetWorktreeFiles overwrote existing target file.'
    }

    foreach ($badRel in @('..\secret', 'C:\abs.env', '*.env', '.git\config')) {
        $blockedRel = $false
        try { [void](Assert-FleetSafeRelativeCopyPath $badRel) } catch { $blockedRel = $true }
        if (-not $blockedRel) { throw "Unsafe copy path was accepted: $badRel" }
    }
    Write-Output 'PASS: WorktreeCopyFiles, opt-in .worktreeinclude, no-overwrite, and path guards.'

    # 8. Invoke-FleetOpenTab + Remove-FleetWorktree 7 fail-closed guards.
    $openCol = $false
    try { [void](Invoke-FleetOpenTab -Manifest $multiManifest -InstallRoot $installRoot -Client Antigravity -Directory $workers[0] -PlanOnly) } catch { if ($_.Exception.Message -match 'already owned') { $openCol = $true } }
    if (-not $openCol) { throw 'Invoke-FleetOpenTab allowed owned worktree collision.' }

    $openBadBranch = $false
    try { [void](Invoke-FleetOpenTab -Manifest $multiManifest -InstallRoot $installRoot -Client Antigravity -Repository $gitRepo -Branch '--upload-pack=bad' -PlanOnly) } catch { $openBadBranch = $true }
    if (-not $openBadBranch) { throw 'Invoke-FleetOpenTab accepted option-like branch name.' }

    $wtFree = Join-Path $tmpRoot 'wt-open-free'
    $null = New-FleetWorktree -Repository $gitRepo -Path $wtFree -BaseRef HEAD -Branch 'feat/open-free'
    $openPlan = Invoke-FleetOpenTab -Manifest $multiManifest -InstallRoot $installRoot -Client Antigravity -Directory $wtFree -TabTitle 'agy-free' -TabColor '#40a02b' -PlanOnly
    if ($openPlan.Result -cne 'planned' -or ($openPlan.Arguments -join ' ') -notmatch '--tabColor #40a02b') {
        throw 'Invoke-FleetOpenTab plan failed.'
    }

    # Windows Terminal gets each argument whole, and the sign-in environment instead of the variables of the calling shell.
    $env:FLEET_CALLER_ONLY = 'leaked-from-caller'
    try {
        Clear-TestStubRun $stubExe
        $openTab = Invoke-FleetOpenTab -Manifest $multiManifest -InstallRoot $installRoot -Client Antigravity -Directory $wtFree -TabTitle 'Agent Fleet | free tab'
        if ($openTab.Result -cne 'opened') { throw 'Invoke-FleetOpenTab did not open the tab.' }
        $run = Wait-TestStubRun $stubExe
        $joined = @($run.Args) -join '|'
        if (-not $joined.Contains((@('--title', 'Agent Fleet | free tab', '--suppressApplicationTitle', '-d', $wtFree, $stubExe) -join '|'))) {
            throw "Windows Terminal did not receive the tab title as one argument: $joined"
        }
        if ($run.CallerOnly) { throw 'Windows Terminal received a variable of the calling shell.' }
        if (-not $run.UserProfile) { throw 'Windows Terminal did not receive the sign-in environment.' }

        Clear-TestStubRun $stubExe
        $openArgsTab = Invoke-FleetOpenTab -Manifest $multiManifest -InstallRoot $installRoot -Client Antigravity -Directory $wtFree -TabTitle 'args' -ClientArgs @('-File', 'C:\with space\x.ps1', '-Flag')
        if ($openArgsTab.Result -cne 'opened') { throw 'Invoke-FleetOpenTab with client arguments did not open the tab.' }
        $run = Wait-TestStubRun $stubExe
        if (((@($run.Args) | Select-Object -Last 4) -join '|') -cne (@($stubExe, '-File', 'C:\with space\x.ps1', '-Flag') -join '|')) {
            throw "Invoke-FleetOpenTab did not pass each client argument separately: $(@($run.Args) -join '|')"
        }

        $sampleArgs = @('-w', 'new', 'new-tab', '--title', 'Agent Fleet Jobs | tag/nonce', '-d', 'C:\Program Files\', ';', 'split-pane', '', 'C:\a b\\')
        Clear-TestStubRun $stubExe
        Start-FleetTerminal $stubExe $sampleArgs
        $run = Wait-TestStubRun $stubExe
        if ((@($run.Args) -join '|') -cne ($sampleArgs -join '|') -or @($run.Args).Count -ne $sampleArgs.Count) {
            throw "Start-FleetTerminal changed the arguments: $(@($run.Args) -join '|')"
        }
    } finally {
        Remove-Item Env:FLEET_CALLER_ONLY -ErrorAction SilentlyContinue
    }
    foreach ($badArg in @('say "hi"', 'a;b')) {
        $refusedArg = $false
        try { Start-FleetTerminal $stubExe @('--title', $badArg) } catch { $refusedArg = $true }
        if (-not $refusedArg) { throw "Start-FleetTerminal accepted an argument that Windows Terminal reads differently: $badArg" }
    }

    # A command line from ConvertTo-FleetCommandLine splits back into the same arguments.
    $hardArgs = @('exec', 'fix the "login" bug', 'C:\path with space\', 'trail\\', 'quote\"inside', '', "two`nlines", "tab`there", 'plain', '\\server\share\', 'ünïcødé ✓', '"')
    Clear-TestStubRun $stubExe
    Start-Process -FilePath $stubExe -ArgumentList (ConvertTo-FleetCommandLine $hardArgs) -WindowStyle Hidden -Wait
    $run = Wait-TestStubRun $stubExe
    for ($i = 0; $i -lt $hardArgs.Count; $i++) {
        if (@($run.Args).Count -ne $hardArgs.Count -or [string]@($run.Args)[$i] -cne $hardArgs[$i]) {
            throw "ConvertTo-FleetCommandLine did not keep argument ${i}: $(@($run.Args) | ConvertTo-Json -Compress)"
        }
    }

    # Every [FleetWindow] call in the runtime matches a method of FleetWindow.cs by name and argument count.
    $windowMethods = @{}
    foreach ($method in [FleetWindow].GetMethods([Reflection.BindingFlags]'Public, Static')) {
        if (-not $windowMethods.ContainsKey($method.Name)) { $windowMethods[$method.Name] = [Collections.Generic.List[int]]::new() }
        $windowMethods[$method.Name].Add($method.GetParameters().Count)
    }
    $badCalls = foreach ($file in Get-ChildItem -LiteralPath $runtimeRoot -Filter '*.ps1') {
        $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
        $calls = $ast.FindAll({ param($node) $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static -and
            $node.Expression -is [Management.Automation.Language.TypeExpressionAst] -and $node.Expression.TypeName.Name -ceq 'FleetWindow' }, $true)
        foreach ($call in $calls) {
            $count = if ($call.Arguments) { $call.Arguments.Count } else { 0 }
            if (-not $windowMethods.ContainsKey($call.Member.Value) -or $count -notin $windowMethods[$call.Member.Value]) {
                "$($file.Name):$($call.Extent.StartLineNumber) [FleetWindow]::$($call.Member.Value) with $count arguments"
            }
        }
    }
    if ($badCalls) { throw "FleetWindow calls that match no method: $($badCalls -join '; ')" }

    # A session keeps the FleetWindow type that it loaded first, so the runtime loads it only through Import-FleetWindowType.
    $directLoads = foreach ($file in Get-ChildItem -LiteralPath $runtimeRoot -Filter '*.ps1') {
        $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
        foreach ($call in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Add-Type' -and $node.Extent.Text.Contains('FleetWindow.cs') }, $true)) {
            $owner = $call.Parent
            while ($owner -and $owner -isnot [Management.Automation.Language.FunctionDefinitionAst]) { $owner = $owner.Parent }
            if (-not $owner -or $owner.Name -cne 'Import-FleetWindowType') { "$($file.Name):$($call.Extent.StartLineNumber)" }
        }
    }
    if ($directLoads) { throw "FleetWindow.cs is loaded outside Import-FleetWindowType: $($directLoads -join '; ')" }
    # A session that loaded another FleetWindow.cs, older or newer, asks for a new session, instead of failing on a missing
    # or changed method.
    $apiLevel = [FleetWindow]::ApiLevel
    foreach ($oldCase in @(
        @{ Name = 'without ApiLevel'; Source = 'public static class FleetWindow { public static int Old() { return 1; } }'; Refused = $true },
        @{ Name = "at level $($apiLevel - 1)"; Source = "public static class FleetWindow { public const int ApiLevel = $($apiLevel - 1); }"; Refused = $true },
        @{ Name = "at level $($apiLevel + 1)"; Source = "public static class FleetWindow { public const int ApiLevel = $($apiLevel + 1); }"; Refused = $true },
        @{ Name = "at level $apiLevel"; Source = "public static class FleetWindow { public const int ApiLevel = $apiLevel; }"; Refused = $false })) {
        $oldProbe = Join-Path $tmpRoot ('old-window-' + [Guid]::NewGuid().ToString('n') + '.ps1')
        [IO.File]::WriteAllText($oldProbe, (@(
            '$ErrorActionPreference = ''Stop''',
            ('Add-Type -TypeDefinition ''' + $oldCase.Source + ''''),
            ('. ''' + (Join-Path $runtimeRoot 'FleetSources.ps1') + ''''),
            'try { Start-FleetTerminal ''C:\no-such-terminal.exe'' @(''new-tab'') } catch { Write-Output $_.Exception.Message }') -join "`r`n"))
        $oldSaid = (& $pwshExe -NoLogo -NoProfile -File $oldProbe 2>&1 | Out-String).Trim()
        $oldRefused = $oldSaid.Contains('This PowerShell session loaded another version of Agent Fleet. Run the agent-fleet command, which starts a new PowerShell, or open a new PowerShell window.')
        if ($oldRefused -ne $oldCase.Refused) { throw "A session with a FleetWindow type $($oldCase.Name) was refused=$oldRefused, expected $($oldCase.Refused): $oldSaid" }
    }
    # The public surface of FleetWindow.cs at this ApiLevel: the methods of FleetWindow and the properties of FleetWindowObservation,
    # which the runtime reads. A session that loaded an older type lacks what changed, so a change of this list raises
    # FleetWindow.ApiLevel and the level in Import-FleetWindowType, and then records the new list here.
    $windowSurface = [string[]]@(
        @([FleetWindow].GetMethods([Reflection.BindingFlags]'Public, Static') | ForEach-Object {
            'FleetWindow ' + $_.ReturnType.ToString() + ' ' + $_.Name + '(' + (@($_.GetParameters() | ForEach-Object { $_.ParameterType.ToString() }) -join ',') + ')'
        }) +
        @([FleetWindowObservation].GetProperties([Reflection.BindingFlags]'Public, Instance') | ForEach-Object {
            'FleetWindowObservation ' + $_.PropertyType.ToString() + ' ' + $_.Name
        }))
    [Array]::Sort($windowSurface, [StringComparer]::Ordinal)
    $recordedSurface = [string[]]@(
        'FleetWindow FleetWindowObservation[] Observe(System.String,System.String)',
        'FleetWindow FleetWindowObservation[] Observe(System.String,System.String,System.String)',
        'FleetWindow System.Boolean Exists(System.Int64)',
        'FleetWindow System.Boolean Fill(System.Int64,System.String,System.Int32[])',
        'FleetWindow System.Boolean Focus(System.Int64)',
        'FleetWindow System.Boolean HasProperty(System.Int64,System.String)',
        'FleetWindow System.Boolean IsResponsive(System.Int64)',
        'FleetWindow System.Boolean Place(System.Int64,System.String,System.Int32,System.Int32,System.Int32,System.Int32)',
        'FleetWindow System.Boolean Register(System.Int64,System.String)',
        'FleetWindow System.Collections.Generic.Dictionary`2[System.String,System.String] GetSignInEnvironment()',
        'FleetWindow System.Int32[] GetCurrentWorkArea()',
        'FleetWindow System.Int32[] TileBounds(System.Int32[],System.Int32,System.Int32)',
        'FleetWindow System.Int64[] Find(System.String)',
        'FleetWindow System.Int64[] FindByTitle()',
        'FleetWindow System.Int64[] FindJobTitles(System.String)',
        'FleetWindow System.Int64[] FindTitle(System.String)',
        'FleetWindow System.Int64[] FindTitlePrefix(System.String)',
        'FleetWindow System.Void ExpandReferences(System.Collections.Generic.Dictionary`2[System.String,System.String])',
        'FleetWindowObservation System.Boolean Minimized',
        'FleetWindowObservation System.Boolean PropertyMatch',
        'FleetWindowObservation System.Boolean TitleMatch',
        'FleetWindowObservation System.Boolean Visible',
        'FleetWindowObservation System.Boolean WindowPropertyMatch',
        'FleetWindowObservation System.Int32 Pid',
        'FleetWindowObservation System.Int64 Handle',
        'FleetWindowObservation System.Nullable`1[System.Boolean] Cloaked',
        'FleetWindowObservation System.String CloakQuery',
        'FleetWindowObservation System.String ProcessStartUtc')
    if ($apiLevel -ne 2 -or ($windowSurface -join "`n") -cne ($recordedSurface -join "`n")) {
        throw "FleetWindow.cs changed its public surface at ApiLevel ${apiLevel}: raise the level and record the new list. Now: $($windowSurface -join '; ')"
    }
    # A reference expands whatever the order of the block. A single pass in block order left %C% in A here.
    $expandBlock = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    $expandBlock['A'] = '%B%\x'
    $expandBlock['C'] = 'c'
    $expandBlock['B'] = '%c%'
    [FleetWindow]::ExpandReferences($expandBlock)
    if ($expandBlock['A'] -cne 'c\x' -or $expandBlock['B'] -cne 'c') {
        throw "The sign-in environment depends on the order of its references: $($expandBlock | ConvertTo-Json -Compress)"
    }
    # A reference to itself never expands, so a Path that holds %Path% keeps it, and a variable that refers to that Path
    # gets its value once. A chain of four references expands fully. A loop of references stops where it started, also
    # when each side doubles the other, and a reference that stays keeps its closing %. A value past 32767 characters
    # keeps its text, also when it is built from values that are already expanded, which also ends a chain of loops that
    # double. A loop that follows its references to an empty variable again and again keeps its text after a million
    # steps. A chain of 600 references keeps the text of its first variable, because it is deeper than 512, and the end
    # of the chain expands. The cases run in a child process, because a .NET loop
    # cannot be stopped inside this one: a loop that does not stop is killed and the check fails instead of hanging.
    $expandScript = Join-Path $tmpRoot 'expand-references.ps1'
    [IO.File]::WriteAllLines($expandScript, @(
        'param([string]$Source)',
        'Add-Type -Path $Source',
        '$block = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)',
        '$block[''Grow''] = ''%Grow%;x''; $block[''N''] = ''%Z%''; $block[''C''] = ''c''; $block[''P''] = ''%Q%\x''',
        '$block[''Q''] = ''%c%''; $block[''Z''] = ''%P%''; $block[''G1''] = ''%G2%a''; $block[''G2''] = ''%G1%b''',
        '$block[''FromGrow''] = ''%grow%''; $block[''DA''] = ''%DB%%DB%''; $block[''DB''] = ''%DA%%DA%''',
        '$block[''Self''] = ''%Self%''; $block[''L1''] = ''%L2%''; $block[''L2''] = ''%L1%''',
        '$block[''Tail''] = ''%Tail%C%''; $block[''Big''] = ''b'' * 20000; $block[''TwiceBig''] = ''%Big%%Big%''',
        '$block[''F1''] = ''%F2%%F2%''; for ($i = 2; $i -lt 40; $i++) { $block["F$i"] = "%F$($i + 1)%%F$($i + 1)%" }; $block[''F40''] = ''%F1%''',
        '$block[''H1''] = ''%H2%%H2%''; for ($i = 2; $i -lt 40; $i++) { $block["H$i"] = "%H$($i + 1)%%H$($i + 1)%" }; $block[''H40''] = ''%C%''',
        '$block[''Empty''] = ''''; $block[''K1''] = ''%K2%'' * 1000; for ($i = 2; $i -le 11; $i++) { $block["K$i"] = (''%Empty%'' * 10000) + "%K$($i + 1)%" }; $block[''K12''] = ''%K1%''',
        '$block[''E1''] = ''%E2%%E2%''; for ($i = 2; $i -lt 40; $i++) { $block["E$i"] = "%E$($i + 1)%%E$($i + 1)%" }; $block[''E40''] = ''''',
        'for ($i = 1; $i -lt 600; $i++) { $block["D$i"] = "%D$($i + 1)%" }; $block[''D600''] = ''d''',
        '$sensitive = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)',
        '$sensitive[''Path''] = ''%x%;1''; $sensitive[''PATH''] = ''%x%;2''; $sensitive[''x''] = ''X''',
        '[FleetWindow]::ExpandReferences($sensitive)',
        '$block[''Sensitive''] = $sensitive[''Path''] + ''|'' + $sensitive[''PATH'']',
        '[FleetWindow]::ExpandReferences($block)',
        '$block | ConvertTo-Json -Compress'))
    $expandOut = Join-Path $tmpRoot 'expand-references.txt'
    $expandRun = Start-Process -FilePath $pwshExe -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $expandScript, (Join-Path $runtimeRoot 'FleetWindow.cs')) -NoNewWindow -PassThru -RedirectStandardOutput $expandOut
    if (-not $expandRun.WaitForExit(60000)) { $expandRun.Kill(); $expandRun.WaitForExit(); throw 'ExpandReferences did not stop on a cycle of references.' }
    $expandBlock = [IO.File]::ReadAllText($expandOut) | ConvertFrom-Json
    if ($expandRun.ExitCode -ne 0 -or $expandBlock.Grow -cne '%Grow%;x' -or $expandBlock.FromGrow -cne '%Grow%;x' -or $expandBlock.N -cne 'c\x' -or
        $expandBlock.G1 -cne '%G1%ba' -or $expandBlock.G2 -cne '%G2%ab' -or $expandBlock.DA -cne '%DA%%DA%%DA%%DA%' -or
        $expandBlock.Self -cne '%Self%' -or $expandBlock.L1 -cne '%L1%' -or $expandBlock.E1 -cne '' -or $expandBlock.Sensitive -cne 'X;1|X;2' -or
        $expandBlock.Tail -cne '%Tail%C%' -or $expandBlock.Big.Length -ne 20000 -or $expandBlock.TwiceBig -cne '%Big%%Big%' -or $expandBlock.F1 -cne '%F2%%F2%' -or
        $expandBlock.H1 -cne '%H2%%H2%' -or $expandBlock.H30 -cne ('c' * 1024) -or $expandBlock.K1 -cne ('%K2%' * 1000) -or
        $expandBlock.D1 -cne '%D2%' -or $expandBlock.D599 -cne 'd') {
        throw "The sign-in environment expanded a reference to itself, stopped a chain early, or grew a cycle: $([IO.File]::ReadAllText($expandOut))"
    }

    # Placement binds to the C# methods for every layout that Fleet uses. A handle of 0 has no property, so nothing moves.
    $workArea = [int[]]@(0, 0, 1000, 800)
    if (([FleetWindow]::TileBounds($workArea, 4, 3) -join ',') -cne '500,400,500,400') { throw 'TileBounds placed the fourth tile wrongly.' }
    # A JobWindows manifest can hold 16 jobs, and each window gets its own tile.
    if (([FleetWindow]::TileBounds($workArea, 6, 5) -join ',') -cne '666,400,334,400') { throw 'TileBounds placed the sixth of 6 tiles wrongly.' }
    if (([FleetWindow]::TileBounds($workArea, 16, 15) -join ',') -cne '750,600,250,200') { throw 'TileBounds placed the last of 16 tiles wrongly.' }
    foreach ($count in 1..16) {
        foreach ($index in 0..($count - 1)) {
            if (Move-FleetWindowToTile 0 'AgentFleet.test.none' $workArea $count $index $false) { throw 'A window without the property was moved.' }
        }
    }
    if (Move-FleetWindowToTile 0 'AgentFleet.test.none' $workArea 1 0 $true) { throw 'A shared window without the property was moved.' }

    # A pending marker of an earlier boot is set aside. One of this boot, one without a boot ID, or an unknown one stays.
    $bootState = Join-Path $tmpRoot 'boot-state'
    [void][IO.Directory]::CreateDirectory($bootState)
    $currentBoot = Get-FleetBootId
    $markerBoots = [ordered]@{ 'job-old' = "earlier-$currentBoot"; 'job-now' = $currentBoot; 'job-legacy' = $null; 'job-unknown' = 'unknown' }
    foreach ($entry in $markerBoots.GetEnumerator()) {
        $marker = [ordered]@{ Id = $entry.Key; Title = "Agent Fleet Jobs | test/$($entry.Key)"; InstanceProperty = "AgentFleet.test.Instance.$($entry.Key)"; WindowProperty = "AgentFleet.test.Window.$($entry.Key)" }
        if ($null -ne $entry.Value) { $marker.BootId = $entry.Value }
        [IO.File]::WriteAllText((Join-Path $bootState "job-$($entry.Key).pending.json"), ($marker | ConvertTo-Json))
    }
    $movedMarkers = @(Move-FleetEarlierBootPendingMarkers $bootState)
    $remaining = @(Get-ChildItem -LiteralPath $bootState -Filter 'job-*.pending.json' -File | ForEach-Object Name | Sort-Object)
    if ($currentBoot -ceq 'unknown') {
        if ($movedMarkers.Count -ne 0 -or $remaining.Count -ne 4) { throw 'A pending marker was set aside although the boot is unknown.' }
    } else {
        if (($movedMarkers -join ',') -cne 'job-old' -or ($remaining -join ',') -cne 'job-job-legacy.pending.json,job-job-now.pending.json,job-job-unknown.pending.json' -or
            @(Get-ChildItem -LiteralPath (Join-Path $bootState 'retired') -Filter 'job-job-old.pending.*.json').Count -ne 1) {
            throw "Earlier-boot markers were not set aside exactly: moved $($movedMarkers -join ','); left $($remaining -join ',')"
        }
    }

    # The launcher waits for the invocation record of each pane before it moves a window, and names the panes that wrote none.
    $paneState = Join-Path $tmpRoot 'pane-state'
    [void][IO.Directory]::CreateDirectory($paneState)
    $paneA = [pscustomobject]@{ Id = 'job-a'; Nonce = 'a' * 32 }
    $paneB = [pscustomobject]@{ Id = 'job-b'; Nonce = 'b' * 32 }
    [IO.File]::WriteAllText((Join-Path $paneState "invocation-$($paneA.Nonce)-1.json"), '{}')
    $stillWaiting = @(Wait-FleetPanesStarted $paneState @($paneA, $paneB) 300)
    if ($stillWaiting.Count -ne 1 -or $stillWaiting[0].Id -cne 'job-b') { throw 'Wait-FleetPanesStarted did not name the pane without an invocation record.' }
    [IO.File]::WriteAllText((Join-Path $paneState "invocation-$($paneB.Nonce)-1.json"), '{}')
    if (@(Wait-FleetPanesStarted $paneState @($paneA, $paneB) 300).Count -ne 0) { throw 'Wait-FleetPanesStarted waited for panes that started.' }
    if ([FleetWindow]::IsResponsive(0)) { throw 'IsResponsive reported a window that does not exist as responsive.' }
    # A window whose thread pumps messages answers. A window whose thread stops pumping is hung, as a frozen Terminal is.
    # Both are message-only windows (parent HWND_MESSAGE): window enumeration skips them, so GetWindowText in this process
    # never waits on the hung one.
    if (-not ('FleetTestWindows' -as [type])) {
        Add-Type -TypeDefinition @"
using System; using System.Threading; using System.Runtime.InteropServices;
public static class FleetTestWindows {
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateWindowEx(int ex, string cls, string title, int style, int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    public static long Live() { return CreateWindowEx(0, "STATIC", "fleet-live", 0, 0, 0, 10, 10, new IntPtr(-3), IntPtr.Zero, IntPtr.Zero, IntPtr.Zero).ToInt64(); }
    public static long Hung() {
        long handle = 0; var ready = new ManualResetEvent(false);
        var thread = new Thread(() => { handle = CreateWindowEx(0, "STATIC", "fleet-hung", 0, 0, 0, 10, 10, new IntPtr(-3), IntPtr.Zero, IntPtr.Zero, IntPtr.Zero).ToInt64(); ready.Set(); Thread.Sleep(Timeout.Infinite); });
        thread.IsBackground = true; thread.Start(); ready.WaitOne(); return handle;
    }
}
"@
    }
    $liveWindow = [FleetTestWindows]::Live()
    $hungWindow = [FleetTestWindows]::Hung()
    if ($liveWindow -eq 0 -or $hungWindow -eq 0) { throw 'The test windows could not be created.' }
    if (-not [FleetWindow]::IsResponsive($liveWindow)) { throw 'IsResponsive reported a window that answers as hung.' }
    if ([FleetWindow]::IsResponsive($hungWindow)) { throw 'IsResponsive reported a window whose thread stopped as responsive.' }
    if (-not [FleetWindow]::Exists($hungWindow)) { throw 'Exists did not find a hung window.' }
    $hungDelay = Get-FleetPaneDelay $hungWindow 20
    if ($hungDelay.Result -cne 'blocked' -or $hungDelay.Message -notmatch 'stopped responding') { throw "A hung window was not reported as frozen: $($hungDelay.Message)" }
    $slowDelay = Get-FleetPaneDelay $liveWindow 20
    if ($slowDelay.Result -cne 'launched' -or -not $slowDelay.Notice -or $slowDelay.Message -notmatch '-Arrange') { throw "A slow pane in a responsive window was not reported as open: $($slowDelay.Message)" }
    # CreateEnvironmentBlock leaves some system values unexpanded; Fleet expands them as Explorer does.
    $signIn = [FleetWindow]::GetSignInEnvironment()
    $unexpanded = @($signIn.GetEnumerator() | Where-Object { $value = $_.Value; @($signIn.Keys | Where-Object { $value -match ('%' + [regex]::Escape($_) + '%') }).Count -gt 0 } | ForEach-Object Key)
    if ($unexpanded.Count -gt 0) { throw "The sign-in environment keeps unexpanded references: $($unexpanded -join ', ')" }
    # A window that closed during the pane wait also fails IsResponsive, but Terminal is not hung, so no Task Manager step.
    $closedDelay = Get-FleetPaneDelay 0 20
    if ($closedDelay.Result -cne 'blocked' -or $closedDelay.Message -notmatch 'closed before its pane started' -or $closedDelay.Message -match 'Task Manager') { throw "A closed window was reported as a hung Terminal: $($closedDelay.Message)" }
    if (@($planSingle.Windows[0].Arguments) -contains '--maximized') { throw 'The SingleWindow command line asks Windows Terminal to maximize while it creates the panes.' }

    # A blocked job names the command that clears it, and a quiet launch lists only the jobs that did not open.
    if ((Get-FleetResetHint 'job-1') -notmatch 'run: agent-fleet -Job job-1 -ResetPending$') { throw 'The reset hint names the wrong command.' }
    if ((Get-FleetResetHint 'job-1' 'work') -notmatch 'run: agent-fleet -Job job-1 -ResetPending -Profile work$') { throw 'The reset hint lacks the profile.' }
    # A blocked recovery names the reset only when that reset can succeed: a pending file that cannot be read blocks the reset too.
    $hintState = Get-FleetStateDirectory $installRoot 'hint'
    [void][IO.Directory]::CreateDirectory($hintState)
    $hintNonce = [Guid]::NewGuid().ToString('n')
    $hintContext = [ordered]@{} + $ctx
    $hintContext.Nonce = $hintNonce
    $hintContext.WindowName = "AgentFleetJob-$lockHash-job-1-$hintNonce"
    $hintContext.Title = "Agent Fleet Job [job-1] | Codex | $lockHash/$hintNonce"
    $hintContextPath = Join-Path $hintState "launch-context-$hintNonce.json"
    [IO.File]::WriteAllText($hintContextPath, ($hintContext | ConvertTo-Json -Depth 6))
    $hintPending = Get-FleetJobStatePath $hintState 'job-1' 'pending'
    [IO.File]::WriteAllText($hintPending, ([ordered]@{
        Id = 'job-1'; Client = 'Codex'; Directory = $workers[0]; GitDirectory = $gitDir; ObservedHead = $head0; NativeExecutable = $stubExe
        InstallationTag = $lockHash; Property = (Get-FleetJobProperty $lockHash 'job-1'); InstanceProperty = "AgentFleet.$lockHash.Instance.$hintNonce"
        WindowName = $hintContext.WindowName; Title = $hintContext.Title; TitleMode = 'Console'; ContextPath = $hintContextPath
    } | ConvertTo-Json))
    $hintManifest = [pscustomobject]@{ Jobs = @([pscustomobject]@{ Id = 'job-1' }) }
    $windowless = (Invoke-FleetJobBatch $hintManifest 'job-1' $false $false $hintState $lockHash $installRoot 'hint').Jobs[0]
    if ($windowless.Result -cne 'blocked' -or $windowless.Message -notmatch 'run: agent-fleet -Job job-1 -ResetPending -Profile hint$') {
        throw "A pending launch without a window did not name the reset: $($windowless.Message)"
    }
    $hintReset = (Invoke-FleetJobBatch $hintManifest 'job-1' $true $false $hintState $lockHash $installRoot 'hint').Jobs[0]
    if ($hintReset.Result -cne 'reset' -or (Test-Path -LiteralPath $hintPending)) { throw "The named reset did not clear the pending launch: $($hintReset.Message)" }
    [IO.File]::WriteAllText($hintPending, '{}')
    $unreadable = (Invoke-FleetJobBatch $hintManifest 'job-1' $false $false $hintState $lockHash $installRoot 'hint').Jobs[0]
    $unreadableReset = (Invoke-FleetJobBatch $hintManifest 'job-1' $true $false $hintState $lockHash $installRoot 'hint').Jobs[0]
    if ($unreadable.Result -cne 'blocked' -or $unreadable.Message -match 'ResetPending' -or $unreadableReset.Result -cne 'blocked') {
        throw "An unreadable pending file named a reset that refuses: $($unreadable.Message)"
    }
    $noticeText = Format-FleetLaunchNotice ([pscustomobject]@{ Result = 'partial'; Jobs = @(
        [pscustomobject]@{ Id = 'job-1'; Result = 'blocked'; Message = 'Blocked here.' },
        [pscustomobject]@{ Id = 'job-2'; Result = 'launched'; Message = 'Opened.' }) })
    if ($noticeText -notmatch 'job-1: Blocked here\.' -or $noticeText -match 'job-2') { throw "The launch notice lists the wrong jobs: $noticeText" }
    $profileNotice = Format-FleetLaunchNotice ([pscustomobject]@{ Result = 'partial'; Jobs = @([pscustomobject]@{ Id = 'job-1'; Result = 'blocked'; Message = 'x' }) }) 'work'
    if ($profileNotice -notmatch 'agent-fleet -Status -Profile work') { throw 'The launch notice of a profile names the default status command.' }

    # An update waits only for a pending launch that can still run: one of this boot, one whose boot is unknown, one without
    # a boot record, and one that cannot be read. A marker of an earlier boot does not hold it back. Only a marker that
    # parses is cleared by -ResetPending, so only such a marker gets the command.
    $updateRoot = Join-Path $tmpRoot 'update-root'
    $updateState = Join-Path $updateRoot 'state'
    $updateProfileState = Join-Path $updateRoot 'profiles\work\state'
    [void][IO.Directory]::CreateDirectory($updateState)
    [void][IO.Directory]::CreateDirectory($updateProfileState)
    [IO.File]::WriteAllText((Join-Path $updateRoot 'manifest.json'), '{}')
    [IO.File]::WriteAllText((Join-Path $updateRoot 'profiles\work\manifest.json'), '{}')
    # Without a readable boot of this machine, no marker can be shown to come from an earlier boot.
    $bootKnown = $currentBoot -cne 'unknown'
    if ($bootKnown) {
        [IO.File]::WriteAllText((Join-Path $updateState 'job-job-1.pending.json'), (@{ Id = 'job-1'; BootId = "earlier-$currentBoot" } | ConvertTo-Json))
        [IO.File]::WriteAllText((Join-Path $updateProfileState 'job-job-1.pending.json'), (@{ Id = 'job-1'; BootId = "earlier-$currentBoot" } | ConvertTo-Json))
        if (@(Get-FleetLivePendingLaunch $updateRoot).Count -ne 0) { throw 'A pending launch of an earlier boot held back the update.' }
    }
    [IO.File]::WriteAllText((Join-Path $updateProfileState 'job-job-2.pending.json'), (@{ Id = 'job-2' } | ConvertTo-Json))
    $livePending = @(Get-FleetLivePendingLaunch $updateRoot)
    if ($livePending.Count -ne 1 -or $livePending[0].Profile -cne 'work' -or $livePending[0].JobId -cne 'job-2' -or -not $livePending[0].Resettable) {
        throw "A pending launch of a profile without a boot record did not hold back the update: $($livePending | ConvertTo-Json -Compress)"
    }
    Remove-Item -LiteralPath (Join-Path $updateProfileState 'job-job-2.pending.json')
    [IO.File]::WriteAllText((Join-Path $updateState 'job-job-2.pending.json'), (@{ Id = 'job-2'; BootId = $(if ($bootKnown) { $currentBoot } else { 'unknown' }) } | ConvertTo-Json))
    [IO.File]::WriteAllText((Join-Path $updateState 'job-job-3.pending.json'), (@{ Id = 'job-3'; BootId = 'unknown' } | ConvertTo-Json))
    [IO.File]::WriteAllText((Join-Path $updateState 'job-job-4.pending.json'), 'not json')
    [IO.File]::WriteAllText((Join-Path $updateState 'job-job-5.pending.json'), '"text"')
    [IO.File]::WriteAllText((Join-Path $updateState 'job-X.pending.json'), '{}')
    [void][IO.Directory]::CreateDirectory((Join-Path $updateRoot 'profiles\Bad\state'))
    [IO.File]::WriteAllText((Join-Path $updateRoot 'profiles\Bad\manifest.json'), '{}')
    [IO.File]::WriteAllText((Join-Path $updateRoot 'profiles\Bad\state\job-job-6.pending.json'), '{}')
    $livePending = @(Get-FleetLivePendingLaunch $updateRoot | Sort-Object -Property JobId)
    $liveShape = ($livePending | ForEach-Object { "$($_.Profile)/$($_.JobId)/$($_.Resettable)" }) -join ' '
    if ($liveShape -cne '//False /job-2/True /job-3/True /job-4/False /job-5/False Bad/job-6/False') {
        throw "Pending launches of this boot, of an unknown boot, or that cannot be read did not hold back the update as expected: $liveShape"
    }
    # The message of a deferred update names the command that clears each launch with the file to delete if it refuses,
    # and only the file when no command can clear it.
    $deferredMessage = Format-FleetDeferredUpdateMessage @(
        [pscustomobject]@{ Profile = ''; JobId = 'job-2'; Path = 'C:\i\state\job-job-2.pending.json'; Resettable = $true },
        [pscustomobject]@{ Profile = 'work'; JobId = 'job-1'; Path = 'C:\i\profiles\work\state\job-job-1.pending.json'; Resettable = $true },
        [pscustomobject]@{ Profile = 'gone'; JobId = 'job-1'; Path = 'C:\i\profiles\gone\state\job-job-1.pending.json'; Resettable = $false })
    $expectedDeferred = 'Fleet update waits for pending launches to finish. When no window or client of a launch is still running, clear it: ' +
        'agent-fleet -Job job-2 -ResetPending, or if that refuses for a reason other than an open window, delete "C:\i\state\job-job-2.pending.json"; ' +
        'agent-fleet -Job job-1 -ResetPending -Profile work, or if that refuses for a reason other than an open window, delete "C:\i\profiles\work\state\job-job-1.pending.json"; ' +
        'delete "C:\i\profiles\gone\state\job-job-1.pending.json".'
    if ($deferredMessage -cne $expectedDeferred) { throw "The deferred update message is wrong: $deferredMessage" }
    # A state folder that cannot be listed stops the check with a message that names it, because a marker in it can be live.
    # Each error of a folder that cannot be listed is marked, so that the update check defers on it.
    $deniedState = Join-Path $tmpRoot 'update-denied\profiles\locked\state'
    [void][IO.Directory]::CreateDirectory($deniedState)
    $deniedSid = '*' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls.exe $deniedState /deny "${deniedSid}:(RD)" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'icacls could not deny the listing of the test state folder.' }
    try {
        $deniedMessage = ''
        try { [void](Get-FleetLivePendingLaunch (Join-Path $tmpRoot 'update-denied')) } catch { $deniedMessage = $_.Exception.Message; if (-not $_.Exception.Data['FleetStateUnreadable']) { $deniedMessage = "Not marked FleetStateUnreadable: $deniedMessage" } }
        if (-not $deniedMessage.StartsWith("Fleet cannot read the launch state in $deniedState, so it cannot tell whether a launch is still running:", [StringComparison]::Ordinal)) {
            throw "A state folder that cannot be listed did not stop the check with its name: '$deniedMessage'"
        }
    } finally {
        & icacls.exe $deniedState /remove:d $deniedSid | Out-Null
    }
    # When the attributes of a state or profiles folder cannot be read either, Test-Path cannot tell it from a missing
    # folder, so only an error of the listing itself names the folder. The message holds the error without the wrapper of
    # PowerShell. A file in place of the folder is skipped, as a missing folder is.
    foreach ($hidden in @(
        @{ Root = 'update-hidden-state'; Parent = 'profiles\locked'; Folder = 'profiles\locked\state'; Prefix = 'Fleet cannot read the launch state in {0}, so it cannot tell whether a launch is still running: ' },
        @{ Root = 'update-hidden-profiles'; Parent = ''; Folder = 'profiles'; Prefix = 'Fleet cannot read the profiles folder {0}, so it cannot tell whether a launch is still running there: ' })) {
        $hiddenRoot = Join-Path $tmpRoot $hidden.Root
        $hiddenParent = if ($hidden.Parent) { Join-Path $hiddenRoot $hidden.Parent } else { $hiddenRoot }
        $hiddenFolder = Join-Path $hiddenRoot $hidden.Folder
        [void][IO.Directory]::CreateDirectory($hiddenFolder)
        try {
            & icacls.exe $hiddenFolder /deny "${deniedSid}:(RA)" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "icacls could not deny the attributes of $hiddenFolder." }
            & icacls.exe $hiddenParent /deny "${deniedSid}:(RD)" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "icacls could not deny the listing of $hiddenParent." }
            $deniedMessage = ''
            try { [void](Get-FleetLivePendingLaunch $hiddenRoot) } catch { $deniedMessage = $_.Exception.Message; if (-not $_.Exception.Data['FleetStateUnreadable']) { $deniedMessage = "Not marked FleetStateUnreadable: $deniedMessage" } }
            if (-not $deniedMessage.StartsWith(($hidden.Prefix -f $hiddenFolder), [StringComparison]::Ordinal) -or $deniedMessage.Contains('Exception calling')) {
                throw "A folder whose attributes cannot be read did not stop the check with its name: '$deniedMessage'"
            }
        } finally {
            & icacls.exe $hiddenParent /remove:d $deniedSid | Out-Null
            & icacls.exe $hiddenFolder /remove:d $deniedSid | Out-Null
        }
    }
    $fileRoot = Join-Path $tmpRoot 'update-file-folders'
    [void][IO.Directory]::CreateDirectory($fileRoot)
    [IO.File]::WriteAllText((Join-Path $fileRoot 'state'), 'x')
    [IO.File]::WriteAllText((Join-Path $fileRoot 'profiles'), 'x')
    if (@(Get-FleetLivePendingLaunch $fileRoot).Count -ne 0) { throw 'A file named state or profiles held back the update.' }
    # A marker that its launch removed after the listing holds nothing back. A link to a missing file is listed and then
    # cannot be found, as such a marker is. Making the link needs an elevated shell or Developer Mode.
    $goneRoot = Join-Path $tmpRoot 'update-gone-marker'
    $goneState = Join-Path $goneRoot 'state'
    [void][IO.Directory]::CreateDirectory($goneState)
    $goneLinked = try { [void](New-Item -ItemType SymbolicLink -Path (Join-Path $goneState 'job-job-1.pending.json') -Target (Join-Path $goneRoot 'missing.json') -ErrorAction Stop); $true } catch { $false }
    if ($goneLinked) {
        if (@([IO.DirectoryInfo]::new($goneState).GetFiles('job-*.pending.json')).Count -ne 1) { throw 'The link that stands for a removed marker was not listed.' }
        $goneLive = @(Get-FleetLivePendingLaunch $goneRoot)
        if ($goneLive.Count -ne 0) { throw "A marker that was removed after the listing held back the update: $($goneLive | ConvertTo-Json -Compress)" }
    } else {
        Write-Output 'SKIP: F6-4: this account cannot make a symbolic link, so a marker removed after the listing is not tested here.'
    }
    $deniedProfiles = Join-Path $tmpRoot 'update-denied-profiles\profiles'
    [void][IO.Directory]::CreateDirectory($deniedProfiles)
    & icacls.exe $deniedProfiles /deny "${deniedSid}:(RD)" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'icacls could not deny the listing of the test profiles folder.' }
    try {
        $deniedMessage = ''
        try { [void](Get-FleetLivePendingLaunch (Join-Path $tmpRoot 'update-denied-profiles')) } catch { $deniedMessage = $_.Exception.Message; if (-not $_.Exception.Data['FleetStateUnreadable']) { $deniedMessage = "Not marked FleetStateUnreadable: $deniedMessage" } }
        if (-not $deniedMessage.StartsWith("Fleet cannot read the profiles folder $deniedProfiles, so it cannot tell whether a launch is still running there:", [StringComparison]::Ordinal)) {
            throw "A profiles folder that cannot be listed did not stop the check with its name: '$deniedMessage'"
        }
    } finally {
        & icacls.exe $deniedProfiles /remove:d $deniedSid | Out-Null
    }
    Write-Output 'PASS: Terminal arguments and sign-in environment, command-line quoting, FleetWindow call shapes, placement, earlier-boot markers, and recovery text.'

    # Remove-FleetWorktree guards: main repo, configured job, CWD, dirty tree, unmerged commit.
    foreach ($refusalTarget in @($gitRepo, $workers[0])) {
        $refused = $false
        try { [void](Remove-FleetWorktree -Path $refusalTarget -InstallRoot $installRoot) } catch { $refused = $true }
        if (-not $refused) { throw "Remove-FleetWorktree did not refuse protected path: $refusalTarget" }
    }

    Push-Location $wtFree
    try {
        $cwdRefused = $false
        try { [void](Remove-FleetWorktree -Path $wtFree -InstallRoot $installRoot) } catch { if ($_.Exception.Message -match 'current working directory') { $cwdRefused = $true } }
        if (-not $cwdRefused) { throw 'Remove-FleetWorktree did not refuse CWD.' }
    } finally { Pop-Location }

    [IO.File]::WriteAllText((Join-Path $wtFree 'dirty.txt'), 'd')
    $dirtyRefused = $false
    try { [void](Remove-FleetWorktree -Path $wtFree -InstallRoot $installRoot) } catch { if ($_.Exception.Message -match 'uncommitted changes') { $dirtyRefused = $true } }
    if (-not $dirtyRefused) { throw 'Remove-FleetWorktree did not refuse dirty worktree.' }
    Remove-Item -LiteralPath (Join-Path $wtFree 'dirty.txt')

    & git -C $wtFree -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m 'unmerged'
    $unmergedRefused = $false
    try { [void](Remove-FleetWorktree -Path $wtFree -InstallRoot $installRoot) } catch { if ($_.Exception.Message -match 'not merged') { $unmergedRefused = $true } }
    if (-not $unmergedRefused) { throw 'Remove-FleetWorktree did not refuse unmerged worktree.' }

    # Clean merged worktree: -DryRun keeps it, normal removal deletes it (even after locking).
    $wtClean = Join-Path $tmpRoot 'wt-clean-ok'
    $null = New-FleetWorktree -Repository $gitRepo -Path $wtClean -BaseRef HEAD -Branch 'feat/clean-ok' -Lock
    $dryRes = Remove-FleetWorktree -Path $wtClean -InstallRoot $installRoot -DryRun
    if ($dryRes.Result -cne 'dry-run' -or -not $dryRes.Locked -or -not (Test-Path -LiteralPath $wtClean)) {
        throw 'Remove-FleetWorktree -DryRun mutated disk or missed lock.'
    }
    $remRes = Remove-FleetWorktree -Path $wtClean -InstallRoot $installRoot
    if ($remRes.Result -cne 'removed' -or -not $remRes.WasLocked -or (Test-Path -LiteralPath $wtClean)) {
        throw 'Remove-FleetWorktree did not unlock and remove clean worktree.'
    }
    Write-Output 'PASS: Invoke-FleetOpenTab and Remove-FleetWorktree 7 safety guards.'

    # 9. -Profile isolation and -Status -Watch (-MaxIterations 1) + install.ps1 SHA-256 verification.
    $profState = Get-FleetStateDirectory $installRoot 'work'
    [void][IO.Directory]::CreateDirectory($profState)
    [IO.File]::WriteAllText((Get-FleetManifestPath $installRoot 'work'), ($manifest | ConvertTo-Json -Depth 7))
    Copy-Item -LiteralPath (Join-Path $runtimeRoot 'Fleet.ps1') -Destination $installRoot -Force
    foreach ($f in @('Fleet.ps1','FleetJobs.ps1','FleetDispatch.ps1','FleetSources.ps1','FleetUpdate.ps1','FleetWindow.cs','Open-Fleet.ps1','FleetNotifyInstall.ps1')) {
        Copy-Item -LiteralPath (Join-Path $runtimeRoot $f) -Destination $installRoot -Force
    }
    $watchOut = (& $pwshExe -NoLogo -NoProfile -File (Join-Path $installRoot 'Fleet.ps1') -InstallRoot $installRoot -Profile 'work' -Status -Watch -MaxIterations 1 2>&1) | Out-String
    if ($watchOut -notmatch 'profile: work' -or $watchOut -notmatch 'job-1') {
        throw "Status -Watch -Profile output unexpected: $watchOut"
    }
    $statusNotify = & $pwshExe -NoLogo -NoProfile -File (Join-Path $installRoot 'Fleet.ps1') -InstallRoot $installRoot -Status -InstallNotifications 2>&1
    if ($LASTEXITCODE -eq 0) { throw 'Fleet.ps1 accepted -Status with -InstallNotifications.' }

    # Test install.ps1 SHA-256 verification + tamper rejection offline.
    . (Join-Path $repoRoot 'install.ps1')
    $bootStageGood = Join-Path $tmpRoot 'boot-good'
    [void][IO.Directory]::CreateDirectory($bootStageGood)
    $relJsonPath = Join-Path $repoRoot 'release.json'
    function Invoke-FleetBootstrapFetch([string]$Uri, [string]$Accept) {
        if ($Uri -like '*/commits/main') { return (@{ sha = ('d' * 40) } | ConvertTo-Json) }
        if ($Uri -like '*/contents/release.json?*') { return Get-Content -LiteralPath $relJsonPath -Raw }
        if ($Uri -like '*/contents/Install-AgentFleet.ps1?*') { return Get-Content -LiteralPath (Join-Path $repoRoot 'Install-AgentFleet.ps1') -Raw }
        $relName = [IO.Path]::GetFileName(($Uri -split '\?')[0])
        return Get-Content -LiteralPath (Join-Path $runtimeRoot $relName) -Raw
    }
    $bootRes = Invoke-FleetRemoteBootstrap -Repo 'fergeley/agent-fleet' -Branch 'main' -StageRoot $bootStageGood -RunInstaller:$false
    $bootRelease = Get-Content -LiteralPath $relJsonPath -Raw | ConvertFrom-Json
    if ($bootRes.Result -cne 'staged' -or $bootRes.Version -cne $bootRelease.Version) { throw 'install.ps1 valid verification failed.' }
    foreach ($file in $bootRelease.Files.PSObject.Properties.Name) {
        if (-not (Test-Path -LiteralPath (Join-Path $bootStageGood "runtime/$file") -PathType Leaf)) {
            throw "install.ps1 did not stage $file."
        }
    }

    function Invoke-FleetBootstrapFetch([string]$Uri, [string]$Accept) {
        if ($Uri -like '*/commits/main') { return (@{ sha = ('d' * 40) } | ConvertTo-Json) }
        if ($Uri -like '*/contents/release.json?*') { return Get-Content -LiteralPath $relJsonPath -Raw }
        if ($Uri -like '*/contents/Install-AgentFleet.ps1?*') { return Get-Content -LiteralPath (Join-Path $repoRoot 'Install-AgentFleet.ps1') -Raw }
        $relName = [IO.Path]::GetFileName(($Uri -split '\?')[0])
        if ($relName -ceq 'Fleet.ps1') { return '# tampered!' }
        return Get-Content -LiteralPath (Join-Path $runtimeRoot $relName) -Raw
    }
    $bootStageBad = Join-Path $tmpRoot 'boot-bad'
    [void][IO.Directory]::CreateDirectory($bootStageBad)
    $tamperRejected = $false
    try { [void](Invoke-FleetRemoteBootstrap -Repo 'fergeley/agent-fleet' -Branch 'main' -StageRoot $bootStageBad -RunInstaller:$false) } catch { if ($_.Exception.Message -match 'SHA-256 verification failed') { $tamperRejected = $true } }
    if (-not $tamperRejected) { throw 'install.ps1 accepted a tampered file.' }
    Write-Output 'PASS: -Profile watch mode and install.ps1 SHA-256 verification / tamper rejection.'

    # P9: install.ps1 reads each value as a whole. A final line break passes an expression that ends with $ and not with \z, and
    # would reach the URL (the repository and the branch) or the file that Fleet writes (the version, the file name and the digest).
    foreach ($bootCase in @(
        @{ Repo = "fergeley/agent-fleet`n"; Branch = 'main'; Message = 'Invalid repository slug' },
        @{ Repo = 'fergeley/agent-fleet'; Branch = "main`n"; Message = 'Invalid branch name' })) {
        $bootRefused = ''
        try { [void](Invoke-FleetRemoteBootstrap -Repo $bootCase.Repo -Branch $bootCase.Branch -StageRoot $bootStageBad -RunInstaller:$false) } catch { $bootRefused = $_.Exception.Message }
        if ($bootRefused -notmatch $bootCase.Message) { throw "P9: install.ps1 did not refuse '$($bootCase.Message)' for a final line break: '$bootRefused'" }
    }
    $bootRelText = ''
    function Invoke-FleetBootstrapFetch([string]$Uri, [string]$Accept) {
        if ($Uri -like '*/commits/main') { return (@{ sha = ('d' * 40) } | ConvertTo-Json) }
        if ($Uri -like '*/contents/release.json?*') { return $bootRelText }
        return '# placeholder'
    }
    foreach ($bootCase in @(
        @{ Mutate = { param($release) $release.Version = "$($release.Version)`n" }; Message = 'Invalid release version' },
        @{ Mutate = { param($release) $name = @($release.Files.Keys)[0]; $release.Files[$name] = "$($release.Files[$name])`n" }; Message = 'Invalid digest format' },
        @{ Mutate = $null; Message = 'Invalid release file name' })) {
        $bootRelease = Get-Content -LiteralPath $relJsonPath -Raw | ConvertFrom-Json -AsHashtable
        if ($bootCase.Mutate) { & $bootCase.Mutate $bootRelease }
        $bootRelText = $bootRelease | ConvertTo-Json -Depth 5
        # The first file name is checked before any other, and release.json lists Fleet.ps1 first, so the text of the file is edited.
        if (-not $bootCase.Mutate) { $bootRelText = (Get-Content -LiteralPath $relJsonPath -Raw).Replace('"Fleet.ps1":', '"Fleet.ps1\n":') }
        $bootRefused = ''
        try { [void](Invoke-FleetRemoteBootstrap -Repo 'fergeley/agent-fleet' -Branch 'main' -StageRoot $bootStageBad -RunInstaller:$false) } catch { $bootRefused = $_.Exception.Message }
        if ($bootRefused -notmatch $bootCase.Message) { throw "P9: install.ps1 did not refuse '$($bootCase.Message)' for a final line break: '$bootRefused'" }
    }
    # Update-ReleaseManifest.ps1 reads the version as a whole as well. It runs in a copy, so that a version that gets through
    # cannot rewrite the release.json of this checkout.
    $relCopy = Join-Path $tmpRoot 'release-copy'
    [void][IO.Directory]::CreateDirectory($relCopy)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'Update-ReleaseManifest.ps1') -Destination $relCopy
    Copy-Item -LiteralPath $runtimeRoot -Destination (Join-Path $relCopy 'runtime') -Recurse
    foreach ($badVersion in @("2.4.0`n", "1$([char]0x0662).0.0", '2.4', '01.0.0')) {
        $relOut = (& $pwshExe -NoLogo -NoProfile -File (Join-Path $relCopy 'Update-ReleaseManifest.ps1') -Version $badVersion 2>&1) | Out-String
        if ($LASTEXITCODE -eq 0 -or $relOut -notmatch 'release version is invalid' -or (Test-Path -LiteralPath (Join-Path $relCopy 'release.json'))) {
            throw "P9: Update-ReleaseManifest.ps1 accepted the version '$($badVersion -replace "`n", '<LF>')' (exit $LASTEXITCODE): $relOut"
        }
    }
    $null = & $pwshExe -NoLogo -NoProfile -File (Join-Path $relCopy 'Update-ReleaseManifest.ps1') -Version '12.0.3' 2>&1
    if ($LASTEXITCODE -ne 0 -or (Get-Content -LiteralPath (Join-Path $relCopy 'release.json') -Raw | ConvertFrom-Json).Version -cne '12.0.3') { throw 'P9: Update-ReleaseManifest.ps1 refused a version that is valid.' }
    # \d reads a digit of any script, so a version such as 2.4<ARABIC-INDIC DIGIT FOUR>.0 passed the check of the runtime that reads release.json.
    $asciiRelease = Join-Path $tmpRoot 'release-ascii.json'
    [IO.File]::WriteAllText($asciiRelease, (Get-Content -LiteralPath (Join-Path $relCopy 'release.json') -Raw).Replace('"Version": "12.0.3"', "`"Version`": `"12.0$([char]0x0664).3`""))
    $asciiRefused = ''
    try { [void](Read-FleetRelease $asciiRelease) } catch { $asciiRefused = $_.Exception.Message }
    if ($asciiRefused -cne 'The Fleet release version is invalid.') { throw "P9: Read-FleetRelease accepted a version with a digit that is not ASCII: '$asciiRefused'" }
    Write-Output 'PASS: P9 install.ps1 and Update-ReleaseManifest.ps1 read a repository, branch, version, file name and digest as a whole.'

    # 10. The launch selector, the saved launch preferences, and the optional headless ollama serve.
    # The stub in serve mode stands in for ollama serve. Every serve run is stopped in the finally block below, and no test
    # uses the real port 11434.
    function New-TestLaunchManifest([object[]]$Jobs, [string]$OllamaPath, [int]$Port) {
        $launchManifest = [ordered]@{
            DefaultMode = 'Jobs'; PowerShell = $pwshExe; Terminal = $stubExe; Codex = $stubExe; Claude = $stubExe
            Antigravity = $stubExe; OpenCode = $stubExe; Jobs = $Jobs
        }
        if ($OllamaPath) {
            $launchManifest.Ollama = $OllamaPath
            $launchManifest.OllamaEnv = @{ OLLAMA_HOST = "127.0.0.1:$Port" }
        }
        $launchManifest
    }
    function New-TestAnswer([hashtable]$Jobs, [bool]$Ollama, [bool]$DontAskAgain) {
        [pscustomobject]@{ Jobs = $Jobs; Ollama = $Ollama; DontAskAgain = $DontAskAgain }
    }
    # The one selector scriptblock reads only global variables, so that it behaves the same when Start-Fleet and Fleet.ps1
    # call it. Answer $null is a Cancel.
    function Set-TestSelector($Answer, [string]$Throw = '') {
        $global:FleetTestSelector = @{ Calls = 0; Model = $null; Answer = $Answer; Before = $null; Throw = $Throw }
    }
    $testSelector = {
        param($model)
        $record = $global:FleetTestSelector
        $record.Calls++
        $record.Model = $model
        if ($record.Before) { & $record.Before }
        if ($record.Throw) { throw $record.Throw }
        $record.Answer
    }
    # ConvertFrom-FleetManifestJson keeps SavedAtUtc a string, so that its text can be checked.
    function Read-TestPreferences([string]$Path) { ConvertFrom-FleetManifestJson ([IO.File]::ReadAllText($Path)) }
    function Invoke-TestStartFleet([string]$StartCommand, [hashtable]$Arguments) {
        $global:LASTEXITCODE = 0
        $everything = @(& $StartCommand @Arguments *>&1)
        [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Text = ($everything | Where-Object { $_ -is [string] } | Out-String)
            Other = ($everything | Where-Object { $_ -isnot [string] } | Out-String)
        }
    }
    # Runs Start-Fleet -Quiet in a child shell where the popups are recorded instead of shown. Notice is the text of the popup,
    # whether Start-Fleet shows it or Fleet.ps1 hands it to a separate process.
    $quietScript = Join-Path $tmpRoot 'quiet-popup.ps1'
    [IO.File]::WriteAllLines($quietScript, @(
        'param([string]$StartCommand, [string]$Record, [switch]$Select)',
        '$global:PopupRecord = $Record',
        '# Stand in for the process and the window that show a popup, so that none opens.',
        'function Start-Process { param($FilePath, $ArgumentList, $WindowStyle) [IO.File]::WriteAllText($global:PopupRecord, [string]$ArgumentList) }',
        'function New-Object {',
        '    param([string]$ComObject)',
        '    $popup = [pscustomobject]@{}',
        '    $popup | Add-Member -MemberType ScriptMethod -Name Popup -Value { param($Text) [IO.File]::WriteAllText("$($global:PopupRecord).popup", [string]$Text); 0 }',
        '    $popup',
        '}',
        '$options = @{ Quiet = $true; NoUpdate = $true }',
        'if ($Select) { $options.Select = $true }',
        '& $StartCommand @options',
        'exit $LASTEXITCODE'))
    function Invoke-TestQuietStart([string]$StartCommand, [switch]$Select) {
        $record = Join-Path $tmpRoot 'quiet-popup.txt'
        foreach ($file in @($record, "$record.popup")) { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file } }
        $arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $quietScript, $StartCommand, $record)
        if ($Select) { $arguments += '-Select' }
        $output = & $pwshExe @arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
        $notice = ''
        if (Test-Path -LiteralPath "$record.popup") {
            $notice = [IO.File]::ReadAllText("$record.popup")
        } elseif (Test-Path -LiteralPath $record) {
            $command = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String(([IO.File]::ReadAllText($record) -split ' ')[-1]))
            $notice = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([regex]::Match($command, "FromBase64String\('([^']+)'\)").Groups[1].Value))
        }
        [pscustomobject]@{ ExitCode = $code; Notice = $notice; Output = $output }
    }
    function ConvertFrom-TestJsonOutput([string]$Text) {
        $first = $Text.IndexOf('{')
        $last = $Text.LastIndexOf('}')
        if ($first -lt 0 -or $last -le $first) { throw "The output holds no JSON object: $Text" }
        $Text.Substring($first, $last - $first + 1) | ConvertFrom-Json
    }

    # tests/fleet-messages.json holds the exact messages that the Windows and Unix launchers share. The platform values are
    # substituted first, then the values of the call, as the file's rules say.
    $fleetMessages = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fleet-messages.json') -Raw | ConvertFrom-Json
    function Get-TestMessage([string]$Key, [hashtable]$Values = @{}) {
        $text = [string]$fleetMessages.messages.$Key
        if (-not $text) { throw "tests/fleet-messages.json has no message '$Key'." }
        foreach ($name in @('logSuffix', 'prog', 'select')) { $text = $text.Replace("{$name}", [string]$fleetMessages.platform.windows.$name) }
        foreach ($name in $Values.Keys) { $text = $text.Replace("{$name}", [string]$Values[$name]) }
        $text
    }
    # A check of the parity section: a failure is listed and the section goes on, so that one run shows every difference.
    $parityFailures = [Collections.Generic.List[string]]::new()
    function Test-Parity([string]$Name, [scriptblock]$Check) {
        try { & $Check } catch {
            $parityFailures.Add($Name)
            Write-Output "FAIL: $Name -> $($_.Exception.Message)"
        }
    }

    $olJobs = @(
        @{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0] },
        @{ Id = 'job-2'; Client = 'Claude'; Directory = $workers[1]; Tab = 'ops' },
        @{ Id = 'job-3'; Client = 'OpenCode'; Directory = $workers[2] }
    )
    $oldOllamaHost = [Environment]::GetEnvironmentVariable('OLLAMA_HOST', 'Process')
    $global:FleetTestSelector = @{ Calls = 0; Model = $null; Answer = $null; Before = $null; Throw = '' }
    try {
        # 10a. Saved launch preferences: first-run prompt, Do not ask again, -Select, Cancel, no prompt without a desktop.
        $olRoot = Join-Path $tmpRoot 'prefs-install'
        [void][IO.Directory]::CreateDirectory((Join-Path $olRoot 'state'))
        $olManifest = New-TestLaunchManifest $olJobs $stubExe (Get-TestFreePort)
        [IO.File]::WriteAllText((Join-Path $olRoot 'manifest.json'), ($olManifest | ConvertTo-Json -Depth 7))
        $olPrefs = Get-FleetLaunchPreferencesPath $olRoot
        if ($olPrefs -cne (Join-Path $olRoot 'launch-preferences.json') -or
            (Get-FleetLaunchPreferencesPath $olRoot 'work') -cne (Join-Path (Join-Path (Join-Path $olRoot 'profiles') 'work') 'launch-preferences.json')) {
            throw "The launch preferences path is wrong: $olPrefs"
        }

        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $false; 'job-3' = $true } $true $false)
        $olResult = Invoke-FleetLaunchSelection $olManifest $olRoot '' $false $true $testSelector
        if ($global:FleetTestSelector.Calls -ne 1 -or $olResult.Result -cne 'launch' -or -not $olResult.Prompted -or $olResult.Reason -cne 'selected') {
            throw "The first launch did not ask once and launch: calls $($global:FleetTestSelector.Calls), $($olResult | ConvertTo-Json -Compress)"
        }
        $olModel = $global:FleetTestSelector.Model
        if ((@($olModel.Jobs | ForEach-Object Id) -join ',') -cne 'job-1,job-2,job-3' -or
            (@($olModel.Jobs | ForEach-Object Client) -join ',') -cne 'Codex,Claude,OpenCode' -or
            (@($olModel.Jobs | ForEach-Object Tab) -join ',') -cne 'fleet,ops,fleet' -or
            @($olModel.Jobs | Where-Object { -not $_.Checked }).Count -ne 0) {
            throw "The first-run model did not list every job with its client and tab, all checked: $($olModel.Jobs | ConvertTo-Json -Compress)"
        }
        if (-not $olModel.Ollama.Available -or $olModel.Ollama.Checked -or $olModel.Ollama.Path -cne $stubExe -or $olModel.DontAskAgain) {
            throw "The first-run model shows the wrong ollama or remember state: $($olModel | ConvertTo-Json -Compress -Depth 4)"
        }
        $olSaved = Read-TestPreferences $olPrefs
        if ($olSaved.SchemaVersion -ne 1 -or $olSaved.DontAskAgain -ne $false -or $olSaved.Jobs.'job-1' -ne $true -or $olSaved.Jobs.'job-2' -ne $false -or
            $olSaved.Jobs.'job-3' -ne $true -or $olSaved.Services.Ollama -ne $true -or $olSaved.SavedAtUtc -cnotmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{7}Z$') {
            throw "The saved preferences do not hold the answer: $($olSaved | ConvertTo-Json -Compress -Depth 4)"
        }

        # Do not ask again: the next call keeps the choice and does not call the selector.
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $false; 'job-3' = $true } $true $true)
        [void](Invoke-FleetLaunchSelection $olManifest $olRoot '' $false $true $testSelector)
        if ($global:FleetTestSelector.Calls -ne 1 -or (Read-TestPreferences $olPrefs).DontAskAgain -ne $true) { throw 'Do not ask again was not saved.' }
        $olRemembered = [IO.File]::ReadAllText($olPrefs)
        Set-TestSelector $null
        $olResult = Invoke-FleetLaunchSelection $olManifest $olRoot '' $false $true $testSelector
        if ($global:FleetTestSelector.Calls -ne 0 -or $olResult.Result -cne 'launch' -or $olResult.Prompted -or $olResult.Reason -cne 'remembered' -or
            [IO.File]::ReadAllText($olPrefs) -cne $olRemembered) {
            throw "A remembered choice asked again or changed the file: calls $($global:FleetTestSelector.Calls), $($olResult | ConvertTo-Json -Compress)"
        }

        # -Select shows the selector although the choice is remembered, with the remembered state, so that it can be cleared.
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $false; 'job-3' = $true } $true $false)
        $olResult = Invoke-FleetLaunchSelection $olManifest $olRoot '' $true $true $testSelector
        $olModel = $global:FleetTestSelector.Model
        if ($global:FleetTestSelector.Calls -ne 1 -or $olResult.Reason -cne 'selected' -or -not $olModel.DontAskAgain -or -not $olModel.Ollama.Checked -or
            (@($olModel.Jobs | Where-Object Checked | ForEach-Object Id) -join ',') -cne 'job-1,job-3') {
            throw "-Select did not show the remembered choice: calls $($global:FleetTestSelector.Calls), $($olModel | ConvertTo-Json -Compress -Depth 4)"
        }
        if ((Read-TestPreferences $olPrefs).DontAskAgain -ne $false) { throw 'Clearing Do not ask again was not saved.' }
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $false; 'job-3' = $true } $true $false)
        [void](Invoke-FleetLaunchSelection $olManifest $olRoot '' $false $true $testSelector)
        if ($global:FleetTestSelector.Calls -ne 1) { throw 'The launch did not ask again after Do not ask again was cleared.' }

        # Cancel saves nothing.
        $olBeforeCancel = [IO.File]::ReadAllText($olPrefs)
        Set-TestSelector $null
        $olResult = Invoke-FleetLaunchSelection $olManifest $olRoot '' $false $true $testSelector
        if ($olResult.Result -cne 'cancel' -or -not $olResult.Prompted -or $global:FleetTestSelector.Calls -ne 1 -or [IO.File]::ReadAllText($olPrefs) -cne $olBeforeCancel) {
            throw "Cancel did not leave the preferences unchanged: $($olResult | ConvertTo-Json -Compress)"
        }

        # Without a desktop session nothing is asked, and -Select fails instead of waiting for a window.
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $false } $false $true)
        $olResult = Invoke-FleetLaunchSelection $olManifest $olRoot '' $false $false $testSelector
        if ($global:FleetTestSelector.Calls -ne 0 -or $olResult.Result -cne 'launch' -or $olResult.Prompted -or $olResult.Reason -cne 'non-interactive' -or
            [IO.File]::ReadAllText($olPrefs) -cne $olBeforeCancel) {
            throw "A non-interactive launch asked or changed the preferences: calls $($global:FleetTestSelector.Calls), $($olResult | ConvertTo-Json -Compress)"
        }
        # A11: -Select without an interactive session is an error result, not an exception, so that Start-Fleet can exit 2 without a stack trace.
        $olForced = Invoke-FleetLaunchSelection $olManifest $olRoot '' $true $false $testSelector
        if ($olForced.Result -cne 'error' -or $olForced.Reason -cne 'not-interactive' -or $olForced.Prompted -or $olForced.Message -cne '-Select needs an interactive desktop session.' -or
            $global:FleetTestSelector.Calls -ne 0 -or [IO.File]::ReadAllText($olPrefs) -cne $olBeforeCancel) {
            throw "-Select without an interactive session did not return the not-interactive error: $($olForced | ConvertTo-Json -Compress)"
        }

        # A job that the manifest gained after the choice is selected, and a job that the choice skipped stays skipped.
        $olGrown = [ordered]@{} + $olManifest
        $olGrown.Jobs = @($olJobs) + @(@{ Id = 'job-4'; Client = 'Antigravity'; Directory = $workers[3] })
        $olSelection = Get-FleetSavedLaunchSelection $olGrown $olRoot
        if ($olSelection.Selection -cne 'saved' -or $olSelection.Problem -or (@($olSelection.SelectedJobs) -join ',') -cne 'job-1,job-3,job-4' -or
            (@($olSelection.SkippedJobs) -join ',') -cne 'job-2') {
            throw "A job added after the choice was not selected by default: $($olSelection | ConvertTo-Json -Compress)"
        }
        Set-TestSelector $null
        [void](Invoke-FleetLaunchSelection $olGrown $olRoot '' $true $true $testSelector)
        if ((@($global:FleetTestSelector.Model.Jobs | Where-Object Checked | ForEach-Object Id) -join ',') -cne 'job-1,job-3,job-4') {
            throw 'The selector did not check the job that the manifest gained.'
        }

        # A preferences file that cannot be read counts as no choice, and the status says why.
        foreach ($olBad in @('{bad', '[]', '{"SchemaVersion":2}', '{"SchemaVersion":1,"DontAskAgain":"yes"}', '{"SchemaVersion":1,"Jobs":{"job-1":"yes"}}',
            '{"SchemaVersion":1,"Jobs":{"Job_1":true}}', '{"SchemaVersion":1,"Services":{"Ollama":1}}')) {
            [IO.File]::WriteAllText($olPrefs, $olBad)
            $olSelection = Get-FleetSavedLaunchSelection $olManifest $olRoot
            if (-not $olSelection.Problem -or $olSelection.Selection -cne 'default' -or @($olSelection.SelectedJobs).Count -ne 3 -or @($olSelection.SkippedJobs).Count -ne 0 -or $olSelection.Ollama) {
                throw "An invalid preferences file was not treated as no choice: $olBad -> $($olSelection | ConvertTo-Json -Compress)"
            }
        }
        # An invalid file is reported in Launch.Problem and does not change the result or the exit code of -Status.
        Remove-Item -LiteralPath $olPrefs -Force
        $olClean = Get-FleetLifecycleStatus $olRoot (Get-FleetLaunchLockHash $olRoot) ''
        [IO.File]::WriteAllText($olPrefs, '{bad')
        $olStatus = Get-FleetLifecycleStatus $olRoot (Get-FleetLaunchLockHash $olRoot) ''
        if (-not $olStatus.Launch.Problem -or $olClean.Launch.Problem -or $olStatus.Result -cne $olClean.Result -or $olStatus.ExitCode -ne $olClean.ExitCode -or
            @($olStatus.Diagnostics).Count -ne @($olClean.Diagnostics).Count -or $olStatus.Launch.Selection -cne 'default' -or @($olStatus.Launch.SelectedJobs).Count -ne 3) {
            throw "The status did not report the invalid preferences in Launch.Problem alone: $($olStatus.Launch | ConvertTo-Json -Compress -Depth 4)"
        }
        $olStatusText = Format-FleetLaunchStatusLines $olStatus.Launch
        if (-not (@($olStatusText) -like 'Launch preferences: *')) { throw "The status text did not show the preferences problem: $($olStatusText -join ' | ')" }
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $true; 'job-3' = $false } $false $false)
        [void](Invoke-FleetLaunchSelection $olManifest $olRoot '' $false $true $testSelector)
        if ($global:FleetTestSelector.Calls -ne 1 -or @($global:FleetTestSelector.Model.Jobs | Where-Object { -not $_.Checked }).Count -ne 0) {
            throw 'An invalid preferences file was not offered as all jobs checked.'
        }
        $olStatus = Get-FleetLifecycleStatus $olRoot (Get-FleetLaunchLockHash $olRoot) ''
        if ($olStatus.Launch.Problem -or (@($olStatus.Launch.SkippedJobs) -join ',') -cne 'job-3') {
            throw "A new choice did not replace the invalid preferences: $($olStatus.Launch | ConvertTo-Json -Compress -Depth 4)"
        }

        # Pass 13: the status reads the saved choice into Launch, so a save while it collects is a concurrent change, as for the manifest.
        # The wrapper runs the real collection and then saves the preferences, so the files differ between the two stamps.
        $ccLockHash = Get-FleetLaunchLockHash $olRoot
        $ccQuiet = Get-FleetLifecycleStatus $olRoot $ccLockHash ''
        if (@($ccQuiet.Diagnostics | Where-Object Code -ceq 'snapshot-concurrent-change').Count -ne 0) { throw 'The status reported a concurrent change while no file changed.' }
        $ccCollect = (Get-Command Get-FleetStatusCollection -CommandType Function).ScriptBlock
        $ccSaves = @{ N = 0 }
        $ccPath = $olPrefs
        $ccBefore = [IO.File]::ReadAllText($olPrefs)
        $ccChanged = & {
            function Get-FleetStatusCollection([string]$InstallRoot, [string]$LockHash, [string]$JobId = '', [string]$Profile = '') {
                $collection = & $ccCollect $InstallRoot $LockHash $JobId $Profile
                $ccSaves.N++
                [IO.File]::WriteAllText($ccPath, "{`"SchemaVersion`":1,`"Jobs`":{`"job-1`":false},`"Saves`":$($ccSaves.N)}")
                $collection
            }
            Get-FleetLifecycleStatus $olRoot $ccLockHash ''
        }
        [IO.File]::WriteAllText($olPrefs, $ccBefore)
        if ($ccSaves.N -lt 1 -or @($ccChanged.Diagnostics | Where-Object Code -ceq 'snapshot-concurrent-change').Count -ne 1 -or $ccChanged.Result -cne 'degraded' -or $ccChanged.ExitCode -ne 1) {
            throw "A save of the launch preferences during the status collection was not reported as a concurrent change: saves $($ccSaves.N), $($ccChanged.Diagnostics | ConvertTo-Json -Compress -Depth 4)"
        }
        # The files that the collection reads are the files that are stamped: the preferences of each profile, and the marker that
        # says that a window did not register (the collection reads whether it exists).
        $ccNonce = 'a1b2c3d4e5f60718293a4b5c6d7e8f90'
        $ccHadProfiles = Test-Path -LiteralPath (Join-Path $olRoot 'profiles')
        $ccState = Get-FleetStateDirectory $olRoot 'work'
        [void][IO.Directory]::CreateDirectory($ccState)
        [IO.File]::WriteAllText((Join-Path $ccState 'job-job-1.pending.json'), "{`"LaunchNonce`":`"$ccNonce`"}")
        $ccSet = @(Get-FleetStatusFileSet $olRoot 'work')
        foreach ($ccExpected in @((Get-FleetLaunchPreferencesPath $olRoot 'work'), (Get-FleetManifestPath $olRoot 'work'), (Join-Path $olRoot 'installation.json'),
                (Join-Path $ccState "registration-timeout-$ccNonce.json"), (Join-Path $ccState "launch-context-$ccNonce.json"))) {
            if ($ccSet -cnotcontains $ccExpected) { throw "The stamped file set of a profile status misses $ccExpected." }
        }
        Remove-Item -LiteralPath $(if ($ccHadProfiles) { $ccState } else { Join-Path $olRoot 'profiles' }) -Recurse -Force

        # A choice that cannot be saved is an error: the locked launch would otherwise apply an older choice.
        $nsRoot = Join-Path $tmpRoot 'prefs-not-saved'
        [void][IO.Directory]::CreateDirectory((Join-Path $nsRoot 'launch-preferences.json'))
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $false; 'job-3' = $false } $false $true)
        $notSaved = Invoke-FleetLaunchSelection $olManifest $nsRoot '' $false $true $testSelector
        $notSavedStart = (Get-TestMessage 'N4' @{ error = '' })
        if ($notSaved.Result -cne 'error' -or $notSaved.Reason -cne 'not-saved' -or -not $notSaved.Prompted -or -not $notSaved.Message.StartsWith($notSavedStart) -or $notSaved.Message.Length -le $notSavedStart.Length) {
            throw "A choice that could not be saved was not an error with the N4 message: $($notSaved | ConvertTo-Json -Compress)"
        }
        # A6: a preferences path that exists but is not a file is a problem, and only a missing path means no saved choice.
        $nsSelection = Get-FleetSavedLaunchSelection $olManifest $nsRoot
        $nsExpected = Get-TestMessage 'pref.problem' @{ reason = (Get-TestMessage 'pref.read'); path = (Join-Path $nsRoot 'launch-preferences.json') }
        if ($nsSelection.Problem -cne $nsExpected -or $nsSelection.Selection -cne 'default' -or @($nsSelection.SelectedJobs).Count -ne 3) {
            throw "A6: a directory in place of the preferences file was not reported as unreadable: $($nsSelection | ConvertTo-Json -Compress)"
        }

        # While ollama is not available, the selector shows a saved "on" as checked (the person can turn it off), and a saved "off"
        # as unchecked, which no answer turns on.
        $olMissing = Join-Path $tmpRoot 'missing\ollama.exe'
        $olNoOllama = New-TestLaunchManifest $olJobs $olMissing (Get-TestFreePort)
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true } $true $false)
        [void](Invoke-FleetLaunchSelection $olManifest $olRoot '' $false $true $testSelector)
        if (-not (Read-TestPreferences $olPrefs).Services.Ollama) { throw 'The ollama choice was not saved while ollama is available.' }
        Set-TestSelector $null
        [void](Invoke-FleetLaunchSelection $olNoOllama $olRoot '' $true $true $testSelector)
        $olModel = $global:FleetTestSelector.Model
        # The choice saved just above is on, so the box is checked although ollama.exe is not available.
        if ($olModel.Ollama.Available -or -not $olModel.Ollama.Checked -or $null -ne $olModel.Ollama.Path -or $olModel.Ollama.Note -notmatch 'was not found') {
            throw "The model does not show a saved ollama on as checked and unavailable without ollama.exe: $($olModel.Ollama | ConvertTo-Json -Compress)"
        }
        Remove-Item -LiteralPath $olPrefs
        [void](Invoke-FleetLaunchSelection $olNoOllama $olRoot '' $false $true $testSelector)
        if (Test-Path -LiteralPath $olPrefs) { throw 'Cancel created a preferences file.' }
        if ($global:FleetTestSelector.Model.Ollama.Available -or $global:FleetTestSelector.Model.Ollama.Checked) {
            throw "The model shows ollama as available or checked with no saved choice and no ollama.exe: $($global:FleetTestSelector.Model.Ollama | ConvertTo-Json -Compress)"
        }
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $true; 'job-3' = $true } $true $false)
        [void](Invoke-FleetLaunchSelection $olNoOllama $olRoot '' $false $true $testSelector)
        if ((Read-TestPreferences $olPrefs).Services.Ollama -ne $false) { throw 'The ollama choice was saved as true although ollama.exe is not available.' }
        # P9 (owner decision): while ollama is not found, a saved on is shown as checked and the person can turn it off. Unchecking
        # saves off, leaving it as it was keeps it on, and nothing turns a saved off on. When ollama is found, the box decides.
        $olAll = @{ 'job-1' = $true; 'job-2' = $true; 'job-3' = $true }
        $olSavedOn = [pscustomobject]@{ DontAskAgain = $false; Jobs = [ordered]@{ 'job-1' = $true; 'job-2' = $true; 'job-3' = $true }; Ollama = $true }
        Write-FleetLaunchPreferences $olPrefs $olSavedOn
        Set-TestSelector (New-TestAnswer $olAll $true $true)
        $keepResult = Invoke-FleetLaunchSelection $olNoOllama $olRoot '' $true $true $testSelector
        $keepSaved = Read-TestPreferences $olPrefs
        if ($keepSaved.Services.Ollama -ne $true -or $keepSaved.DontAskAgain -ne $true -or $keepResult.Selection.Ollama -ne $true -or -not $global:FleetTestSelector.Model.Ollama.Checked) {
            throw "P9: a saved ollama on that was left alone was not kept while ollama.exe is not available: $($keepSaved | ConvertTo-Json -Compress -Depth 4)"
        }
        Set-TestSelector (New-TestAnswer $olAll $false $true)
        $offResult = Invoke-FleetLaunchSelection $olNoOllama $olRoot '' $true $true $testSelector
        if ((Read-TestPreferences $olPrefs).Services.Ollama -ne $false -or $offResult.Selection.Ollama -ne $false -or -not $global:FleetTestSelector.Model.Ollama.Checked) {
            throw "P9: unchecking a saved ollama on while ollama.exe is not available did not save off: $((Read-TestPreferences $olPrefs) | ConvertTo-Json -Compress -Depth 4)"
        }
        Set-TestSelector (New-TestAnswer $olAll $true $true)
        $stayOff = Invoke-FleetLaunchSelection $olNoOllama $olRoot '' $true $true $testSelector
        if ((Read-TestPreferences $olPrefs).Services.Ollama -ne $false -or $stayOff.Selection.Ollama -ne $false -or $global:FleetTestSelector.Model.Ollama.Checked) {
            throw 'P9: a saved ollama off was turned on while ollama.exe is not available.'
        }
        Write-FleetLaunchPreferences $olPrefs $olSavedOn
        Set-TestSelector (New-TestAnswer $olAll $false $true)
        [void](Invoke-FleetLaunchSelection $olManifest $olRoot '' $true $true $testSelector)
        if ((Read-TestPreferences $olPrefs).Services.Ollama -ne $false) { throw 'P9: the saved ollama value did not follow the box while ollama.exe is available.' }
        Set-TestSelector (New-TestAnswer $olAll $true $true)
        [void](Invoke-FleetLaunchSelection $olManifest $olRoot '' $true $true $testSelector)
        if ((Read-TestPreferences $olPrefs).Services.Ollama -ne $true) { throw 'P9: the box did not turn ollama on while ollama.exe is available.' }
        Write-Output 'PASS: Launch selection: first-run prompt, Do not ask again, -Select, Cancel, no prompt without a desktop, new jobs, invalid preferences, and no ollama.'

        # 10b. OLLAMA_HOST endpoint, ollama path, and OllamaEnv validation.
        # tests/ollama-host-cases.json holds the cases of Ollama's own parser, which the Unix launcher reads too.
        $hostCases = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'ollama-host-cases.json') -Raw | ConvertFrom-Json).cases)
        if ($hostCases.Count -lt 51) { throw "The OLLAMA_HOST cases are missing: $($hostCases.Count)" }
        foreach ($case in $hostCases) {
            $hostIn = if ($case.PSObject.Properties.Match('in_repeat').Count -gt 0) { $case.in_repeat.prefix + ([string]$case.in_repeat.char * [int]$case.in_repeat.count) + $case.in_repeat.suffix } else { $case.in }
            $hostLabel = if ($hostIn -and $hostIn.Length -gt 60) { $hostIn.Substring(0, 60) + '...' } else { [string]$hostIn }
            if ($case.PSObject.Properties.Match('error').Count -gt 0) {
                $refusedHost = ''
                try { [void](Get-FleetOllamaEndpoint $hostIn) } catch { $refusedHost = $_.Exception.Message }
                if ($refusedHost -notmatch $case.error) { throw "OLLAMA_HOST '$hostLabel' was not refused with '$($case.error)': '$refusedHost'" }
                continue
            }
            $endpoint = Get-FleetOllamaEndpoint $hostIn
            $hostDisplay = if (([string]$case.host).Contains(':')) { "[$($case.host)]:$($case.port)" } else { "$($case.host):$($case.port)" }
            # Ordinal: -cne follows culture rules, which ignore the control and format characters that some cases hold.
            if (-not [string]::Equals($endpoint.Host, [string]$case.host, [StringComparison]::Ordinal) -or $endpoint.Port -ne $case.port -or
                -not [string]::Equals($endpoint.Display, $hostDisplay, [StringComparison]::Ordinal)) {
                throw "OLLAMA_HOST '$hostLabel' gave $($endpoint | ConvertTo-Json -Compress), expected $($case.host) $($case.port) $hostDisplay."
            }
        }
        # localhost resolves to ::1 first. The probe must still find a server that listens on 127.0.0.1 only, and a
        # service that is not selected is not probed at all: Listening stays $null even while a server listens.
        $lhListener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $lhListener.Start()
        try {
            $lhPort = $lhListener.LocalEndpoint.Port
            if (-not (Test-FleetTcpListening 'localhost' $lhPort)) { throw 'A localhost probe missed a server that listens on 127.0.0.1.' }
            if (-not (Test-FleetTcpListening '::ffff:127.0.0.1' $lhPort)) { throw 'A probe of an IPv4-mapped address missed a server that listens on 127.0.0.1.' }
            $lhState = Get-FleetOllamaState ([pscustomobject]@{ Ollama = $stubExe; OllamaEnv = [pscustomobject]@{ OLLAMA_HOST = "localhost:$lhPort" } }) $false
            if ($lhState.State -cne 'disabled' -or $null -ne $lhState.Listening) { throw "A service that is not selected was probed: $($lhState | ConvertTo-Json -Compress)" }
            $lhSelected = Get-FleetOllamaState ([pscustomobject]@{ Ollama = $stubExe; OllamaEnv = [pscustomobject]@{ OLLAMA_HOST = "localhost:$lhPort" } }) $true
            if ($lhSelected.State -cne 'already-running') { throw "OLLAMA_HOST=localhost did not find the running server: $($lhSelected | ConvertTo-Json -Compress)" }
        } finally { $lhListener.Stop() }

        # Port 0 is a random port, which Fleet cannot probe, so it is refused rather than read as the default.
        foreach ($badHost in @('host:0', ':0', '[::1]:0', 'http://host:0')) {
            $refusedPort = $false
            try { [void](Get-FleetOllamaEndpoint $badHost) } catch { if ($_.Exception.Message -match 'port 0') { $refusedPort = $true } }
            if (-not $refusedPort) { throw "OLLAMA_HOST '$badHost' did not fail with the port 0 message." }
        }

        # Every way to break the path rule gives the one sentence O15.
        $accent = [string][char]0xE9
        foreach ($badPath in @("C:\tools\olla${accent}ma.exe", 'C:\to"ols\ollama.exe', 'C:\%TEMP%\ollama.exe', 'ollama.exe', '.\ollama.exe', 'bin\ollama.exe',
            'C:ollama.exe', '\ollama.exe', '   ', 42)) {
            $problem = Get-FleetOllamaPathProblem $badPath
            if ($problem -cne (Get-TestMessage 'O15')) { throw "The ollama path '$badPath' was not rejected with O15: '$problem'" }
        }
        if (Get-FleetOllamaPathProblem 'C:\Tools\Ollama\ollama.exe') { throw 'A plain absolute ollama path was rejected.' }

        $envParsed = Get-FleetOllamaEnv ([pscustomobject]@{ OllamaEnv = [pscustomobject]@{ OLLAMA_HOST = '127.0.0.1:9'; OLLAMA_MODELS = 'D:\m' } })
        if ((@($envParsed.Keys) -join ',') -cne 'OLLAMA_HOST,OLLAMA_MODELS' -or $envParsed['OLLAMA_HOST'] -cne '127.0.0.1:9' -or (Get-FleetOllamaEnv @{ Jobs = @() }).Count -ne 0) {
            throw 'Get-FleetOllamaEnv did not read an object or a missing field.'
        }
        # O11 for a value that is not an object, O12 for an entry that is not a non-empty name without '=' and a string, O18 for a NUL.
        foreach ($badEnv in @(@{ Value = 'text'; Key = 'O11' }, @{ Value = @('a'); Key = 'O11' }, @{ Value = 5; Key = 'O11' },
            @{ Value = @{ A = 1 }; Key = 'O12' }, @{ Value = @{ 'A=B' = 'c' }; Key = 'O12' }, @{ Value = @{ ' ' = 'c' }; Key = 'O12' },
            @{ Value = @{ "A$([char]0)" = 'c' }; Key = 'O18' }, @{ Value = @{ A = "c$([char]0)d" }; Key = 'O18' })) {
            $envProblem = ''
            try { [void](Get-FleetOllamaEnv @{ OllamaEnv = $badEnv.Value }) } catch { $envProblem = $_.Exception.Message }
            if ($envProblem -cne (Get-TestMessage $badEnv.Key)) { throw "OllamaEnv $($badEnv.Value | ConvertTo-Json -Compress) gave '$envProblem', not $($badEnv.Key)." }
        }
        # A28: blank means Unicode white space only, so a name of U+001C is valid, as Go and the Unix launcher read it.
        if (@((Get-FleetOllamaEnv @{ OllamaEnv = @{ ([string][char]0x1C) = 'x' } }).Keys).Count -ne 1) { throw 'A28: an OllamaEnv name of U+001C was refused.' }
        $found = Find-FleetOllamaExecutable @{ Ollama = $stubExe }
        if ($found.Path -cne $stubExe -or $found.Source -cne 'manifest' -or $found.Note) { throw "The manifest ollama path was not used: $($found | ConvertTo-Json -Compress)" }
        # A31: a missing file, a file that is not a program and a path with .. all keep Source manifest, and the path is normalized.
        $found = Find-FleetOllamaExecutable @{ Ollama = $olMissing }
        if ($null -ne $found.Path -or $found.Source -cne 'manifest' -or $found.Note -cne (Get-TestMessage 'O16' @{ path = [IO.Path]::GetFullPath($olMissing) })) { throw "A missing ollama.exe was not reported with O16: $($found | ConvertTo-Json -Compress)" }
        $notesFile = Join-Path $tmpRoot 'notes.txt'
        [IO.File]::WriteAllText($notesFile, 'not a program')
        $found = Find-FleetOllamaExecutable @{ Ollama = $notesFile }
        if ($null -ne $found.Path -or $found.Source -cne 'manifest' -or $found.Note -cne (Get-TestMessage 'O16' @{ path = $notesFile })) { throw "A31: a .txt file was accepted as ollama.exe: $($found | ConvertTo-Json -Compress)" }
        $stubFolder = Split-Path -Parent $stubExe
        $dotted = Join-Path $stubFolder ('..\' + (Split-Path -Leaf $stubFolder) + '\' + (Split-Path -Leaf $stubExe))
        $found = Find-FleetOllamaExecutable @{ Ollama = $dotted }
        if ($found.Path -cne [IO.Path]::GetFullPath($stubExe) -or $found.Source -cne 'manifest' -or $found.Note) { throw "A31: a path with .. was not normalized: $($found | ConvertTo-Json -Compress)" }
        $found = Find-FleetOllamaExecutable @{ Ollama = 'C:\a"b\ollama.exe' }
        if ($null -ne $found.Path -or $found.Source -cne 'manifest' -or $found.Note -cne (Get-TestMessage 'O15')) { throw "A quoted ollama path was not reported with O15: $($found | ConvertTo-Json -Compress)" }
        Write-Output 'PASS: OLLAMA_HOST endpoints, ollama path and OllamaEnv validation.'

        # 10c. Start-FleetOllamaServer and Get-FleetOllamaState against the stub in serve mode.
        $serverPort = Get-TestFreePort
        $serverManifest = New-TestLaunchManifest $olJobs $stubExe $serverPort
        $disabled = Get-FleetOllamaState $serverManifest $false
        $notRunning = Get-FleetOllamaState $serverManifest $true
        if ($disabled.State -cne 'disabled' -or $null -ne $disabled.Listening -or $disabled.Selected -or $disabled.Host -cne "127.0.0.1:$serverPort" -or
            $notRunning.State -cne 'not-running' -or $notRunning.Listening -or -not $notRunning.Selected -or $notRunning.Executable -cne $stubExe) {
            throw "Get-FleetOllamaState before any server: $($disabled | ConvertTo-Json -Compress) / $($notRunning | ConvertTo-Json -Compress)"
        }
        $started = Start-FleetOllamaServer $serverManifest 15000
        $runs = @(Get-TestServeRuns $stubExe)
        if ($started.State -cne 'started' -or -not $started.Listening -or -not $started.Pid -or $runs.Count -ne 1 -or [string]$started.Pid -cne $runs[0]) {
            throw "The first Start-FleetOllamaServer did not start one server: $($started | ConvertTo-Json -Compress), runs $($runs -join ',')"
        }
        # A34: the server runs in the folder of ollama.exe, so it never holds a worktree open.
        $serveCwd = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $stubExe) 'serve-cwd.txt')).TrimEnd('\')
        if ($serveCwd -cne (Split-Path -Parent $stubExe).TrimEnd('\')) { throw "A34: ollama serve ran in '$serveCwd', not in the folder of ollama.exe." }
        if ($started.Message -cne (Get-TestMessage 'O6' @{ addr = "127.0.0.1:$serverPort" }) -or $started.Executable -cne $stubExe) { throw "A17: the started message is not O6: $($started | ConvertTo-Json -Compress)" }
        # An unset variable can come back as an empty string, which no program reads as a host, so compare as text.
        $restoredOllamaHost = [Environment]::GetEnvironmentVariable('OLLAMA_HOST', 'Process')
        if (($null -eq $restoredOllamaHost) -ne ($null -eq $oldOllamaHost) -or $restoredOllamaHost -cne $oldOllamaHost) { throw "Start-FleetOllamaServer left OLLAMA_HOST changed in this process: '$restoredOllamaHost'." }
        $running = Get-FleetOllamaState $serverManifest $true
        if ($running.State -cne 'already-running' -or -not $running.Listening) { throw "A listening server was not reported: $($running | ConvertTo-Json -Compress)" }
        $again = Start-FleetOllamaServer $serverManifest 15000
        if ($again.State -cne 'already-running' -or -not $again.Listening -or $null -ne $again.Pid -or @(Get-TestServeRuns $stubExe).Count -ne 1) {
            throw "The second Start-FleetOllamaServer started another server: $($again | ConvertTo-Json -Compress), runs $(@(Get-TestServeRuns $stubExe).Count)"
        }
        if ($again.Message -cne (Get-TestMessage 'O4' @{ addr = "127.0.0.1:$serverPort" }) -or $again.Executable -cne $stubExe) { throw "A17/A19: the already-running message is not O4 with the executable: $($again | ConvertTo-Json -Compress)" }
        if ($running.Message -cne (Get-TestMessage 'O2' @{ addr = "127.0.0.1:$serverPort" }) -or $notRunning.Message -cne (Get-TestMessage 'O3' @{ addr = "127.0.0.1:$serverPort" }) -or $disabled.Message -cne (Get-TestMessage 'O1')) {
            throw "A17: the state messages are not O1, O2 and O3: $($disabled.Message) / $($notRunning.Message) / $($running.Message)"
        }
        # A35: the key order of Launch.Services.Ollama is the same on every platform.
        if ((@($running.PSObject.Properties.Name) -join ',') -cne 'Selected,State,Host,Listening,Executable,Pid,Message') { throw "A35: the ollama result keys changed order: $(@($running.PSObject.Properties.Name) -join ',')" }
        Stop-TestServeRuns $stubExe
        Remove-Item -LiteralPath (Join-Path (Split-Path -Parent $stubExe) 'serve-runs.txt')

        # P7-2: an OllamaEnv value of "" removes the variable for the server, and a variable that OllamaEnv does not name still
        # reaches the server from the shell. The Unix launcher does the same. SetEnvironmentVariable with '' deletes it on .NET 8
        # and earlier (Windows PowerShell 5.1, pwsh 7.0 to 7.4) but sets it empty on .NET 9 and later (pwsh 7.5 and later);
        # [NullString]::Value deletes it on all of them, and the PASS line below names the PowerShell version that ran.
        $oldStubProbe = [Environment]::GetEnvironmentVariable('STUB_PROBE', 'Process')
        [Environment]::SetEnvironmentVariable('STUB_PROBE', 'from the shell', 'Process')
        try {
            # Pass 21: one zero width space is a value, not an empty one: -ceq '' follows culture rules, which ignore it.
            $probeZw = [string][char]0x200B
            foreach ($probeCase in @(@{ Env = $null; Expected = 'set:from the shell' }, @{ Env = ''; Expected = 'unset' }, @{ Env = $probeZw; Expected = "set:$probeZw" })) {
                $probeManifest = New-TestLaunchManifest $olJobs $stubExe (Get-TestFreePort)
                if ($null -ne $probeCase.Env) { $probeManifest.OllamaEnv.STUB_PROBE = $probeCase.Env }
                $probeResult = Start-FleetOllamaServer $probeManifest 15000
                $probeSeen = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $stubExe) 'serve-env.txt'))
                if ($probeResult.State -cne 'started' -or -not [string]::Equals($probeSeen, $probeCase.Expected, [StringComparison]::Ordinal)) {
                    throw "P7-2: OllamaEnv STUB_PROBE '$($probeCase.Env)' gave '$probeSeen', not '$($probeCase.Expected)': $($probeResult | ConvertTo-Json -Compress)"
                }
                Stop-TestServeRuns $stubExe
                Remove-Item -LiteralPath (Join-Path (Split-Path -Parent $stubExe) 'serve-runs.txt')
            }
        } finally {
            [Environment]::SetEnvironmentVariable('STUB_PROBE', $(if ($null -eq $oldStubProbe) { [NullString]::Value } else { $oldStubProbe }), 'Process')
        }
        Write-Output "PASS: P7-2 an empty OllamaEnv value removes the variable for the server (PowerShell $($PSVersionTable.PSVersion))."

        # A server that another program runs is not started again.
        $heldPort = Get-TestFreePort
        $heldListener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $heldPort)
        $heldListener.Start()
        try {
            $held = Start-FleetOllamaServer (New-TestLaunchManifest $olJobs $stubExe $heldPort) 15000
        } finally {
            $heldListener.Stop()
        }
        if ($held.State -cne 'already-running' -or -not $held.Listening -or @(Get-TestServeRuns $stubExe).Count -ne 0 -or $held.Executable -cne $stubExe -or
            $held.Message -cne (Get-TestMessage 'O4' @{ addr = "127.0.0.1:$heldPort" })) {
            throw "A port held by another program started a server: $($held | ConvertTo-Json -Compress)"
        }

        # A missing ollama.exe is a result, not an exception, and nothing starts.
        $missingResult = $null
        try { $missingResult = Start-FleetOllamaServer (New-TestLaunchManifest $olJobs $olMissing (Get-TestFreePort)) } catch { throw "Start-FleetOllamaServer threw for a missing ollama.exe: $($_.Exception.Message)" }
        if ($missingResult.State -cne 'unavailable' -or $missingResult.Listening -or $null -ne $missingResult.Pid -or $missingResult.Message -cne (Get-TestMessage 'O16' @{ path = $olMissing }) -or @(Get-TestServeRuns $stubExe).Count -ne 0) {
            throw "A missing ollama.exe was not reported as unavailable with its path: $($missingResult | ConvertTo-Json -Compress)"
        }
        $missingState = Get-FleetOllamaState (New-TestLaunchManifest $olJobs $olMissing (Get-TestFreePort)) $true
        if ($missingState.State -cne 'unavailable' -or -not $missingState.Message.Contains($olMissing)) { throw "Get-FleetOllamaState did not report a missing ollama.exe: $($missingState | ConvertTo-Json -Compress)" }
        # A server that exits at once is reported with its exit code.
        $exitedResult = Start-FleetOllamaServer (New-TestLaunchManifest $olJobs $pwshExe (Get-TestFreePort)) 15000
        $exitedCode = [regex]::Match($exitedResult.Message, 'exited with code (\w+) before').Groups[1].Value
        if ($exitedResult.State -cne 'unavailable' -or $exitedResult.Message -cne (Get-TestMessage 'O7' @{ code = $exitedCode; addr = $exitedResult.Host })) { throw "A server that exited was not reported with O7: $($exitedResult | ConvertTo-Json -Compress)" }
        Write-Output 'PASS: Start-FleetOllamaServer starts once, never twice, and reports a missing or failed ollama as unavailable.'

        # P5-3: -NonInteractive in every spelling that pwsh 7 and Windows PowerShell 5.1 accept (one dash or a slash, any case, any
        # prefix down to -noni, and two dashes in pwsh 7), and the parameters that end those of pwsh. The parser is run against the
        # command line of each real shell below: pwsh 7, and Windows PowerShell 5.1 when powershell.exe is there.
        foreach ($niForm in @('-NonInteractive', '-noninteractive', '-NONINTERACTIVE', '--NonInteractive', '/NonInteractive', '/noninteractive',
            '-NonInteractiv', '-NonInteract', '-NonInter', '-NonI', '-Noni', '--noni', '/noni', '-NONI')) {
            foreach ($niBefore in @(@(), @('-NoProfile'), @('-NoLogo', '-ExecutionPolicy', 'Bypass', '-NoProfile'))) {
                if (-not (Test-FleetNonInteractiveArguments (@($niBefore) + $niForm + @('-File', 'x.ps1')))) { throw "P5-3: $niForm after '$($niBefore -join ' ')' was not read as -NonInteractive." }
            }
        }
        foreach ($niForm in @('-NoProfile', '-NoLogo', '-NoExit', '-nop', '-nol', '-noe', '-Non', '-No', '-N', '-n', '-NonInteractiveX', '-Nonx', '-File', 'noni', 'x.ps1', '')) {
            if (Test-FleetNonInteractiveArguments @('-NoProfile', $niForm, '-Command', 'x')) { throw "P5-3: '$niForm' was read as -NonInteractive." }
        }
        # What follows -Command, -CommandWithArgs, -EncodedCommand or -File, in any spelling, belongs to the command or the script.
        $niEnders = @('-Command', '-command', '-c', '-co', '-com', '-comm', '-comma', '-comman', '-CommandWithArgs', '-commandwithargs', '-cwa', '-CWA',
            '-EncodedCommand', '-encodedcommand', '-e', '-en', '-enc', '-enco', '-encod', '-encode', '-encoded', '-encodedc', '-encodedco', '-encodedcom', '-encodedcomm',
            '-encodedcomma', '-encodedcomman', '-ec', '-EC', '-File', '-file', '-f', '-fi', '-fil', '--command', '--file', '--c', '--f', '/command', '/c', '/file', '/f')
        foreach ($niEnder in $niEnders) {
            if (Test-FleetNonInteractiveArguments @('-NoProfile', $niEnder, 'x', '-NonInteractive')) { throw "P5-3: -NonInteractive after $niEnder was read as a parameter of pwsh." }
            if (-not (Test-FleetNonInteractiveArguments @('-NonInteractive', $niEnder, 'x'))) { throw "P5-3: -NonInteractive before $niEnder was not read." }
        }
        # P9: pwsh trims each argument before it reads it (CommandLineParameterParser GetSwitchKey), so a parameter with white space
        # around it is the parameter. This was checked with pwsh 7.7.0 and Windows PowerShell 5.1: "-NonInteractive`n" makes Read-Host
        # fail as -NonInteractive does, and "-File`n" ends the parameters of pwsh, so that a later -NonInteractive goes to the script.
        foreach ($padding in @("`n", "`r`n", ' ', "`t", [string][char]0xA0)) {
            if (-not (Test-FleetNonInteractiveArguments @("-NonInteractive$padding", '-File', 'x.ps1'))) { throw "P9: -NonInteractive followed by U+$(([int][char]$padding[-1]).ToString('X4')) was not read as -NonInteractive." }
            if (-not (Test-FleetNonInteractiveArguments @("${padding}-NonInteractive", '-File', 'x.ps1'))) { throw "P9: -NonInteractive after U+$(([int][char]$padding[0]).ToString('X4')) was not read as -NonInteractive." }
            if (Test-FleetNonInteractiveArguments @("-File$padding", 'x.ps1', '-NonInteractive')) { throw "P9: -File followed by U+$(([int][char]$padding[-1]).ToString('X4')) did not end the parameters of pwsh." }
            if (Test-FleetNonInteractiveArguments @("-Command$padding", 'x', '-NonInteractive')) { throw "P9: -Command followed by U+$(([int][char]$padding[-1]).ToString('X4')) did not end the parameters of pwsh." }
        }
        if (-not (Test-FleetNonInteractiveArguments @('-NonInteractive', '-File', 'x.ps1'))) { throw 'P9: the control -NonInteractive was not read.' }
        if (Test-FleetNonInteractiveArguments @('-File', 'x.ps1', '-NonInteractive')) { throw 'P9: the control -File did not end the parameters of pwsh.' }
        if (Test-FleetNonInteractiveArguments @($null, '-NoProfile')) { throw 'P9: a null argument was read as -NonInteractive.' }
        # P8-3: the nonce of an evidence record is read only from a whole WindowName or ContextPath, as Read-FleetJobEvidence reads them.
        $p83Nonce = 'a' * 32
        foreach ($p83Case in @(
            @{ Name = 'WindowName'; Value = "AgentFleetJob-abc123-job-1-$p83Nonce" },
            @{ Name = 'ContextPath'; Value = "C:\state\launch-context-$p83Nonce.json" })) {
            $p83Evidence = [pscustomobject]@{ $p83Case.Name = $p83Case.Value }
            if ((Get-FleetEvidenceNonce $p83Evidence) -cne $p83Nonce) { throw "P8-3: the control $($p83Case.Name) gave no nonce." }
            $p83Evidence = [pscustomobject]@{ $p83Case.Name = "$($p83Case.Value)`n" }
            if ($null -ne (Get-FleetEvidenceNonce $p83Evidence)) { throw "P8-3: a $($p83Case.Name) with a final newline gave a nonce." }
        }
        # The injected list decides Test-FleetInteractiveSession. A shell that runs this test is often not interactive (CI is set, or its
        # input is redirected), and then the answer is false whatever the list says, so the answer alone proves nothing. The parser is
        # replaced by a recorder instead: the list that Test-FleetInteractiveSession gives it, and the answer that it takes from it, are
        # what the wiring consists of. CI is cleared for the check, because it comes before the list. A session that is not a user's
        # session (UserInteractive false) never reaches the list, so there the check cannot run.
        $niList = @('-NoProfile', '-NonInteractive', '-File', 'x.ps1')
        $niSession = Test-FleetInteractiveSession -Arguments $niList
        if ($niSession) { throw 'P5-3: Test-FleetInteractiveSession ignored -NonInteractive in its argument list.' }
        if (-not [Environment]::UserInteractive) {
            Write-Output 'SKIP: P5-3 wiring check: this session is not UserInteractive, so Test-FleetInteractiveSession returns before it reads its argument list.'
        } else {
            $niReal = (Get-Item -Path Function:Test-FleetNonInteractiveArguments).ScriptBlock
            $niOldCi = $env:CI
            $niLog = @{ Seen = $null; Calls = 0 }
            try {
                $env:CI = ''
                foreach ($niAnswer in @($true, $false)) {
                    $niLog.Seen = $null; $niLog.Calls = 0; $niLog.Answer = $niAnswer
                    Set-Item -Path Function:Test-FleetNonInteractiveArguments -Value ({ param([string[]]$Arguments) $niLog.Calls++; $niLog.Seen = @($Arguments); $niLog.Answer }.GetNewClosure())
                    $niResult = Test-FleetInteractiveSession -Arguments $niList
                    if ($niLog.Calls -ne 1 -or ($niLog.Seen -join '|') -cne ($niList -join '|')) { throw "P5-3: Test-FleetInteractiveSession gave the parser '$($niLog.Seen -join '|')' ($($niLog.Calls) calls), not its -Arguments list." }
                    # A parser that says non-interactive makes the session non-interactive. The other answer leaves the redirected-input check, which this shell decides.
                    if ($niAnswer -and $niResult) { throw 'P5-3: Test-FleetInteractiveSession ignored the answer of the parser.' }
                    if (-not $niAnswer -and $niResult -ne -not [Console]::IsInputRedirected) { throw 'P5-3: a parser answer of false did not leave the input check to decide.' }
                }
            } finally {
                Set-Item -Path Function:Test-FleetNonInteractiveArguments -Value $niReal
                [Environment]::SetEnvironmentVariable('CI', $(if ($null -eq $niOldCi) { [NullString]::Value } else { $niOldCi }), 'Process')
            }
        }
        # A real shell: the command line that it gives is read as -NonInteractive in every spelling, and by that spelling only.
        $niShells = @($pwshExe)
        $niWindowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if ($env:SystemRoot -and (Test-Path -LiteralPath $niWindowsPowerShell -PathType Leaf)) { $niShells += $niWindowsPowerShell }
        foreach ($niShell in $niShells) {
            foreach ($niCase in @(@('-NonInteractive', $true), @('-noni', $true), @('/NonInteractive', $true), @("-NonInteractive`n", $true), @('-NoLogo', $false))) {
                $niCommand = ". '$(Join-Path $runtimeRoot 'FleetJobs.ps1')'; Test-FleetNonInteractiveArguments @([Environment]::GetCommandLineArgs() | Select-Object -Skip 1)"
                # Bypass: a Windows PowerShell 5.1 whose policy is Restricted would refuse to dot-source FleetJobs.ps1.
                $niText = (& $niShell -NoProfile -ExecutionPolicy Bypass $niCase[0] -Command $niCommand 2>&1 | Out-String).Trim()
                if ($niText -cne [string]$niCase[1]) { throw "P5-3: $(Split-Path -Leaf $niShell) $($niCase[0]) read as '$niText', not $($niCase[1])." }
            }
            # -File, also with a line break after it, ends the parameters of the shell: the -NonInteractive after the script is the script's.
            $niScript = Join-Path $tmpRoot 'ni-file-case.ps1'
            [IO.File]::WriteAllText($niScript, ". '$(Join-Path $runtimeRoot 'FleetJobs.ps1')'; Test-FleetNonInteractiveArguments @([Environment]::GetCommandLineArgs() | Select-Object -Skip 1)")
            foreach ($niFileArgument in @('-File', "-File`n")) {
                $niText = (& $niShell -NoProfile -ExecutionPolicy Bypass $niFileArgument $niScript -NonInteractive 2>&1 | Out-String).Trim()
                if ($niText -cne 'False') { throw "P5-3: $(Split-Path -Leaf $niShell) $niFileArgument script -NonInteractive read as '$niText', not False." }
            }
        }
        Write-Output 'PASS: P5-3 -NonInteractive is read in every spelling that pwsh accepts, and -Command, -File and -EncodedCommand end its parameters.'

        # 10c2. A plan with a problem, a folder with brackets, and an address that another program takes.
        # An OllamaEnv that is not valid and port 0 give the same status as the Unix launcher: no probe, the detected ollama.exe kept.
        foreach ($check in @(
            @{ Env = @{ ' ' = 'x' }; Host = $null; Message = (Get-TestMessage 'O12'); Match = 'OllamaEnv' },
            @{ Env = 'x'; Host = $null; Message = (Get-TestMessage 'O11'); Match = 'OllamaEnv' },
            @{ Env = @{ OLLAMA_HOST = 'h:0' }; Host = 'h:0'; Message = (Get-TestMessage 'O10' @{ raw = 'h:0' }); Match = 'port 0' })) {
            $planManifest = @{ Ollama = $stubExe; OllamaEnv = $check.Env }
            $planOn = Get-FleetOllamaState $planManifest $true
            $planOff = Get-FleetOllamaState $planManifest $false
            $planStart = Start-FleetOllamaServer $planManifest 2000
            foreach ($planResult in @($planOn, $planStart)) {
                if ($planResult.State -cne 'unavailable' -or $planResult.Message -cne $check.Message -or $planResult.Host -cne $check.Host -or
                    $planResult.Executable -cne $stubExe -or $null -ne $planResult.Listening -or $null -ne $planResult.Pid) {
                    throw "A plan with '$($check.Match)' was not unavailable with its host and ollama.exe: $($planResult | ConvertTo-Json -Compress)"
                }
            }
            if ($planOff.State -cne 'disabled' -or $planOff.Host -cne $check.Host -or $planOff.Executable -cne $stubExe -or $null -ne $planOff.Listening -or $planOff.Message -cne (Get-TestMessage 'O1')) {
                throw "A plan with '$($check.Match)' that is not selected was not disabled with its host and ollama.exe: $($planOff | ConvertTo-Json -Compress)"
            }
        }
        if (@(Get-TestServeRuns $stubExe).Count -ne 0) { throw 'A plan with a problem started a server.' }

        # [ and ] in the folder of ollama.exe are part of its name, not a wildcard.
        $brDir = Join-Path $tmpRoot 'Tools [x]'
        Copy-Item -LiteralPath (Split-Path -Parent $stubExe) -Destination $brDir -Recurse
        $brExe = Join-Path $brDir 'stub.exe'
        try {
            $brResult = Start-FleetOllamaServer (New-TestLaunchManifest $olJobs $brExe (Get-TestFreePort)) 15000
            if ($brResult.State -cne 'started' -or -not $brResult.Listening -or -not $brResult.Pid) { throw "An ollama.exe in a folder with brackets did not start: $($brResult | ConvertTo-Json -Compress)" }
        } finally { Stop-TestServeRuns $brExe }

        # A20: after the first successful probe, Fleet waits up to the settle time for its own process to exit. An exit in that
        # time means that another server answered, because the second one stops at once when the address is in use. The probe is
        # replaced so that the answer comes from the second call on, and no timing decides the result.
        $probeReal = (Get-Command Test-FleetTcpListening -CommandType Function).ScriptBlock
        $probeLog = @{ Calls = 0 }
        Set-Item -Path Function:Test-FleetTcpListening -Value ({
            param([string]$HostName, [int]$Port, [int]$TimeoutMilliseconds = 500)
            $probeLog.Calls++
            $probeLog.Calls -gt 1
        }.GetNewClosure())
        try {
            # A stand-in that exits at once, with a settle time long enough to see it exit.
            $takenPort = Get-TestFreePort
            $takenResult = Start-FleetOllamaServer (New-TestLaunchManifest $olJobs $pwshExe $takenPort) 15000 10000
            # A stand-in that stays alive: the settle time passes with the process still running.
            $probeLog.Calls = 0
            $aliveResult = Start-FleetOllamaServer (New-TestLaunchManifest $olJobs $stubExe $takenPort) 15000 200
        } finally {
            Set-Item -Path Function:Test-FleetTcpListening -Value $probeReal
            Stop-TestServeRuns $stubExe
        }
        if ($takenResult.State -cne 'already-running' -or -not $takenResult.Listening -or $null -ne $takenResult.Pid -or $takenResult.Executable -cne $pwshExe -or
            $takenResult.Message -cne (Get-TestMessage 'O5' @{ addr = "127.0.0.1:$takenPort" })) {
            throw "A20: a server that stopped while another program held the address was not already-running with O5: $($takenResult | ConvertTo-Json -Compress)"
        }
        if ($aliveResult.State -cne 'started' -or -not $aliveResult.Listening -or -not $aliveResult.Pid -or $aliveResult.Message -cne (Get-TestMessage 'O6' @{ addr = "127.0.0.1:$takenPort" })) {
            throw "A20: a server that stayed up was not started with O6: $($aliveResult | ConvertTo-Json -Compress)"
        }
        # P5-2: Fleet's own server listened and then stopped within the settle time, and no other server listens. The answer was then
        # its own, so the state is unavailable with the exit code. The probe answers true once, for the first loop probe only.
        $probeLog.Calls = 0
        Set-Item -Path Function:Test-FleetTcpListening -Value ({
            param([string]$HostName, [int]$Port, [int]$TimeoutMilliseconds = 500)
            $probeLog.Calls++
            $probeLog.Calls -eq 2
        }.GetNewClosure())
        try { $stoppedResult = Start-FleetOllamaServer (New-TestLaunchManifest $olJobs $pwshExe $takenPort) 15000 10000 }
        finally { Set-Item -Path Function:Test-FleetTcpListening -Value $probeReal }
        $stoppedCode = [regex]::Match($stoppedResult.Message, 'exited with code (\w+),').Groups[1].Value
        if ($stoppedResult.State -cne 'unavailable' -or $stoppedResult.Listening -or $stoppedResult.Executable -cne $pwshExe -or
            $stoppedResult.Message -cne (Get-TestMessage 'O17' @{ code = $stoppedCode; addr = "127.0.0.1:$takenPort" })) {
            throw "P5-2: a server that listened and stopped, with no other server, was not unavailable with O17: $($stoppedResult | ConvertTo-Json -Compress)"
        }
        # O8: the server stays up but nothing answers before the deadline.
        Set-Item -Path Function:Test-FleetTcpListening -Value ({ param([string]$HostName, [int]$Port, [int]$TimeoutMilliseconds = 500) $false })
        try { $lateResult = Start-FleetOllamaServer (New-TestLaunchManifest $olJobs $stubExe $takenPort) 1000 }
        finally { Set-Item -Path Function:Test-FleetTcpListening -Value $probeReal; Stop-TestServeRuns $stubExe }
        if ($lateResult.State -cne 'started' -or $lateResult.Listening -or $lateResult.Message -cne (Get-TestMessage 'O8' @{ addr = "127.0.0.1:$takenPort"; seconds = 1 })) {
            throw "A17: a server that never listened was not started with O8: $($lateResult | ConvertTo-Json -Compress)"
        }
        # A19: an exception after the executable was found keeps the executable. The start is replaced by one that throws:
        # Windows answers a file that is not a program, started through the shell, with a dialog on the desktop.
        $serveReal = (Get-Command Start-FleetServeProcess -CommandType Function).ScriptBlock
        Set-Item -Path Function:Start-FleetServeProcess -Value { throw 'not a program' }
        try { $throwResult = Start-FleetOllamaServer (New-TestLaunchManifest $olJobs $stubExe (Get-TestFreePort)) 1000 }
        finally { Set-Item -Path Function:Start-FleetServeProcess -Value $serveReal }
        if ($throwResult.State -cne 'unavailable' -or $throwResult.Executable -cne $stubExe -or $throwResult.Message -cne (Get-TestMessage 'O9' @{ error = 'not a program' })) {
            throw "A19: an exception while starting was not unavailable with O9 and the executable: $($throwResult | ConvertTo-Json -Compress)"
        }
        Write-Output 'PASS: A plan with a problem is unavailable with its host, ollama.exe in a folder with brackets starts, and an address that another program holds is already-running.'

        # 10d. Invoke-FleetJobBatch applies -LaunchIds to a full launch only. A state file that no job owns makes the
        # state uncertain, so any job that the batch would open is blocked before it opens a window.
        $jbState = Join-Path $tmpRoot 'batch-state'
        [void][IO.Directory]::CreateDirectory($jbState)
        $jbHash = Get-FleetLaunchLockHash $olRoot
        $jbManifest = [pscustomobject]@{ PowerShell = $pwshExe; Terminal = $stubExe; Jobs = @($olJobs | ForEach-Object { [pscustomobject]$_ }) }
        [IO.File]::WriteAllText((Join-Path $jbState 'job-unowned.bogus.json'), '{}')
        Clear-TestStubRun $stubExe
        $jbNone = Invoke-FleetJobBatch $jbManifest '' $false $false $jbState $jbHash $olRoot '' @()
        if ($jbNone.Result -cne 'skipped' -or @($jbNone.Jobs).Count -ne 3 -or @($jbNone.Jobs | Where-Object { $_.Result -cne 'skipped' -or $_.Message -notmatch 'Not selected' }).Count -ne 0) {
            throw "An empty selection did not skip every job without scanning windows: $($jbNone | ConvertTo-Json -Compress -Depth 4)"
        }
        $jbSome = Invoke-FleetJobBatch $jbManifest '' $false $false $jbState $jbHash $olRoot '' @('job-1')
        $jbSomeResults = (@($jbSome.Jobs | Sort-Object Id | ForEach-Object { "$($_.Id)=$($_.Result)" })) -join ','
        if ($jbSome.Result -cne 'partial' -or $jbSomeResults -cne 'job-1=blocked,job-2=skipped,job-3=skipped') {
            throw "A one-job selection did not open only job-1: $jbSomeResults"
        }
        $jbJob = Invoke-FleetJobBatch $jbManifest 'job-2' $false $false $jbState $jbHash $olRoot '' @('job-1')
        if ($jbJob.Result -cne 'partial' -or @($jbJob.Jobs).Count -ne 1 -or $jbJob.Jobs[0].Id -cne 'job-2' -or $jbJob.Jobs[0].Result -cne 'blocked') {
            throw "-Job did not ignore the selection: $($jbJob | ConvertTo-Json -Compress -Depth 4)"
        }
        $jbAll = Invoke-FleetJobBatch $jbManifest '' $false $false $jbState $jbHash $olRoot ''
        if ($jbAll.Result -cne 'partial' -or @($jbAll.Jobs | Where-Object { $_.Result -cne 'blocked' }).Count -ne 0) {
            throw "A launch without a selection did not try every job: $($jbAll | ConvertTo-Json -Compress -Depth 4)"
        }
        if (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $stubExe) 'last-run.json')) { throw 'A batch that must not open a window ran the Terminal stub.' }
        Write-Output 'PASS: Invoke-FleetJobBatch -LaunchIds skips unselected jobs, and -Job ignores the selection.'

        # 10e. Start-Fleet applies the selector and the saved choice to a full launch.
        $lrPkg = Join-Path $tmpRoot 'pkg-launch'
        $lrRoot = Join-Path $tmpRoot 'launch-install'
        [void][IO.Directory]::CreateDirectory($lrPkg)
        [void][IO.Directory]::CreateDirectory($lrRoot)
        foreach ($file in Get-FleetUpdateFiles 3) {
            Copy-Item -LiteralPath (Join-Path $runtimeRoot $file) -Destination (Join-Path $lrPkg $file) -Force
        }
        $hLaunch = [ordered]@{}; foreach ($f in Get-FleetUpdateFiles 3) { $hLaunch[$f] = Get-FleetReleaseHash (Join-Path $lrPkg $f) }
        Write-FleetUpdateJson (Join-Path $lrPkg 'release.json') @{ Protocol = 3; Version = '2.2.0'; Files = $hLaunch }
        $ptrLaunch = Publish-FleetGeneration $lrRoot $lrPkg (Read-FleetRelease (Join-Path $lrPkg 'release.json'))
        Write-FleetUpdateJson (Join-Path $lrRoot 'installation.json') @{
            InstallRoot = $lrRoot; UpdateProtocol = 3; ReleaseVersion = '2.2.0'
            RuntimeDirectory = $ptrLaunch; SourceCommit = ''; AutoUpdateEnabled = $false; InstalledAtUtc = [DateTime]::UtcNow.ToString('o')
        }
        foreach ($f in @('Start-Fleet.ps1', 'FleetUpdate.ps1')) {
            Copy-Item -LiteralPath (Join-Path $runtimeRoot $f) -Destination (Join-Path $lrRoot $f) -Force
        }
        $lrPort = Get-TestFreePort
        $lrManifest = New-TestLaunchManifest $olJobs $stubExe $lrPort
        [IO.File]::WriteAllText((Join-Path $lrRoot 'manifest.json'), ($lrManifest | ConvertTo-Json -Depth 7))
        $lrStart = Join-Path $lrRoot 'Start-Fleet.ps1'
        $lrPrefs = Join-Path $lrRoot 'launch-preferences.json'
        $lrState = Join-Path $lrRoot 'state'
        $lrRuntime = Resolve-FleetRuntime $lrRoot (Get-Content -LiteralPath (Join-Path $lrRoot 'installation.json') -Raw | ConvertFrom-Json)
        $lrServeFile = Join-Path (Split-Path -Parent $stubExe) 'serve-runs.txt'
        if (Test-Path -LiteralPath $lrServeFile) { Remove-Item -LiteralPath $lrServeFile }

        # The selector runs before the launch lock: a second process takes the lock while the selector waits for the person.
        $lrMutexName = "Local\AgentFleet.$(Get-FleetEntryLockHash $lrRoot).Launch"
        $global:FleetTestPwsh = $pwshExe
        $global:FleetTestProbe = "`$probe = [Threading.Mutex]::new(`$false, '$lrMutexName'); try { if (`$probe.WaitOne(0)) { 'free'; `$probe.ReleaseMutex() } else { 'held' } } finally { `$probe.Dispose() }"
        $global:FleetTestMutexAnswer = ''
        $lrControl = [Threading.Mutex]::new($false, $lrMutexName)
        try {
            [void]$lrControl.WaitOne(0)
            $lrHeld = (& $pwshExe -NoLogo -NoProfile -Command $global:FleetTestProbe | Out-String).Trim()
        } finally {
            $lrControl.ReleaseMutex()
            $lrControl.Dispose()
        }
        if ($lrHeld -cne 'held') { throw "The mutex probe cannot see a held launch lock, so the selector check proves nothing: '$lrHeld'" }
        Clear-TestStubRun $stubExe
        Set-TestSelector $null
        $global:FleetTestSelector.Before = { $global:FleetTestMutexAnswer = (& $global:FleetTestPwsh -NoLogo -NoProfile -Command $global:FleetTestProbe | Out-String).Trim() }

        # Cancel starts nothing and saves nothing.
        $lrRun = Invoke-TestStartFleet $lrStart @{ LaunchSelector = $testSelector; NoUpdate = $true }
        if ($global:FleetTestMutexAnswer -cne 'free') { throw "Start-Fleet held the launch lock while the selector was open: '$($global:FleetTestMutexAnswer)'" }
        $lrRecord = Join-Path (Split-Path -Parent $stubExe) 'last-run.json'
        if ($lrRun.ExitCode -ne 0 -or $global:FleetTestSelector.Calls -ne 1) { throw "Cancel did not exit 0 after one prompt: exit $($lrRun.ExitCode), calls $($global:FleetTestSelector.Calls), $($lrRun.Text) $($lrRun.Other)" }
        if ($lrRun.Text -notmatch [regex]::Escape((Get-TestMessage 'N1'))) { throw "A12: Cancel did not print N1: $($lrRun.Text) $($lrRun.Other)" }
        $lrQuietCancel = Invoke-TestStartFleet $lrStart @{ LaunchSelector = $testSelector; NoUpdate = $true; Quiet = $true }
        if ($lrQuietCancel.ExitCode -ne 0 -or $lrQuietCancel.Text.Trim() -or $lrQuietCancel.Other.Trim()) { throw "A12: a quiet Cancel printed something: $($lrQuietCancel.Text) $($lrQuietCancel.Other)" }
        if (@(Get-ChildItem -LiteralPath $lrState -Filter 'job-*.pending.json' -ErrorAction SilentlyContinue).Count -ne 0 -or (Test-Path -LiteralPath $lrPrefs) -or
            (Test-Path -LiteralPath $lrRecord) -or @(Get-TestServeRuns $stubExe).Count -ne 0 -or (Test-FleetTcpListening '127.0.0.1' $lrPort)) {
            throw 'Cancel saved a choice, wrote a pending launch, ran the Terminal stub, or started ollama.'
        }
        $global:FleetTestSelector.Before = $null

        # Without a desktop session a full launch does not ask. The child runs with -NonInteractive, so no window can open.
        $lrChild = & $pwshExe -NoLogo -NoProfile -NonInteractive -File (Join-Path $lrRuntime 'Fleet.ps1') -InstallRoot $lrRoot -SelectLaunch 2>&1 | Out-String
        $lrDecision = ConvertFrom-TestJsonOutput $lrChild
        if ($LASTEXITCODE -ne 0 -or $lrDecision.Result -cne 'launch' -or $lrDecision.Prompted -or $lrDecision.Reason -cne 'non-interactive' -or (Test-Path -LiteralPath $lrPrefs)) {
            throw "A non-interactive -SelectLaunch asked or saved: exit $LASTEXITCODE, $lrChild"
        }
        # A11: -Select where no one can answer is a usage error: one line, exit 2, no stack trace. A quiet launch shows it as the popup.
        $lrChildText = & $pwshExe -NoLogo -NoProfile -NonInteractive -File $lrStart -Select 2>&1 | Out-String
        $lrChild = $lrChildText -replace '\s+', ' '
        if ($LASTEXITCODE -ne 2 -or -not $lrChild.Contains('-Select needs an interactive desktop session.') -or @($lrChildText -split '\r?\n' | Where-Object { $_.Trim() }).Count -ne 1 -or
            $lrChildText -match 'CategoryInfo|FullyQualifiedErrorId|At line:|ScriptStackTrace' -or (Test-Path -LiteralPath $lrPrefs) -or (Test-Path -LiteralPath $lrRecord)) {
            throw "A11: Start-Fleet -Select without a desktop session did not exit 2 with one line: exit $LASTEXITCODE, $lrChildText"
        }
        $lrQuietSelect = Invoke-TestQuietStart $lrStart -Select
        if ($lrQuietSelect.ExitCode -ne 2 -or $lrQuietSelect.Notice -cne 'Agent Fleet could not start: -Select needs an interactive desktop session.' -or (Test-Path -LiteralPath $lrPrefs)) {
            throw "A11: a quiet -Select without a desktop session did not show the popup without the -Rollback hint and exit 2: exit $($lrQuietSelect.ExitCode), '$($lrQuietSelect.Notice)', $($lrQuietSelect.Output)"
        }

        # Every job off, ollama on, remembered: the launch opens no window and starts the server once.
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $false; 'job-2' = $false; 'job-3' = $false } $true $true)
        $lrRun = Invoke-TestStartFleet $lrStart @{ LaunchSelector = $testSelector; NoUpdate = $true }
        if ($lrRun.ExitCode -ne 0 -or $global:FleetTestSelector.Calls -ne 1) { throw "The launch with no job selected failed: exit $($lrRun.ExitCode), calls $($global:FleetTestSelector.Calls), $($lrRun.Text) $($lrRun.Other)" }
        $lrOutcome = ConvertFrom-TestJsonOutput $lrRun.Text
        if ($lrOutcome.Result -cne 'skipped' -or @($lrOutcome.Jobs).Count -ne 3 -or @($lrOutcome.Jobs | Where-Object { $_.Result -cne 'skipped' }).Count -ne 0) {
            throw "A launch with no job selected did not skip every job: $($lrRun.Text)"
        }
        # A9 (a): no job but ollama selected starts ollama and gives no notice.
        if (($lrRun.Text + $lrRun.Other) -match 'started nothing') { throw "A9: a choice with ollama and no job gave the started-nothing notice: $($lrRun.Text) $($lrRun.Other)" }
        # A18: a started or already-running server prints no human line. The outcome JSON carries it.
        if ($lrRun.Text -match '(?m)^ollama serve:') { throw "A18: a started server printed a human line: $($lrRun.Text)" }
        $lrOllama = $lrOutcome.Launch.Services.Ollama
        if ($lrOutcome.Launch.Selection -cne 'saved' -or -not $lrOutcome.Launch.DontAskAgain -or @($lrOutcome.Launch.SelectedJobs).Count -ne 0 -or
            @($lrOutcome.Launch.SkippedJobs).Count -ne 3 -or $lrOllama.State -cne 'started' -or -not $lrOllama.Listening -or -not $lrOllama.Pid) {
            throw "The launch report is wrong: $($lrOutcome.Launch | ConvertTo-Json -Compress -Depth 5)"
        }
        $lrPrefsSaved = Read-TestPreferences $lrPrefs
        if ($lrPrefsSaved.DontAskAgain -ne $true -or $lrPrefsSaved.Services.Ollama -ne $true -or $lrPrefsSaved.Jobs.'job-2' -ne $false) { throw 'The launch did not save the answer.' }
        if (@(Get-TestServeRuns $stubExe).Count -ne 1 -or (Test-Path -LiteralPath $lrRecord) -or
            @(Get-ChildItem -LiteralPath $lrState -Filter 'job-*.pending.json' -ErrorAction SilentlyContinue).Count -ne 0) {
            throw 'The launch with no job selected opened a window or started ollama more or less than once.'
        }

        # A second launch keeps the choice: the selector does not run, and the running server is not started again.
        Set-TestSelector $null 'The selector ran although the choice is remembered.'
        $lrRun = Invoke-TestStartFleet $lrStart @{ LaunchSelector = $testSelector; NoUpdate = $true }
        $lrOutcome = ConvertFrom-TestJsonOutput $lrRun.Text
        if ($global:FleetTestSelector.Calls -ne 0 -or $lrRun.ExitCode -ne 0 -or $lrOutcome.Result -cne 'skipped' -or $lrOutcome.Launch.Services.Ollama.State -cne 'already-running' -or
            @(Get-TestServeRuns $stubExe).Count -ne 1) {
            throw "The second launch asked again or started ollama again: calls $($global:FleetTestSelector.Calls), exit $($lrRun.ExitCode), $($lrRun.Text), runs $(@(Get-TestServeRuns $stubExe).Count)"
        }

        # -Select asks again although the choice is remembered, and shows it.
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $false; 'job-2' = $false; 'job-3' = $false } $true $true)
        $lrRun = Invoke-TestStartFleet $lrStart @{ Select = $true; LaunchSelector = $testSelector; NoUpdate = $true }
        if ($global:FleetTestSelector.Calls -ne 1 -or $lrRun.ExitCode -ne 0 -or -not $global:FleetTestSelector.Model.DontAskAgain -or (ConvertFrom-TestJsonOutput $lrRun.Text).Result -cne 'skipped') {
            throw "-Select did not open the selector over a remembered choice: calls $($global:FleetTestSelector.Calls), exit $($lrRun.ExitCode), $($lrRun.Text) $($lrRun.Other)"
        }
        # P5-4: the launch applies the choice that the selector returned, not the file. A child process holds the launch lock while
        # the selector is open, waits until Start-Fleet has saved the answer, saves another choice (no ollama, not remembered) and
        # lets go, so that the second save happens before the launch reads anything.
        Stop-TestServeRuns $stubExe
        Remove-Item -LiteralPath (Join-Path (Split-Path -Parent $stubExe) 'serve-runs.txt') -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $lrPrefs
        $p54Ready = Join-Path $tmpRoot 'p54-ready.txt'
        if (Test-Path -LiteralPath $p54Ready) { Remove-Item -LiteralPath $p54Ready }
        $p54Script = Join-Path $tmpRoot 'p54-second-write.ps1'
        [IO.File]::WriteAllText($p54Script, @'
param([string]$MutexName, [string]$Prefs, [string]$Ready)
$mutex = [Threading.Mutex]::new($false, $MutexName)
[void]$mutex.WaitOne()
try {
    [IO.File]::WriteAllText($Ready, 'held')
    $limit = [DateTime]::UtcNow.AddSeconds(60)
    while ([DateTime]::UtcNow -lt $limit) {
        $text = try { [IO.File]::ReadAllText($Prefs) } catch { '' }
        if ($text -match 'SavedAtUtc') { break }
        Start-Sleep -Milliseconds 50
    }
    [IO.File]::WriteAllText($Prefs, '{ "SchemaVersion": 1, "DontAskAgain": false, "Jobs": { "job-1": false, "job-2": false, "job-3": false }, "Services": { "Ollama": false } }')
} finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
'@)
        $global:FleetTestP54 = @{ Command = ('-NoLogo -NoProfile -NonInteractive -File "{0}" "{1}" "{2}" "{3}"' -f $p54Script, $lrMutexName, $lrPrefs, $p54Ready); Ready = $p54Ready; Process = $null }
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $false; 'job-2' = $false; 'job-3' = $false } $true $true)
        $global:FleetTestSelector.Before = {
            $p54 = $global:FleetTestP54
            $p54.Process = Start-Process -FilePath $global:FleetTestPwsh -ArgumentList $p54.Command -PassThru -WindowStyle Hidden
            $limit = [DateTime]::UtcNow.AddSeconds(60)
            while (-not (Test-Path -LiteralPath $p54.Ready) -and [DateTime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 50 }
        }
        $lrRun = Invoke-TestStartFleet $lrStart @{ LaunchSelector = $testSelector; NoUpdate = $true }
        $global:FleetTestSelector.Before = $null
        if (-not $global:FleetTestP54.Process.WaitForExit(30000)) { throw 'P5-4: the helper that saves the second choice did not finish.' }
        $p54Saved = Read-TestPreferences $lrPrefs
        if ($p54Saved.Services.Ollama -ne $false -or $p54Saved.DontAskAgain -ne $false -or -not (Test-Path -LiteralPath $p54Ready)) {
            throw "P5-4: the second save did not reach the preferences, so the check proves nothing: $([IO.File]::ReadAllText($lrPrefs))"
        }
        $p54Outcome = ConvertFrom-TestJsonOutput $lrRun.Text
        if ($lrRun.ExitCode -ne 0 -or $p54Outcome.Launch.Services.Ollama.State -cne 'started' -or -not $p54Outcome.Launch.DontAskAgain -or @($p54Outcome.Launch.SelectedJobs).Count -ne 0 -or
            @(Get-TestServeRuns $stubExe).Count -ne 1) {
            throw "P5-4: the launch applied the file that another command saved, not the choice that the selector returned: exit $($lrRun.ExitCode), $($lrRun.Text) $($lrRun.Other)"
        }
        Write-Output 'PASS: Start-Fleet asks before the launch lock, cancels cleanly, remembers the choice, starts ollama once, and -Select asks again.'

        # 10f. The saved choice shows in -PrintPlan and -Status, and -Select is refused for every targeted command.
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $false; 'job-3' = $true } $true $true)
        [void](Invoke-FleetLaunchSelection $lrManifest $lrRoot '' $true $true $testSelector)
        $lrPrefsText = [IO.File]::ReadAllText($lrPrefs)
        $lrRun = Invoke-TestStartFleet $lrStart @{ PrintPlan = $true }
        $lrPlan = ConvertFrom-TestJsonOutput $lrRun.Text
        if ($lrRun.ExitCode -ne 0 -or (@($lrPlan.Windows[0].Jobs | ForEach-Object Id) -join ',') -cne 'job-1,job-3' -or (@($lrPlan.Launch.SkippedJobs) -join ',') -cne 'job-2' -or
            (@($lrPlan.Launch.SelectedJobs) -join ',') -cne 'job-1,job-3' -or $lrPlan.Launch.Selection -cne 'saved' -or $lrPlan.Launch.Services.Ollama.State -cne 'already-running') {
            throw "-PrintPlan did not show the saved selection: exit $($lrRun.ExitCode), $($lrRun.Text) $($lrRun.Other)"
        }
        $lrRun = Invoke-TestStartFleet $lrStart @{ PrintPlan = $true; Job = 'job-2' }
        $lrPlan = ConvertFrom-TestJsonOutput $lrRun.Text
        # A16: the plan always has a Launch key, and it is null with -Job.
        if ($lrRun.ExitCode -ne 0 -or (@($lrPlan.Windows | ForEach-Object Id) -join ',') -cne 'job-2' -or $null -ne $lrPlan.Launch -or 'Launch' -cnotin $lrPlan.PSObject.Properties.Name) {
            throw "-PrintPlan -Job applied the saved selection: $($lrRun.Text) $($lrRun.Other)"
        }
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $false; 'job-2' = $false; 'job-3' = $false } $false $true)
        [void](Invoke-FleetLaunchSelection $lrManifest $lrRoot '' $true $true $testSelector)
        $lrRun = Invoke-TestStartFleet $lrStart @{ PrintPlan = $true }
        $lrPlan = ConvertFrom-TestJsonOutput $lrRun.Text
        if ($lrRun.ExitCode -ne 0 -or @($lrPlan.Windows).Count -ne 0 -or @($lrPlan.Launch.SkippedJobs).Count -ne 3 -or $lrPlan.Launch.Services.Ollama.State -cne 'disabled') {
            throw "-PrintPlan with no job selected did not plan an empty launch: $($lrRun.Text) $($lrRun.Other)"
        }
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $false; 'job-3' = $true } $true $true)
        [void](Invoke-FleetLaunchSelection $lrManifest $lrRoot '' $true $true $testSelector)
        $lrPrefsText = [IO.File]::ReadAllText($lrPrefs)

        $lrRun = Invoke-TestStartFleet $lrStart @{ Status = $true; Json = $true }
        $lrStatus = ConvertFrom-TestJsonOutput $lrRun.Text
        $lrLaunch = $lrStatus.Launch
        if ($null -eq $lrLaunch -or $lrLaunch.Selection -cne 'saved' -or -not $lrLaunch.DontAskAgain -or (@($lrLaunch.SelectedJobs) -join ',') -cne 'job-1,job-3' -or
            (@($lrLaunch.SkippedJobs) -join ',') -cne 'job-2' -or -not $lrLaunch.Services.Ollama.Selected -or $lrLaunch.Services.Ollama.State -cne 'already-running' -or
            $lrLaunch.Services.Ollama.Host -cne "127.0.0.1:$lrPort") {
            throw "-Status -Json lacks the launch selection: $($lrRun.Text)"
        }
        $lrRun = Invoke-TestStartFleet $lrStart @{ Status = $true }
        if ($lrRun.Text -notmatch 'Launch selection \(saved, remembered\): job-1, job-3; skipped: job-2' -or $lrRun.Text -notmatch "ollama serve: already-running \(127\.0\.0\.1:$lrPort\)") {
            throw "-Status text lacks the launch selection lines: $($lrRun.Text)"
        }
        # The watch view formats the status on its own, and a merge once dropped these lines from it.
        $lrRun = Invoke-TestStartFleet $lrStart @{ Status = $true; Watch = $true; MaxIterations = 1 }
        if ($lrRun.Text -notmatch 'Launch selection \(saved, remembered\): job-1, job-3; skipped: job-2' -or $lrRun.Text -notmatch "ollama serve: already-running \(127\.0\.0\.1:$lrPort\)") {
            throw "-Status -Watch text lacks the launch selection lines: $($lrRun.Text)"
        }
        Stop-TestServeRuns $stubExe
        $lrRun = Invoke-TestStartFleet $lrStart @{ Status = $true; Json = $true }
        $lrLaunch = (ConvertFrom-TestJsonOutput $lrRun.Text).Launch
        if ($lrLaunch.Services.Ollama.State -cne 'not-running' -or $lrLaunch.Services.Ollama.Listening) { throw "-Status did not see that the server stopped: $($lrLaunch | ConvertTo-Json -Compress -Depth 5)" }

        # N7b names every conflicting flag. A41: -Select with -Status is a usage error too, and no JSON object is printed.
        foreach ($case in @(
            @{ Arguments = @('-Status', '-Select'); Flags = '-Status' },
            @{ Arguments = @('-Status', '-Json', '-Select'); Flags = '-Status' },
            @{ Arguments = @('-PrintPlan', '-Select'); Flags = '-PrintPlan' },
            @{ Arguments = @('-Job', 'job-1', '-Select'); Flags = '-Job' },
            @{ Arguments = @('-PrintPlan', '-Job', 'job-1', '-Arrange', '-Select'); Flags = '-PrintPlan, -Job, -Arrange' })) {
            # -NonInteractive: a command that wrongly reaches the selector fails at once instead of opening the window.
            $rejectedText = & $pwshExe -NoLogo -NoProfile -NonInteractive -File $lrStart @($case.Arguments) 2>&1 | Out-String
            $rejected = $rejectedText -replace '\s+', ' '
            if ($LASTEXITCODE -ne 2 -or -not $rejected.Contains((Get-TestMessage 'N7b' @{ flags = $case.Flags })) -or $rejectedText.Contains('SchemaVersion')) {
                throw "Start-Fleet $($case.Arguments -join ' ') was not refused with N7b and exit 2: exit $LASTEXITCODE, $rejected"
            }
        }
        Set-TestSelector $null
        $lrRun = Invoke-TestStartFleet $lrStart @{ Job = 'job-1'; LaunchSelector = $testSelector }
        if ($lrRun.ExitCode -ne 2 -or $global:FleetTestSelector.Calls -ne 0) { throw "-Job with -LaunchSelector was not refused with exit 2: exit $($lrRun.ExitCode), calls $($global:FleetTestSelector.Calls), $($lrRun.Text) $($lrRun.Other)" }
        if ([IO.File]::ReadAllText($lrPrefs) -cne $lrPrefsText -or @(Get-TestServeRuns $stubExe).Count -ne 1) { throw 'A refused -Select changed the preferences or started ollama.' }
        Write-Output 'PASS: -PrintPlan and -Status show the saved selection, and -Select is refused for targeted commands.'

        # A copy of the stub named WindowsTerminal.exe owns a hidden window that carries the properties of $JobId, as a launch
        # registers them for a job of a shared window, and the state files of that job are written under $Root. The caller stops
        # the process that the result holds.
        function Start-TestSharedWindow([string]$Root, [string]$JobId) {
            $state = Join-Path $Root 'state'
            [void][IO.Directory]::CreateDirectory($state)
            $manifest = New-TestLaunchManifest $olJobs '' 0
            $manifest.JobsLayout = 'SingleWindow'
            $hash = Get-FleetLaunchLockHash $Root
            $openFleet = Join-Path $runtimeRoot 'Open-Fleet.ps1'
            $plan = @(Get-FleetJobs $manifest $Root $openFleet '' '' ([string[]]@($JobId)))[0]
            $window = New-FleetSingleWindowPlan $pwshExe $openFleet $Root $hash $plan.WindowNonce @($plan) @{} ''
            Write-FleetJobState $plan.ContextPath ([ordered]@{
                Nonce = $plan.Nonce; InstallationTag = $hash; Id = $plan.Id; Client = $plan.Client
                Tab = $plan.Tab; Directory = $plan.Directory; GitDirectory = $plan.GitDirectory; ObservedHead = $plan.ObservedHead
                NativeExecutable = $plan.NativeExecutable; NativeArguments = $plan.NativeArguments; NativeEnv = $plan.NativeEnv
                WindowName = $window.WindowName; Title = $window.Title; TitleMode = 'Native'
                Layout = 'SingleWindow'; WindowNonce = $window.WindowNonce
            })
            Write-FleetJobState $plan.InstancePath ([ordered]@{
                Id = $plan.Id; Client = $plan.Client; Directory = $plan.Directory
                GitDirectory = $plan.GitDirectory; ObservedHead = $plan.ObservedHead; NativeExecutable = $plan.NativeExecutable
                InstallationTag = $hash; Property = $plan.Property; InstanceProperty = $plan.InstanceProperty
                WindowName = $window.WindowName; Title = $window.Title; TitleMode = 'Native'; ContextPath = $plan.ContextPath
                Layout = 'SingleWindow'; LaunchNonce = $plan.Nonce; WindowNonce = $window.WindowNonce; WindowProperty = $window.WindowProperty
                BootId = Get-FleetBootId
            })
            $fakeDir = Join-Path $tmpRoot ('fake-terminal-' + (Split-Path -Leaf $Root))
            Copy-Item -LiteralPath (Split-Path -Parent $stubExe) -Destination $fakeDir -Recurse
            Rename-Item -LiteralPath (Join-Path $fakeDir 'stub.exe') -NewName 'WindowsTerminal.exe'
            $fakeArguments = ConvertTo-FleetCommandLine @('window', $window.Title, $plan.Property, $plan.InstanceProperty, "AgentFleet.$hash.Jobs", $window.WindowProperty)
            $process = Start-Process -FilePath (Join-Path $fakeDir 'WindowsTerminal.exe') -ArgumentList $fakeArguments -WindowStyle Hidden -PassThru
            try {
                $clock = [Diagnostics.Stopwatch]::StartNew()
                while (@([FleetWindow]::Find($plan.InstanceProperty)).Count -ne 1) {
                    if ($clock.ElapsedMilliseconds -gt 15000) { throw 'The stand-in for the shared Terminal window did not appear.' }
                    Start-Sleep -Milliseconds 100
                }
            } catch {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
                throw
            }
            [pscustomobject]@{ Manifest = $manifest; State = $state; Hash = $hash; Root = $Root; Process = $process }
        }

        # 10g. With SingleWindow, an open shared window that holds only jobs that the selection skips still counts: the
        # selected job opens in a window of its own, and no second shared window opens.
        $sw = Start-TestSharedWindow (Join-Path $tmpRoot 'single-install') 'job-2'
        try {
            Clear-TestStubRun $stubExe
            $swResult = Invoke-FleetJobBatch $sw.Manifest '' $false $false $sw.State $sw.Hash $sw.Root '' ([string[]]@('job-1'))
            $swArgs = @((Wait-TestStubRun $stubExe).Args) -join '|'
            if ($swArgs -cnotmatch "^-w\|AgentFleetJob-$($sw.Hash)-job-1-[a-f0-9]{32}\|new-tab" -or $swArgs -match 'AgentFleetJobs-') {
                throw "A job that the selection added did not open in its own window beside the open shared window: $swArgs"
            }
            $swSkipped = @($swResult.Jobs | Where-Object { $_.Id -ceq 'job-2' })
            if ($swSkipped.Count -ne 1 -or $swSkipped[0].Result -cne 'skipped') { throw "The skipped job was touched: $($swResult | ConvertTo-Json -Compress -Depth 4)" }
        } finally {
            Stop-Process -Id $sw.Process.Id -Force -ErrorAction SilentlyContinue
        }
        Write-Output 'PASS: An open shared window of skipped jobs takes no second shared window.'

        # 10g2. Only a live window of a job that the manifest still lists stops a new shared window. The state file of a removed
        # job keeps its window accounted for, so that the state is not uncertain, but the jobs that are left open together.
        $swGone = Start-TestSharedWindow (Join-Path $tmpRoot 'single-install-removed') 'job-2'
        try {
            $swGoneManifest = New-TestLaunchManifest @($olJobs | Where-Object { $_.Id -cne 'job-2' }) '' 0
            $swGoneManifest.JobsLayout = 'SingleWindow'
            Clear-TestStubRun $stubExe
            $swGoneResult = Invoke-FleetJobBatch $swGoneManifest '' $false $false $swGone.State $swGone.Hash $swGone.Root ''
            $swGoneArgs = @((Wait-TestStubRun $stubExe).Args) -join '|'
            if ($swGoneArgs -cnotmatch "^-w\|AgentFleetJobs-$($swGone.Hash)-[a-f0-9]{32}\|new-tab" -or $swGoneArgs -match 'AgentFleetJob-') {
                throw "A removed job with an open window kept the other jobs out of a shared window: $swGoneArgs $($swGoneResult | ConvertTo-Json -Compress -Depth 4)"
            }
        } finally {
            Stop-Process -Id $swGone.Process.Id -Force -ErrorAction SilentlyContinue
        }
        Write-Output 'PASS: The open window of a removed job takes no part in the choice of a shared window.'

        # 10h. Rules around the selection: distinct worktrees, a failing job, an unreadable manifest, and an empty remembered choice.
        $mfPath = Join-Path $lrRoot 'manifest.json'
        $mfValid = [IO.File]::ReadAllText($mfPath)
        $dwOpenFleet = Join-Path $runtimeRoot 'Open-Fleet.ps1'
        # Two jobs in one worktree are refused also when the selection leaves one of them out, as long as the other directories are readable.
        $dwJobs = @(
            @{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0] },
            @{ Id = 'job-2'; Client = 'Claude'; Directory = $workers[0] },
            @{ Id = 'job-3'; Client = 'OpenCode'; Directory = $workers[2] })
        $dwManifest = New-TestLaunchManifest $dwJobs '' 0
        # A36: two jobs of which one is not selected are refused by the text of their directories, naming both, before any Git command.
        # Two selected jobs keep the Git check.
        $dwDir = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($workers[0]))
        $dwNamed = Get-TestMessage 'N8' @{ a = 'job-1'; b = 'job-2'; dir = $dwDir }
        foreach ($dwCase in @(
            @{ Ids = $null; Expected = 'Workers must identify distinct Git worktrees.' },
            @{ Ids = [string[]]@('job-1'); Expected = $dwNamed },
            @{ Ids = [string[]]@('job-3'); Expected = $dwNamed })) {
            $dwMessage = ''
            if ($null -ne $dwCase.Ids) { Set-Item -Path Function:git -Value { throw 'A git command ran.' } }
            try { [void](Get-FleetJobs $dwManifest $olRoot $dwOpenFleet '' '' $dwCase.Ids) } catch { $dwMessage = $_.Exception.Message }
            finally { if (Test-Path -Path Function:git) { Remove-Item -Path Function:git } }
            if ($dwMessage -cne $dwCase.Expected) { throw "Jobs in one worktree gave '$dwMessage' for the selection '$($dwCase.Ids -join ',')', not '$($dwCase.Expected)'." }
        }
        $dwGone = New-TestLaunchManifest @(
            @{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0] },
            @{ Id = 'job-2'; Client = 'Claude'; Directory = (Join-Path $tmpRoot 'no-such-worktree') },
            @{ Id = 'job-3'; Client = 'OpenCode'; Directory = $workers[2] }) '' 0
        if (@(Get-FleetJobs $dwGone $olRoot $dwOpenFleet '' '' ([string[]]@('job-1'))).Count -ne 1) { throw 'A skipped job with a missing directory blocked the selected job.' }
        # A directory with a NUL blocks nothing when its job is skipped (GetFullPath refuses a NUL), and a selected job with one is
        # refused in one line, the same line as the Unix launcher gives.
        $dwNulDir = "$(Join-Path $tmpRoot 'nul-worktree')$([char]0)x"
        $dwNul = New-TestLaunchManifest @(
            @{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0] },
            @{ Id = 'job-2'; Client = 'Claude'; Directory = $dwNulDir },
            @{ Id = 'job-3'; Client = 'OpenCode'; Directory = $dwNulDir }) '' 0
        if (@(Get-FleetJobs $dwNul $olRoot $dwOpenFleet '' '' ([string[]]@('job-1'))).Count -ne 1) { throw 'A skipped job with a NUL in its directory blocked the selected job.' }
        foreach ($nulCase in @(@{ Ids = [string[]]@('job-2'); Id = 'job-2' }, @{ Ids = [string[]]@('job-1', 'job-3'); Id = 'job-3' }, @{ Ids = $null; Id = 'job-2' })) {
            $nulMessage = ''
            try { [void](Get-FleetJobs $dwNul $olRoot $dwOpenFleet '' '' $nulCase.Ids) } catch { $nulMessage = $_.Exception.Message }
            if ($nulMessage -cne (Get-TestMessage 'N9' @{ id = $nulCase.Id })) { throw "A selected job with a NUL in its directory gave '$nulMessage' for the selection '$($nulCase.Ids -join ',')'." }
        }
        # The NUL line is the answer whatever else is wrong with the directory: a semicolon, or a path that is not absolute.
        foreach ($nulMixed in @("$(Join-Path $tmpRoot 'semi;worktree')$([char]0)x", "relative$([char]0)worktree", "relative;$([char]0)worktree")) {
            $nulMixedManifest = New-TestLaunchManifest @(@{ Id = 'job-1'; Client = 'Codex'; Directory = $nulMixed }) '' 0
            $nulMixedMessage = ''
            try { [void](Get-FleetJobs $nulMixedManifest $olRoot $dwOpenFleet '' '' $null) } catch { $nulMixedMessage = $_.Exception.Message }
            if ($nulMixedMessage -cne (Get-TestMessage 'N9' @{ id = 'job-1' })) { throw "A directory with a NUL and another fault gave '$nulMixedMessage', not the NUL line." }
        }
        Write-Output 'PASS: A NUL in a job directory blocks nothing when the job is skipped and is refused in one line when it is selected.'
        [IO.File]::WriteAllText($mfPath, ($dwManifest | ConvertTo-Json -Depth 7))
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $false; 'job-3' = $true } $false $true)
        [void](Invoke-FleetLaunchSelection $dwManifest $lrRoot '' $true $true $testSelector)
        $dwText = ''
        try { $dwRun = Invoke-TestStartFleet $lrStart @{ PrintPlan = $true }; $dwText = $dwRun.Text + $dwRun.Other } catch { $dwText = $_.Exception.Message }
        if (-not $dwText.Contains($dwNamed)) { throw "-PrintPlan accepted two jobs in one worktree: $dwText" }

        # A8: a job list that cannot launch fails before the preferences are read and before any prompt: nothing is asked, saved or started.
        $ajDirectory = $workers[0]
        $ajBad = @(
            @{ Name = 'no jobs'; Jobs = @(); Expected = 'Configure 1 to 16 Jobs entries.' },
            @{ Name = '17 jobs'; Jobs = @(1..17 | ForEach-Object { @{ Id = "job-$_"; Client = 'Codex'; Directory = $ajDirectory } }); Expected = 'Configure 1 to 16 Jobs entries.' },
            @{ Name = 'entry that is not an object'; Jobs = @('job-1'); Expected = 'Each Jobs entry must be an object.' },
            @{ Name = 'ID with an underscore'; Jobs = @(@{ Id = 'Bad_ID'; Client = 'Codex'; Directory = $ajDirectory }); Expected = 'Every Jobs entry needs an explicit lowercase ASCII ID of 1 to 32 filename-safe characters.' },
            @{ Name = 'ID that ends with a newline'; Jobs = @(@{ Id = "job-1`n"; Client = 'Codex'; Directory = $ajDirectory }); Expected = 'Every Jobs entry needs an explicit lowercase ASCII ID of 1 to 32 filename-safe characters.' },
            @{ Name = 'ID in capitals'; Jobs = @(@{ Id = 'BAD'; Client = 'Codex'; Directory = $ajDirectory }); Expected = 'Every Jobs entry needs an explicit lowercase ASCII ID of 1 to 32 filename-safe characters.' },
            @{ Name = 'duplicate ID'; Jobs = @(@{ Id = 'job-1'; Client = 'Codex'; Directory = $ajDirectory }, @{ Id = 'job-1'; Client = 'Claude'; Directory = $workers[1] }); Expected = 'The Jobs ID is duplicated: job-1' })
        $ajRoot = Join-Path $tmpRoot 'bad-jobs'
        [void][IO.Directory]::CreateDirectory($ajRoot)
        foreach ($ajCase in $ajBad) {
            $ajManifest = New-TestLaunchManifest $ajCase.Jobs $stubExe $lrPort
            foreach ($ajForce in @($false, $true)) {
                foreach ($ajInteractive in @($false, $true)) {
                    Set-TestSelector (New-TestAnswer @{ 'job-1' = $true } $false $true)
                    $ajMessage = ''
                    try { [void](Invoke-FleetLaunchSelection $ajManifest $ajRoot '' $ajForce $ajInteractive $testSelector) } catch { $ajMessage = $_.Exception.Message }
                    if ($ajMessage -cne $ajCase.Expected -or $global:FleetTestSelector.Calls -ne 0 -or (Test-Path -LiteralPath (Get-FleetLaunchPreferencesPath $ajRoot))) {
                        throw "A8: $($ajCase.Name) (force $ajForce, interactive $ajInteractive) gave '$ajMessage' after $($global:FleetTestSelector.Calls) prompts, not '$($ajCase.Expected)' before any prompt."
                    }
                }
            }
        }
        $ajRunPrefs = [IO.File]::ReadAllText($lrPrefs)
        $ajServes = @(Get-TestServeRuns $stubExe).Count
        # P4-4: the error comes once, from the launch, and Start-Fleet does not also say that the selector could not run. A manifest that is
        # missing or not JSON is the same case. A8 adds the first three cases, P4-4 the last two.
        # The parser's own message is the reason that the error gives, so each PowerShell is checked against the text that it gives.
        $ajParserMessage = try { [void](ConvertFrom-FleetManifestJson '{ not json'); '' } catch { $_.Exception.Message }
        if (-not $ajParserMessage) { throw 'A8: ConvertFrom-Json accepted { not json, so the check of the reason proves nothing.' }
        $ajUnreadable = @(
            @{ Name = 'missing manifest'; Write = $null; Expected = 'The Fleet manifest is missing' },
            @{ Name = 'manifest that is not JSON'; Write = '{ not json'; Expected = $ajParserMessage })
        $ajCases = @(@($ajBad | Where-Object { $_.Name -in @('no jobs', 'ID with an underscore', 'duplicate ID') }) | ForEach-Object { @{ Name = $_.Name; Write = (New-TestLaunchManifest $_.Jobs $stubExe $lrPort | ConvertTo-Json -Depth 7); Expected = $_.Expected } }) + $ajUnreadable
        foreach ($ajCase in $ajCases) {
            if ($null -eq $ajCase.Write) { Remove-Item -LiteralPath $mfPath } else { [IO.File]::WriteAllText($mfPath, $ajCase.Write) }
            foreach ($ajSelect in @($false, $true)) {
                Set-TestSelector (New-TestAnswer @{ 'job-1' = $true } $false $true)
                $ajArguments = @{ LaunchSelector = $testSelector; NoUpdate = $true }
                if ($ajSelect) { $ajArguments.Select = $true }
                $ajMessage = ''
                $ajWarnings = [Collections.Generic.List[string]]::new()
                try { & $lrStart @ajArguments 3>&1 | ForEach-Object { $ajWarnings.Add([string]$_) } } catch { $ajMessage = $_.Exception.Message }
                if (-not $ajMessage -or -not $ajMessage.Contains($ajCase.Expected) -or $global:FleetTestSelector.Calls -ne 0 -or [IO.File]::ReadAllText($lrPrefs) -cne $ajRunPrefs -or @(Get-TestServeRuns $stubExe).Count -ne $ajServes) {
                    throw "A8: Start-Fleet with $($ajCase.Name) (select $ajSelect) did not fail with '$($ajCase.Expected)' before any prompt: '$ajMessage'"
                }
                if ($ajWarnings -match 'selector could not run') { throw "P4-4: Start-Fleet with $($ajCase.Name) (select $ajSelect) said that the selector could not run: $($ajWarnings -join ' / ')" }
            }
        }
        [IO.File]::WriteAllText($mfPath, $mfValid)

        # A job that cannot launch, even with an exception, does not stop ollama.
        $fsManifest = New-TestLaunchManifest @(
            @{ Id = 'job-1'; Client = 'Codex'; Directory = (Join-Path $tmpRoot 'removed-worktree') },
            @{ Id = 'job-2'; Client = 'Claude'; Directory = $workers[1] },
            @{ Id = 'job-3'; Client = 'OpenCode'; Directory = $workers[2] }) $stubExe $lrPort
        [IO.File]::WriteAllText($mfPath, ($fsManifest | ConvertTo-Json -Depth 7))
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $true; 'job-2' = $false; 'job-3' = $false } $true $true)
        [void](Invoke-FleetLaunchSelection $fsManifest $lrRoot '' $true $true $testSelector)
        Stop-TestServeRuns $stubExe
        if (Test-Path -LiteralPath $lrServeFile) { Remove-Item -LiteralPath $lrServeFile }
        Set-TestSelector $null
        $fsMessage = ''
        try { [void](Invoke-TestStartFleet $lrStart @{ LaunchSelector = $testSelector; NoUpdate = $true }) } catch { $fsMessage = $_.Exception.Message }
        if ($fsMessage -notmatch 'directory is unavailable') { throw "The launch with a missing worktree did not fail with its message: '$fsMessage'" }
        if (@(Get-TestServeRuns $stubExe).Count -ne 1 -or -not (Test-FleetTcpListening '127.0.0.1' $lrPort)) { throw 'A job that failed to launch stopped ollama from starting.' }
        Stop-TestServeRuns $stubExe
        Remove-Item -LiteralPath $lrServeFile

        # A21: when the job batch throws while ollama is unavailable, a terminal launch warns first and then fails, and a quiet launch
        # shows one popup that names both.
        $fqManifest = New-TestLaunchManifest @(
            @{ Id = 'job-1'; Client = 'Codex'; Directory = (Join-Path $tmpRoot 'removed-worktree') },
            @{ Id = 'job-2'; Client = 'Claude'; Directory = $workers[1] },
            @{ Id = 'job-3'; Client = 'OpenCode'; Directory = $workers[2] }) $olMissing $lrPort
        [IO.File]::WriteAllText($mfPath, ($fqManifest | ConvertTo-Json -Depth 7))
        Write-FleetLaunchPreferences $lrPrefs ([pscustomobject]@{ DontAskAgain = $true; Jobs = [ordered]@{ 'job-1' = $true; 'job-2' = $false; 'job-3' = $false }; Ollama = $true })
        $fqUnavailable = Get-TestMessage 'N3' @{ Message = (Get-TestMessage 'O16' @{ path = $olMissing }) }
        $fqTerminal = (& $pwshExe -NoLogo -NoProfile -NonInteractive -File $lrStart -NoUpdate 2>&1 | Out-String) -replace '\s+', ' '
        $fqWarning = $fqTerminal.IndexOf($fqUnavailable)
        $fqError = $fqTerminal.IndexOf('directory is unavailable')
        if ($LASTEXITCODE -ne 1 -or $fqWarning -lt 0 -or $fqError -lt 0 -or $fqWarning -gt $fqError) { throw "A21: a terminal launch did not warn about ollama and then fail: exit $LASTEXITCODE, $fqTerminal" }
        $fqQuiet = Invoke-TestQuietStart $lrStart
        $fqBatchAt = $fqQuiet.Notice.IndexOf('directory is unavailable')
        $fqSideAt = $fqQuiet.Notice.IndexOf("`n`n$fqUnavailable")
        if ($fqQuiet.ExitCode -ne 1 -or -not $fqQuiet.Notice.StartsWith('Agent Fleet could not start: ') -or $fqBatchAt -lt 0 -or $fqSideAt -lt $fqBatchAt -or
            -not $fqQuiet.Notice.EndsWith("`n`nIf an update damaged this version, run agent-fleet -Rollback.")) {
            throw "A21: the quiet popup did not name the batch error and the ollama failure, then the -Rollback sentence: exit $($fqQuiet.ExitCode), '$($fqQuiet.Notice)', $($fqQuiet.Output)"
        }

        # P8-1: Ctrl+C during the job batch must not start a hidden ollama serve, and a batch that fails with an error still does.
        # A copy of the runtime gets a batch that blocks or throws and a Start-FleetOllamaServer that only records its call. Fleet.ps1
        # runs in a hosted pipeline, which Stop() ends the way Ctrl+C does: a stopped pipeline runs finally blocks but no catch block.
        $ctRuntime = Join-Path $tmpRoot 'ctrlc-runtime'
        $ctRoot = Join-Path $tmpRoot 'ctrlc-install'
        [void][IO.Directory]::CreateDirectory($ctRuntime)
        [void][IO.Directory]::CreateDirectory($ctRoot)
        Copy-Item -Path (Join-Path $lrRuntime '*') -Destination $ctRuntime -Recurse -Force
        Copy-Item -LiteralPath (Join-Path $lrRoot 'manifest.json') -Destination $ctRoot -Force
        Write-FleetLaunchPreferences (Get-FleetLaunchPreferencesPath $ctRoot) ([pscustomobject]@{ DontAskAgain = $true; Jobs = [ordered]@{ 'job-1' = $true; 'job-2' = $true; 'job-3' = $true }; Ollama = $true })
        $ctMarkers = $ctRoot.Replace("'", "''")
        [IO.File]::AppendAllText((Join-Path $ctRuntime 'FleetJobs.ps1'), @"

function Invoke-FleetJobBatch {
    [IO.File]::WriteAllText((Join-Path '$ctMarkers' 'batch-started.txt'), 'x')
    if ([IO.File]::ReadAllText((Join-Path '$ctMarkers' 'mode.txt')) -ceq 'throw') { throw 'stub batch failure' }
    Start-Sleep -Seconds 120
}
function Start-FleetOllamaServer(`$Manifest) {
    [IO.File]::WriteAllText((Join-Path '$ctMarkers' 'ollama-started.txt'), 'x')
    [pscustomobject]@{ State = 'started'; Message = '' }
}
"@)
        foreach ($ctMode in @('stop', 'throw')) {
            foreach ($ctFile in @('batch-started.txt', 'ollama-started.txt')) { Remove-Item -LiteralPath (Join-Path $ctRoot $ctFile) -ErrorAction SilentlyContinue }
            [IO.File]::WriteAllText((Join-Path $ctRoot 'mode.txt'), $ctMode)
            $ctShell = [powershell]::Create()
            try {
                [void]$ctShell.AddCommand((Join-Path $ctRuntime 'Fleet.ps1')).AddParameter('InstallRoot', $ctRoot)
                $ctAsync = $ctShell.BeginInvoke()
                $ctClock = [Diagnostics.Stopwatch]::StartNew()
                while (-not (Test-Path -LiteralPath (Join-Path $ctRoot 'batch-started.txt')) -and $ctClock.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
                if (-not (Test-Path -LiteralPath (Join-Path $ctRoot 'batch-started.txt'))) { throw "P8-1: the stub batch never started ($ctMode): $($ctShell.Streams.Error | Out-String)" }
                if ($ctMode -ceq 'stop') {
                    $ctShell.Stop()
                } else {
                    [void]$ctAsync.AsyncWaitHandle.WaitOne(60000)
                    $ctFailure = ''
                    try { [void]$ctShell.EndInvoke($ctAsync) } catch { $ctFailure = $_.Exception.Message }
                    if ($ctFailure -notmatch 'stub batch failure') { throw "P8-1: the failing batch did not rethrow its error: '$ctFailure'" }
                }
            } finally {
                $ctShell.Dispose()
            }
            $ctStarted = Test-Path -LiteralPath (Join-Path $ctRoot 'ollama-started.txt')
            if ($ctMode -ceq 'stop' -and $ctStarted) { throw 'P8-1: Ctrl+C during the job batch still started ollama serve.' }
            if ($ctMode -ceq 'throw' -and -not $ctStarted) { throw 'P8-1: a job batch that failed with an error did not leave ollama serve to start.' }
        }
        Write-Output 'PASS: P8-1 Ctrl+C during the job batch starts no ollama serve, and a failing batch still does.'

        # -SelectLaunch without -Select goes on when the manifest cannot be read, so that the locked launch reports the real error.
        # Its Reason is 'manifest', so that Start-Fleet does not say that the selector could not run.
        $mbRoot = Join-Path $tmpRoot 'bad-manifest'
        [void][IO.Directory]::CreateDirectory($mbRoot)
        [IO.File]::WriteAllText((Join-Path $mbRoot 'manifest.json'), '{ not json')
        $mbFleet = Join-Path $lrRuntime 'Fleet.ps1'
        $mbOut = & $pwshExe -NoLogo -NoProfile -NonInteractive -File $mbFleet -InstallRoot $mbRoot -SelectLaunch 2>&1 | Out-String
        $mbCode = $LASTEXITCODE
        $mbDecision = ConvertFrom-TestJsonOutput $mbOut
        if ($mbCode -ne 0 -or $mbDecision.Result -cne 'launch' -or $mbDecision.Reason -cne 'manifest' -or -not $mbDecision.Message) {
            throw "-SelectLaunch with a manifest that cannot be read did not let the launch go on: exit $mbCode, $mbOut"
        }
        $null = & $pwshExe -NoLogo -NoProfile -NonInteractive -File $mbFleet -InstallRoot $mbRoot -SelectLaunch -Select 2>&1
        if ($LASTEXITCODE -eq 0) { throw '-Select with a manifest that cannot be read did not fail.' }

        # A remembered choice that selects nothing, for example after the manifest dropped the only selected job, is not kept.
        [IO.File]::WriteAllText($mfPath, $mfValid)
        Set-TestSelector (New-TestAnswer @{ 'job-1' = $false; 'job-2' = $false; 'job-3' = $false } $false $true)
        [void](Invoke-FleetLaunchSelection $lrManifest $lrRoot '' $true $true $testSelector)
        Set-TestSelector $null
        $nsRun = Invoke-TestStartFleet $lrStart @{ LaunchSelector = $testSelector; NoUpdate = $true }
        if ($global:FleetTestSelector.Calls -ne 1 -or $global:FleetTestSelector.Model.DontAskAgain -or $nsRun.ExitCode -ne 0) {
            throw "A remembered choice that selects nothing did not ask again: calls $($global:FleetTestSelector.Calls), exit $($nsRun.ExitCode), $($nsRun.Text) $($nsRun.Other)"
        }
        # Without a desktop it cannot ask, so it starts nothing and says so. A terminal gets a warning, a quiet launch the popup.
        Clear-TestStubRun $stubExe
        $nsText = (& $pwshExe -NoLogo -NoProfile -NonInteractive -File $lrStart -NoUpdate 2>&1 | Out-String) -replace '\s+', ' '
        if ($LASTEXITCODE -ne 0 -or -not $nsText.Contains((Get-TestMessage 'N2')) -or (Test-Path -LiteralPath $lrRecord)) {
            throw "A launch that selects nothing and cannot ask did not warn with N2: exit $LASTEXITCODE, $nsText"
        }
        $nsQuiet = Invoke-TestQuietStart $lrStart
        if ($nsQuiet.ExitCode -ne 0 -or $nsQuiet.Notice -cne (Get-TestMessage 'N2')) { throw "A quiet launch that selects nothing did not show N2 and exit 0: exit $($nsQuiet.ExitCode), '$($nsQuiet.Notice)', $($nsQuiet.Output)" }
        # P4-4 pin: a selector that really fails keeps the fall-through. The launch uses the saved choice, and Start-Fleet says so.
        Write-FleetLaunchPreferences $lrPrefs ([pscustomobject]@{ DontAskAgain = $false; Jobs = [ordered]@{ 'job-1' = $false; 'job-2' = $false; 'job-3' = $false }; Ollama = $false })
        Set-TestSelector $null 'selector boom'
        $rsRun = Invoke-TestStartFleet $lrStart @{ LaunchSelector = $testSelector; NoUpdate = $true }
        $rsText = ($rsRun.Text + $rsRun.Other) -replace '\s+', ' '
        if ($global:FleetTestSelector.Calls -ne 1 -or $rsRun.ExitCode -ne 0 -or -not $rsText.Contains('The launch selector could not run, so Fleet uses the saved choice: selector boom') -or -not $rsText.Contains((Get-TestMessage 'N2'))) {
            throw "A selector that failed did not warn and let the launch use the saved choice: calls $($global:FleetTestSelector.Calls), exit $($rsRun.ExitCode), $rsText"
        }
        Write-Output 'PASS: Two jobs in one worktree are refused for any selection, a failing job does not stop ollama, an unreadable manifest does not stop -SelectLaunch, and an empty remembered choice asks or warns.'

        # 10i. Parity with the Unix launcher. The cases and messages come from tests/launch-preferences-cases.json and
        # tests/fleet-messages.json, which unix/test_agent_fleet.py reads too. Every check runs, and the failures are listed at the end.
        $pfRoot = Join-Path $tmpRoot 'parity-prefs'
        [void][IO.Directory]::CreateDirectory($pfRoot)
        $pfPath = Get-FleetLaunchPreferencesPath $pfRoot
        $pfCases = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot 'launch-preferences-cases.json') -Raw | ConvertFrom-Json).cases)
        if ($pfCases.Count -lt 24) { throw "The launch preferences cases are missing: $($pfCases.Count)" }
        # Only the Windows reader can get this wrong: ConvertFrom-Json unrolls a top-level array of one object.
        $pfCases += [pscustomobject]@{ name = 'array of one object'; text = '[{"SchemaVersion":1}]'; reason = 'object' }
        foreach ($pfCase in $pfCases) {
            Test-Parity "A1-A5 preferences case '$($pfCase.name)'" {
                $pfBytes = if ($pfCase.PSObject.Properties.Match('hex').Count -gt 0) { [Convert]::FromHexString($pfCase.hex) } else { [Text.UTF8Encoding]::new($false).GetBytes([string]$pfCase.text) }
                # An empty array leaves the if expression as $null.
                if ($null -eq $pfBytes) { $pfBytes = [byte[]]::new(0) }
                [IO.File]::WriteAllBytes($pfPath, $pfBytes)
                $pfSaved = Get-FleetSavedLaunchSelection $olManifest $pfRoot
                if ($pfCase.PSObject.Properties.Match('reason').Count -gt 0) {
                    $pfExpected = Get-TestMessage 'pref.problem' @{ reason = (Get-TestMessage "pref.$($pfCase.reason)"); path = $pfPath }
                    if ($pfSaved.Problem -cne $pfExpected -or $pfSaved.Selection -cne 'default' -or @($pfSaved.SelectedJobs).Count -ne 3) { throw "Problem '$($pfSaved.Problem)', expected '$pfExpected'" }
                } else {
                    if ($pfSaved.Problem -or $pfSaved.Selection -cne 'saved') { throw "A valid file gave the problem '$($pfSaved.Problem)'" }
                    $pfRead = Read-FleetLaunchPreferences $pfPath
                    $pfJobs = @($pfRead.Jobs.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ','
                    $pfWant = @($pfCase.expect.Jobs.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ','
                    if ($pfRead.DontAskAgain -ne $pfCase.expect.DontAskAgain -or $pfRead.Ollama -ne $pfCase.expect.Ollama -or $pfJobs -cne $pfWant) {
                        throw "Read $($pfRead | ConvertTo-Json -Compress), expected $($pfCase.expect | ConvertTo-Json -Compress)"
                    }
                }
            }
        }
        Test-Parity 'A3 a file with a BOM keeps its remembered choice' {
            [IO.File]::WriteAllBytes($pfPath, [Convert]::FromHexString(($pfCases | Where-Object { $_.name -ceq 'BOM valid' }).hex))
            Set-TestSelector $null 'The selector ran although the choice is remembered.'
            $bomResult = Invoke-FleetLaunchSelection $olManifest $pfRoot '' $false $true $testSelector
            $bomSaved = Get-FleetSavedLaunchSelection $olManifest $pfRoot
            if ($bomResult.Reason -cne 'remembered' -or $global:FleetTestSelector.Calls -ne 0 -or $bomSaved.Problem -or (@($bomSaved.SkippedJobs) -join ',') -cne 'job-1') {
                throw "A saved choice with a BOM was not honored: $($bomResult | ConvertTo-Json -Compress), $($bomSaved | ConvertTo-Json -Compress)"
            }
        }
        Test-Parity 'A6 only a missing path means no saved choice' {
            Remove-Item -LiteralPath $pfPath
            $missingSaved = Get-FleetSavedLaunchSelection $olManifest $pfRoot
            if ($missingSaved.Problem -or $missingSaved.Selection -cne 'default') { throw "A missing file gave a problem: $($missingSaved | ConvertTo-Json -Compress)" }
        }
        Test-Parity 'A10 -Select shows Do not ask again cleared when the saved choice selects nothing' {
            Write-FleetLaunchPreferences $pfPath ([pscustomobject]@{ DontAskAgain = $true; Jobs = [ordered]@{ 'job-1' = $false; 'job-2' = $false; 'job-3' = $false }; Ollama = $false })
            Set-TestSelector $null
            [void](Invoke-FleetLaunchSelection $olManifest $pfRoot '' $true $true $testSelector)
            if ($global:FleetTestSelector.Calls -ne 1 -or $global:FleetTestSelector.Model.DontAskAgain) { throw "The selector was not offered with Do not ask again cleared: $($global:FleetTestSelector.Model | ConvertTo-Json -Compress -Depth 4)" }
        }
        Test-Parity 'A13 CI is trimmed and compared without case' {
            $nbsp = [string][char]0xA0
            foreach ($ciCase in @(@(' 0 ', $false), @(' false', $false), @('FALSE ', $false), @('', $false), @('   ', $false), @($null, $false), @("${nbsp}0${nbsp}", $false),
                @('1', $true), @('true', $true), @(' yes ', $true), @('0 0', $true),
                # Pass 18: culture rules ignored these format characters, so Windows read them as unset; Python does not.
                @([string][char]0x200B, $true), @("0$([char]0xAD)", $true), @("fal$([char]0xAD)se", $true),
                # Pass 19: .NET Trim keeps U+001C to U+001F, and Python now strips the same characters.
                @("$([char]0x1C)0", $true), @("false$([char]0x1D)", $true))) {
                if ((Test-FleetCiRun $ciCase[0]) -ne $ciCase[1]) { throw "Test-FleetCiRun '$($ciCase[0])' was not $($ciCase[1])." }
            }
        }
        Test-Parity 'A14 the selector model shows the trimmed tab and the profile title' {
            $tabManifest = New-TestLaunchManifest @(@{ Id = 'job-1'; Client = 'Antigravity'; Directory = $workers[0]; Tab = ' agy ' }, @{ Id = 'job-2'; Client = 'Codex'; Directory = $workers[1] }) $stubExe $lrPort
            $tabSelection = Get-FleetLaunchSelection $tabManifest $null
            $tabModel = New-FleetLaunchSelectorModel $tabManifest $tabSelection 'work'
            if ($tabModel.Title -cne 'Agent Fleet (work)' -or (@($tabModel.Jobs | ForEach-Object Tab) -join ',') -cne 'agy,fleet' -or (New-FleetLaunchSelectorModel $tabManifest $tabSelection '').Title -cne 'Agent Fleet') {
                throw "The model has the wrong title or tab: $($tabModel | ConvertTo-Json -Compress -Depth 4)"
            }
        }
        Test-Parity 'A31 the selector shows a tab unless it is exactly fleet, compared ordinal' {
            $shy = [string][char]0xAD
            foreach ($jobTextCase in @(
                @('fleet', 'job-1 (Codex)'), @('agy', 'job-1 (Codex), tab agy'),
                # Pass 21: -cne followed culture rules, which ignore U+00AD, U+200B and U+001C, so these tabs showed as fleet.
                @("fle${shy}et", "job-1 (Codex), tab fle${shy}et"), @("fleet$([char]0x200B)", "job-1 (Codex), tab fleet$([char]0x200B)"),
                @("$([char]0x1C)fleet", "job-1 (Codex), tab $([char]0x1C)fleet"))) {
                $jobText = Get-FleetLaunchSelectorJobText ([pscustomobject]@{ Id = 'job-1'; Client = 'Codex'; Tab = $jobTextCase[0] })
                if (-not [string]::Equals($jobText, $jobTextCase[1], [StringComparison]::Ordinal)) { throw "The selector text of the tab '$($jobTextCase[0])' was '$jobText'." }
            }
            # The model keeps the characters that .NET Trim keeps, as the Unix model does with GO_SPACE.
            $fsManifest = New-TestLaunchManifest @(@{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0]; Tab = "$([char]0x1C)agy$([char]0xA0)" }) $stubExe $lrPort
            $fsModel = New-FleetLaunchSelectorModel $fsManifest (Get-FleetLaunchSelection $fsManifest $null) ''
            if (-not [string]::Equals([string]$fsModel.Jobs[0].Tab, "$([char]0x1C)agy", [StringComparison]::Ordinal)) { throw "The model tab was '$($fsModel.Jobs[0].Tab)'." }
        }
        Test-Parity 'A32 a Claude dispatch prompt is trimmed, then read for a dash by ordinal rules' {
            $dashManifest = New-TestLaunchManifest $olJobs $stubExe $lrPort
            # Pass 21: StartsWith('-') followed culture rules, which skip a leading U+00AD or U+001C, so these prompts were refused here
            # and accepted by the Unix launcher. Python lstrip(GO_SPACE) keeps both, so the prompt does not start with a dash.
            foreach ($dashPrompt in @("$([char]0xAD)-p fix", "$([char]0x1C)-p fix", "$([char]0x200B)--help", 'fix -p', 'fix tests')) {
                $dashRes = Invoke-FleetDispatch -Manifest $dashManifest -Client Claude -Directory $workers[1] -Prompt $dashPrompt -InstallRoot $installRoot
                if ($dashRes.Result -cne 'dispatched') { throw "A prompt that does not start with a dash was not dispatched: $($dashPrompt.Length) characters." }
            }
            # White space is trimmed first, with the set of Char.IsWhiteSpace, as in Python.
            foreach ($dashPrompt in @('-p fix', '  --help', "$([char]0xA0)-p fix", "$([char]0x3000)$([char]0x2003)--help", "`t-x")) {
                $dashMessage = ''
                try { [void](Invoke-FleetDispatch -Manifest $dashManifest -Client Claude -Directory $workers[1] -Prompt $dashPrompt -InstallRoot $installRoot) } catch { $dashMessage = $_.Exception.Message }
                if (-not [string]::Equals($dashMessage, 'A Claude dispatch prompt cannot start with -. Start it with a word.', [StringComparison]::Ordinal)) { throw "A prompt that starts with a dash gave '$dashMessage'." }
            }
        }
        Test-Parity 'A33 two jobs share a worktree only when their directories are the same text, ignoring case' {
            $sameOpenFleet = Join-Path $runtimeRoot 'Open-Fleet.ps1'
            # Pass 21: -ieq followed culture rules, which ignore U+200B and U+00AD, so a folder with one in its name was the same worktree.
            foreach ($sameCase in @(
                @{ Other = "$($workers[0])$([char]0x200B)"; Same = $false }, @{ Other = "$($workers[0])$([char]0xAD)"; Same = $false },
                @{ Other = $workers[0].ToUpperInvariant(); Same = $true }, @{ Other = $workers[0].ToLowerInvariant(); Same = $true })) {
                $sameJobs = @(@{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0] }, @{ Id = 'job-2'; Client = 'Claude'; Directory = $sameCase.Other })
                $sameManifest = New-TestLaunchManifest $sameJobs '' 0
                $sameMessage = ''
                try { [void](Get-FleetJobs $sameManifest $olRoot $sameOpenFleet '' '' ([string[]]@('job-1'))) } catch { $sameMessage = $_.Exception.Message }
                $isSame = $sameMessage -cmatch '^Jobs job-1 and job-2 use the same worktree: '
                if ($isSame -ne $sameCase.Same -or (-not $sameCase.Same -and $sameMessage)) { throw "Directory '$($sameCase.Other)' gave '$sameMessage', expected same worktree: $($sameCase.Same)." }
            }
        }
        Test-Parity 'A34 a job ID, client, layout or update transport is exact text: a control or format character makes another value' {
            # Pass 21: -cin, -cnotin and -cne followed culture rules, which ignore U+00AD, so "job-1" with one inside was job-1 here.
            # The Unix launcher compares exactly and refuses it.
            $shy = [string][char]0xAD
            $expectRefusal = {
                param([string]$Label, [scriptblock]$Run, [string]$Expected)
                $refusal = ''
                try { [void](& $Run) } catch { $refusal = $_.Exception.Message }
                if (-not [string]::Equals($refusal, $Expected, [StringComparison]::Ordinal)) { throw "$Label gave '$refusal', expected '$Expected'." }
            }
            $idManifest = New-TestLaunchManifest $olJobs $stubExe $lrPort
            $badId = "job${shy}-1"
            $idOpenFleet = Join-Path $runtimeRoot 'Open-Fleet.ps1'
            & $expectRefusal 'Get-FleetJobs -Job' { Get-FleetJobs $idManifest $olRoot $idOpenFleet $badId } "The Jobs ID is not configured: $badId"
            & $expectRefusal 'Invoke-FleetJobBatch -Job' { Invoke-FleetJobBatch $idManifest $badId $true $false (Get-FleetStateDirectory $olRoot) (Get-FleetLaunchLockHash $olRoot) $olRoot '' } "The Jobs ID is not configured: $badId"
            try {
                [IO.File]::WriteAllText($mfPath, ($idManifest | ConvertTo-Json -Depth 7))
                & $expectRefusal 'Get-FleetStatusCollection -Job' { Get-FleetStatusCollection $lrRoot (Get-FleetLaunchLockHash $lrRoot) $badId } "The Jobs ID is not configured: $badId"
            } finally {
                [IO.File]::WriteAllText($mfPath, $mfValid)
            }
            $clientJobs = @(@{ Id = 'job-1'; Client = "Co${shy}dex"; Directory = $workers[0] })
            & $expectRefusal 'a job client' { Get-FleetJobs (New-TestLaunchManifest $clientJobs $stubExe $lrPort) $olRoot $idOpenFleet } "The Jobs client is unsupported: Co${shy}dex"
            $layoutManifest = New-TestLaunchManifest $olJobs $stubExe $lrPort
            $layoutManifest.JobsLayout = "Single${shy}Window"
            & $expectRefusal 'a layout' { Get-FleetJobsLayout $layoutManifest } 'The Jobs layout is invalid.'
            & $expectRefusal 'a dispatch client' { Invoke-FleetDispatch -Manifest $idManifest -Client "Cl${shy}aude" -Directory $workers[1] -Prompt 'x' -InstallRoot $installRoot } "Dispatch supports Claude or Codex only: Cl${shy}aude"
            & $expectRefusal 'an open-tab client' { Invoke-FleetOpenTab -Manifest $idManifest -InstallRoot $installRoot -Client "Co${shy}dex" -Directory $workers[1] } "OpenTab client is unsupported: Co${shy}dex"
            $transportRoot = Join-Path $tmpRoot 'transport-install'
            [void][IO.Directory]::CreateDirectory($transportRoot)
            [IO.File]::WriteAllText((Join-Path $transportRoot 'manifest.json'), "{`"UpdateTransport`":`"g${shy}h`"}")
            & $expectRefusal 'an update transport' { Get-FleetUpdateSource $transportRoot } 'The UpdateTransport manifest field is invalid.'
        }
        Test-Parity 'A35 a Git source variable is matched by ASCII case only, as the Unix launcher matches it' {
            $shy = [string][char]0xAD
            foreach ($envCase in @(@('GIT_DIR', $true), @('git_dir', $true), @('Git_Work_Tree', $true), @("GIT_DIR$shy", $false), @("GIT${shy}_INDEX_FILE", $false), @("g$([char]0x131)t_dir", $false))) {
                $envRefused = $false
                try { [void](Parse-FleetJobEnv ([pscustomobject]@{ Env = [pscustomobject]@{ $envCase[0] = 'x' } }) 'job-1') } catch { $envRefused = $_.Exception.Message -cmatch '^The Jobs Env cannot override Git source variables: ' }
                if ($envRefused -ne $envCase[1]) { throw "The Env name '$($envCase[0])' was refused: $envRefused, expected $($envCase[1])." }
            }
        }
        Test-Parity 'A36 a worktree copy path is read by ordinal rules' {
            # Pass 22: StartsWith(string) and -eq followed culture rules, which ignore U+00AD and U+200B, so "<U+00AD>/x" was a rooted
            # path here and "<U+200B>.." was the segment .., where the Unix launcher reads neither.
            $shy = [string][char]0xAD
            $zw = [string][char]0x200B
            foreach ($copyCase in @(@("$shy/x.txt", "$shy$([IO.Path]::DirectorySeparatorChar)x.txt"), @("a/$zw..", "a$([IO.Path]::DirectorySeparatorChar)$zw.."), @("$zw.", "$zw."))) {
                $copyResult = ''
                try { $copyResult = Assert-FleetSafeRelativeCopyPath $copyCase[0] } catch { $copyResult = $_.Exception.Message }
                if (-not [string]::Equals($copyResult, $copyCase[1], [StringComparison]::Ordinal)) { throw "The copy path '$($copyCase[0])' gave '$copyResult'." }
            }
            foreach ($refused in @('/x.txt', '\x.txt', 'a/..', 'a/.', 'a/.git', 'a/.GIT')) {
                $refusedMessage = ''
                try { [void](Assert-FleetSafeRelativeCopyPath $refused) } catch { $refusedMessage = $_.Exception.Message }
                if (-not $refusedMessage) { throw "The copy path '$refused' was accepted." }
            }
        }
        Test-Parity 'A37 a Jobs field that is not a list and a TabColors field that is a number or a boolean are refused as on Unix' {
            foreach ($jobsValue in @(@{ Id = 'job-1'; Client = 'Codex'; Directory = $workers[0] }, 'job-1', 5, $null)) {
                $jobsMessage = ''
                try { [void](Get-FleetJobIds ([pscustomobject]@{ Jobs = $jobsValue })) } catch { $jobsMessage = $_.Exception.Message }
                if (-not [string]::Equals($jobsMessage, 'Configure 1 to 16 Jobs entries.', [StringComparison]::Ordinal)) { throw "A Jobs value of '$jobsValue' gave '$jobsMessage'." }
            }
            foreach ($colorsValue in @(5, $true, $false, 0, 1.5)) {
                $colorsRefused = $false
                try { [void](Get-FleetTabColors ([pscustomobject]@{ TabColors = $colorsValue })) } catch { $colorsRefused = $_.Exception.Message -cmatch '^The TabColors manifest field must be an object' }
                if (-not $colorsRefused) { throw "A TabColors value of $colorsValue was accepted." }
            }
        }
        Test-Parity 'A38 null reads as the default and false or 0 as invalid in JobsLayout, UpdateRepo and UpdateTransport' {
            if ((Get-FleetJobsLayout ([pscustomobject]@{ JobsLayout = $null })) -cne 'SingleWindow') { throw 'A null JobsLayout was not SingleWindow.' }
            foreach ($layoutValue in @($false, 0, 5, @())) {
                $layoutMessage = ''
                try { [void](Get-FleetJobsLayout ([pscustomobject]@{ JobsLayout = $layoutValue })) } catch { $layoutMessage = $_.Exception.Message }
                if ($layoutMessage -cne 'The Jobs layout is invalid.') { throw "A JobsLayout of $layoutValue gave '$layoutMessage'." }
            }
            $sourceRoot = Join-Path $tmpRoot 'null-source-install'
            [void][IO.Directory]::CreateDirectory($sourceRoot)
            [IO.File]::WriteAllText((Join-Path $sourceRoot 'manifest.json'), '{"UpdateRepo":null,"UpdateTransport":null}')
            $nullSource = Get-FleetUpdateSource $sourceRoot
            if ($nullSource.Repo -cne 'fergeley/agent-fleet' -or $nullSource.Transport -cne 'https') { throw "A null UpdateRepo and UpdateTransport gave $($nullSource | ConvertTo-Json -Compress)." }
            foreach ($badSource in @('{"UpdateRepo":false}', '{"UpdateRepo":0}', '{"UpdateTransport":false}', '{"UpdateTransport":0}')) {
                [IO.File]::WriteAllText((Join-Path $sourceRoot 'manifest.json'), $badSource)
                $sourceMessage = ''
                try { [void](Get-FleetUpdateSource $sourceRoot) } catch { $sourceMessage = $_.Exception.Message }
                if ($sourceMessage -cnotmatch '^The Update(Repo|Transport) manifest field is invalid\.$') { throw "$badSource gave '$sourceMessage'." }
            }
        }
        Test-Parity 'A22 an invalid OllamaEnv makes the ollama box unavailable with the OllamaEnv note' {
            $boxSelection = [pscustomobject]@{ SelectedJobs = @('job-1'); Ollama = $true; DontAskAgain = $false }
            foreach ($boxCase in @(@('x', 'O11'), @(@{ ' ' = 'x' }, 'O12'))) {
                $boxModel = New-FleetLaunchSelectorModel @{ OllamaEnv = $boxCase[0]; Ollama = $stubExe; Jobs = @(@{ Id = 'job-1'; Client = 'Codex' }) } $boxSelection
                # The saved choice is on, so the unavailable box is checked, and the person can turn it off.
                if ($boxModel.Ollama.Available -or -not $boxModel.Ollama.Checked -or $null -ne $boxModel.Ollama.Path -or $boxModel.Ollama.Note -cne (Get-TestMessage $boxCase[1])) {
                    throw "The ollama box for $($boxCase[1]) is wrong: $($boxModel.Ollama | ConvertTo-Json -Compress)"
                }
            }
            $portZero = New-FleetLaunchSelectorModel @{ OllamaEnv = @{ OLLAMA_HOST = 'h:0' }; Ollama = $stubExe; Jobs = @(@{ Id = 'job-1'; Client = 'Codex' }) } $boxSelection
            if (-not $portZero.Ollama.Available -or -not $portZero.Ollama.Checked) { throw 'A port 0 address made the ollama box unavailable.' }
        }
        Test-Parity 'A15 the status lines follow B2' {
            $statusOllama = { param($State, $HostText) [pscustomobject]@{ State = $State; Host = $HostText } }
            foreach ($statusCase in @(
                @{ Selection = 'saved'; Remember = $true; Selected = @(); Skipped = @('job-1'); Problem = ''; State = 'unavailable'; Host = $null
                   Launch = 'Launch selection (saved, remembered): no jobs; skipped: job-1'; Ollama = 'ollama serve: unavailable' },
                @{ Selection = 'default'; Remember = $false; Selected = @('job-1', 'job-2'); Skipped = @(); Problem = 'The launch preferences file cannot be read: x'; State = 'not-running'; Host = '127.0.0.1:11434'
                   Launch = 'Launch selection (default): job-1, job-2'; Ollama = 'ollama serve: not-running (127.0.0.1:11434)' })) {
                $statusLaunch = [pscustomobject]@{
                    Selection = $statusCase.Selection; DontAskAgain = $statusCase.Remember; SelectedJobs = $statusCase.Selected; SkippedJobs = $statusCase.Skipped; Problem = $statusCase.Problem
                    Services = [pscustomobject]@{ Ollama = (& $statusOllama $statusCase.State $statusCase.Host) }
                }
                $statusLines = @(Format-FleetLaunchStatusLines $statusLaunch)
                $fromFixture = Get-TestMessage 'status.launch' @{ Selection = $statusCase.Selection; remembered = $(if ($statusCase.Remember) { ', remembered' } else { '' })
                    selected = $(if ($statusCase.Selected.Count) { $statusCase.Selected -join ', ' } else { 'no jobs' }); skipped = $(if ($statusCase.Skipped.Count) { '; skipped: ' + ($statusCase.Skipped -join ', ') } else { '' }) }
                $wantLines = @($statusCase.Launch)
                if ($statusCase.Problem) { $wantLines += Get-TestMessage 'status.problem' @{ Problem = $statusCase.Problem } }
                $wantLines += $statusCase.Ollama
                if ($statusLines[0] -cne $fromFixture -or ($statusLines -join '|') -cne ($wantLines -join '|')) { throw "The status lines are '$($statusLines -join '|')', not '$($wantLines -join '|')'." }
            }
        }
        Test-Parity 'A17 and A30 detection of ollama.exe: not found is O13, a path that breaks the rule is O14, a relative PATH entry is made absolute' {
            $detectPath = $env:PATH
            $detectLocal = $env:LOCALAPPDATA
            $detectLocation = Get-Location
            try {
                $env:LOCALAPPDATA = Join-Path $tmpRoot 'no-local-appdata'
                $emptyBin = Join-Path $tmpRoot 'empty-bin'
                [void][IO.Directory]::CreateDirectory($emptyBin)
                $env:PATH = $emptyBin
                $none = Find-FleetOllamaExecutable @{}
                if ($null -ne $none.Path -or $null -ne $none.Source -or $none.Note -cne (Get-TestMessage 'O13')) { throw "Nothing found was not O13: $($none | ConvertTo-Json -Compress)" }
                foreach ($folder in @("caf$([char]0xE9)", '50%')) {
                    $oddDir = Join-Path $tmpRoot "detect-$folder"
                    [void][IO.Directory]::CreateDirectory($oddDir)
                    Copy-Item -LiteralPath $stubExe -Destination (Join-Path $oddDir 'ollama.exe')
                    $env:PATH = $oddDir
                    $odd = Find-FleetOllamaExecutable @{}
                    if ($null -ne $odd.Path -or $null -ne $odd.Source -or $odd.Note -cne (Get-TestMessage 'O14' @{ path = (Join-Path $oddDir 'ollama.exe') })) { throw "A detected path in '$folder' was not O14: $($odd | ConvertTo-Json -Compress)" }
                }
                $relDir = Join-Path $tmpRoot 'detect-relative'
                [void][IO.Directory]::CreateDirectory($relDir)
                Copy-Item -LiteralPath $stubExe -Destination (Join-Path $relDir 'ollama.exe')
                Set-Location -LiteralPath $relDir
                [Environment]::CurrentDirectory = $relDir
                $env:PATH = '.'
                $rel = Find-FleetOllamaExecutable @{}
                if (-not $rel.Path -or -not [IO.Path]::IsPathRooted($rel.Path) -or $rel.Path -ine (Join-Path $relDir 'ollama.exe') -or $rel.Source -cne 'detected') { throw "A relative PATH entry was not made absolute: $($rel | ConvertTo-Json -Compress)" }
            } finally {
                Set-Location -LiteralPath $detectLocation
                [Environment]::CurrentDirectory = $detectLocation.Path
                $env:PATH = $detectPath
                $env:LOCALAPPDATA = $detectLocal
            }
        }
        Test-Parity 'A29 an OllamaEnv value that looks like a date stays a string in Fleet.ps1, Open-Fleet.ps1 and the status' {
            if (-not $hasDateKind) {
                Write-Output 'SKIP: A29 status: this PowerShell has no ConvertFrom-Json -DateKind (7.5 or later), so a date-like OllamaEnv value is read as a date.'
                return
            }
            $dateManifest = New-TestLaunchManifest $olJobs $stubExe $lrPort
            $dateManifest.OllamaEnv.OLLAMA_KEEP_ALIVE = '2025-01-01T10:00:00'
            [IO.File]::WriteAllText($mfPath, ($dateManifest | ConvertTo-Json -Depth 7))
            Write-FleetLaunchPreferences $lrPrefs ([pscustomobject]@{ DontAskAgain = $true; Jobs = [ordered]@{ 'job-1' = $true; 'job-2' = $true; 'job-3' = $true }; Ollama = $true })
            $datePlan = ConvertFrom-TestJsonOutput (Invoke-TestStartFleet $lrStart @{ PrintPlan = $true }).Text
            if ($datePlan.Launch.Services.Ollama.State -ceq 'unavailable') { throw "-PrintPlan read the date-like value as a date: $($datePlan.Launch.Services.Ollama.Message)" }
            $dateStatus = ConvertFrom-TestJsonOutput (Invoke-TestStartFleet $lrStart @{ Status = $true; Json = $true }).Text
            if ($dateStatus.Launch.Services.Ollama.State -ceq 'unavailable') { throw "-Status read the date-like value as a date: $($dateStatus.Launch.Services.Ollama.Message)" }
        }
        [IO.File]::WriteAllText($mfPath, $mfValid)
        if ($parityFailures.Count -gt 0) { throw "$($parityFailures.Count) parity checks failed: $($parityFailures -join '; ')" }
        Write-Output 'PASS: Parity with the Unix launcher: the shared preference cases and messages, CI, the selector model, status lines, ollama detection and date-like OllamaEnv values.'

    } finally {
        Stop-TestServeRuns $stubExe
        [Environment]::SetEnvironmentVariable('OLLAMA_HOST', $(if ($null -eq $oldOllamaHost) { [NullString]::Value } else { $oldOllamaHost }), 'Process')
        foreach ($globalName in @('FleetTestSelector', 'FleetTestPwsh', 'FleetTestProbe', 'FleetTestMutexAnswer', 'FleetTestP54')) {
            Remove-Variable -Name $globalName -Scope Global -ErrorAction SilentlyContinue
        }
    }
} finally {
    if (Test-Path -LiteralPath $tmpRoot) {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
