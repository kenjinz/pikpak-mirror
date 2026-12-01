# Entry point of the "change a folder's kind" job (started detached by the app, like Repair): synced <-> encrypted.
# Exit 0 when the folder was changed, 1 otherwise. See Invoke-MirrorFolderConversion (scripts\lib\Convert.ps1).
[CmdletBinding()]
param(
    [string]$ConfigPath,
    # The folder on this PC, as in the config (a synced folder's Local or an encrypted folder's Path).
    [Parameter(Mandatory)][string]$Path,
    # 'encrypted' makes a synced folder encrypted; 'plain' makes an encrypted folder a normal synced folder.
    [Parameter(Mandatory)][ValidateSet('encrypted', 'plain')][string]$To,
    # Delete the old copy in PikPak (it goes to PikPak's trash) once the new copy is complete and checked.
    [switch]$DeleteOldCopy
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\_load.ps1')

if ([string]::IsNullOrEmpty($ConfigPath)) {
    $ConfigPath = Get-DefaultConfigPath -ScriptsRoot (Split-Path -Path $PSScriptRoot -Parent)
}

$config = $null
$activityJob = $null
try {
    $config = Get-MirrorConfig -Path $ConfigPath
    $activityName = ($Path.TrimEnd([char[]]@('/', '\')) -split '[\\/]')[-1]
    $activityJob = New-ConversionActivity -StateDir $config.StateDir -Name $activityName -To $To -DeleteOldCopy ([bool]$DeleteOldCopy)
    $result = Invoke-MirrorFolderConversion -ConfigPath $ConfigPath -Path $Path -To $To -DeleteOldCopy:$DeleteOldCopy -Now (Get-Date) -ActivityJob $activityJob
}
catch {
    if ($null -ne $activityJob) {
        $outcome = if ($activityJob.Data.Switched) { 'follow-up' }
            elseif ($activityJob.Data.Phase -eq 'switching') { 'attention' } else { 'unchanged' }
        Set-ConversionActivity $activityJob -Phase done -Outcome $outcome
    }
    # The toast names the folder; the log keeps only the exception's type (an encrypted folder's path or name must
    # never reach the log).
    $text = 'Changing {0} stopped: {1}' -f $Path, $_.Exception.Message
    $logText = 'Change of kind stopped ({0})' -f $_.Exception.GetType().Name
    try { if ($null -ne $config) { Write-MirrorLog -Config $config -Message $logText } } catch { }
    try { Send-MirrorToast -Title $script:MirrorToastTitle -Message $text -Config $config -LogMessage $logText } catch { }
    Write-Error $text -ErrorAction Continue
    exit 1
}

# The job's toast already logged its outcome by folder Id.
Write-Output $result.Message
if ($result.Changed) { exit 0 }
exit 1
