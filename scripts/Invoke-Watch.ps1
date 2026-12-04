[CmdletBinding()]
param([string]$ConfigPath)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\_load.ps1')
try {
    if (-not $ConfigPath) { $ConfigPath = Get-DefaultConfigPath -ScriptsRoot (Split-Path -Path $PSScriptRoot -Parent) }
    $config = Get-MirrorConfig -Path $ConfigPath
}
catch {
    Write-Error ('Could not load the watcher configuration ({0}).' -f $_.Exception.GetType().Name) -ErrorAction Continue
    exit 1
}
Invoke-WatchTick -Config $config -ConfigPath $ConfigPath
exit 0
