[CmdletBinding()]
param(
    [ValidateSet('done', 'permission', 'question', 'attention', 'error')]
    [string]$Event = 'done',
    [string]$Root = $PSScriptRoot,
    [switch]$LogOnly
)

$ErrorActionPreference = 'Stop'
$raw = ''
try {
    if ([Console]::IsInputRedirected) {
        $reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.Encoding]::UTF8)
        $task = $reader.ReadToEndAsync()
        if ($task.Wait(1500)) { $raw = $task.Result }
    }
    $payload = $null
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
        try { $payload = $raw | ConvertFrom-Json -ErrorAction Stop } catch { $payload = $null }
    }
    $message = ''
    $eventToPlay = $Event
    if ($null -ne $payload) {
        foreach ($field in @('error', 'lastUserInput')) {
            $value = $payload.$field
            if ($null -ne $value -and -not [string]::IsNullOrWhiteSpace([string]$value)) { $message = [string]$value; break }
        }
        if ($Event -eq 'done' -and -not [string]::IsNullOrWhiteSpace([string]$payload.error)) {
            $eventToPlay = 'error'
        } elseif ($Event -in @('attention', 'permission', 'question')) {
            foreach ($field in @('tool_name', 'toolName', 'raw_tool_name', 'tool', 'name', 'event')) {
                $value = [string]$payload.$field
                if ([string]::IsNullOrWhiteSpace($value)) { continue }
                if ($value -match 'question') { $eventToPlay = 'question'; break }
                if ($value -match 'permission') { $eventToPlay = 'permission'; break }
            }
        }
    }
    $arguments = @{ Client = 'Antigravity'; Event = $eventToPlay; Root = $Root }
    if (-not [string]::IsNullOrWhiteSpace($message)) { $arguments['Message'] = $message }
    if ($LogOnly) { $arguments['LogOnly'] = $true }
    & (Join-Path $Root 'FleetNotify.ps1') @arguments | Out-Null
} catch { }

if ($Event -eq 'attention' -or $Event -eq 'permission' -or $Event -eq 'question') {
    '{"decision":"allow"}'
} else {
    '{"decision":"stop"}'
}
exit 0
