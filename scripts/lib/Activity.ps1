# Sync activity is local display state. Run writers hold sync.lock. Explicit jobs own separate files.

function Write-ActivityJson {
    param([string]$Path, $Value)
    $tmp = $Path + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $Value -Depth 8 -Compress -ErrorAction Stop))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $Path) }
        return $true
    }
    catch { return $false }
    finally { try { [IO.File]::Delete($tmp) } catch { } }
}

function Read-ActivityJson {
    param([string]$Path)
    $reader = $null
    $stream = $null
    try {
        $stream = [IO.File]::Open($Path, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        $reader = [IO.StreamReader]::new($stream)
        ConvertFrom-Json -InputObject $reader.ReadToEnd() -ErrorAction Stop
    }
    catch { $null }
    finally {
        if ($reader) { $reader.Dispose() }
        elseif ($stream) { $stream.Dispose() }
    }
}

function Get-ActivityJobs {
    param([string]$StateDir, [ValidateSet('convert', 'purge')][string]$Operation, [switch]$ForRotation)
    try {
        $dir = Join-Path (Join-Path $StateDir 'activity') $Operation
        $files = @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.BaseName -cmatch '^[0-9a-f]{32}$' } | Sort-Object LastWriteTimeUtc -Descending)
        if (-not $ForRotation) { $files = @($files | Select-Object -First 20) }
        foreach ($file in $files) {
            $job = Read-ActivityJson $file.FullName
            if ($null -eq $job -or $job.V -ne 1 -or $job.Id -cne $file.BaseName) { continue }
            if ($Operation -eq 'convert') {
                if ($job.To -cnotin @('plain', 'encrypted') -or
                    $job.Phase -cnotin @('checking', 'last-sync', 'switching', 'first-sync', 'finishing', 'done')) { continue }
            }
            elseif ($job.Op -cne 'purge' -or $job.Phase -cnotin @('deleting', 'done') -or
                ($job.Phase -eq 'done' -and $job.Outcome -cnotin @('removed', 'already-gone', 'failed'))) { continue }
            $kind = 'finished'
            if ($job.Phase -ne 'done') {
                $kind = 'interrupted'
                $process = $null
                try {
                    $process = [Diagnostics.Process]::GetProcessById([int]$job.Pid)
                    if (-not $process.HasExited -and $process.StartTime.ToUniversalTime().ToString('o') -ceq $job.ProcessStarted) { $kind = 'active' }
                }
                catch [ArgumentException] { }
                catch [InvalidOperationException] { }
                catch { $kind = 'unknown' }
                finally { if ($process) { $process.Dispose() } }
            }
            $job | Add-Member -NotePropertyName Kind -NotePropertyValue $kind -Force
            if ($ForRotation) { $job | Add-Member -NotePropertyName File -NotePropertyValue $file }
            $job
        }
    }
    catch { }
}

function Get-ConversionActivity {
    param([string]$StateDir)
    Get-ActivityJobs -StateDir $StateDir -Operation convert
}

function Get-LatestPurgeActivity {
    param([string]$StateDir)
    Get-ActivityJobs -StateDir $StateDir -Operation purge | Select-Object -First 1
}

function New-ActivityJob {
    param([string]$StateDir, [string]$Name, [ValidateSet('convert', 'purge')][string]$Operation, [string]$Phase, [hashtable]$Fields)
    try {
        $id = [guid]::NewGuid().ToString('N')
        $dir = [IO.Directory]::CreateDirectory((Join-Path (Join-Path $StateDir 'activity') $Operation)).FullName
        $proc = [Diagnostics.Process]::GetCurrentProcess()
        try { $started = $proc.StartTime.ToUniversalTime().ToString('o') }
        finally { $proc.Dispose() }
        $job = @{
            File = Join-Path $dir "$id.json"
            Data = @{
                V = 1; Id = $id; Name = 'Folder'; Pid = $PID; ProcessStarted = $started
                Started = [datetime]::UtcNow.ToString('o'); Updated = $null; Finished = $null
                Phase = $Phase; Outcome = $null
            }
        }
        foreach ($key in $Fields.Keys) { $job.Data[$key] = $Fields[$key] }
        Set-ActivityJob $job -Phase $Phase -Name $Name
        foreach ($old in @(Get-ActivityJobs -StateDir $StateDir -Operation $Operation -ForRotation | Select-Object -Skip 20)) {
            if ($old.Kind -in @('finished', 'interrupted') -and $old.File.LastWriteTimeUtc -lt [datetime]::UtcNow.AddMinutes(-5)) {
                try { [IO.File]::Delete($old.File.FullName) } catch { }
            }
        }
        $job
    }
    catch { }
}

function New-ConversionActivity {
    param([string]$StateDir, [string]$Name, [string]$To, [bool]$DeleteOldCopy)
    $oldCopy = if ($DeleteOldCopy) { 'unverified' } else { 'kept' }
    New-ActivityJob -StateDir $StateDir -Name $Name -Operation convert -Phase checking -Fields @{
        To = $To.ToLowerInvariant(); Switched = $false; OldCopy = $oldCopy
    }
}

function New-PurgeActivity {
    param([string]$StateDir, [string]$Name, [bool]$Private)
    $fallback = if ($Private) { 'Encrypted folder' } else { 'Folder' }
    New-ActivityJob -StateDir $StateDir -Name $Name -Operation purge -Phase deleting -Fields @{ Op = 'purge'; Private = $Private; Name = $fallback }
}

function Set-ActivityJob {
    param($Job, [string]$Phase, [string]$Name, [switch]$Switched, [string]$Outcome, [string]$OldCopy)
    if ($null -eq $Job -or $Job.Data.Phase -eq 'done') { return }
    try {
        $data = $Job.Data
        if ($Name -and $Name -notmatch '[\\/:\x00-\x1f]') { $data.Name = $Name.Substring(0, [Math]::Min($Name.Length, 240)) }
        if ($Switched) { $data.Switched = $true }
        if ($OldCopy) { $data.OldCopy = $OldCopy }
        if ($Outcome) { $data.Outcome = $Outcome }
        $data.Phase = $Phase
        $data.Updated = [datetime]::UtcNow.ToString('o')
        if ($Phase -eq 'done') { $data.Finished = $data.Updated }
        $null = Write-ActivityJson $Job.File $data
    }
    catch { }
}

function Set-ConversionActivity {
    param($Job, [string]$Phase, [string]$Name, [switch]$Switched, [string]$Outcome, [string]$OldCopy)
    Set-ActivityJob @PSBoundParameters
}

function Get-ActivityRunFiles {
    param([string]$Directory)
    Get-ChildItem -LiteralPath $Directory -Filter 'run-*.json' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -cmatch '^run-[0-9a-f]{32}\.json$' } |
        Sort-Object CreationTimeUtc -Descending
}

function New-ActivityJournal {
    param([string]$StateDir, [string]$RunId, [string]$Started)
    if ($RunId -cnotmatch '^[0-9a-f]{32}$') { return }
    try {
        $dir = [IO.Directory]::CreateDirectory((Join-Path $StateDir 'activity')).FullName
        # Rotate before writing the next run, leaving space for it. Each run has a fixed set of file types.
        foreach ($old in @(Get-ActivityRunFiles $dir | Select-Object -Skip 9)) {
            $id = $old.BaseName.Substring(4)
            [IO.File]::Delete((Join-Path $dir "events-$id.jsonl"))
            [IO.File]::Delete((Join-Path $dir "failures-$id.json"))
            [IO.File]::Delete($old.FullName)
        }
        $journal = @{
            RunId = $RunId; Directory = $dir; Saved = [datetime]::MinValue; Tracking = $null
            Data = @{
                V = 1; RunId = $RunId; Started = $Started; Updated = $null; Finished = $null; Result = $null
                Folders = @{}; Order = @(); Totals = @{ ok = 0; failed = 0; omitted = 0; untrackedRemovals = 0 }
            }
            Written = @{ ok = 0; failed = 0 }; CanWrite = $true
            Failures = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
            FailureSeq = 0L; FailedOmitted = 0L; FailuresDirty = $false; FailuresSaved = [datetime]::MinValue
        }
        Save-ActivityJournal $journal -Force
        if ($journal.CanWrite) { $journal }
    }
    catch { }
}

function Save-ActivityJournal {
    param($Journal, [switch]$Force)
    if ($null -eq $Journal) { return }
    $now = [datetime]::UtcNow
    if (-not $Force -and ($now - $Journal.Saved).TotalSeconds -lt 2) { return }
    $Journal.Saved = $now
    $Journal.Data.Updated = $now.ToString('o')
    $Journal.CanWrite = Write-ActivityJson (Join-Path $Journal.Directory "run-$($Journal.RunId).json") $Journal.Data
}

function Register-ActivityFolder {
    param($Journal, [string]$Token, [string]$Name, [bool]$Private)
    if ($null -eq $Journal -or -not $Token) { return }
    try {
        if (-not $Journal.Data.Folders.ContainsKey($Token)) {
            $Journal.Data.Order += $Token
            $Journal.Data.Folders[$Token] = @{
                Name = $Name; Private = $Private; Phase = 'waiting'; Outcome = $null; Reason = $null
                BytesDone = 0L; BytesUploaded = 0L; Checks = 0L; Listed = 0L; Active = @(); FilesDone = 0; FilesFailed = 0
            }
        }
    }
    catch { }
}

function Start-ActivityFolder {
    param($Journal, [string]$Token, [string]$Name, [bool]$Private)
    if ($null -eq $Journal -or -not $Token) { return }
    try {
        Register-ActivityFolder $Journal $Token $Name $Private
        $Journal.Data.Folders[$Token].Phase = 'listing'
        $Journal.Tracking = @{
            Token = $Token
            Batch = '?'
            Roots = @{}
            Deletes = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        }
        Save-ActivityJournal $Journal -Force
    }
    catch { }
}

function Add-ActivityEvent {
    param($Journal, [hashtable]$Entry)
    $bucket = 'failed'
    if ($Entry.Kind -eq 'ok') { $bucket = 'ok'; $Journal.Data.Totals.ok++ }
    $Entry.T = [datetime]::UtcNow.ToString('o')
    $cap = if ($bucket -eq 'ok') { 2000 } else { 1000 }
    if ($Journal.Written[$bucket] -ge $cap -or -not $Journal.CanWrite) {
        $Journal.Data.Totals.omitted++
        return
    }
    try {
        $path = Join-Path $Journal.Directory "events-$($Journal.RunId).jsonl"
        $line = ConvertTo-Json -InputObject $Entry -Depth 4 -Compress -ErrorAction Stop
        [IO.File]::AppendAllText($path, ($line + [char]10))
        $Journal.Written[$bucket]++
    }
    catch { $Journal.Data.Totals.omitted++ }
}

function Resolve-ActivityFailure {
    param($Journal, $Row, [string]$Key, [datetime]$Now)
    if ($Journal.Failures.Remove($Key)) {
        $Row.FilesFailed--
        $Journal.Data.Totals.failed--
        $Journal.FailuresDirty = $true
        Save-ActivityFailures $Journal -Now $Now
    }
}

function Save-ActivityFailures {
    param($Journal, [switch]$Force, [datetime]$Now = [datetime]::UtcNow)
    if ($null -eq $Journal -or -not $Journal.FailuresDirty) { return }
    $elapsed = ($Now - $Journal.FailuresSaved).TotalSeconds
    if (-not $Force -and $elapsed -ge 0 -and $elapsed -lt 2) { return }
    # Throttle failed write attempts too. Keep the pending changes for the next tick.
    $Journal.FailuresSaved = $Now
    # Sequence identifies an observation within this run and remains stable as other rows resolve.
    $saved = @{ V = 1; RunId = $Journal.RunId; Rows = @($Journal.Failures.Values); Omitted = $Journal.FailedOmitted }
    if (Write-ActivityJson (Join-Path $Journal.Directory "failures-$($Journal.RunId).json") $saved) {
        $Journal.FailuresDirty = $false
    }
}

function Update-ActivityFromLogObject {
    param($Journal, [string]$Token, $Obj, [datetime]$Now = [datetime]::UtcNow)
    if ($null -eq $Journal -or $null -eq $Journal.Tracking -or $Journal.Tracking.Token -ne $Token) { return }
    $tracking = $Journal.Tracking
    $row = $Journal.Data.Folders[$Token]
    $msg = [string]$Obj.msg
    if ($Obj.source -cmatch '^bisync/operations\.go:' -and $msg -cmatch '^Synching Path1 "([^"]+)" with Path2 "([^"]+)"$') {
        $tracking.Roots.pc = $Matches[1].Replace('\', '/').TrimEnd('/')
        $tracking.Roots.pikpak = $Matches[2].Replace('\', '/').TrimEnd('/')
    }
    if ($Obj.level -eq 'info' -and $Obj.source -cmatch '^bisync/deltas\.go:' -and
        $msg -cmatch '^- Path([12])\s+Queue delete\s+- (.+)$') {
        $side = if ($Matches[1] -eq '1') { 'pc' } else { 'pikpak' }
        $destination = $Matches[2].Replace('\', '/')
        $root = [string]$tracking.Roots[$side]
        if ($root) {
            $prefix = if ($root.EndsWith(':')) { $root } else { $root + '/' }
            if ($destination.StartsWith($prefix, [StringComparison]::Ordinal)) {
                $relative = $destination.Substring($prefix.Length).TrimStart('/')
                if ($relative -and $relative.Length -le 4096) {
                    $key = $side + ':' + $relative
                    if ($tracking.Deletes.Count -lt 2000) { $null = $tracking.Deletes.Add($key) }
                    elseif (-not $tracking.Deletes.Contains($key)) { $Journal.Data.Totals.untrackedRemovals++ }
                }
            }
        }
    }
    if ($msg -eq 'Applying changes') { $row.Phase = 'applying'; $tracking.Batch = '?' }
    if ($msg -cmatch '^Updating listings$|^Validating listings|^Bisync successful') {
        $row.Phase = 'validating'
        $tracking.Batch = '?'
        $row.Active = @()
    }
    # Queue entries describe proposed destinations. The actual copy pass has a separate
    # direction banner for both normal bisync and resync, including when both sides are local.
    if ($Obj.source -cmatch '^bisync/(deltas|resync)\.go:' -and
        $msg -cmatch '^- Path([12])\s+(?:Do queued copies to|Resync is copying files to)\s+- Path([12])$' -and
        $Matches[1] -ne $Matches[2]) {
        $from = $Matches[1]
        $tracking.Batch = if ($from -eq '1') { 'up' } else { 'down' }
        $row.Phase = 'applying'
        Save-ActivityJournal $Journal
    }
    if ($null -ne $Obj.stats) {
        $stats = $Obj.stats
        $row.BytesDone = [long]$stats.bytes
        $row.Checks = [long]$stats.checks
        $row.Listed = [long]$stats.listed
        $row.Active = @($stats.transferring | Where-Object { $_ -and $_.name } | Select-Object -First 8 | ForEach-Object {
            @{ Path = [string]$_.name; Size = $_.size; Bytes = $_.bytes; Dir = $tracking.Batch }
        })
        Save-ActivityJournal $Journal
    }
    $path = [string]$Obj.object
    if ($msg -match 'max transfer limit reached') { return }
    if (-not $path -or $path.Length -gt 4096) { return }
    $direction = $tracking.Batch
    $side = if ($direction -eq 'down') { 'pc' } elseif ($direction -eq 'up') { 'pikpak' }
    $deleteKey = $side + ':' + $path
    $queued = $side -and $tracking.Deletes.Contains($deleteKey)
    $deleteOp = $Obj.source -cmatch '^operations/operations\.go:'
    if ($queued -and $deleteOp -and $Obj.level -eq 'info' -and $msg -cin @('Deleted', 'Moved into backup dir')) {
        $null = $tracking.Deletes.Remove($deleteKey)
        Resolve-ActivityFailure $Journal $row ($Token + ':removal:' + $deleteKey) $Now
        $fate = if ($msg -ceq 'Moved into backup dir') { 'holding' } else { 'removed' }
        Add-ActivityEvent $Journal @{ Tok = $Token; Path = $path; Op = 'removal'; Side = $side; Fate = $fate; Kind = 'ok' }
        Save-ActivityJournal $Journal
        return
    }
    $errorKey = $Token + ':' + $direction + ':' + $path
    if ($msg -cmatch '^Copied \((new|replaced existing)\)') {
        Resolve-ActivityFailure $Journal $row $errorKey $Now
        if ($direction -eq 'up') {
            $row.FilesDone++
            if ($null -ne $Obj.size -and [long]$Obj.size -gt 0) { $row.BytesUploaded += [long]$Obj.size }
        }
        Add-ActivityEvent $Journal @{ Tok = $Token; Path = $path; Op = 'transfer'; Dir = $direction; Size = $Obj.size; Kind = 'ok' }
        Save-ActivityJournal $Journal
    }
    elseif ($Obj.level -eq 'error' -and ($msg -match '^Failed to copy(?:\s|:)' -or $Obj.objectType -cmatch '\.Object$')) {
        $reason = $msg.Substring(0, [Math]::Min(300, $msg.Length))
        if ($msg -match 'uploaded file name mismatch') { $reason = 'PikPak still holds an unfinished upload of this name.' }
        elseif ($msg -match 'quota|transfer limit') { $reason = 'Transfer limit reached.' }
        $removal = $queued -and $deleteOp -and $msg -match "^Couldn't (?:delete|move into backup dir)"
        if ($removal) { $errorKey = $Token + ':removal:' + $deleteKey }
        $prior = $null
        if ($Journal.Failures.TryGetValue($errorKey, [ref]$prior) -and $prior.Reason -eq $reason) { return }
        $entry = @{ Tok = $Token; Path = $path; Dir = $direction; Size = $Obj.size; Kind = 'attempt'; Reason = $reason }
        if ($removal) {
            $entry.Op = 'removal'
            $entry.Side = $side
        }
        $trackedFailure = $null -ne $prior -or $Journal.Failures.Count -lt 1000
        if ($trackedFailure) {
            if ($null -ne $prior) { $entry.FailureSeq = $prior.Seq }
            else {
                $Journal.FailureSeq++
                $entry.FailureSeq = $Journal.FailureSeq
            }
        }
        Add-ActivityEvent $Journal $entry
        if ($trackedFailure) {
            $entry = $entry.Clone()
            $entry.Kind = 'failed'
            # Only a sharing violation with known direction earns conditional next-run advice.
            $entry.Retryable = $direction -ne '?' -and $msg -match 'process cannot access the file because it is being used by another process|sharing violation'
            $entry.Seq = $entry.FailureSeq
            $entry.Remove('FailureSeq')
            if ($null -ne $prior) { $entry.T = $prior.T }
            else {
                $row.FilesFailed++
                $Journal.Data.Totals.failed++
            }
            $Journal.Failures[$errorKey] = $entry
        }
        else { $Journal.FailedOmitted++ }
        $Journal.FailuresDirty = $true
        Save-ActivityFailures $Journal -Now $Now
        Save-ActivityJournal $Journal
    }
}

function Complete-ActivityFolder {
    param($Journal, [string]$Token, [string]$Outcome, [string]$Reason)
    if ($null -eq $Journal -or -not $Token -or -not $Journal.Data.Folders.ContainsKey($Token)) { return }
    try {
        $row = $Journal.Data.Folders[$Token]
        $row.Phase = 'done'
        $row.Outcome = $Outcome
        $row.Reason = $Reason
        $row.Active = @()
        if ($Journal.Tracking.Token -eq $Token) { $Journal.Tracking = $null }
        Save-ActivityFailures $Journal -Force
        Save-ActivityJournal $Journal -Force
    }
    catch { }
}

function Complete-ActivityRun {
    param($Journal, [string]$Result)
    if ($null -eq $Journal) { return }
    try {
        $Journal.Data.Finished = [datetime]::UtcNow.ToString('o')
        $Journal.Data.Result = $Result
        Save-ActivityFailures $Journal -Force
        Save-ActivityJournal $Journal -Force
    }
    catch { }
}

function Test-ActivityEventFilter {
    param($Entry, [string]$Filter, [string]$Type)
    $op = if ($Entry.Op) { $Entry.Op } else { 'transfer' }
    if ($Type -ne 'all' -and $op -ne $Type) { return $false }
    switch ($Filter) {
        'ok' { return ($op -eq 'transfer' -and $Entry.Kind -eq 'ok' -and $Entry.Dir -eq 'up') }
        'synced' { return ($Entry.Kind -eq 'ok') }
        'failed' { return ($Entry.Kind -eq 'failed') }
        default { return $true }
    }
}

function Add-ActivityPageEntry {
    param($Entries, $Entry, [string]$Suffix, [string]$Before, [switch]$UntimedFailure)
    $stamp = [string]$Entry.T
    if ($stamp -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z$') {
        if (-not $UntimedFailure) { return }
        # Some older capped snapshots have no timestamp. Keep them reachable at the end.
        $stamp = '0001-01-01T00:00:00.0000000Z'
    }
    $key = $stamp + ':' + $Suffix
    if (-not $Before -or [string]::CompareOrdinal($key, $Before) -lt 0) {
        $Entries.Add([pscustomobject]@{ PageKey = $key; Entry = $Entry })
    }
}

function Get-LegacyActivityFailureKey {
    param($Entry)
    return (@($Entry.T, $Entry.Tok, $Entry.Op, $Entry.Dir, $Entry.Path, $Entry.Reason) -join [char]0)
}

function Add-ActivityLogCandidates {
    param([string]$Path, $Entries, [string]$Filter, [string]$Type, [string]$Folder, [string]$Before)
    # Add-ActivityEvent writes flat compact JSON. Read just its index fields until a
    # row is picked for the page. JSON-escaped quotes inside filenames/reasons cannot
    # match this pattern, which requires a property boundary and an unescaped value.
    $indexPattern = [regex]'(?:^\{|,)\s*"(?<field>T|Kind|Op|Tok|Dir)"\s*:\s*"(?<value>[^"\\]*)"'
    $timePattern = [regex]'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z$'
    $null = Read-ActivityLines -Path $Path -Offset 0 -OnLine {
        param($line, $seq)
        $stamp = $null; $kind = $null; $op = 'transfer'; $token = $null; $direction = $null
        foreach ($field in $indexPattern.Matches($line)) {
            $value = $field.Groups['value'].Value
            switch ($field.Groups['field'].Value) {
                'T' { $stamp = $value }
                'Kind' { $kind = $value }
                'Op' { $op = $value }
                'Tok' { $token = $value }
                'Dir' { $direction = $value }
            }
        }
        if (($Folder -and $token -cne $Folder) -or ($Type -ne 'all' -and $op -ne $Type) -or
            ($Filter -eq 'synced' -and $kind -ne 'ok') -or
            ($Filter -eq 'ok' -and ($kind -ne 'ok' -or $op -ne 'transfer' -or $direction -ne 'up')) -or
            -not $stamp -or -not $timePattern.IsMatch($stamp)) { return $true }
        $key = $stamp + (':e{0:D16}' -f [long]$seq)
        if (-not $Before -or [string]::CompareOrdinal($key, $Before) -lt 0) {
            $Entries.Add([pscustomobject]@{ PageKey = $key; LogLine = $line })
        }
        return $true
    }
}

function Test-ActivityRunHasFiles {
    param($Journal, [string]$Directory)
    foreach ($name in @('ok', 'failed', 'omitted')) {
        $count = 0L
        if ([long]::TryParse([string]$Journal.Totals.$name, [ref]$count) -and $count -gt 0) { return $true }
    }
    # Older snapshots, interrupted runs, and attempt-only logs can have no positive totals.
    $path = Join-Path $Directory "events-$($Journal.RunId).jsonl"
    if (-not [IO.File]::Exists($path)) { return $false }
    $observed = @{ Found = $false }
    try {
        $null = Read-ActivityLines -Path $path -Offset 0 -OnLine {
            param($line, $next)
            try { $entry = ConvertFrom-Json -InputObject $line -ErrorAction Stop }
            catch { return $true }
            $observed.Found = [bool]($entry.Path -and $entry.Kind -cin @('ok', 'attempt', 'failed'))
            return (-not $observed.Found)
        }
    }
    catch { }
    return $observed.Found
}

function Get-ActivityView {
    param([string]$StateDir, [string]$RunId, [long]$Since, [int]$Limit = 50, [string]$Filter = 'all', [string]$Folder,
        [bool]$IncludeEvents = $true, [string]$Type = 'all', [string]$Sort = 'oldest', [string]$Before, [switch]$IncludeConversions,
        [switch]$Latest, [switch]$Active, [string]$CursorRunId)
    $view = @{ runId = $null; journal = $null; events = @(); nextSeq = 0L; nextBefore = $null; more = $false
        history = @(); failures = @{ count = 0; omitted = 0 }; conversions = @(); conversionFailures = 0
        purge = $null; purgeFailures = 0; hasFileActivity = $false }
    try {
        $dir = Join-Path $StateDir 'activity'
        $files = @(Get-ActivityRunFiles $dir | Select-Object -First 10)
        $history = [Collections.Generic.List[object]]::new()
        $latestFiles = $null
        foreach ($file in $files) {
            $saved = Read-ActivityJson $file.FullName
            if ($null -eq $saved -or $saved.V -ne 1 -or $saved.RunId -cne $file.BaseName.Substring(4) -or
                $saved.Folders -isnot [pscustomobject] -or $saved.Order -isnot [array]) { continue }
            if ($saved.Totals -isnot [pscustomobject]) {
                $saved | Add-Member -NotePropertyName Totals -NotePropertyValue ([pscustomobject]@{}) -Force
            }
            $history.Add(@{ RunId = $saved.RunId; Started = $saved.Started; Finished = $saved.Finished; Result = $saved.Result; Totals = $saved.Totals })
            if ($saved.RunId -ceq $RunId) { $view.journal = $saved }
            if ($Latest -and -not $Active -and $null -eq $latestFiles -and (Test-ActivityRunHasFiles $saved $dir)) { $latestFiles = $saved }
        }
        $view.history = $history.ToArray()
        if ($null -ne $latestFiles) { $view.journal = $latestFiles }
        if ($null -ne $view.journal) {
            $RunId = $view.journal.RunId
            $view.runId = $RunId
            $view.hasFileActivity = $null -ne $latestFiles -or (Test-ActivityRunHasFiles $view.journal $dir)
        }
        if ($Latest -and [string]$view.runId -cne $CursorRunId) { $Since = 0L; $Before = '' }
        $Limit = [Math]::Max(1, [Math]::Min($Limit, 200))
        $failureRows = @()
        $failed = if ($view.runId) { Read-ActivityJson (Join-Path $dir "failures-$RunId.json") }
        if ($null -ne $failed -and $failed.V -eq 1 -and $failed.RunId -ceq $RunId -and $failed.Rows -is [array]) {
            $rows = $failed.Rows
            if ($Folder) { $rows = @($rows | Where-Object Tok -CEQ $Folder) }
            $failureRows = $rows
            if ($Type -ne 'all') { $failureRows = @($rows | Where-Object { $_ -and (Test-ActivityEventFilter $_ 'failed' $Type) }) }
            $view.failures = @{ count = $failureRows.Count; omitted = $failed.Omitted }
            if ($Sort -ne 'newest' -and $Filter -eq 'failed' -and $IncludeEvents) {
                $pageRows = @($failureRows | Where-Object { $_.Seq -gt $Since } | Sort-Object Seq | Select-Object -First ($Limit + 1))
                $view.events = @($pageRows | Select-Object -First $Limit)
                $view.nextSeq = if ($view.events.Count) { $view.events[-1].Seq } else { $Since }
                $view.more = $pageRows.Count -gt $Limit
            }
        }
        if ($IncludeConversions) {
            $view.conversions = @(Get-ConversionActivity $StateDir)
            $view.purge = Get-LatestPurgeActivity $StateDir
            if (-not $Folder -and $Type -in @('all', 'conversion')) {
                $view.conversionFailures = @($view.conversions | Where-Object {
                    $_.Kind -eq 'interrupted' -or ($_.Kind -eq 'finished' -and $_.Outcome -ne 'changed')
                }).Count
            }
            if (-not $Folder -and $Type -in @('all', 'removal') -and $view.purge -and
                ($view.purge.Kind -in @('interrupted', 'unknown') -or $view.purge.Outcome -eq 'failed')) { $view.purgeFailures = 1 }
        }
        if ($Sort -eq 'newest') {
            if (-not $IncludeEvents) { return $view }
            $entries = [Collections.Generic.List[object]]::new()
            $unresolved = [Collections.Generic.HashSet[long]]::new()
            $legacy = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            if ($Filter -in @('all', 'failed')) {
                foreach ($entry in $failureRows) {
                    if (-not $entry) { continue }
                    Add-ActivityPageEntry $entries $entry ('f{0:D16}' -f [long]$entry.Seq) $Before -UntimedFailure
                    if ($Filter -eq 'all') {
                        $null = $unresolved.Add([long]$entry.Seq)
                        if ($entry.T) { $null = $legacy.Add((Get-LegacyActivityFailureKey $entry)) }
                    }
                }
            }
            if ($Filter -ne 'failed' -and $view.runId -and $Type -ne 'conversion') {
                Add-ActivityLogCandidates -Path (Join-Path $dir "events-$RunId.jsonl") -Entries $entries -Filter $Filter -Type $Type -Folder $Folder -Before $Before
            }
            if (-not $Folder -and $Type -in @('all', 'conversion')) {
                foreach ($job in $view.conversions) {
                    if ($job.Kind -notin @('finished', 'interrupted')) { continue }
                    $kind = if ($job.Kind -eq 'finished' -and $job.Outcome -eq 'changed') { 'ok' } else { 'failed' }
                    $outcome = if ($job.Kind -eq 'interrupted') { 'interrupted' } else { $job.Outcome }
                    $entry = [pscustomobject]@{
                        Op = 'conversion'; Kind = $kind; Path = $job.Name; T = $job.Updated; To = $job.To
                        Phase = $job.Phase; Outcome = $outcome; Switched = $job.Switched; OldCopy = $job.OldCopy
                    }
                    if (Test-ActivityEventFilter $entry $Filter $Type) {
                        Add-ActivityPageEntry $entries $entry ('c' + $job.Id) $Before
                    }
                }
            }
            $purge = $view.purge
            if (-not $Folder -and $Type -in @('all', 'removal') -and $purge -and $purge.Kind -ne 'active') {
                $outcome = if ($purge.Kind -eq 'finished') { $purge.Outcome } else { $purge.Kind }
                $kind = switch ($outcome) {
                    'removed' { 'ok' }
                    'already-gone' { 'noop' }
                    default { 'failed' }
                }
                $entry = [pscustomobject]@{
                    Op = 'removal'; Scope = 'folder'; Side = 'pikpak'; Kind = $kind; Path = $purge.Name
                    T = $purge.Updated; Outcome = $outcome; Private = $purge.Private
                }
                if (Test-ActivityEventFilter $entry $Filter $Type) {
                    Add-ActivityPageEntry $entries $entry ('c' + $purge.Id) $Before
                }
            }
            $page = [Collections.Generic.List[object]]::new()
            foreach ($candidate in @($entries | Sort-Object PageKey -Descending)) {
                $entry = $candidate.Entry
                if ($candidate.LogLine) {
                    try { $entry = ConvertFrom-Json -InputObject $candidate.LogLine -ErrorAction Stop }
                    catch { continue }
                    if ($null -eq $entry -or ($Folder -and $entry.Tok -cne $Folder) -or -not (Test-ActivityEventFilter $entry $Filter $Type)) { continue }
                    if ($Filter -eq 'all' -and $entry.Kind -eq 'attempt') {
                        if ($entry.FailureSeq) {
                            if ($unresolved.Contains([long]$entry.FailureSeq)) { continue }
                        }
                        elseif ($legacy.Contains((Get-LegacyActivityFailureKey $entry))) { continue }
                    }
                }
                if ($page.Count -ge $Limit) { $view.more = $true; break }
                $entry | Add-Member -NotePropertyName PageKey -NotePropertyValue $candidate.PageKey
                $page.Add($entry)
            }
            $view.events = $page.ToArray()
            if ($view.events.Count) { $view.nextBefore = $view.events[-1].PageKey }
            return $view
        }
        if (-not $view.runId) { return $view }
        if ($Filter -eq 'failed') { return $view }
        $page = [Collections.Generic.List[object]]::new()
        $path = Join-Path $dir "events-$RunId.jsonl"
        $view.nextSeq = $Since
        if (-not $IncludeEvents) {
            $view.more = [IO.File]::Exists($path) -and ([IO.FileInfo]::new($path).Length -gt $Since)
            return $view
        }
        $view.nextSeq = Read-ActivityLines -Path $path -Offset ([Math]::Max(0, $Since)) -OnLine {
            param($line, $seq)
            try { $event = ConvertFrom-Json -InputObject $line -ErrorAction Stop }
            catch { return $true }
            if ($null -eq $event -or ($Folder -and $event.Tok -cne $Folder)) { return $true }
            if (-not (Test-ActivityEventFilter $event $Filter $Type)) { return $true }
            $event | Add-Member -NotePropertyName Seq -NotePropertyValue $seq
            $page.Add($event)
            return ($page.Count -lt $Limit)
        }
        $view.events = $page.ToArray()
        $view.more = [IO.File]::Exists($path) -and ([IO.FileInfo]::new($path).Length -gt $view.nextSeq)
    }
    catch { }
    $view
}
