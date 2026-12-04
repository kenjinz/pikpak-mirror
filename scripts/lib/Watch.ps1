function Test-WatchSyncEnabled {
    param([string]$ConfigPath)
    if (-not $ConfigPath) { return [bool](Get-GuiTaskInfo 'PikPakMirror-Sync').Enabled }
    $task = Get-ScheduledTask -TaskName 'PikPakMirror-Sync' -ErrorAction SilentlyContinue
    if ($null -eq $task -or [string]$task.State -eq 'Disabled') { return $false }
    $expected = ' -ConfigPath "' + [IO.Path]::GetFullPath($ConfigPath) + '"'
    $actions = @($task.Actions)
    $actions.Count -eq 1 -and ([string]$actions[0].Arguments).EndsWith($expected, [StringComparison]::OrdinalIgnoreCase)
}

function Invoke-WatchTick {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [datetime]$Now = (Get-Date), [string]$ConfigPath)

    try {
        if ([string]$Config.Layout -cne 'tree' -or -not (Test-WatchSyncEnabled -ConfigPath $ConfigPath)) { return }
        $state = Get-MirrorState -StateDir $Config.StateDir
        if (Get-BudgetPause -State $state -Config $Config -Now $Now) { return }
        if (@(Test-MirrorConfig -Config $Config).Count -gt 0) { return }

        $scan = @{ Scanned = 0; Files = 0; Ms = 0; Changed = @(); Untrusted = @{}; Echo = 0 }
        $before = Get-TargetQueue -StateDir $Config.StateDir
        if (-not $before.FullPendingSince) {
            $scan = Invoke-InventoryScan -Config $Config -Queue $before -Now $Now
        }
        if ($ConfigPath) {
            $fresh = Get-MirrorConfig -Path $ConfigPath
            if ([string]$fresh.Layout -cne 'tree' -or [string]$fresh.StateDir -ine [string]$Config.StateDir) { return }
            $Config = $fresh
        }
        $runStarted = $Now
        if (-not $PSBoundParameters.ContainsKey('Now')) { $runStarted = Get-Date }
        $snapshot = Get-ChangeRunSnapshot -Config $Config -Now $runStarted -Prepare {
            param($queued)
            # An in-memory inventory result contributes only its changes, never a stale queue.
            if (-not $scan.Persisted) {
                foreach ($key in $scan.Changed) {
                    $item = $before.Items[$key]
                    foreach ($source in @($item.Sources | Where-Object { $_ -in @('pc-change','recheck') })) {
                        Add-TargetWork -Queue $queued -StateKey $key -Source $source -Now ([datetime]$item.LastAdded)
                    }
                }
            }
            if ($scan.Scanned -gt 0) { $queued.Detector.LastScan = $Now.ToString('o') }
            $queued.Detector.LastTick = $Now.ToString('o')
            if ($queued.Detector.LastError -eq 'watch-failed') { $queued.Detector.LastError = $null }
            Update-TargetQueueOwners -Queue $queued -Config $Config
        }
        $full = [bool]$snapshot.Queue.FullPendingSince
        $due = @()
        if ($full) {
            if (-not (Test-WatchSyncEnabled -ConfigPath $ConfigPath)) { return }
            $result = Invoke-MirrorRun -Config $Config -Now $runStarted
            Complete-ChangeRun -Config $Config -Now $runStarted -RunResult $result -Snapshot $snapshot -Full
        }
        else {
            $active = @(Get-TreeEntries -Config $Config | Where-Object {
                -not $_.Paused -and -not $_.Stopped -and (Test-TreeRegionRoot -TreeEntry $_)
            } | ForEach-Object { Get-TargetTreeKey $_ })
            $due = @(Get-DueTargets -Queue $snapshot.Queue -Now $Now | Where-Object { $_ -in $active })
            if ($due.Count -gt 0) {
                # A pause or budget change during the scan must still take effect.
                if (-not (Test-WatchSyncEnabled -ConfigPath $ConfigPath)) { return }
                $result = Invoke-MirrorRun -Config $Config -Now $runStarted -OnlyFolders $due -ExpandMoves -Scope changes
                Complete-ChangeRun -Config $Config -Now $runStarted -RunResult $result -Snapshot $snapshot -Attempted $due
            }
        }
        $remaining = Get-TargetQueue -StateDir $Config.StateDir
        Write-MirrorLog -Config $Config -Message ('watch: scanned={0} files={1} scanMs={2} changed={3} queued={4} untrusted={5} echo={6}' -f
            $scan.Scanned, $scan.Files, $scan.Ms, @($scan.Changed).Count, $remaining.Items.psbase.Count, $remaining.Detector.Untrusted.psbase.Count, $scan.Echo)
    }
    catch {
        try { Write-MirrorLog -Config $Config -Message ('watch failed ({0})' -f $_.Exception.GetType().Name) } catch { }
        try {
            $null = Invoke-QueueUpdate -StateDir $Config.StateDir -Action {
                param($queued)
                if (-not $queued.Detector.LastError) { $queued.Detector.LastError = 'watch-failed' }
            }
        }
        catch { }
    }
}
