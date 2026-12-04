# Best-effort display data. The sync lock serializes writers; readers only open the snapshot.

function Get-RunFolderToken {
    param([string]$Kind, [string]$Name)
    Get-TextHash -Lines @($Kind, $Name.ToLowerInvariant())
}

function ConvertTo-RunStatusDate {
    param($Value)
    if ($Value -is [datetime]) { return $Value }
    $date = [datetime]::MinValue
    if ([datetime]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind, [ref]$date)) { return $date }
    $null
}

function Get-PairLastSuccess {
    param($Pair)
    if ($null -eq $Pair) { return $null }
    if ($Pair['LastSuccess']) { return $Pair['LastSuccess'] }
    if ($Pair['Seeded'] -and $null -ne $Pair['LastExit'] -and $Pair['LastExit'] -eq 0) { return $Pair['LastRun'] }
    $null
}

function New-RunStatus {
    param([datetime]$Started, [string]$Scope)
    $proc = $null
    try {
        $proc = [Diagnostics.Process]::GetCurrentProcess()
        @{
            V = 1; RunId = [guid]::NewGuid().ToString('N'); Pid = $PID
            ProcStart = $proc.StartTime.ToUniversalTime().ToString('o'); Started = $Started.ToString('o')
            Updated = $null; Scope = $Scope; Phase = 'checking'; Order = [string[]]@()
            Current = $null; Done = @{}; Result = $null; Finished = $null; Budget = $null
        }
    }
    catch { $null }
    finally { if ($null -ne $proc) { $proc.Dispose() } }
}

function Write-RunStatus {
    # Call only while holding sync.lock. A reporting failure must not change the run.
    param([string]$StateDir, [hashtable]$Snapshot)
    if ($null -eq $Snapshot) { return $false }
    $tmp = $null
    try {
        $path = Join-Path $StateDir 'run-status.json'
        $tmp = Join-Path $StateDir 'run-status.json.tmp'
        $Snapshot.Updated = [datetime]::Now.ToString('o')
        [IO.File]::WriteAllText($tmp, ($Snapshot | ConvertTo-Json -Depth 5 -Compress -ErrorAction Stop))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($tmp, $path, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $path) }
        $true
    }
    catch { $false }
    finally { if ($null -ne $tmp) { try { [IO.File]::Delete($tmp) } catch { } } }
}

function Get-RunStatus {
    param([string]$StateDir)
    $stream = $null
    $reader = $null
    try {
        $path = Join-Path $StateDir 'run-status.json'
        # Share delete so the writer can replace the file while this consistent copy is open.
        $stream = [IO.File]::Open($path, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        $reader = [IO.StreamReader]::new($stream)
        $json = ConvertFrom-Json -InputObject $reader.ReadToEnd() -ErrorAction Stop
        if ($null -eq $json -or $json -is [array] -or $json.V -ne 1 -or $json.RunId -cnotmatch '^[0-9a-f]{32}$' -or
            [int]$json.Pid -le 0 -or $json.Scope -notin @('all', 'some', 'first', 'repair', 'convert', 'changes') -or
            $json.Phase -notin @('checking', 'reconciling', 'syncing', 'finishing', 'done') -or
            $json.Order -isnot [array] -or $json.Done -isnot [pscustomobject]) { return $null }
        foreach ($name in @('ProcStart', 'Started', 'Updated')) {
            if ($null -eq (ConvertTo-RunStatusDate $json.$name)) { return $null }
        }
        $order = @{}
        foreach ($token in $json.Order) {
            if ($token -cnotmatch '^[0-9a-f]{64}$' -or $order.ContainsKey($token)) { return $null }
            $order[$token] = $true
        }
        $done = @{}
        foreach ($entry in $json.Done.PSObject.Properties) {
            if (-not $order.ContainsKey($entry.Name) -or $entry.Value -notin @('synced', 'budget-cut', 'failed', 'skipped')) { return $null }
            $done[$entry.Name] = [string]$entry.Value
        }
        if ($json.Current -and ($json.Phase -ne 'syncing' -or -not $order.ContainsKey($json.Current) -or $done.ContainsKey($json.Current))) { return $null }
        if ($json.Budget -and $json.Budget -notin @('daily', 'monthly')) { return $null }
        if ($json.Phase -eq 'done') {
            if ($json.Result -notin @('ok', 'partial', 'failed', 'budget-stopped', 'day-paused', 'month-paused', 'migration-needed') -or
                $null -eq (ConvertTo-RunStatusDate $json.Finished)) { return $null }
            if ($json.Result -eq 'ok' -and ($done.Count -ne $order.Count -or @($done.Values | Where-Object { $_ -ne 'synced' }).Count -gt 0)) { return $null }
            if ($json.Result -eq 'budget-stopped' -and -not $json.Budget) { return $null }
        }
        elseif ($json.Result -or $json.Finished) { return $null }
        @{
            V = 1; RunId = [string]$json.RunId; Pid = [int]$json.Pid; ProcStart = $json.ProcStart
            Started = $json.Started; Updated = $json.Updated; Scope = [string]$json.Scope; Phase = [string]$json.Phase
            Order = [string[]]$json.Order; Current = $json.Current; Done = $done
            Result = $json.Result; Finished = $json.Finished; Budget = $json.Budget
        }
    }
    catch { $null }
    finally {
        if ($null -ne $reader) { $reader.Dispose() }
        elseif ($null -ne $stream) { $stream.Dispose() }
    }
}

function Resolve-RunActivity {
    param([hashtable]$Snapshot, $LastRunInfo)
    if ($null -eq $Snapshot) { return $null }
    if ($null -ne $LastRunInfo) {
        $legacyStart = ConvertTo-RunStatusDate $LastRunInfo['Started']
        $start = ConvertTo-RunStatusDate $Snapshot.Started
        if ($null -ne $legacyStart -and $legacyStart.ToUniversalTime() -gt $start.ToUniversalTime()) { return $null }
        if ($Snapshot.Phase -ne 'done' -and $null -ne $legacyStart -and $legacyStart.ToUniversalTime() -eq $start.ToUniversalTime()) {
            $legacyFinish = ConvertTo-RunStatusDate $LastRunInfo['Finished']
            if ($null -ne $legacyFinish -and $legacyFinish.ToUniversalTime() -ge (ConvertTo-RunStatusDate $Snapshot.Updated).ToUniversalTime()) {
                # State was saved even if the last snapshot could not be published.
                return $null
            }
        }
    }
    if ($Snapshot.Phase -eq 'done') { return @{ Kind = 'finished'; Run = $Snapshot } }
    $proc = $null
    try {
        $proc = [Diagnostics.Process]::GetProcessById([int]$Snapshot.Pid)
        if ($proc.StartTime.ToUniversalTime() -eq (ConvertTo-RunStatusDate $Snapshot.ProcStart).ToUniversalTime() -and -not $proc.HasExited) {
            return @{ Kind = 'active'; Run = $Snapshot }
        }
    }
    catch [ArgumentException] { }
    catch [InvalidOperationException] { }
    catch { return $null }  # A process whose identity can't be read is neither confirmed live nor confirmed gone.
    finally { if ($null -ne $proc) { $proc.Dispose() } }
    @{ Kind = 'interrupted'; Run = $Snapshot }
}

function Complete-RunStatus {
    param([string]$StateDir, [hashtable]$Snapshot, [string]$Result)
    if ($null -eq $Snapshot) { return }
    $Snapshot.Phase = 'done'
    $Snapshot.Finished = [datetime]::Now.ToString('o')
    $Snapshot.Current = $null
    $Snapshot.Result = $Result
    if (-not (Write-RunStatus -StateDir $StateDir -Snapshot $Snapshot)) {
        Clear-RunStatus -StateDir $StateDir -Snapshot $Snapshot
    }
}

function Clear-RunStatus {
    # Call with sync.lock held. An in-process run can outlive its failed report.
    param([string]$StateDir, [hashtable]$Snapshot)
    try {
        $prior = Get-RunStatus -StateDir $StateDir
        if ($null -ne $prior -and $prior.RunId -eq $Snapshot.RunId) { [IO.File]::Delete((Join-Path $StateDir 'run-status.json')) }
    }
    catch { }
}

function Complete-RunFolder {
    param([string]$StateDir, [hashtable]$Snapshot, [string]$Token, [string]$Outcome)
    if (-not $Token) { return }
    $Snapshot.Current = $null
    $Snapshot.Done[$Token] = $Outcome
    $null = Write-RunStatus -StateDir $StateDir -Snapshot $Snapshot
}
