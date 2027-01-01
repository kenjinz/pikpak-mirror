# Desktop app helpers. Windows PowerShell 5.1 compatible, ASCII source (non-ASCII built with [char]).
# Requires Config, State, Run, Status.

# ===== Home status (Task 5) =====================================================================

function Get-BudgetPreset {
    # Pure: upload budgets that fit the PikPak plan. <= 10 GiB of space is a free account.
    [CmdletBinding()]
    param([Parameter(Mandatory)][long]$TotalBytes)
    if ($TotalBytes -le [long]10GB) { return @{ Name = 'free'; DailyBudgetGB = 1; MonthlyBudgetGB = 30 } }
    @{ Name = 'premium'; DailyBudgetGB = 8; MonthlyBudgetGB = 230 }
}

function ConvertTo-GuiDate {
    # ISO text (or datetime) -> datetime, or $null when empty/unreadable.
    param($Value)
    if ($null -eq $Value -or [string]::IsNullOrEmpty([string]$Value)) { return $null }
    if ($Value -is [datetime]) { return $Value }
    $d = [datetime]::MinValue
    if ([datetime]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind, [ref]$d)) { return $d }
    $null
}

function Format-GuiWhen {
    # "today at HH:mm", "yesterday at HH:mm", "tomorrow at HH:mm" or "d MMM at HH:mm". $null in -> $null out.
    param($Value, [Parameter(Mandatory)][datetime]$Now)
    $d = ConvertTo-GuiDate $Value
    if ($null -eq $d) { return $null }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $time = $d.ToString('HH:mm', $inv)
    $days = [int](($d.Date - $Now.Date).TotalDays)
    if ($days -eq 0) { return ('today at {0}' -f $time) }
    if ($days -eq -1) { return ('yesterday at {0}' -f $time) }
    if ($days -eq 1) { return ('tomorrow at {0}' -f $time) }
    '{0} at {1}' -f $d.ToString('d MMM', $inv), $time
}

function Get-GuiRunHeadline {
    param($Activity, $Folders, $Issues, [datetime]$Now, $NextRun)
    if ($null -eq $Activity) { return $null }
    $run = $Activity.Run
    $current = $null
    if ($run.Current) { $current = $Folders | Where-Object { $_.RunToken -eq $run.Current } | Select-Object -First 1 }
    $total = @($run.Order).Count
    $synced = @($run.Done.Values | Where-Object { $_ -eq 'synced' }).Count
    $skipped = @($run.Done.Values | Where-Object { $_ -eq 'skipped' }).Count
    $failed = @($run.Done.Values | Where-Object { $_ -eq 'failed' }).Count
    $waiting = $total - $run.Done.Count - [int][bool]$run.Current
    $name = 'Sync'
    if ($run.Scope -eq 'repair') { $name = 'Repair run' }
    elseif ($run.Scope -eq 'convert') { $name = 'Sync for the folder change' }
    elseif ($run.Scope -eq 'some') { $name = 'Selected folders' }
    elseif ($run.Scope -eq 'first') { $name = 'First sync' }
    elseif ($run.Scope -eq 'changes') { $name = 'Changed folders' }
    $next = Format-GuiWhen $NextRun $Now
    if ($next) { $next = " The next scheduled check is $next." }

    if ($Activity.Kind -eq 'active') {
        $title = switch ($run.Phase) {
            'checking'    { 'Checking your folders' }
            'reconciling' { 'Matching PikPak to your PC folders' }
            'finishing'   { 'Finishing up' }
            default       { 'Working through your folders' }
        }
        if ($null -ne $current) {
            $title = 'Syncing {0} ({1} of {2})' -f $current.Name, (1 + [array]::IndexOf($run.Order, $run.Current)), $total
        }
        $detail = '{0} completed, {1} waiting.' -f $synced, $waiting
        if ($run.Budget) {
            $detail = '{0} completed, {1} did not get a turn. The {2} transfer limit was reached.' -f $synced, $waiting, $run.Budget
        }
        if ($failed -gt 0) { $detail += " $failed with problems." }
        if ($skipped -gt 0) { $detail += " $skipped skipped." }
        if ($total -eq 0) { $detail = 'You can keep using your PC.' }
        if ($run.Scope -in @('first', 'repair', 'convert', 'changes')) { $detail = "$name. $detail" }
        return @{ Situation = 'running'; Tone = 'ok'; Title = $title; Detail = $detail }
    }
    if ($Activity.Kind -eq 'interrupted') {
        $started = Format-GuiWhen $run.Started $Now
        $detail = 'The last folder may be incomplete.'
        if ($null -ne $current) { $detail = "It was working on $($current.Name)." }
        if (-not $run.Current) { $detail = 'The run ended before it reported a result.' }
        return @{ Situation = 'interrupted'; Tone = 'warn'; Title = "$name stopped before it finished, after starting $started"; Detail = $detail + $next }
    }

    $finished = Format-GuiWhen $run.Finished $Now
    $noun = 'folders'
    if ($total -eq 1) { $noun = 'folder' }
    $count = '{0} of {1} {2} synced.' -f $synced, $total, $noun
    if ($failed -gt 0) { $count += " $failed had problems." }
    if ($skipped -gt 0) { $count += " $skipped skipped." }
    if ($waiting -gt 0) { $count += " $waiting did not get a turn." }
    if ($total -eq 0) { $count = 'No folders were synced.' }
    if ($run.Budget) {
        $limit = "The $($run.Budget) transfer limit was reached."
        if ($run.Done.Values -contains 'budget-cut') { $count += ' 1 folder was cut off.' }
        $budgetTitle = "$name stopped $finished at the $($run.Budget) transfer limit"
        if ($run.Result -eq 'budget-stopped') {
            return @{ Situation = 'partial'; Tone = 'warn'; Title = $budgetTitle; Detail = $count + $next }
        }
        $count += ' ' + $limit
    }
    if ($run.Result -in @('failed', 'partial')) {
        $detail = $count
        $problem = $Folders | Where-Object { $_.Issue -and $run.Done.ContainsKey($_.RunToken) -and $run.Done[$_.RunToken] -in @('failed', 'skipped') } | Select-Object -First 1
        if ($null -ne $problem -and $problem.Missing -eq 'drive') { $detail += " Connect the drive for $($problem.Name) to sync it." }
        elseif ($null -ne $problem -and $problem.Missing -eq 'folder') { $detail += " If you moved $($problem.Name), use Locate on its row." }
        elseif ($null -ne $problem) { $detail += ' ' + $problem.Issue }
        elseif ($run.Result -eq 'failed') {
            $globalIssue = $Issues | Where-Object { $null -eq $_['Pair'] -and $_['Message'] } | Select-Object -First 1
            if ($null -ne $globalIssue) { $detail += ' ' + $globalIssue['Message'] }
        }
        if ($run.Result -eq 'partial') {
            return @{ Situation = 'missing'; Tone = 'warn'; Title = "$name finished $finished with folders skipped"; Detail = $detail }
        }
        return @{ Situation = 'attention'; Tone = 'bad'; Title = "$name finished $finished with problems"; Detail = $detail }
    }
    if ($run.Result -eq 'ok') { return @{ Situation = 'ok'; Tone = 'ok'; Title = "$name finished $finished"; Detail = $count + $next } }
    # Current budget and layout gates already have issue-specific messages below.
    $null
}

function Get-GuiPrivateUnconfirmedHeadline {
    param($Issues, [string]$Result, [hashtable]$Config, $State, $Finished, [datetime]$Now)
    if ($Result -ne 'failed' -or @($Issues).Count -eq 0) { return $null }
    foreach ($issue in $Issues) {
        if ($null -eq $issue -or $issue['Kind'] -ne 'private-unconfirmed' -or $null -ne $issue['Pair']) { return $null }
    }

    $confirmed = $false
    try { $confirmed = ($State.PrivateConfirmedHash -eq (Get-PrivatePathsHash -Config $Config)) }
    catch { }
    $title = 'Sync skipped'
    $when = Format-GuiWhen $Finished $Now
    if ($when) { $title += " $when" }
    $detail = 'Your encrypted folder list needs confirmation before syncing can continue. No files were changed.'
    if ($confirmed) {
        $detail = 'The last sync was skipped because your list of encrypted folders needed confirming. It is confirmed now, so you can sync again.'
    }
    @{ Situation = 'private-unconfirmed'; Tone = 'warn'; Title = $title; Detail = $detail }
}

function Get-GuiChangeDetection {
    param([hashtable]$Config, [switch]$SyncEnabled, [switch]$WatchEnabled, [datetime]$Now)
    $queue = Get-TargetQueue -StateDir $Config.StateDir
    $detector = $queue.Detector
    $reason = $detector.Reason
    $mode = $detector.Mode
    if (-not $SyncEnabled) { $reason = 'sync-paused'; $mode = 'off' }
    elseif ([string]$Config.Layout -cne 'tree') { $reason = 'layout'; $mode = 'off' }
    elseif (-not $WatchEnabled) { $reason = 'watch-off'; $mode = 'off' }
    elseif ($detector.LastTick -and ([datetime]$detector.LastTick).ToUniversalTime() -lt $Now.ToUniversalTime().AddMinutes(-30)) {
        $reason = 'watch-overdue'
        $mode = 'off'
    }
    $entries = @(Get-TreeEntries -Config $Config | Where-Object {
        -not $_.Paused -and -not $_.Stopped -and (Test-TreeRegionRoot -TreeEntry $_)
    })
    $untrusted = @(foreach ($entry in $entries) {
        $key = Get-TargetTreeKey $entry
        if ($detector.Untrusted.ContainsKey($key)) {
            $private = $entry.Kind -eq 'private'
            $name = [string]$entry.Entry['Name']
            if ($private) { $name = 'Encrypted folder' }
            @{ Name = $name; Private = $private; Reason = $detector.Untrusted[$key] }
        }
    })
    # Waiting: folders with PC changes queued for upload. Only counts and times leave this function, never folder keys.
    $waiting = Get-GuiWaitingChanges -Config $Config -Queue $queue
    $changed = @($waiting.Values | Where-Object { $_.Changed })
    $since = $null; $nextTry = $null
    foreach ($w in $changed) {
        $s = ConvertTo-GuiDate $w.Since
        if ($null -ne $s -and ($null -eq $since -or $s -lt $since)) { $since = $s }
        $n = ConvertTo-GuiDate $w.NextTry
        if ($null -ne $n -and ($null -eq $nextTry -or $n -lt $nextTry)) { $nextTry = $n }
    }
    @{
        Mode = $mode; Pending = $queue.Items.psbase.Count; Untrusted = $untrusted; LastScan = $detector.LastScan
        LastError = $detector.LastError; Reason = $reason; CanQueue = [bool]($SyncEnabled -and $WatchEnabled)
        Waiting = $changed.Count; Checking = $waiting.Count - $changed.Count
        WaitingSince = (ConvertTo-IsoText $since); NextTry = (ConvertTo-IsoText $nextTry); LastTick = $detector.LastTick
    }
}

function Get-GuiWaitingChanges {
    # The queued work of active region roots, keyed by state key (internal: the key names an encrypted folder's label).
    # Changed: a PC change or a requested sync is waiting. Otherwise the folder only waits for a recheck.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][hashtable]$Queue)
    $active = @{}
    foreach ($entry in @(Get-TreeEntries -Config $Config)) {
        if (-not $entry.Paused -and -not $entry.Stopped -and (Test-TreeRegionRoot -TreeEntry $entry)) { $active[(Get-TargetTreeKey $entry)] = $true }
    }
    $out = @{}
    foreach ($key in @($Queue.Items.psbase.Keys)) {
        if (-not $active.ContainsKey($key)) { continue }
        $item = $Queue.Items[$key]
        $out[$key] = @{
            Since = [string]$item.FirstAdded; NextTry = [string]$item.NextTry
            Changed = (@(@($item.Sources) | Where-Object { $_ -in @('pc-change', 'manual') }).Count -gt 0)
        }
    }
    $out
}

function Get-GuiStatus {
    # Pure: the ONE Home message plus folder rows.
    # Never reports "in sync" after a failed or missing run: the situation order below enforces that.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][hashtable]$Facts
    )
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $ellipsis = [string][char]0x2026

    $syncRunning = ($Facts.ContainsKey('SyncRunning') -and [bool]$Facts['SyncRunning'])
    $activity = $Facts['Activity']
    $run = $null
    $isActive = $null -ne $activity -and $activity.Kind -eq 'active'
    if ($null -ne $activity) { $run = $activity.Run }
    $taskEnabled = (-not $Facts.ContainsKey('TaskEnabled')) -or [bool]$Facts['TaskEnabled']
    $nextRun = $null; if ($Facts.ContainsKey('NextRun')) { $nextRun = $Facts['NextRun'] }
    $about = @{}; if ($Facts.ContainsKey('About') -and $Facts['About'] -is [hashtable]) { $about = $Facts['About'] }
    $aboutError = $null; if ($about.ContainsKey('Error')) { $aboutError = $about['Error'] }
    $configErrors = @(); if ($Facts.ContainsKey('ConfigErrors')) { $configErrors = @(@($Facts['ConfigErrors']) | Where-Object { $_ }) }

    $mstat = Get-MirrorStatus -Config $Config -State $State -Now $Now -SkipPrivateConfirmation
    $info = $State.LastRunInfo
    $result = $null; $issues = @()
    if ($null -ne $info) {
        $result = [string]$info['Result']
        $issues = @(@($info['Issues']) | Where-Object { $null -ne $_ })
    }

    # Folder rows: pairs first, then encrypted folders. An issue belongs to the row with its Name and its
    # Private flag (an issue saved before the flag existed is a pair's), so same-named folders stay apart.
    $folders = New-Object System.Collections.Generic.List[object]
    $anyFirstIncomplete = $false
    $anyWaitingToSync = $false
    $missingDrives = @(); if ($Facts.ContainsKey('MissingDrives')) { $missingDrives = @(@($Facts['MissingDrives']) | Where-Object { $_ } | ForEach-Object { ([string]$_).Substring(0, 1).ToUpperInvariant() }) }
    $missingLocal = $Facts['MissingLocal']
    $waitingChanges = @{}; if ($Facts['WaitingChanges'] -is [hashtable]) { $waitingChanges = $Facts['WaitingChanges'] }
    $dayFull = ($null -ne $mstat.DayBudgetGB -and [double]$mstat.DayUsedGB -ge [double]$mstat.DayBudgetGB)
    $runWait = $null
    if ($null -ne $run -and $activity.Kind -eq 'finished') {
        $started = ConvertTo-GuiDate $run.Started
        if ($null -ne $started -and $run.Result -eq 'day-paused' -and $null -ne $mstat.DayBudgetGB -and $started.Date -eq $Now.Date) {
            $runWait = 'Waiting for the daily transfer limit to reset.'
        }
        elseif ($null -ne $started -and $run.Result -eq 'month-paused' -and $null -ne $mstat.BudgetGB -and (Get-MonthKey -Now $started) -eq (Get-MonthKey -Now $Now)) {
            $runWait = 'Waiting for the monthly transfer limit to reset.'
        }
        elseif ($run.Result -eq 'migration-needed' -and $mstat.LayoutMigrationNeeded) {
            $runWait = 'PikPak needs to be reorganised before this folder can sync.'
        }
    }
    $newRow = {
        param($Name, $Local, $IsPrivate, $Seeded, $Paused, $Id, $Stopped, $Pair, $Owner, $Waiting)
        $kindKey = 'pair'
        if ($IsPrivate) { $kindKey = 'private' }
        $token = Get-RunFolderToken -Kind $kindKey -Name $Name
        $coverageName = $null
        $coverageActive = $false
        $lastSynced = Format-GuiWhen (Get-PairLastSuccess -Pair $Pair) $Now
        if ($null -ne $Owner) {
            $coverageName = [string]$Owner.Entry['Name']
            $ownerKey = $coverageName
            if ($Owner.Kind -eq 'private') { $ownerKey = 'private:' + $ownerKey }
            $lastSynced = Format-GuiWhen (Get-PairLastSuccess -Pair $State.Pairs[$ownerKey]) $Now
            $coverageActive = $isActive -and $run.Current -eq (Get-RunFolderToken -Kind $Owner.Kind -Name $coverageName)
        }
        $progress = $null; $progressDetail = $null
        $resyncPending = $null -ne $Pair -and [bool]$Pair['ResyncPending']
        $outcome = $null
        $index = -1
        if ($null -ne $run -and $null -eq $coverageName) {
            $outcome = $run.Done[$token]
            $index = [array]::IndexOf($run.Order, $token)
            if ($index -ge 0) {
                if ($isActive) {
                    if ($run.Current -eq $token) { $progress = 'current' }
                    elseif ($outcome) {
                        $progress = $outcome
                        if ($outcome -eq 'budget-cut' -and $run.Budget) {
                            $progressDetail = 'The {0} transfer limit stopped this folder.' -f $run.Budget
                        }
                    }
                    elseif ($run.Budget) {
                        $progress = 'run-wait'
                        $progressDetail = 'It did not get a turn before the {0} transfer limit was reached.' -f $run.Budget
                    }
                    else {
                        $progress = 'queued'
                        $progressDetail = 'Waiting for its turn ({0} of {1}).' -f ($index + 1), $run.Order.Count
                    }
                }
                elseif ($activity.Kind -eq 'interrupted') {
                    $progress = $outcome
                    if ($run.Current -eq $token) {
                        $progress = 'interrupted'
                        $progressDetail = 'The run stopped while working on this folder.'
                    }
                    elseif (-not $outcome) {
                        $progress = 'run-wait'
                        $progressDetail = 'The run stopped before this folder got a turn.'
                    }
                }
                elseif ($outcome -eq 'budget-cut') {
                    $progressDetail = 'The {0} transfer limit stopped this folder.' -f $run.Budget
                }
                elseif (-not $outcome -and $run.Budget) {
                    $progress = 'run-wait'
                    $progressDetail = 'It did not get a turn before the {0} transfer limit was reached.' -f $run.Budget
                }
                elseif (-not $outcome -and $run.Result -eq 'failed') {
                    $progress = 'run-wait'
                    $progressDetail = 'The run ended before this folder got a turn.'
                }
            }
            elseif ($runWait) {
                $progress = 'run-wait'
                $progressDetail = $runWait
            }
        }
        # A completed step in an old snapshot can't confirm a newly requested resync.
        if ($resyncPending -and -not $isActive -and $progress -eq 'synced') { $progress = $null }
        $issue = $null
        $missing = $null
        foreach ($i in $issues) {
            if ($Paused -or $Stopped) { break }
            if ($null -ne $i['Pair'] -and [string]$i['Pair'] -eq $Name -and [bool]$i['Private'] -eq [bool]$IsPrivate) {
                if ([string]$i['Kind'] -eq 'folder-missing') { if ($null -eq $missing) { $missing = $i } }
                elseif ($null -eq $issue) { $issue = $i }
            }
        }
        if ($resyncPending -and $activity.Kind -eq 'finished' -and $outcome -eq 'skipped' -and
            $null -eq $missing -and $null -eq $issue) {
            # A folder located since the last run is waiting for its merge.
            $outcome = $null
        }
        if ($progress -in @('current', 'synced')) {
            $issue = $null; $missing = $null
            # This result lives in the snapshot until final state is saved.
            if ($progress -eq 'synced') { $lastSynced = $null }
        }
        $pill = 'Up to date'; $tone = 'ok'; $msg = $null; $kind = $null; $missingKind = $null
        $driveMissing = (([string]$Local) -match '^[A-Za-z]:' -and $missingDrives -contains ([string]$Local).Substring(0, 1).ToUpperInvariant())
        if ($Stopped) { $pill = 'Stopped'; $tone = 'wait' }
        elseif ($Paused) { $pill = 'Paused'; $tone = 'wait' }
        elseif ($null -ne $issue) { $pill = 'Needs attention'; $tone = 'bad'; $msg = [string]$issue['Message']; $kind = [string]$issue['Kind'] }
        elseif ($driveMissing -and $progress -ne 'current') {
            $pill = 'Drive not connected'; $tone = 'warn'; $missingKind = 'drive'; $kind = 'folder-missing'
            $msg = 'Connect the drive for this folder.'
        }
        elseif ($null -ne $missing) { $pill = 'Folder not found'; $tone = 'warn'; $msg = [string]$missing['Message']; $kind = 'folder-missing'; $missingKind = 'folder' }
        elseif ($Local -and $null -ne $missingLocal -and $missingLocal[$Local] -and $progress -ne 'current') {
            $pill = 'Folder not found'; $tone = 'warn'; $kind = 'folder-missing'; $missingKind = 'folder'
            $msg = 'If you moved this folder, use Locate to show where it went.'
        }
        elseif ($progress -eq 'current') { $pill = 'Syncing now'; $tone = 'wait' }
        elseif ($progress -eq 'synced') { $pill = 'Completed' }
        elseif ($progress -eq 'failed' -or $outcome -eq 'failed') { $pill = 'Had trouble'; $tone = 'warn' }
        elseif ($progress -eq 'skipped' -or $outcome -eq 'skipped') { $pill = 'Skipped'; $tone = 'warn' }
        elseif ($isActive -and $progress -eq 'budget-cut') { $pill = 'Transfer limit reached'; $tone = 'wait' }
        elseif ($progress -in @('queued', 'run-wait')) { $pill = 'Waiting'; $tone = 'wait' }
        elseif ($coverageName) {
            $pill = "Included in $coverageName"; $tone = 'neutral'
            if ($coverageActive) { $pill = "Syncing with $coverageName"; $tone = 'wait' }
        }
        elseif (-not $Seeded -or $progress -eq 'interrupted' -or $outcome -eq 'budget-cut') {
            $pill = 'First sync incomplete'; $tone = 'wait'
            if ($lastSynced -or $Seeded -or ($null -ne $Pair -and $Pair['EverSynced'])) { $pill = 'Sync incomplete' }
            if (-not $progressDetail -and $null -ne $Pair -and $Pair['LastOutcome'] -eq 'budget-cut') {
                $progressDetail = 'A transfer limit stopped this folder.'
            }
            if (-not $progressDetail -and $null -eq $Pair) { $progressDetail = 'No completed sync recorded yet.' }
        }
        elseif ($null -ne $Pair -and $Pair['LastOutcome'] -eq 'failed') { $pill = 'Sync incomplete'; $tone = 'wait' }
        elseif ($resyncPending) {
            $pill = 'Waiting to sync'; $tone = 'wait'
            $progressDetail = 'Its next sync merges both sides and deletes nothing.'
        }
        # PC changes the watch task queued and no sync has carried yet. Only a calm row turns into this, so a
        # problem, a running sync or a first sync keeps its own pill.
        $waitingSince = $null
        if ($null -ne $Waiting -and $Waiting.Changed -and -not $Paused -and -not $Stopped -and $null -eq $coverageName -and
            $pill -in @('Up to date', 'Completed')) {
            $pill = 'Changes waiting'; $tone = 'wait'
            $waitingSince = $Waiting.Since
            $progressDetail = 'Changes on this PC since {0} are not in PikPak yet.' -f (Format-GuiWhen $Waiting.Since $Now)
            $next = ConvertTo-GuiDate $Waiting.NextTry
            if ($dayFull) { $progressDetail += " They upload after today's transfer limit resets." }
            elseif ($null -ne $next -and $next -gt $Now) { $progressDetail += ' Next try {0}.' -f (Format-GuiWhen $next $Now) }
            else { $progressDetail += ' They upload at the next check, within about 5 minutes.' }
        }
        if ($Paused -or $Stopped) { $progress = $null; $progressDetail = $null; $coverageActive = $false }
        # IssueKind lets the app word Repair for the problem (delete-safety: Repair brings the files back).
        [pscustomobject]@{
            Name = $Name; Local = $Local; Private = $IsPrivate; Pill = $pill; PillTone = $tone; Issue = $msg; IssueKind = $kind
            Paused = [bool]$Paused; Missing = $missingKind; Id = $Id; Stopped = [bool]$Stopped
            RunToken = $token; RunState = $progress; ProgressDetail = $progressDetail; LastSynced = $lastSynced
            CoverageName = $coverageName; CoverageActive = $coverageActive; WaitingSince = $waitingSince
        }
    }
    $localByKey = @{}; $pausedByKey = @{}; $idByKey = @{}
    foreach ($f in @(Get-SyncFolders -Config $Config)) {
        $k = ([string][bool]($f.Kind -eq 'private')) + '|' + $f.Name
        $localByKey[$k] = [string]$f.Local; $pausedByKey[$k] = [bool]$f.Paused; $idByKey[$k] = $f.Id
    }
    # The tree facts of each row (same key): StoppedBy (the Local of the top-most strictly enclosing entry whose own
    # Stopped is $true), TopLevel (nothing encloses it) and StoppedInside (entries strictly under it whose own
    # Stopped is $true).
    $treeByKey = @{}; $insideByKey = @{}
    $treeEntries = @(Get-TreeEntries -Config $Config)
    $rawLocal = { param($t) if ($t.Kind -eq 'private') { [string]$t.Entry['Path'] } else { [string]$t.Entry['Local'] } }
    foreach ($t in $treeEntries) {
        $k = ([string][bool]($t.Kind -eq 'private')) + '|' + [string]$t.Entry['Name']
        $treeByKey[$k] = $t
        if ($null -eq $insideByKey[$k]) { $insideByKey[$k] = 0 }
    }
    foreach ($t in $treeEntries) {
        if (-not $t.Entry['Stopped']) { continue }
        for ($a = $t.Parent; $null -ne $a; $a = $a.Parent) {
            $ak = ([string][bool]($a.Kind -eq 'private')) + '|' + [string]$a.Entry['Name']
            $insideByKey[$ak] = [int]$insideByKey[$ak] + 1
        }
    }
    # The Ids whose old copy in PikPak is still to be deleted after a change of kind (State.PendingOldCopies records).
    $pendingIds = @{}
    $pendingAll = $State.PendingOldCopies
    if ($pendingAll -is [hashtable]) {
        foreach ($rec in @($pendingAll.Values)) {
            if ($rec -is [hashtable] -and -not [string]::IsNullOrWhiteSpace([string]$rec['Id'])) { $pendingIds[([string]$rec['Id']).ToLowerInvariant()] = $true }
        }
    }
    $rows = @(@($mstat.Pairs | Where-Object { -not $_.Private }) + @($mstat.Pairs | Where-Object { $_.Private }))
    foreach ($row in $rows) {
        $isPrivate = [bool]$row.Private
        $rk = ([string]$isPrivate) + '|' + $row.Name
        $isPaused = [bool]$pausedByKey[$rk]
        $isStopped = [bool]$row.Stopped
        $tt = $treeByKey[$rk]
        $key = $row.Name
        if ($isPrivate) { $key = 'private:' + $key }
        $owner = $null
        if ($null -ne $tt -and -not (Test-TreeRegionRoot -TreeEntry $tt)) { $owner = Get-TreeRegionRoot -TreeEntry $tt }
        $r = & $newRow $row.Name $localByKey[$rk] $isPrivate $row.Seeded $isPaused $idByKey[$rk] $isStopped $State.Pairs[$key] $owner $waitingChanges[$key]
        if ($r.Pill -eq 'First sync incomplete') { $anyFirstIncomplete = $true }
        if ($r.Pill -eq 'Waiting to sync') { $anyWaitingToSync = $true }
        $stoppedBy = $null; $topLevel = $true; $stoppedInside = 0
        if ($null -ne $tt) {
            $topLevel = ($null -eq $tt.Parent)
            for ($a = $tt.Parent; $null -ne $a; $a = $a.Parent) { if ($a.Entry['Stopped']) { $stoppedBy = (& $rawLocal $a) } }
            $stoppedInside = [int]$insideByKey[$rk]
        }
        # OwnStopped: the entry's own Stopped flag (Stopped alone is effective: an ancestor's counts too).
        $ownStopped = $false
        if ($null -ne $tt) { $ownStopped = [bool]$tt.Entry['Stopped'] }
        $r | Add-Member -NotePropertyName OwnStopped -NotePropertyValue $ownStopped
        $r | Add-Member -NotePropertyName StoppedBy -NotePropertyValue $stoppedBy
        $r | Add-Member -NotePropertyName TopLevel -NotePropertyValue $topLevel
        $r | Add-Member -NotePropertyName StoppedInside -NotePropertyValue $stoppedInside
        # OldCopyPending: a change of kind left this folder's old copy in PikPak, deleted once the new copy is checked.
        $rid = [string]$idByKey[$rk]
        $r | Add-Member -NotePropertyName OldCopyPending -NotePropertyValue (-not [string]::IsNullOrWhiteSpace($rid) -and $pendingIds.ContainsKey($rid.ToLowerInvariant()))
        # InsidePair: an encrypted folder that sits inside a synced folder (that folder's filter excludes it).
        $inside = $false
        if ($isPrivate -and $r.Local) {
            $lk = ConvertTo-PrefixKey ([string]$r.Local)
            foreach ($pr in @(@($Config['Pairs']) | Where-Object { $_ })) {
                $pk = ConvertTo-PrefixKey ([string]$pr.Local)
                if ($lk.Length -gt $pk.Length -and $lk.StartsWith($pk)) { $inside = $true; break }
            }
        }
        $r | Add-Member -NotePropertyName InsidePair -NotePropertyValue $inside
        $folders.Add($r)
    }

    # Issues of paused or stopped folders do not count in the headline. When every issue belonged to such a folder,
    # the run counts as it would have with none (a failed run caused only by them is not a failure now).
    if ($issues.Count -gt 0) {
        $isPausedIssue = {
            param($i)
            if ($null -eq $i['Pair'] -or [string]::IsNullOrEmpty([string]$i['Pair'])) { return $false }
            foreach ($f in $folders) { if (($f.Paused -or $f.Stopped) -and $f.Name -eq [string]$i['Pair'] -and [bool]$f.Private -eq [bool]$i['Private']) { return $true } }
            $false
        }
        $kept = @($issues | Where-Object { -not (& $isPausedIssue $_) })
        if ($kept.Count -lt $issues.Count) {
            if ($kept.Count -eq 0 -and $result -eq 'failed') { $result = 'ok' }
            $issues = $kept
        }
    }

    $res = @{
        Situation = $null; Tone = $null; Title = $null; Detail = $null
        Folders   = $folders.ToArray()
        LastSuccess = $State.LastSuccess
        SyncRunning = $syncRunning
        RunId     = $null
        RunKind   = $null
        RunStamp  = $null
        NextRun   = $nextRun
        Month     = @{ UsedGB = $mstat.UsedGB; BudgetGB = $mstat.BudgetGB }
        Day       = @{ UsedGB = $mstat.DayUsedGB; BudgetGB = $mstat.DayBudgetGB }
        Space     = @{ UsedBytes = $null; TotalBytes = $null }
        LayoutMigrationNeeded = [bool]$mstat.LayoutMigrationNeeded
        ChangeDetection = $Facts['ChangeDetection']
    }
    if ($null -ne $info) { $res.RunStamp = $info['Finished'] }
    if ($null -ne $run) {
        $res.RunId = $run.RunId
        $res.RunKind = $activity.Kind
        if ($run.Finished) { $res.RunStamp = ConvertTo-IsoText $run.Finished }
        else { $res.RunStamp = ConvertTo-IsoText $run.Started }
    }
    # The daily limit is this app's own setting (Settings, Advanced), kept under PikPak's. Name it, so a pause
    # is not read as PikPak refusing: "1 GB a day". $null when the config has no readable number.
    $dayLimit = $null
    if ($null -ne $mstat.DayBudgetGB) { $dayLimit = '{0} GB a day' -f ([double]$mstat.DayBudgetGB).ToString('0.#', $inv) }
    if ($about.ContainsKey('UsedBytes')) { $res.Space.UsedBytes = $about['UsedBytes'] }
    if ($about.ContainsKey('TotalBytes')) { $res.Space.TotalBytes = $about['TotalBytes'] }
    $set = {
        param($Situation, $Tone, $Title, $Detail)
        $res.Situation = $Situation; $res.Tone = $Tone; $res.Title = $Title; $res.Detail = $Detail
        $res
    }
    # The stale-success headline (the last success is older than StaleRunDays): used by the layout-gated and the
    # normal path below.
    $setStale = {
        $last = ConvertTo-GuiDate $State.LastSuccess
        $days = 0
        if ($null -ne $last) { $days = [int][Math]::Floor(($Now - $last).TotalDays) }
        & $set 'stale' 'warn' ('No sync for {0} days' -f $days) 'Check that this PC is on and that syncing is not paused.'
    }
    $setWaitingToSync = {
        & $set 'first' 'ok' 'Waiting to sync' 'Some folders are waiting for their next sync.'
    }

    if ($configErrors.Count -gt 0) {
        return (& $set 'config-error' 'bad' 'Something is wrong with your settings' ([string]$configErrors[0]))
    }
    $runHeadline = Get-GuiRunHeadline -Activity $activity -Folders $res.Folders -Issues $issues -Now $Now -NextRun $nextRun
    if ($isActive -and $null -ne $runHeadline) {
        return (& $set $runHeadline.Situation $runHeadline.Tone $runHeadline.Title $runHeadline.Detail)
    }
    if (-not $taskEnabled) {
        return (& $set 'paused' 'warn' 'Syncing is paused' 'Nothing is synced until you turn syncing back on.')
    }
    if ($syncRunning -and $null -eq $runHeadline) {
        return (& $set 'running' 'ok' ('Syncing now' + $ellipsis) 'You can keep using your PC.')
    }
    if (@($folders | Where-Object { $_.Stopped }).Count -gt 0 -and @($folders | Where-Object { -not $_.Stopped -and -not $_.Paused }).Count -eq 0) {
        return (& $set 'all-stopped' 'warn' 'No folder is syncing' 'Nothing is synced until you start or resume a folder.')
    }
    if ($folders.Count -gt 0 -and @($folders | Where-Object { -not $_.Paused }).Count -eq 0) {
        return (& $set 'all-paused' 'warn' 'All folders are paused' 'Nothing is synced until you resume a folder.')
    }
    if ($aboutError -eq 'auth') {
        return (& $set 'signed-out' 'bad' 'PikPak signed you out' "Sign in again so syncing can carry on. Your files on this PC and in PikPak are fine.")
    }
    if ($null -ne $runHeadline) {
        if ($runHeadline.Situation -eq 'missing' -and $anyWaitingToSync -and -not $run.Budget -and
            $issues.Count -eq 0 -and @($folders | Where-Object Missing).Count -eq 0) {
            return (& $setWaitingToSync)
        }
        if ($activity.Kind -eq 'finished' -and $run.Result -eq 'failed' -and @($run.Done.Keys).Count -eq 0) {
            $finished = $run.Finished
            if (-not $finished -and $null -ne $info) { $finished = $info['Finished'] }
            $warning = Get-GuiPrivateUnconfirmedHeadline -Issues $issues -Result $run.Result -Config $Config -State $State -Finished $finished -Now $Now
            if ($null -ne $warning) { $runHeadline = $warning }
        }
        if ($runHeadline.Situation -eq 'ok' -and $run.Scope -in @('some', 'first', 'repair', 'convert', 'changes')) {
            # A scoped run can succeed while LastRunInfo retains another folder's issue.
            $outstanding = $folders | Where-Object { $_.Pill -eq 'Needs attention' -and $run.Order -notcontains $_.RunToken } | Select-Object -First 1
            if ($null -ne $outstanding) {
                $detail = '{0}. {1}' -f $runHeadline.Title, $runHeadline.Detail
                if ($outstanding.Issue) { $detail = $outstanding.Issue + ' ' + $detail }
                return (& $set 'attention' 'bad' ('{0} still needs attention' -f $outstanding.Name) $detail)
            }
        }
        if ($runHeadline.Situation -eq 'ok' -and $run.Scope -eq 'all' -and (Test-StaleSuccess -State $State -Config $Config -Now $Now)) { return (& $setStale) }
        if ($runHeadline.Situation -eq 'ok') {
            if ($anyWaitingToSync) { return (& $setWaitingToSync) }
            if ($run.Scope -eq 'all' -and $anyFirstIncomplete) {
                return (& $set 'first' 'ok' 'First sync incomplete' 'Some folders have no completed sync yet.')
            }
        }
        return (& $set $runHeadline.Situation $runHeadline.Tone $runHeadline.Title $runHeadline.Detail)
    }

    # A paused run keeps the last real run's issues. While any issue other than folder-missing is open, the
    # real problem is the headline and the calm pause message waits (see 'attention' below).
    $realIssues = @($issues | Where-Object { [string]$_['Kind'] -ne 'folder-missing' })
    $isPausedResult = ($result -eq 'month-paused' -or $result -eq 'day-paused')
    # A month-paused result only counts while it is from the current month.
    $resultPaused = ($result -eq 'month-paused')
    if ($null -eq $mstat.BudgetGB) { $resultPaused = $false }   # the limit was removed since
    if ($resultPaused) {
        $fin = ConvertTo-GuiDate $info['Finished']
        if ($null -ne $fin -and (Get-MonthKey -Now $fin) -ne (Get-MonthKey -Now $Now)) { $resultPaused = $false }
    }
    $overBudget = ($null -ne $mstat.BudgetGB -and [double]$mstat.UsedGB -ge [double]$mstat.BudgetGB)
    # A day-paused record only counts on the day it was written.
    $dayPausedNow = ($result -eq 'day-paused')
    if ($null -eq $mstat.DayBudgetGB) { $dayPausedNow = $false }   # the limit was removed since
    if ($dayPausedNow) {
        $fin = ConvertTo-GuiDate $info['Finished']
        if ($null -eq $fin -or $fin.Date -ne $Now.Date) { $dayPausedNow = $false }
    }
    if (($resultPaused -or $overBudget) -and $realIssues.Count -eq 0) {
        $first = New-Object DateTime ($Now.Year), ($Now.Month), 1
        $next = $first.AddMonths(1)
        $title = 'Syncing is paused until 1 {0}' -f $next.ToString('MMMM', $inv)
        $detail = 'The monthly transfer limit is reached. It resets on 1 {0}.' -f $next.ToString('MMMM', $inv)
        if ($run -and $run.Result -eq 'month-paused') { $detail = 'No folders were synced in this run. ' + $detail }
        return (& $set 'month-paused' 'warn' $title $detail)
    }

    # A run the layout gate stopped (Run.ps1: the PikPak folders are not reorganised yet) is neither a success nor a
    # failure. While the config is still on the old layout it is the headline, after the stale-success warning (the
    # gate never touches LastSuccess); once the config is on the tree layout it is a leftover record, like none.
    $gatedResult = ($result -eq 'migration-needed')
    if ($gatedResult -and $mstat.LayoutMigrationNeeded) {
        if (Test-StaleSuccess -State $State -Config $Config -Now $Now) { return (& $setStale) }
        $gateMsg = 'PikPak needs to be reorganised for the new folder tree. Open PikPak Sync to start it.'
        if ($issues.Count -gt 0 -and -not [string]::IsNullOrEmpty([string]$issues[0]['Message'])) { $gateMsg = [string]$issues[0]['Message'] }
        return (& $set 'migration-needed' 'warn' 'PikPak needs to be reorganised' $gateMsg)
    }

    if ($null -ne $info -and -not $gatedResult -and (($result -ne 'ok' -and $result -ne 'budget-stopped' -and -not $isPausedResult) -or ($isPausedResult -and $realIssues.Count -gt 0))) {
        # 'failed', or an empty/unknown Result: never treated as success.
        if ($null -eq $activity -and $result -eq 'failed') {
            $warning = Get-GuiPrivateUnconfirmedHeadline -Issues $issues -Result $result -Config $Config -State $State -Finished $info['Finished'] -Now $Now
            if ($null -ne $warning) { return (& $set $warning.Situation $warning.Tone $warning.Title $warning.Detail) }
        }
        $firstIssue = $null; if ($realIssues.Count -gt 0) { $firstIssue = $realIssues[0] } elseif ($issues.Count -gt 0) { $firstIssue = $issues[0] }
        $title = "Your last sync didn't finish"
        $detail = 'Open the details to see what went wrong.'
        if ($null -ne $firstIssue) {
            if ($null -ne $firstIssue['Pair'] -and -not [string]::IsNullOrEmpty([string]$firstIssue['Pair'])) {
                if ([string]$firstIssue['Kind'] -eq 'delete-safety') { $title = 'Lots of files disappeared from {0}' -f $firstIssue['Pair'] }
                else { $title = "Couldn't sync {0}" -f $firstIssue['Pair'] }
            }
            if (-not [string]::IsNullOrEmpty([string]$firstIssue['Message'])) { $detail = [string]$firstIssue['Message'] }
        }
        return (& $set 'attention' 'bad' $title $detail)
    }

    $miss = $null
    $missRow = $null
    foreach ($i in $issues) {
        if ([string]$i['Kind'] -ne 'folder-missing') { continue }
        $pausedHere = $false
        foreach ($f in $folders) { if ($f.Name -eq [string]$i['Pair'] -and [bool]$f.Private -eq [bool]$i['Private'] -and ($f.Paused -or $f.Stopped)) { $pausedHere = $true; break } }
        if ($pausedHere) { continue }
        $miss = $i; break
    }
    if ($null -ne $miss) {
        $mName = [string]$miss['Pair']
        $mLocal = ''
        foreach ($f in $folders) { if ($f.Name -eq $mName -and [bool]$f.Private -eq [bool]$miss['Private']) { $mLocal = [string]$f.Local; $missRow = $f; break } }
        # A folder no longer in the settings has no known location: name it instead of printing an empty path.
        $where = 'The folder {0}' -f $mLocal
        if ([string]::IsNullOrWhiteSpace($mLocal)) { $where = $mName }
        if ($null -ne $missRow -and $missRow.Missing -eq 'drive') {
            $drive = ([string]$mLocal).Substring(0, 1).ToUpperInvariant() + ':'
            return (& $set 'missing' 'warn' ("{0} isn't connected" -f $drive) ("{0} is on {1}, which isn't connected. It syncs again when the drive is back." -f $mName, $drive))
        }
        return (& $set 'missing' 'warn' ("{0} wasn't found" -f $mName) ("{0} wasn't there at the last sync, so it was skipped. If you moved it, use Locate on its row to show where it went." -f $where))
    }

    # No usable run record (none yet, or a month-paused one left over from last month, or a day-paused one
    # from an earlier day).
    if ($null -eq $info -or $gatedResult -or $result -eq 'month-paused' -or ($result -eq 'day-paused' -and -not $dayPausedNow)) {
        if ([string]::IsNullOrEmpty([string]$State.LastSuccess)) {
            return (& $set 'never' 'ok' "Your first sync hasn't run yet" 'It runs by itself. You can also press Sync now.')
        }
        $w = Format-GuiWhen $State.LastSuccess $Now
        if ($null -eq $w) { $w = 'unknown' }
        return (& $set 'waiting' 'ok' 'Waiting for the next sync' ('Last sync: {0}. Full details appear after the next sync.' -f $w))
    }
    if ($dayPausedNow) {
        $detail = 'The daily limit resets tomorrow.'
        if ($null -ne $dayLimit) { $detail = 'Your limit is {0} (you can change it in Settings, under Advanced). {1}' -f $dayLimit, $detail }
        if ($run -and $run.Result -eq 'day-paused') { $detail = 'No folders were synced in this run. ' + $detail }
        return (& $set 'day-paused' 'ok' "Today's transfer limit is reached" $detail)
    }
    if ($result -eq 'budget-stopped') {
        $detail = 'The last run reached a transfer limit.'
        $lastDay = ConvertTo-GuiDate $info['Started']
        if ($null -eq $lastDay) { $lastDay = ConvertTo-GuiDate $info['Finished'] }
        if ($null -ne $lastDay -and [string]$State.MonthStopped -eq (Get-MonthKey -Now $lastDay)) {
            $detail = 'The last run reached the monthly transfer limit.'
        }
        elseif ($null -ne $lastDay -and [string]$State.DayStopped -eq (Get-DayKey -Now $lastDay)) {
            $detail = 'The last run reached the daily transfer limit.'
        }
        return (& $set 'partial' 'warn' 'Sync stopped at a transfer limit' $detail)
    }
    if ($anyFirstIncomplete) {
        return (& $set 'first' 'ok' 'First sync incomplete' 'Some folders have no completed sync yet.')
    }
    if (Test-StaleSuccess -State $State -Config $Config -Now $Now) { return (& $setStale) }
    if ($anyWaitingToSync) { return (& $setWaitingToSync) }

    $when = Format-GuiWhen $State.LastSuccess $Now
    if ($null -eq $when) { $when = Format-GuiWhen $info['Finished'] $Now }
    if ($null -eq $when) { $when = 'unknown' }
    $detail = 'Last sync: {0}.' -f $when
    $detail += ' Folder results were not recorded.'
    $nextText = Format-GuiWhen $nextRun $Now
    if ($null -ne $nextText) { $detail += (' Next sync: {0}.' -f $nextText) }
    & $set 'ok' 'ok' 'Last sync finished' $detail
}

# ---------------------------------------------------------------------------
# Get back a deleted file: holding listing and restore targets (pure)
# ---------------------------------------------------------------------------

function ConvertTo-HoldingItems {
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][ValidateSet('pc', 'cloud', 'private')][string]$Source, [object[]]$Entries)
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $pairs = @{}
    foreach ($p in @($Config.Pairs)) { $pairs[[string]$p.Name] = $p }
    $privs = @{}
    if ($Config.ContainsKey('PrivatePaths')) { foreach ($p in @($Config.PrivatePaths)) { if ($null -ne $p) { $privs[[string]$p.Name] = $p } } }
    $items = New-Object System.Collections.ArrayList
    $flat = New-Object System.Collections.ArrayList
    foreach ($x in @($Entries)) { if ($x -is [array]) { foreach ($y in $x) { [void]$flat.Add($y) } } else { [void]$flat.Add($x) } }
    foreach ($e in $flat) {
        if ($null -eq $e) { continue }
        if ($e.IsDir) { continue }
        $parts = ([string]$e.Path).Replace('\', '/').Split('/')
        if ($parts.Count -lt 3) { continue }
        $d = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($parts[0], 'yyyy-MM-dd', $inv, [Globalization.DateTimeStyles]::None, [ref]$d)) { continue }
        # An encrypted folder's entry: source private (<date>/<Name>/<rel>) or pc under the reserved _private folder.
        $isPriv = ($Source -eq 'private') -or ($Source -eq 'pc' -and $parts[1] -eq '_private')
        $nameIdx = 1
        if ($Source -eq 'pc' -and $isPriv) { $nameIdx = 2 }
        if ($parts.Count -lt ($nameIdx + 2)) { continue }
        $name = $parts[$nameIdx]
        if ($isPriv) { if (-not $privs.ContainsKey($name)) { continue } }
        elseif (-not $pairs.ContainsKey($name)) { continue }
        $rest = @($parts[($nameIdx + 1)..($parts.Count - 1)])
        if (($rest | Where-Object { $_ -eq '' -or $_ -eq '.' -or $_ -eq '..' -or $_.Contains(':') }).Count -gt 0) { continue }
        $rel = $rest -join '\'
        if ($isPriv) { $target = [string]$privs[$name].Path } else { $target = [string]$pairs[$name].Local }
        if ($Source -eq 'pc') {
            $hold = (([string]$Config.LocalHolding).TrimEnd('\')) + '\' + $parts[0] + '\' + $(if ($isPriv) { '_private\' } else { '' }) + $name + '\' + $rel
        }
        elseif ($Source -eq 'private') { $hold = '_holding/' + $parts[0] + '/' + $name + '/' + ($rest -join '/') }
        else { $hold = (([string]$Config.HoldingRoot).TrimEnd('/')) + '/' + $parts[0] + '/' + $name + '/' + ($rest -join '/') }
        [void]$items.Add(@{
            Source = $Source; Date = $parts[0]; Pair = $name; RelPath = $rel; Name = $rest[$rest.Count - 1]; Private = [bool]$isPriv
            Size = $e.Size; HoldingPath = $hold; RestoreTo = ($target.TrimEnd('\')) + '\' + $rel
        })
    }
    $sorted = @($items | Sort-Object -Property @{ Expression = { $_.Date }; Descending = $true }, @{ Expression = { $_.Name }; Descending = $false })
    $sorted
}

function Get-RestoreTarget {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][scriptblock]$Exists)
    if (-not (& $Exists $Path)) { return $Path }
    $slash = [Math]::Max($Path.LastIndexOf('\'), $Path.LastIndexOf('/'))
    $dir = $Path.Substring(0, $slash + 1)
    $file = $Path.Substring($slash + 1)
    $dot = $file.LastIndexOf('.')
    if ($dot -le 0) { $base = $file; $ext = '' } else { $base = $file.Substring(0, $dot); $ext = $file.Substring($dot) }
    $n = 1
    while ($true) {
        if ($n -eq 1) { $tag = ' (restored)' } else { $tag = ' (restored {0})' -f $n }
        $cand = $dir + $base + $tag + $ext
        if (-not (& $Exists $cand)) { return $cand }
        $n++
    }
}
