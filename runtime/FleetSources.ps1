function Assert-FleetAbsolutePath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path) -or -not [IO.Path]::IsPathFullyQualified($Path)) {
        throw "The Fleet path must be absolute: $Path"
    }
    $trimmed = $Path.Trim()
    if ($trimmed.StartsWith('\\?\') -or $trimmed.StartsWith('\\.\')) { throw "The Fleet path cannot use a device prefix: $Path" }
    $root = [IO.Path]::GetPathRoot($trimmed)
    if ($root -eq '\' -or ($root.Length -eq 2 -and $root[1] -eq ':')) {
        throw "The Fleet path cannot depend on a current directory or drive root: $Path"
    }
}

function Assert-FleetProfileName([string]$Profile) {
    if ([string]::IsNullOrWhiteSpace($Profile)) { return }
    if ($Profile -cnotmatch '^[a-z][a-z0-9-]{0,31}\z') {
        throw "The Fleet profile name is invalid (use 1-32 lowercase letters, digits, or hyphens): $Profile"
    }
}

function Get-FleetManifestPath([string]$InstallRoot, [string]$Profile = '') {
    Assert-FleetProfileName $Profile
    if ([string]::IsNullOrWhiteSpace($Profile)) {
        return (Join-Path $InstallRoot 'manifest.json')
    }
    return (Join-Path (Join-Path (Join-Path $InstallRoot 'profiles') $Profile) 'manifest.json')
}

function Get-FleetStateDirectory([string]$InstallRoot, [string]$Profile = '') {
    Assert-FleetProfileName $Profile
    if ([string]::IsNullOrWhiteSpace($Profile)) {
        return (Join-Path $InstallRoot 'state')
    }
    return (Join-Path (Join-Path (Join-Path $InstallRoot 'profiles') $Profile) 'state')
}

function Get-FleetFinalDirectoryPath([string]$Path) {
    Assert-FleetAbsolutePath $Path
    if (-not ('FleetPath' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class FleetPath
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
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if (Test-Path -LiteralPath $full) {
        return [FleetPath]::FinalPath($full).TrimEnd('\')
    }
    $parent = [IO.Path]::GetDirectoryName($full)
    $leaf = [IO.Path]::GetFileName($full)
    if (-not [string]::IsNullOrWhiteSpace($parent) -and (Test-Path -LiteralPath $parent)) {
        return (Join-Path ([FleetPath]::FinalPath($parent).TrimEnd('\')) $leaf).TrimEnd('\')
    }
    return $full
}

function Get-FleetLaunchLockHash([string]$InstallRoot, [string]$Profile = '') {
    Assert-FleetProfileName $Profile
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $installKey = $identity + '|' + (Get-FleetFinalDirectoryPath $InstallRoot).ToUpperInvariant()
    if (-not [string]::IsNullOrWhiteSpace($Profile)) { $installKey += '|' + $Profile }
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($installKey))).Substring(0, 16)
}

# -Utf8Only reads UTF-8 with or without a BOM and refuses every other byte order mark, where the default switches to UTF-16
# or UTF-32 when the file starts with their mark.
function Read-FleetSharedText([string]$Path, [switch]$Utf8Only) {
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $reader = if ($Utf8Only) { [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($true, $true), $false) } else { [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false, $true)) }
        try { $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

# ConvertFrom-Json turns a string such as "2025-01-01T10:00:00" into a date, which a manifest field must not become.
# Only PowerShell 7.5 or later has -DateKind, so there such a value stays as written. On 7.0 to 7.4 it is read as a date,
# and a manifest field that holds one (an OllamaEnv value, for example) is refused as a value that is not a string.
function ConvertFrom-FleetManifestJson([string]$Text) {
    $options = @{ ErrorAction = 'Stop' }
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $options.DateKind = 'String' }
    $Text | ConvertFrom-Json @options
}

function Move-FleetFileReplacing([string]$Source, [string]$Destination) {
    for ($attempt = 1; ; $attempt++) {
        try { [IO.File]::Move($Source, $Destination, $true); return }
        catch [UnauthorizedAccessException], [IO.IOException] {
            if ($attempt -ge 40) { throw }
            Start-Sleep -Milliseconds 25
        }
    }
}

function Assert-FleetDistinctWorktrees([string[]]$Worktrees, [int]$ExpectedCount) {
    foreach ($name in @('GIT_DIR','GIT_WORK_TREE','GIT_INDEX_FILE','GIT_COMMON_DIR','GIT_OBJECT_DIRECTORY','GIT_ALTERNATE_OBJECT_DIRECTORIES')) {
        if (Test-Path "Env:$name") {
            throw "Remove the inherited Git source override before launching: $name"
        }
    }
    $resolved = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $heads = [Collections.Generic.List[string]]::new()
    foreach ($worktree in $Worktrees) {
        Assert-FleetAbsolutePath $worktree
        $trimmed = [IO.Path]::TrimEndingDirectorySeparator($worktree)
        if (-not (Test-Path -LiteralPath $trimmed -PathType Container)) {
            throw "The configured directory is unavailable: $worktree"
        }
        $gitDirectory = (& git -C $trimmed rev-parse --absolute-git-dir)
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($gitDirectory)) {
            throw "The configured worker is not a Git worktree: $worktree"
        }
        $canonicalGit = Get-FleetFinalDirectoryPath $gitDirectory.Trim()
        if (-not $seen.Add($canonicalGit)) {
            throw 'Workers must identify distinct Git worktrees.'
        }
        $head = (& git -C $trimmed rev-parse HEAD)
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($head)) {
            throw "The worker Git HEAD is unavailable: $worktree"
        }
        $resolved.Add($trimmed)
        $heads.Add($head.Trim())
    }
    if ($resolved.Count -ne $ExpectedCount) {
        throw "Configure $ExpectedCount distinct worker worktrees."
    }
    [pscustomobject]@{ Worktrees = $resolved.ToArray(); GitDirectories = @($seen); Heads = $heads.ToArray() }
}

# True when $Value is exactly one of $List. -cin and -cnotin follow culture rules, which ignore control and format characters
# such as U+00AD, and the Unix launcher compares exactly, so a text that a person writes (a job ID, a client, a layout) is
# compared with this.
function Test-FleetTextIn([string]$Value, [string[]]$List) {
    foreach ($item in @($List)) {
        if ([string]::Equals($Value, $item, [StringComparison]::Ordinal)) { return $true }
    }
    $false
}

# True for the name of a Git source variable, compared by ASCII case only: Windows ignores that case in an environment name
# (OrdinalIgnoreCase), and the Unix launcher does the same. -contains follows culture rules, which would also match a name that
# holds U+00AD or U+200B.
function Test-FleetGitSourceVariable([string]$Name) {
    foreach ($blocked in @('GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES')) {
        if ([string]::Equals($Name, $blocked, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

function Test-FleetProperty($Object, [string]$Name) {
    if ($null -eq $Object) { return $false }
    if ($Object -is [Collections.IDictionary]) { return $Object.Contains($Name) }
    $Object.PSObject.Properties.Match($Name).Count -gt 0
}

function Get-FleetTabColors($Manifest) {
    $colors = [ordered]@{}
    if (-not (Test-FleetProperty $Manifest 'TabColors') -or $null -eq $Manifest.TabColors) {
        return $colors
    }
    $raw = $Manifest.TabColors
    # A number or a boolean has no properties, so it would read as an object with no colors, where the Unix launcher refuses it.
    if ($raw -is [string] -or $raw -is [Array] -or $raw -is [ValueType]) {
        throw 'The TabColors manifest field must be an object mapping tab names to #RRGGBB hex colors.'
    }
    $pairs = if ($raw -is [Collections.IDictionary]) {
        $raw.GetEnumerator()
    } else {
        @($raw.PSObject.Properties | ForEach-Object { [Collections.DictionaryEntry]::new($_.Name, $_.Value) })
    }
    foreach ($pair in $pairs) {
        $tab = [string]$pair.Key
        $val = $pair.Value
        if ($tab -cnotmatch '^[a-z0-9][a-z0-9 _-]{0,31}\z') {
            throw "The TabColors tab name is invalid: $tab"
        }
        if ($val -isnot [string] -or $val -cnotmatch '^#[0-9A-Fa-f]{6}\z') {
            throw "The TabColors value must be a #RRGGBB hex color for tab $tab."
        }
        $colors[$tab] = $val
    }
    return $colors
}

function Get-FleetJobIds($Manifest) {
    # A missing or null field, and @() would wrap an object, a string or a number as one entry: the Unix launcher refuses all of them
    # with this one line.
    if ($Manifest.Jobs -isnot [Array]) { throw 'Configure 1 to 16 Jobs entries.' }
    $entries = @($Manifest.Jobs)
    if ($entries.Count -lt 1 -or $entries.Count -gt 16) { throw 'Configure 1 to 16 Jobs entries.' }
    $ids = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $entries) {
        if ($entry -is [string] -or ($entry -isnot [psobject] -and $entry -isnot [Collections.IDictionary]) -or $entry -is [Array]) { throw 'Each Jobs entry must be an object.' }
        if ($entry.Id -isnot [string] -or $entry.Id -cnotmatch '^[a-z][a-z0-9-]{0,31}\z') {
            throw 'Every Jobs entry needs an explicit lowercase ASCII ID of 1 to 32 filename-safe characters.'
        }
        if (-not $seen.Add($entry.Id)) { throw "The Jobs ID is duplicated: $($entry.Id)" }
        $ids.Add($entry.Id)
    }
    return $ids.ToArray()
}

function Get-FleetClientArguments([string]$Client, [string[]]$CustomArgs = $null) {
    if ($null -ne $CustomArgs) { return ,$CustomArgs }
    switch ($Client) {
        'Codex' { ,@('agents') }
        'Claude' { ,@('agents') }
        'Antigravity' { ,@() }
        'OpenCode' { ,@() }
        default { throw "The Jobs client is unsupported: $Client" }
    }
}

function Parse-FleetJobArgs($Entry, [string]$Id) {
    if (-not (Test-FleetProperty $Entry 'Args')) { return $null }
    if ($null -eq $Entry.Args -or $Entry.Args -is [string] -or $Entry.Args -isnot [Array]) {
        throw "The Jobs Args field must be a string array for $Id."
    }
    $parsed = [Collections.Generic.List[string]]::new()
    foreach ($item in $Entry.Args) {
        if ($item -isnot [string]) { throw "The Jobs Args entries must be strings for $Id." }
        # A NUL ends the argument for the program that gets it, and the Unix launcher refuses it too.
        if ($item.Contains([char]0)) { throw "A Jobs Args entry for $Id cannot contain a NUL character." }
        $parsed.Add($item)
    }
    return ,$parsed.ToArray()
}

function Parse-FleetJobEnv($Entry, [string]$Id) {
    if (-not (Test-FleetProperty $Entry 'Env')) { return $null }
    $raw = $Entry.Env
    if ($null -eq $raw -or $raw -is [string] -or $raw -is [Array]) {
        throw "The Jobs Env field must be an object for $Id."
    }
    $parsed = [ordered]@{}
    $pairs = if ($raw -is [Collections.IDictionary]) {
        $raw.GetEnumerator()
    } else {
        @($raw.PSObject.Properties | ForEach-Object { [Collections.DictionaryEntry]::new($_.Name, $_.Value) })
    }
    foreach ($pair in $pairs) {
        $k = [string]$pair.Key
        $v = $pair.Value
        if ([string]::IsNullOrWhiteSpace($k) -or $v -isnot [string]) {
            throw "The Jobs Env entries must map non-empty keys to strings for $Id."
        }
        if ($k.Contains([char]0) -or $v.Contains([char]0)) {
            # SetEnvironmentVariable cuts a name or a value at the first NUL, so the client would get another environment.
            throw "The Jobs Env for $Id cannot contain a NUL character in a key or value."
        }
        # The Unix launcher also refuses a key that starts with '-' or ends with ';', which env and tmux would read. Nothing
        # reads a name that way here, because SetEnvironmentVariable takes it as it is.
        if ($k.Contains('=')) {
            # SetEnvironmentVariable refuses a name with '=', so the pane would fail later.
            throw "The Jobs Env key $k for $Id cannot contain '='."
        }
        if (Test-FleetGitSourceVariable $k) {
            throw "The Jobs Env cannot override Git source variables: $k"
        }
        $parsed[$k] = $v
    }
    return $parsed
}

function Parse-FleetJobTab($Entry, [string]$Id) {
    if (-not (Test-FleetProperty $Entry 'Tab') -or $null -eq $Entry.Tab) { return 'fleet' }
    if ($Entry.Tab -isnot [string] -or [string]::IsNullOrWhiteSpace($Entry.Tab)) {
        throw "The Jobs Tab field must be a non-empty string for $Id."
    }
    $tab = $Entry.Tab.Trim()
    if ($tab -cnotmatch '^[a-z0-9][a-z0-9 _-]{0,31}\z') {
        throw "The Jobs Tab name is invalid for $Id (use 1-32 letters, digits, spaces, _ or -): $tab"
    }
    return $tab
}

function Get-FleetJobDefinitions($Manifest, [string]$JobId = '', [string[]]$SelectedIds = $null) {
    $ids = @(Get-FleetJobIds $Manifest)
    $entries = @($Manifest.Jobs)
    if ($JobId -and -not (Test-FleetTextIn $JobId $ids)) { throw "The Jobs ID is not configured: $JobId" }
    [void](Get-FleetJobsLayout $Manifest)
    [void](Get-FleetTabColors $Manifest)

    # Validate full-manifest tab limits even when a single -Job filter is active.
    $tabCounts = [ordered]@{}
    foreach ($entry in $entries) {
        $tabName = Parse-FleetJobTab $entry $entry.Id
        if (-not $tabCounts.Contains($tabName)) { $tabCounts[$tabName] = 0 }
        $tabCounts[$tabName]++
        if ($tabCounts[$tabName] -gt 4) {
            throw "Tab '$tabName' exceeds the limit of 4 panes per tab."
        }
    }
    if ($tabCounts.Count -gt 4) {
        throw "Configure at most 4 distinct tabs in SingleWindow (found $($tabCounts.Count))."
    }

    $selected = [Collections.Generic.List[object]]::new()
    foreach ($entry in $entries) {
        if ($JobId -and -not [string]::Equals($entry.Id, $JobId, [StringComparison]::Ordinal)) { continue }
        # A job that the launch selection skips is not checked, so a missing client of that job does not block the others.
        if ($null -ne $SelectedIds -and $entry.Id -cnotin $SelectedIds) { continue }
        if ($entry.Client -isnot [string] -or -not (Test-FleetTextIn $entry.Client @('Codex','Claude','Antigravity','OpenCode'))) {
            throw "The Jobs client is unsupported: $($entry.Client)"
        }
        if ($entry.Directory -isnot [string]) { throw "The Jobs directory is missing for $($entry.Id)." }
        # A file system call refuses a NUL, with a different message on each platform, so the job is refused here, in one line.
        # This check comes first, so that its one line is the answer whatever else is wrong with the directory.
        if ($entry.Directory.Contains([char]0)) {
            throw "The Jobs directory for $($entry.Id) cannot contain a NUL character."
        }
        # Both layouts pass the directory to Windows Terminal, which reads a semicolon as a command separator.
        if ($entry.Directory.Contains(';')) {
            throw "The Jobs directory for $($entry.Id) cannot contain a semicolon: $($entry.Directory)"
        }
        $tabName = Parse-FleetJobTab $entry $entry.Id
        $customArgs = Parse-FleetJobArgs $entry $entry.Id
        $customEnv = Parse-FleetJobEnv $entry $entry.Id
        $selected.Add([pscustomobject]@{
            Id = $entry.Id
            Client = $entry.Client
            Tab = $tabName
            Directory = [IO.Path]::TrimEndingDirectorySeparator($entry.Directory)
            NativeArguments = Get-FleetClientArguments $entry.Client $customArgs
            NativeEnv = $customEnv
        })
    }
    if ($selected.Count -eq 0) { throw "The Jobs ID is not configured: $JobId" }
    if ($null -ne $SelectedIds) {
        # A job that the launch selection skips shares no directory with another job either, or two agents could work in one
        # worktree after the next selection. The directories are compared as text, so a skipped job whose directory is missing
        # or hangs blocks nothing, and neither does one that holds a NUL, which GetFullPath refuses. Limit: two spellings of one
        # worktree (a symlink, a subfolder) are caught only when both jobs are selected, by the Git check below.
        $normalized = @{}
        foreach ($entry in $entries) {
            if ($entry.Directory -isnot [string] -or $entry.Directory.Contains([char]0) -or -not [IO.Path]::IsPathFullyQualified($entry.Directory)) { continue }
            $normalized[$entry.Id] = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($entry.Directory))
        }
        # OrdinalIgnoreCase, as a Windows volume ignores case: -ieq follows culture rules and would also join two directories
        # that differ by a control or format character such as U+200B, which are different folders.
        for ($first = 0; $first -lt $entries.Count; $first++) {
            for ($second = $first + 1; $second -lt $entries.Count; $second++) {
                $one = $entries[$first].Id
                $other = $entries[$second].Id
                if ($one -cin $SelectedIds -and $other -cin $SelectedIds) { continue }
                if ($normalized.ContainsKey($one) -and $normalized.ContainsKey($other) -and [string]::Equals($normalized[$one], $normalized[$other], [StringComparison]::OrdinalIgnoreCase)) {
                    throw "Jobs $one and $other use the same worktree: $($normalized[$one])"
                }
            }
        }
    }
    $verified = Assert-FleetDistinctWorktrees @($selected | ForEach-Object Directory) $selected.Count
    $gitDirs = [Collections.Generic.List[string]]::new()
    foreach ($dir in $verified.Worktrees) {
        $gitDirs.Add((Get-FleetFinalDirectoryPath ((& git -C $dir rev-parse --absolute-git-dir).Trim())))
    }
    $resolved = [Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $selected.Count; $index++) {
        $entry = $selected[$index]
        $resolved.Add([pscustomobject]@{
            Id = $entry.Id
            Client = $entry.Client
            Tab = $entry.Tab
            Directory = $verified.Worktrees[$index]
            GitDirectory = $gitDirs[$index]
            ObservedHead = $verified.Heads[$index]
            NativeArguments = $entry.NativeArguments
            NativeEnv = $entry.NativeEnv
        })
    }
    return $resolved.ToArray()
}

# The optional Ollama path of a manifest must be absolute and printable ASCII, the same rule as the PowerShell path,
# with no quote or percent sign, which a command line could read differently. Returns the reason, or '' when it is valid.
function Get-FleetOllamaPathProblem($Path) {
    $problem = 'The Ollama manifest field must be an absolute path to ollama.exe with printable ASCII characters only and no double quote or percent sign.'
    if ($Path -isnot [string] -or [string]::IsNullOrWhiteSpace($Path)) { return $problem }
    if ($Path -cmatch '[^\x20-\x7E]' -or $Path.Contains('"') -or $Path.Contains('%')) { return $problem }
    try { Assert-FleetAbsolutePath $Path } catch { return $problem }
    ''
}

# The OllamaEnv manifest field: an object that maps non-empty names to strings, or nothing.
function Get-FleetOllamaEnv($Manifest) {
    $parsed = [ordered]@{}
    if (-not (Test-FleetProperty $Manifest 'OllamaEnv') -or $null -eq $Manifest.OllamaEnv) { return $parsed }
    $raw = $Manifest.OllamaEnv
    if ($raw -is [string] -or $raw -is [Array] -or $raw -is [ValueType]) { throw 'The OllamaEnv manifest field must be an object that maps names to strings.' }
    $pairs = if ($raw -is [Collections.IDictionary]) { $raw.GetEnumerator() } else { @($raw.PSObject.Properties | ForEach-Object { [Collections.DictionaryEntry]::new($_.Name, $_.Value) }) }
    foreach ($pair in $pairs) {
        $name = [string]$pair.Key
        if ([string]::IsNullOrWhiteSpace($name) -or $name.Contains('=') -or $pair.Value -isnot [string]) {
            throw 'The OllamaEnv manifest field must map non-empty names without ''='' to strings.'
        }
        # SetEnvironmentVariable cuts a name or a value at the first NUL. The Unix launcher refuses it as well.
        if ($name.Contains([char]0) -or $pair.Value.Contains([char]0)) { throw 'The OllamaEnv manifest field cannot contain a NUL character.' }
        $parsed[$name] = $pair.Value
    }
    $parsed
}

# The ollama.exe that Fleet can start: the manifest path when it is set, otherwise the one on PATH or in the default
# per-user install folder. Path is $null when none is available, and Note says why.
function Find-FleetOllamaExecutable($Manifest) {
    if ((Test-FleetProperty $Manifest 'Ollama') -and $null -ne $Manifest.Ollama) {
        $problem = Get-FleetOllamaPathProblem $Manifest.Ollama
        if ($problem) { return [pscustomobject]@{ Path = $null; Source = 'manifest'; Note = $problem } }
        $full = [IO.Path]::GetFullPath($Manifest.Ollama)
        if (-not (Test-Path -LiteralPath $full -PathType Leaf) -or [IO.Path]::GetExtension($full) -ine '.exe') {
            return [pscustomobject]@{ Path = $null; Source = 'manifest'; Note = "The configured ollama.exe was not found or is not a program: $full" }
        }
        return [pscustomobject]@{ Path = $full; Source = 'manifest'; Note = '' }
    }
    $candidates = [Collections.Generic.List[string]]::new()
    $command = Get-Command ollama.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command -and $command.Source) { $candidates.Add($command.Source) }
    if ($env:LOCALAPPDATA) { $candidates.Add((Join-Path $env:LOCALAPPDATA 'Programs/Ollama/ollama.exe')) }
    $rejected = ''
    foreach ($candidate in $candidates) {
        $full = [IO.Path]::GetFullPath($candidate)
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
        if (-not (Get-FleetOllamaPathProblem $full)) { return [pscustomobject]@{ Path = $full; Source = 'detected'; Note = '' } }
        if (-not $rejected) {
            $rejected = "ollama.exe is at $full, but Fleet accepts only a path with printable ASCII characters and no quote or percent sign. Install Ollama in such a folder and set Ollama in manifest.json."
        }
    }
    $note = if ($rejected) { $rejected } else { 'ollama.exe was not found. Install Ollama, or set Ollama in manifest.json.' }
    [pscustomobject]@{ Path = $null; Source = $null; Note = $note }
}

# What Go's strings.TrimSpace removes: the Unicode White_Space characters, the same set as .NET Char.IsWhiteSpace.
# Go and .NET keep U+001C to U+001F; Python str.strip() removes them (see GO_SPACE in agent_fleet.py).
$script:FleetGoSpace = [char[]]@(9, 10, 11, 12, 13, 32, 0x85, 0xA0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000)

# The text of an address as Go and Python print it. .NET prints an IPv4-compatible address such as ::1.2.3.4 with a
# dotted quad, where they print eight hex groups with the longest run of zero groups (two or more) as "::".
function Format-FleetIPAddressText($Address) {
    $text = $Address.ToString()
    if ($Address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetworkV6 -or -not $text.Contains('.')) { return $text }
    $bytes = $Address.GetAddressBytes()
    $groups = @(for ($index = 0; $index -lt 16; $index += 2) { [int]$bytes[$index] * 256 + $bytes[$index + 1] })
    $runStart = -1
    $runLength = 1
    for ($index = 0; $index -lt 8; $index++) {
        if ($groups[$index] -ne 0) { continue }
        $end = $index
        while ($end -lt 8 -and $groups[$end] -eq 0) { $end++ }
        if ($end - $index -gt $runLength) { $runStart = $index; $runLength = $end - $index }
        $index = $end
    }
    $hex = @($groups | ForEach-Object { $_.ToString('x') })
    if ($runStart -lt 0) { return $hex -join ':' }
    (@($hex | Select-Object -First $runStart) -join ':') + '::' + (@($hex | Select-Object -Skip ($runStart + $runLength)) -join ':')
}

function Get-FleetOllamaPortZeroMessage([string]$HostValue) {
    "OLLAMA_HOST asks for port 0, a random port. Fleet cannot check a server there, so it does not start one: $HostValue"
}

# The address that ollama serve listens on, read as Ollama's envconfig.Host() reads OLLAMA_HOST (tests/ollama-host-cases.json
# lists the cases): quotes are trimmed, http:// and https:// change the default port to 80 and 443, bare ollama.com is
# port 443, and a missing or invalid port is the default port. Fleet adds two rules: a wildcard or empty host is probed
# on loopback, and port 0 (a random port, which Fleet cannot probe) throws unless -AllowPortZero is set.
function Get-FleetOllamaEndpoint([string]$HostValue, [switch]$AllowPortZero) {
    $text = if ($null -eq $HostValue) { '' } else { $HostValue.Trim($script:FleetGoSpace).Trim('"', "'").Trim($script:FleetGoSpace) }
    $defaultPort = 11434
    $hostPort = $text
    $schemeEnd = $text.IndexOf('://', [StringComparison]::Ordinal)
    if ($schemeEnd -ge 0) {
        $scheme = $text.Substring(0, $schemeEnd)
        $hostPort = $text.Substring($schemeEnd + 3)
        # Ordinal, as Go compares: -ceq follows culture rules, which ignore control and format characters such as U+00AD.
        if ([string]::Equals($scheme, 'http', [StringComparison]::Ordinal)) { $defaultPort = 80 }
        elseif ([string]::Equals($scheme, 'https', [StringComparison]::Ordinal)) { $defaultPort = 443 }
    } elseif ([string]::Equals($text, 'ollama.com', [StringComparison]::Ordinal)) {
        $hostPort = 'ollama.com:443'
    }
    $slash = $hostPort.IndexOf([char]'/')
    if ($slash -ge 0) { $hostPort = $hostPort.Substring(0, $slash) }

    # As Go's net.SplitHostPort. A form that it refuses is a host without a port.
    $hostName = $null
    $portText = $null
    $colon = $hostPort.LastIndexOf([char]':')
    $splits = $colon -ge 0
    $hostFrom = 0
    $portFrom = 0
    if ($splits -and $hostPort.StartsWith([char]'[')) {
        $close = $hostPort.IndexOf([char]']')
        if ($close -lt 0 -or $close + 1 -ne $colon) { $splits = $false }
        else { $hostName = $hostPort.Substring(1, $close - 1); $hostFrom = 1; $portFrom = $close + 1 }
    } elseif ($splits) {
        $hostName = $hostPort.Substring(0, $colon)
        if ($hostName.Contains(':')) { $splits = $false }
    }
    if ($splits -and ($hostPort.IndexOf([char]'[', $hostFrom) -ge 0 -or $hostPort.IndexOf([char]']', $portFrom) -ge 0)) { $splits = $false }
    if ($splits) {
        $portText = $hostPort.Substring($colon + 1)
    } else {
        $hostName = '127.0.0.1'
        $bare = $hostPort.Trim('[', ']')
        $ip = $null
        # IPv4 text is an address only as a strict dotted quad, as Go's ParseIP reads it: no leading zeros, no short forms.
        $isAddress = ($bare.Contains(':') -and $bare -cmatch '^[0-9A-Fa-f:.]+\z') -or $bare -cmatch '^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}\z'
        if ($isAddress -and [Net.IPAddress]::TryParse($bare, [ref]$ip)) { $hostName = $ip.ToString() }
        elseif ($hostPort) { $hostName = $hostPort }
    }

    # As strconv.ParseInt(port, 10, 32): ASCII digits with any leading zeros and an optional sign, no trailing white space.
    $port = $defaultPort
    if ($null -ne $portText -and $portText -cmatch '^(?<sign>[+-]?)(?<digits>[0-9]+)\z') {
        $digits = $Matches.digits.TrimStart('0')
        if ($digits.Length -le 5) {
            $number = if ($digits) { [int]$digits } else { 0 }
            if ($number -le 65535 -and ($Matches.sign -cne '-' -or $number -eq 0)) { $port = $number }
        }
    }
    if ($port -eq 0 -and -not $AllowPortZero) { throw (Get-FleetOllamaPortZeroMessage $HostValue) }

    # The host that Fleet probes. A zone ("%1") is cut only for the wildcard test: ollama serve listens everywhere then.
    # A zone is any text after the first %, line breaks included: Python cuts it at the first % and reads nothing after it.
    # Only an IPv6 literal has a zone, so the part before the % must hold a colon: 0%a:b is text, not the address 0.
    $zone = $hostName.IndexOf([char]'%')
    $beforeZone = if ($zone -ge 0) { $hostName.Substring(0, $zone) } else { $hostName }
    if ($beforeZone.Contains(':') -and $beforeZone -cmatch '^[0-9A-Fa-f:.]+\z') {
        $address = $null
        if ([Net.IPAddress]::TryParse($beforeZone, [ref]$address)) {
            if ($address.IsIPv4MappedToIPv6) { $address = $address.MapToIPv4() }
            if ($address.Equals([Net.IPAddress]::IPv6Any) -or $address.Equals([Net.IPAddress]::Any)) { $hostName = '127.0.0.1' }
            elseif ($zone -lt 0) { $hostName = Format-FleetIPAddressText $address }
        }
    }
    if ($hostName.Length -eq 0 -or [string]::Equals($hostName, '0.0.0.0', [StringComparison]::Ordinal)) { $hostName = '127.0.0.1' }
    $display = if ($hostName.Contains(':')) { "[$hostName]:$port" } else { "${hostName}:$port" }
    [pscustomobject]@{ Host = $hostName; Port = $port; Display = $display }
}

function Get-FleetJobsLayout($Manifest) {
    if (-not (Test-FleetProperty $Manifest 'JobsLayout') -or $null -eq $Manifest.JobsLayout) {
        return 'SingleWindow'
    }
    if ($Manifest.JobsLayout -isnot [string] -or -not (Test-FleetTextIn $Manifest.JobsLayout @('JobWindows', 'SingleWindow'))) {
        throw 'The Jobs layout is invalid.'
    }
    $Manifest.JobsLayout
}

function Get-FleetWindowProperty([string]$LockHash, [string]$WindowNonce) {
    "AgentFleet.$LockHash.Window.$WindowNonce"
}

function Get-FleetEvidenceNonce($Evidence) {
    if ((Test-FleetProperty $Evidence 'LaunchNonce') -and $Evidence.LaunchNonce -is [string] -and $Evidence.LaunchNonce -cmatch '^[a-f0-9]{32}\z') {
        return $Evidence.LaunchNonce
    }
    if ((Test-FleetProperty $Evidence 'WindowName') -and $Evidence.WindowName -is [string] -and $Evidence.WindowName -cmatch '^AgentFleetJob-[a-f0-9]+-[a-z][a-z0-9-]{0,31}-(?<nonce>[a-f0-9]{32})\z') {
        return $Matches.nonce
    }
    if ((Test-FleetProperty $Evidence 'ContextPath') -and $Evidence.ContextPath -is [string] -and $Evidence.ContextPath -cmatch 'launch-context-(?<nonce>[a-f0-9]{32})\.json\z') {
        return $Matches.nonce
    }
    $null
}

function Get-FleetJobArguments([string]$PowerShellExecutable, [string]$OpenFleetPath, [string]$InstallRoot, $Job, [string]$ContextPath, [string]$Profile = '') {
    $argsList = [Collections.Generic.List[string]]::new()
    $argsList.AddRange([string[]]@(
        '-NoLogo', '-NoExit', '-File', $OpenFleetPath,
        '-Job', $Job.Id, '-Pane', $Job.Client,
        '-Directory', $Job.Directory, '-LaunchContext', $ContextPath,
        '-InstallRoot', $InstallRoot
    ))
    if (-not [string]::IsNullOrWhiteSpace($Profile)) {
        $argsList.AddRange([string[]]@('-Profile', $Profile))
    }
    return $argsList.ToArray()
}

# Callers check their arguments with this before they change anything, so that a refused launch leaves nothing behind.
function Assert-FleetTerminalArgument([string[]]$Arguments) {
    foreach ($argument in $Arguments) {
        if ($argument.Contains('"')) { throw 'A Windows Terminal argument cannot contain a double quote.' }
        if ($argument -cne ';' -and $argument.Contains(';')) { throw 'A Windows Terminal argument cannot contain a semicolon, because Windows Terminal reads it as a command separator.' }
    }
}

# Loads FleetWindow.cs once per PowerShell session. .NET cannot unload a type, so a session that loaded another
# FleetWindow.cs, such as a shell that ran Start-Fleet.ps1 itself before an update or a rollback, has to be replaced by a
# new one. The level must be equal: a newer type can lack or change a method that this runtime calls.
# The 2 is FleetWindow.ApiLevel of the FleetWindow.cs that this runtime ships with.
function Import-FleetWindowType {
    $type = 'FleetWindow' -as [type]
    if (-not $type) {
        Add-Type -Path (Join-Path $PSScriptRoot 'FleetWindow.cs')
        return
    }
    $level = $type.GetField('ApiLevel')
    if (-not $level -or [int]$level.GetValue($null) -ne 2) {
        throw 'This PowerShell session loaded another version of Agent Fleet. Run the agent-fleet command, which starts a new PowerShell, or open a new PowerShell window.'
    }
}

function Start-FleetTerminal([string]$Terminal, [string[]]$Arguments) {
    Assert-FleetTerminalArgument $Arguments
    Import-FleetWindowType
    # ArgumentList quotes each argument. A tab that wt.exe opens takes the environment of wt.exe,
    # so give it the sign-in environment instead of the environment of the shell that ran Fleet.
    $start = [Diagnostics.ProcessStartInfo]::new($Terminal)
    $start.UseShellExecute = $false
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $start.Environment.Clear()
    foreach ($variable in [FleetWindow]::GetSignInEnvironment().GetEnumerator()) { $start.Environment[$variable.Key] = $variable.Value }
    [Diagnostics.Process]::Start($start).Dispose()
}

# The Windows command line for these arguments, by the rules that CommandLineToArgvW and the C runtime use to split it.
function ConvertTo-FleetCommandLine([string[]]$Arguments) {
    $parts = foreach ($argument in $Arguments) {
        if ($argument.Length -gt 0 -and $argument -notmatch '[\s"]') { $argument; continue }
        $builder = [Text.StringBuilder]::new('"')
        $backslashes = 0
        foreach ($character in $argument.ToCharArray()) {
            if ($character -eq [char]'\') { $backslashes++; continue }
            if ($character -eq [char]'"') { [void]$builder.Append([char]'\', 2 * $backslashes + 1) }
            elseif ($backslashes -gt 0) { [void]$builder.Append([char]'\', $backslashes) }
            [void]$builder.Append($character)
            $backslashes = 0
        }
        [void]$builder.Append([char]'\', 2 * $backslashes).Append([char]'"')
        $builder.ToString()
    }
    $parts -join ' '
}

# The boot counter of Windows, or 'unknown'. It changes at every restart, so it tells a marker of an earlier boot from one of this boot.
function Get-FleetBootId {
    $bootId = try {
        [string](Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters' -Name BootId -ErrorAction Stop)
    } catch { 'unknown' }
    if ([string]::IsNullOrWhiteSpace($bootId)) { 'unknown' } else { $bootId }
}

function Get-FleetResetHint([string]$JobId, [string]$Profile = '') {
    $profileArgument = if ($Profile) { " -Profile $Profile" } else { '' }
    " When no window or client of that launch is still running, run: agent-fleet -Job $JobId -ResetPending$profileArgument"
}

function New-FleetJobPaneArguments([string]$PowerShellExecutable, [string]$OpenFleetPath, [string]$InstallRoot, $Job, [string]$ContextPath, [string]$Title, [string]$Profile = '', [bool]$UseApplicationTitle = $true) {
    $titleFlag = if ($UseApplicationTitle) { '--useApplicationTitle' } else { '--suppressApplicationTitle' }
    @('--title', $Title, $titleFlag, '-d', $Job.Directory, $PowerShellExecutable) +
        (Get-FleetJobArguments $PowerShellExecutable $OpenFleetPath $InstallRoot $Job $ContextPath $Profile)
}

function New-FleetSingleWindowPlan([string]$PowerShellExecutable, [string]$OpenFleetPath, [string]$InstallRoot, [string]$LockHash, [string]$WindowNonce, [object[]]$JobPlans, $TabColors = @{}, [string]$Profile = '') {
    if ($JobPlans.Count -lt 1 -or $JobPlans.Count -gt 16) { throw 'Configure 1 to 16 Jobs entries for SingleWindow.' }
    $windowName = "AgentFleetJobs-$LockHash-$WindowNonce"
    $title = "Agent Fleet Jobs | $LockHash/$WindowNonce"
    $windowProperty = Get-FleetWindowProperty $LockHash $WindowNonce

    $tabGroups = [ordered]@{}
    foreach ($jp in $JobPlans) {
        $tName = if ((Test-FleetProperty $jp 'Tab') -and -not [string]::IsNullOrWhiteSpace([string]$jp.Tab)) { [string]$jp.Tab } else { 'fleet' }
        if (-not $tabGroups.Contains($tName)) { $tabGroups[$tName] = [Collections.Generic.List[object]]::new() }
        $tabGroups[$tName].Add($jp)
    }
    if ($tabGroups.Count -gt 4) { throw 'Configure at most 4 tabs for SingleWindow.' }

    $terminalArgs = [Collections.Generic.List[string]]::new()
    $tabSummaries = [Collections.Generic.List[object]]::new()
    $tabIndex = 0
    foreach ($entry in $tabGroups.GetEnumerator()) {
        $tabName = [string]$entry.Key
        $tabJobs = @($entry.Value.ToArray())
        if ($tabJobs.Count -lt 1 -or $tabJobs.Count -gt 4) {
            throw "Tab '$tabName' must contain 1 to 4 panes."
        }
        $tabColor = ''
        if ($TabColors -is [Collections.IDictionary] -and $TabColors.Contains($tabName)) {
            $tabColor = [string]$TabColors[$tabName]
        } elseif ($null -ne $TabColors -and (Test-FleetProperty $TabColors $tabName)) {
            $tabColor = [string]$TabColors.$tabName
        }

        if ($tabIndex -eq 0) {
            # No --maximized: Windows Terminal 1.25 often hung when its window changed size while it was still
            # creating the panes of this command line. The launcher maximizes the window after every pane started.
            $terminalArgs.AddRange([string[]]@('-w', $windowName, 'new-tab'))
        } else {
            $terminalArgs.Add(';')
            $terminalArgs.Add('new-tab')
        }
        if ($tabColor) {
            $terminalArgs.AddRange([string[]]@('--tabColor', $tabColor))
        }
        $terminalArgs.AddRange([string[]](New-FleetJobPaneArguments $PowerShellExecutable $OpenFleetPath $InstallRoot $tabJobs[0] $tabJobs[0].ContextPath $title $Profile $true))

        if ($tabJobs.Count -eq 2) {
            $terminalArgs.Add(';')
            $terminalArgs.AddRange([string[]]@('split-pane', '-V'))
            $terminalArgs.AddRange([string[]](New-FleetJobPaneArguments $PowerShellExecutable $OpenFleetPath $InstallRoot $tabJobs[1] $tabJobs[1].ContextPath $title $Profile $true))
        } elseif ($tabJobs.Count -eq 3) {
            $terminalArgs.Add(';')
            $terminalArgs.AddRange([string[]]@('split-pane', '-V'))
            $terminalArgs.AddRange([string[]](New-FleetJobPaneArguments $PowerShellExecutable $OpenFleetPath $InstallRoot $tabJobs[1] $tabJobs[1].ContextPath $title $Profile $true))
            $terminalArgs.AddRange([string[]]@(';', 'move-focus', 'left', ';', 'split-pane', '-H'))
            $terminalArgs.AddRange([string[]](New-FleetJobPaneArguments $PowerShellExecutable $OpenFleetPath $InstallRoot $tabJobs[2] $tabJobs[2].ContextPath $title $Profile $true))
        } elseif ($tabJobs.Count -eq 4) {
            $terminalArgs.Add(';')
            $terminalArgs.AddRange([string[]]@('split-pane', '-V'))
            $terminalArgs.AddRange([string[]](New-FleetJobPaneArguments $PowerShellExecutable $OpenFleetPath $InstallRoot $tabJobs[1] $tabJobs[1].ContextPath $title $Profile $true))
            $terminalArgs.Add(';')
            $terminalArgs.AddRange([string[]]@('split-pane', '-H'))
            $terminalArgs.AddRange([string[]](New-FleetJobPaneArguments $PowerShellExecutable $OpenFleetPath $InstallRoot $tabJobs[3] $tabJobs[3].ContextPath $title $Profile $true))
            $terminalArgs.AddRange([string[]]@(';', 'move-focus', 'left', ';', 'split-pane', '-H'))
            $terminalArgs.AddRange([string[]](New-FleetJobPaneArguments $PowerShellExecutable $OpenFleetPath $InstallRoot $tabJobs[2] $tabJobs[2].ContextPath $title $Profile $true))
        }

        $tabSummaries.Add([pscustomobject]@{
            Tab = $tabName
            Color = if ($tabColor) { $tabColor } else { $null }
            JobIds = @($tabJobs | ForEach-Object Id)
        })
        $tabIndex++
    }

    [pscustomobject]@{
        Layout = 'SingleWindow'
        WindowName = $windowName
        Title = $title
        WindowProperty = $windowProperty
        WindowNonce = $WindowNonce
        Tabs = $tabSummaries.ToArray()
        Arguments = $terminalArgs.ToArray()
        Jobs = @($JobPlans)
    }
}

function Get-FleetJobs($Manifest, [string]$InstallRoot = $PSScriptRoot, [string]$OpenFleetPath = (Join-Path $PSScriptRoot 'Open-Fleet.ps1'), [string]$JobId = '', [string]$Profile = '', [string[]]$SelectedIds = $null) {
    $definitions = @(Get-FleetJobDefinitions $Manifest $JobId $SelectedIds)
    # These paths reach Windows Terminal in every pane command. Check them before the launch writes any launch context or marker.
    Assert-FleetTerminalArgument @([string]$Manifest.PowerShell, $OpenFleetPath, $InstallRoot)
    $layout = Get-FleetJobsLayout $Manifest
    $lockHash = Get-FleetLaunchLockHash $InstallRoot $Profile
    $stateDirectory = Get-FleetStateDirectory $InstallRoot $Profile
    $singleWindowNonce = if ($layout -ceq 'SingleWindow') { [Guid]::NewGuid().ToString('n') } else { '' }
    $windowName = if ($layout -ceq 'SingleWindow') { "AgentFleetJobs-$lockHash-$singleWindowNonce" } else { '' }
    $windowTitle = if ($layout -ceq 'SingleWindow') { "Agent Fleet Jobs | $lockHash/$singleWindowNonce" } else { '' }
    $windowProperty = if ($layout -ceq 'SingleWindow') { Get-FleetWindowProperty $lockHash $singleWindowNonce } else { '' }
    $jobs = [Collections.Generic.List[object]]::new()
    foreach ($entry in $definitions) {
        $executable = [string]$Manifest.($entry.Client)
        Assert-FleetAbsolutePath $executable
        if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) {
            throw "The selected client is unavailable: $($entry.Client)"
        }
        $nonce = [Guid]::NewGuid().ToString('n')
        $contextPath = Join-Path $stateDirectory "launch-context-$nonce.json"
        if ($layout -ceq 'SingleWindow') {
            $jobWindowName = $windowName
            $jobTitle = $windowTitle
        } else {
            $jobWindowName = "AgentFleetJob-$lockHash-$($entry.Id)-$nonce"
            $jobTitle = "Agent Fleet Job [$($entry.Id)] | $($entry.Client) | $lockHash/$nonce"
        }
        $nativeEnv = [ordered]@{}
        if ($null -ne $entry.NativeEnv) {
            foreach ($key in $entry.NativeEnv.Keys) { $nativeEnv[$key] = $entry.NativeEnv[$key] }
        }
        $nativeEnv['FLEET_CLIENT'] = $entry.Client
        $nativeEnv['FLEET_JOB_ID'] = $entry.Id
        if ($Profile) { $nativeEnv['FLEET_PROFILE'] = $Profile }
        $nativeEnv['FLEET_NOTIFY'] = Join-Path (Join-Path $InstallRoot 'notifications') 'FleetNotify.ps1'
        $item = [ordered]@{
            Id = $entry.Id
            Client = $entry.Client
            Tab = $entry.Tab
            Directory = $entry.Directory
            GitDirectory = $entry.GitDirectory
            ObservedHead = $entry.ObservedHead
            NativeExecutable = $executable
            NativeArguments = @($entry.NativeArguments)
            NativeEnv = $nativeEnv
            Nonce = $nonce
            InstallationTag = $lockHash
            Property = "AgentFleet.$lockHash.Job.$($entry.Id)"
            InstanceProperty = "AgentFleet.$lockHash.Instance.$nonce"
            WindowName = $jobWindowName
            Title = $jobTitle
            TitleMode = 'Native'
            ContextPath = $contextPath
            StatePath = Join-Path $stateDirectory "job-$($entry.Id).pending.json"
            InstancePath = Join-Path $stateDirectory "job-$($entry.Id).instance.json"
            Layout = $layout
        }
        if ($Profile) { $item.Profile = $Profile }
        if ($layout -ceq 'SingleWindow') {
            $item.WindowNonce = $singleWindowNonce
            $item.WindowProperty = $windowProperty
        }
        $jobs.Add([pscustomobject]$item)
    }
    return $jobs.ToArray()
}

function Read-FleetLaunchContext([string]$Path, [bool]$AllowCustomArgsAndEnv = $false, [string]$InstallRoot = $PSScriptRoot, [string]$Profile = '') {
    Assert-FleetAbsolutePath $Path
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "The launch context is missing: $Path" }
    $expectedDir = [IO.Path]::GetFullPath((Get-FleetStateDirectory $InstallRoot $Profile)).TrimEnd('\')
    $actualDir = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Path)).TrimEnd('\')
    if ($actualDir -ine $expectedDir) { throw "The launch context is outside the install state directory: $Path" }
    # As the manifest is read, so that a job Env value or Args entry that looks like a date, and passed the manifest checks, stays a string here.
    $context = ConvertFrom-FleetManifestJson (Read-FleetSharedText $Path)
    foreach ($field in @('Nonce','InstallationTag','Id','Client','Directory','GitDirectory','ObservedHead','NativeExecutable','WindowName','Title')) {
        if (-not (Test-FleetProperty $context $field) -or $context.$field -isnot [string] -or [string]::IsNullOrWhiteSpace($context.$field)) {
            throw "The launch context field is invalid: $field"
        }
    }
    if ($context.Nonce -cnotmatch '^[a-f0-9]{32}\z') { throw 'The launch context nonce is invalid.' }
    if ($context.Id -cnotmatch '^[a-z][a-z0-9-]{0,31}\z') { throw 'The launch context job ID is invalid.' }
    if ($context.Client -cnotin @('Codex','Claude','Antigravity','OpenCode')) { throw 'The launch context client is unsupported.' }
    Assert-FleetAbsolutePath $context.Directory
    Assert-FleetAbsolutePath $context.GitDirectory
    Assert-FleetAbsolutePath $context.NativeExecutable
    if ((Test-FleetProperty $context 'Tab') -and $null -ne $context.Tab) {
        if ($context.Tab -isnot [string] -or $context.Tab -cnotmatch '^[a-z0-9][a-z0-9 _-]{0,31}\z') {
            throw 'The launch context Tab field is invalid.'
        }
    }
    if (Test-FleetProperty $context 'NativeArguments') {
        if ($null -eq $context.NativeArguments -or $context.NativeArguments -is [string] -or $context.NativeArguments -isnot [Array]) {
            throw 'The launch context NativeArguments field is invalid.'
        }
        foreach ($arg in $context.NativeArguments) {
            if ($arg -isnot [string]) { throw 'The launch context NativeArguments entries must be strings.' }
        }
    }
    if ((Test-FleetProperty $context 'NativeEnv') -and $null -ne $context.NativeEnv) {
        if ($context.NativeEnv -is [string] -or $context.NativeEnv -is [Array]) {
            throw 'The launch context NativeEnv field is invalid.'
        }
        foreach ($prop in $context.NativeEnv.PSObject.Properties) {
            if ([string]::IsNullOrWhiteSpace($prop.Name) -or $prop.Value -isnot [string]) {
                throw 'The launch context NativeEnv entries must map non-empty keys to strings.'
            }
            if (Test-FleetGitSourceVariable $prop.Name) {
                throw "The launch context NativeEnv cannot override Git source variables: $($prop.Name)"
            }
        }
    }
    if (Test-FleetProperty $context 'Layout') {
        if ($context.Layout -isnot [string] -or $context.Layout -cnotin @('JobWindows', 'SingleWindow')) {
            throw 'The launch context layout is invalid.'
        }
        if ($context.Layout -ceq 'SingleWindow' -and (-not (Test-FleetProperty $context 'WindowNonce') -or $context.WindowNonce -isnot [string] -or $context.WindowNonce -cnotmatch '^[a-f0-9]{32}\z')) {
            throw 'The launch context window nonce is invalid.'
        }
    }
    $context
}

function Wait-FleetJobRegistration($Context, [string]$ContextPath, [string]$InstallRoot, [int]$TimeoutMilliseconds = 60000, [string]$Profile = '') {
    $stateDirectory = Get-FleetStateDirectory $InstallRoot $Profile
    $pendingPath = Join-Path $stateDirectory "job-$($Context.Id).pending.json"
    $instancePath = Join-Path $stateDirectory "job-$($Context.Id).instance.json"
    $isSingleWindow = (Test-FleetProperty $Context 'Layout') -and $Context.Layout -ceq 'SingleWindow'
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    while ($deadline.ElapsedMilliseconds -lt $TimeoutMilliseconds) {
        if (-not (Test-Path -LiteralPath $pendingPath -PathType Leaf)) {
            if (Test-Path -LiteralPath $instancePath -PathType Leaf) {
                $instance = Read-FleetSharedText $instancePath | ConvertFrom-Json -ErrorAction SilentlyContinue
                if ($null -ne $instance -and (Get-FleetEvidenceNonce $instance) -ceq $Context.Nonce) {
                    $live = @([FleetWindow]::Find($instance.InstanceProperty))
                    if ($live.Count -eq 1) { return [long]$live[0] }
                }
            }
            throw 'The launch pending state disappeared before this pane registered.'
        }
        $windows = @([FleetWindow]::Find($Context.InstanceProperty))
        if ($windows.Count -eq 1 -and (-not $isSingleWindow -or @([FleetWindow]::Find($Context.WindowProperty)).Count -eq 1)) {
            return [long]$windows[0]
        }
        Start-Sleep -Milliseconds 150
    }
    try {
        [IO.File]::WriteAllText((Join-Path $stateDirectory "registration-timeout-$($Context.Nonce).json"),
            ([ordered]@{ Nonce = $Context.Nonce; JobId = $Context.Id; AtUtc = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress))
    } catch { }
    throw "The Jobs window was not confirmed within $TimeoutMilliseconds ms. Registration does not prove the client started. Inspect its pending state before retrying."
}

function New-FleetInvocationRecord($Context, [string]$ContextPath, [string]$RuntimeDirectory) {
    $process = [Diagnostics.Process]::GetCurrentProcess()
    try {
        $shellStartedAtUtc = $process.StartTime.ToUniversalTime().ToString('o')
        $sessionId = [int]$process.SessionId
    } finally { $process.Dispose() }
    $bootId = Get-FleetBootId
    $runtimeVersion = $null
    $releasePath = Join-Path $RuntimeDirectory 'release.json'
    if ([IO.File]::Exists($releasePath)) {
        $release = [IO.File]::ReadAllText($releasePath) | ConvertFrom-Json -ErrorAction Stop
        if ($release.Version -isnot [string] -or $release.Version -cnotmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z') {
            throw 'The Fleet runtime version metadata is invalid.'
        }
        $runtimeVersion = $release.Version
    }
    [ordered]@{
        SchemaVersion = 1
        InvocationId = [Guid]::NewGuid().ToString('n')
        LaunchNonce = $Context.Nonce
        InstallationTag = $Context.InstallationTag
        JobId = $Context.Id
        Client = $Context.Client
        ContextPath = $ContextPath
        ShellPid = [int]$PID
        ShellStartedAtUtc = $shellStartedAtUtc
        SessionId = $sessionId
        BootId = $bootId
        RuntimeVersion = $runtimeVersion
        RuntimeDirectory = [IO.Path]::GetFullPath($RuntimeDirectory)
        EnteredAtUtc = [DateTime]::UtcNow.ToString('o')
        ReturnedAtUtc = $null
        ExitCode = $null
    }
}

function Write-FleetInvocationRecord([string]$Path, $Record, [bool]$Replace = $false) {
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($Record | ConvertTo-Json -Depth 4 -Compress -ErrorAction Stop))
    if ($bytes.Length -gt 8192) { throw 'The Fleet invocation record exceeds its size limit.' }
    $directory = [IO.Path]::GetDirectoryName($Path)
    [void][IO.Directory]::CreateDirectory($directory)
    $temporary = Join-Path $directory ('.' + [IO.Path]::GetFileName($Path) + '.' + [Guid]::NewGuid().ToString('n') + '.tmp')
    try {
        $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $stream.Write($bytes)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        if ($Replace) { Move-FleetFileReplacing $temporary $Path } else { [IO.File]::Move($temporary, $Path) }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}
