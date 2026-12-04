# Run as the installed interactive user. The probe cannot turn on change detection.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Path,
    [string]$FixtureRoot,
    [string]$OutFile,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\ChangeJournalProbe.ps1')

$config = $null
$configError = $null
if ($FixtureRoot) {
    try {
        . (Join-Path $PSScriptRoot 'lib\Config.ps1')
        if (-not $ConfigPath) { $ConfigPath = Get-DefaultConfigPath -ScriptsRoot (Split-Path $PSScriptRoot -Parent) }
        $config = Get-MirrorConfig -Path $ConfigPath
    }
    catch { $configError = $_.Exception.GetType().Name }
}
$report = Invoke-ChangeJournalProbe -Path $Path -FixtureRoot $FixtureRoot -Config $config
if ($configError -and $report.Rename.Reason -eq 'sync-roots-unverified') { $report.Rename.Error = $configError }
$json = ConvertTo-Json -InputObject $report -Depth 6
if ($OutFile) {
    $outputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile)
    [IO.File]::WriteAllText($outputPath, $json, [Text.UTF8Encoding]::new($false))
}
$json
