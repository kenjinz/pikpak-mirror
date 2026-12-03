# Scheduled entry point: one sync run. Exit 0 on success, 1 if the run reported errors or failed.
[CmdletBinding()]
param(
    [string]$ConfigPath,
    # Repair a stuck folder: run these folders with --resync. Merges both sides, deletes nothing.
    # A synced folder by its Name, an encrypted folder as private:<Name>.
    [string[]]$Resync,
    # Targeted Add/Start: canonical Base64 of a UTF-8 JSON array of StateKeys.
    [string]$FirstSyncKeys
)

$ErrorActionPreference = 'Stop'
$isFirstSync = $PSBoundParameters.ContainsKey('FirstSyncKeys')
$firstKeys = @()
if ($isFirstSync) {
    try {
        if ($PSBoundParameters.ContainsKey('Resync')) { throw 'First sync cannot be combined with repair.' }
        $bytes = [Convert]::FromBase64String($FirstSyncKeys)
        if ([Convert]::ToBase64String($bytes) -cne $FirstSyncKeys) { throw 'Noncanonical Base64.' }
        $json = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
        # Windows PowerShell's parser also accepts some non-JSON forms. Require an array of standard JSON strings.
        $ws = '[ \t\r\n]*'
        $str = '"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"'
        if ($json -cnotmatch ('\A{0}\[{0}{1}{0}(?:,{0}{1}{0})*\]{0}\z' -f $ws, $str)) {
            throw 'Expected a nonempty JSON string array.'
        }
        $decoded = ConvertFrom-Json -InputObject $json -ErrorAction Stop
        $firstKeys = [string[]]@(
            foreach ($key in $decoded) {
                if ($key -isnot [string] -or [string]::IsNullOrWhiteSpace($key) -or $key.IndexOf([char]0) -ge 0) { throw 'Invalid folder key.' }
                $key
            }
        )
        if ($firstKeys.Count -eq 0) { throw 'First sync needs at least one folder key.' }
    }
    catch {
        Write-Error 'Invalid first-sync folder keys. Supply a nonempty Base64 JSON string array without -Resync.' -ErrorAction Continue
        exit 1
    }
}

. (Join-Path $PSScriptRoot 'lib\_load.ps1')

if ([string]::IsNullOrEmpty($ConfigPath)) {
    $ConfigPath = Get-DefaultConfigPath -ScriptsRoot (Split-Path -Path $PSScriptRoot -Parent)
}

$config = $null
try {
    $config = Get-MirrorConfig -Path $ConfigPath
    if ($isFirstSync) {
        if (@(Get-UnknownPairNames -Config $config -Names $firstKeys -ConfigOnly).Count -gt 0) {
            Write-Error 'A first-sync folder key is no longer in the config.' -ErrorAction Continue
            exit 1
        }
        $result = Invoke-MirrorRun -Config $config -Now (Get-Date) -OnlyFolders $firstKeys -Mode first -FirstConfigPath $ConfigPath
    }
    else {
        $unknown = @(Get-UnknownPairNames -Config $config -Names $Resync)
        if ($unknown.Count -gt 0) {
            $all = @(Get-SyncFolders -Config $config | ForEach-Object { [string]$_.StateKey }) -join ', '
            Write-Error ('Unknown folder name(s): {0}. Names: {1}' -f ($unknown -join ', '), $all) -ErrorAction Continue
            exit 1
        }
        $runArgs = @{}
        if (@($Resync | Where-Object { $_ }).Count -gt 0) { $runArgs.Scope = 'repair' }
        $result = Invoke-MirrorRun -Config $config -Now (Get-Date) -ForceResync @($Resync) @runArgs
    }
}
catch {
    $text = 'Sync failed: {0}' -f $_.Exception.Message
    try { if ($null -ne $config) { Write-MirrorLog -Config $config -Message $text } } catch { }
    # At most once a day per message: this runs on a schedule and the cause (a typo in the config) stays.
    try { $null = Send-CrashToastOnce -Message $text -Config $config } catch { }
    Write-Error $text -ErrorAction Continue
    exit 1
}

$summary = 'Sync finished. Ran: {0}. Skipped: {1}. Errors: {2}.' -f `
    (@($result.Ran) -join ', '), (@($result.Skipped) -join ', '), (@($result.Errors) -join ' | ')
if ([int]$result.Moved -gt 0) { $summary += ' Moved {0} folder(s) in PikPak to match your PC.' -f [int]$result.Moved }
try { Write-MirrorLog -Config $config -Message $summary } catch { }
Write-Output $summary

# Keep the folder list backup in PikPak current (an edit by hand, an earlier failed upload). Quiet: it only logs.
try { $null = Publish-ConfigBackup -ConfigPath $ConfigPath -Config $config -Now (Get-Date) } catch { try { Write-MirrorLog -Config $config -Message ('Folder list backup failed: ' + $_.Exception.Message) } catch { } }

if (@($result.Errors).Count -gt 0) { exit 1 }
exit 0
