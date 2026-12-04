function Resolve-TargetRegion {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [AllowEmptyString()][string]$Path)

    $notFound = @{ Refusal = @{ Code = 'not-found'; Message = 'This folder is not synced.' } }
    try {
        $local = ConvertTo-MirrorPath $Path
        if ($local -notmatch '^[A-Za-z]:\\') { return $notFound }
        $key = ConvertTo-PrefixKey $local
        $nearest = $null
        foreach ($entry in @(Get-TreeEntries -Config $Config)) {
            if ($key.StartsWith($entry.Key, [StringComparison]::Ordinal) -and
                ($null -eq $nearest -or $entry.Key.Length -gt $nearest.Key.Length)) { $nearest = $entry }
        }
        if ($null -eq $nearest) { return $notFound }
        if ($nearest.Stopped -or $nearest.Paused) {
            $flag = 'Paused'
            if ($nearest.Stopped) { $flag = 'Stopped' }
            $blocking = $nearest
            for ($entry = $nearest; $null -ne $entry; $entry = $entry.Parent) {
                if ($entry.Entry[$flag]) { $blocking = $entry }
            }
            $message = "'{0}' is paused. Resume it first." -f $blocking.Entry['Name']
            if ($nearest.Stopped) { $message = "'{0}' is stopped. Start sync for it first." -f $blocking.Entry['Name'] }
            return @{ Refusal = @{ Code = 'refused'; Message = $message } }
        }
        if ([string]$Config['Layout'] -cne 'tree') {
            return @{ Refusal = @{ Code = 'refused'; Message = 'PikPak needs to be reorganised first. Open PikPak Sync to start it.' } }
        }
        if (-not (Test-Path -LiteralPath $local -PathType Container -ErrorAction Stop)) {
            return @{ Refusal = @{ Code = 'not-found'; Message = 'This folder could not be found on this PC.' } }
        }
        $root = Get-TreeRegionRoot -TreeEntry $nearest
        if ($null -eq $root) { return $notFound }
        $stateKey = Get-TargetTreeKey $root
        $region = Get-SyncRegions -Config $Config | Where-Object StateKey -IEQ $stateKey | Select-Object -First 1
        if ($null -eq $region) { return $notFound }
        $partOf = $null
        if ($key -ne $root.Key) {
            $partOf = [IO.Path]::GetFileName($local)
            if ($nearest.Key -ne $root.Key) { $partOf = [string]$nearest.Entry['Name'] }
        }
        return @{ Region = $region; StateKey = $stateKey; Name = $region.Name; Private = ($region.Kind -eq 'private'); PartOf = $partOf; Refusal = $null }
    }
    catch {
        return @{ Refusal = @{ Code = 'refused'; Message = 'The sync region for this folder could not be checked. Try again.' } }
    }
}

function Read-ChangeJson {
    param([string]$Path)
    # Windows PowerShell's ConvertFrom-Json cannot read the empty key for the root directory.
    Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
    $reader = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $reader.MaxJsonLength = [int]::MaxValue
    $stream = [IO.File]::Open($Path, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $text = [IO.StreamReader]::new($stream)
    try { $reader.DeserializeObject($text.ReadToEnd()) }
    finally { $text.Dispose() }
}

function Write-ChangeJson {
    param([string]$Path, $Value)
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $Value -Depth 10 -Compress -ErrorAction Stop))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $Path) }
    }
    finally { try { [IO.File]::Delete($tmp) } catch { } }
}

function Copy-BadChangeFile {
    param([string]$Path)
    # Leave the original in place until an atomic replacement commits recovery state.
    $name = [IO.Path]::GetFileNameWithoutExtension($Path)
    $dir = [IO.Path]::GetDirectoryName($Path)
    $stamp = [IO.File]::GetLastWriteTimeUtc($Path).ToString('yyyyMMddHHmmssfffffff')
    $archive = Join-Path $dir ($name + '.bad-' + $stamp + '.json')
    if ([IO.File]::Exists($archive)) { return }
    try { [IO.File]::Copy($Path, $archive) }
    catch [IO.IOException] { }
}

function New-TargetQueue {
    @{
        Version = 1; Items = @{}; FullPendingSince = $null; FullGeneration = $null
        Detector = @{ Mode = 'inventory'; Reason = $null; LastScan = $null; LastTick = $null; LastError = $null; Untrusted = @{}; Tried = @{} }
    }
}

function Enter-QueueLock {
    param([string]$StateDir)
    $dir = Join-Path $StateDir 'changes'
    $null = [IO.Directory]::CreateDirectory($dir)
    $path = Join-Path $dir 'queue.lock'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { return [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] { Start-Sleep -Milliseconds 100 }
    } while ($timer.ElapsedMilliseconds -lt 5000)
    $null
}

function Get-TargetQueue {
    param([string]$StateDir)
    $q = New-TargetQueue
    $file = Join-Path $StateDir 'changes\queue.json'
    if (-not [IO.File]::Exists($file)) { return $q }
    try {
        $raw = Read-ChangeJson $file
        if ($raw['Version'] -ne 1 -or $raw['Items'] -isnot [Collections.IDictionary] -or
            $raw['Detector'] -isnot [Collections.IDictionary]) { throw 'Invalid queue.' }
        if ($raw['FullPendingSince']) {
            $null = [datetime]$raw['FullPendingSince']
            $q.FullPendingSince = [string]$raw['FullPendingSince']
            if ($raw.ContainsKey('FullGeneration')) { $q.FullGeneration = $raw['FullGeneration'] }
        }
        foreach ($key in $raw['Items'].psbase.Keys) {
            $item = $raw['Items'][$key]
            if ($item['StateKey'] -ine $key -or $item['Sources'] -isnot [array] -or -not $item['Sources'] -or
                @($item['Sources'] | Where-Object { $_ -notin @('manual','pc-change','recheck') }).Count -gt 0 -or
                [int]$item['Attempts'] -lt 0) {
                throw 'Invalid queue item.'
            }
            foreach ($field in 'FirstAdded','LastAdded','NextTry') {
                if (-not $item[$field]) { throw 'Missing queue date.' }
                $null = [datetime]$item[$field]
            }
            $copy = @{}
            foreach ($field in $item.psbase.Keys) { $copy[$field] = $item[$field] }
            $q.Items[$key] = $copy
        }
        foreach ($field in @($q.Detector.Keys)) {
            if ($raw['Detector'].ContainsKey($field)) {
                if ($q.Detector[$field] -is [hashtable]) {
                    foreach ($key in $raw['Detector'][$field].psbase.Keys) { $q.Detector[$field][$key] = [string]$raw['Detector'][$field][$key] }
                }
                else { $q.Detector[$field] = $raw['Detector'][$field] }
            }
        }
        foreach ($field in 'LastScan','LastTick') { if ($q.Detector[$field]) { $null = [datetime]$q.Detector[$field] } }
        foreach ($stamp in $q.Detector.Tried.psbase.Values) { $null = [datetime]$stamp }
        return $q
    }
    catch {
        Copy-BadChangeFile $file
        $q = New-TargetQueue
        $q.FullPendingSince = [IO.File]::GetLastWriteTimeUtc($file).ToString('o')
        $q.Detector.Mode = 'off'
        $q.Detector.Reason = 'queue-corrupt'
        $q.Detector.LastError = 'queue-corrupt'
        return $q
    }
}

function Save-TargetQueue {
    param([string]$StateDir, [hashtable]$Queue)
    Write-ChangeJson (Join-Path $StateDir 'changes\queue.json') $Queue
}

function Invoke-QueueUpdate {
    param([string]$StateDir, [scriptblock]$Action)
    $queueHandle = Enter-QueueLock -StateDir $StateDir
    if ($null -eq $queueHandle) { throw [IO.IOException]::new('Change queue is busy.') }
    try {
        $currentQueue = Get-TargetQueue -StateDir $StateDir
        $output = & $Action $currentQueue
        Save-TargetQueue -StateDir $StateDir -Queue $currentQueue
        $output
    }
    finally { $queueHandle.Dispose() }
}

function Add-TargetWork {
    param([hashtable]$Queue, [string]$StateKey, [ValidateSet('manual','pc-change','recheck')][string]$Source, [datetime]$Now, [switch]$Manual, [string]$Path)
    $stamp = $Now.ToString('o')
    $item = $Queue.Items[$StateKey]
    if ($null -eq $item) {
        $item = @{ StateKey = $StateKey; FirstAdded = $stamp; LastAdded = $stamp; Sources = @(); Attempts = 0; NextTry = $stamp }
        $Queue.Items[$StateKey] = $item
    }
    if ($Now.ToUniversalTime() -gt ([datetime]$item.LastAdded).ToUniversalTime()) { $item.LastAdded = $stamp }
    if ($Now.ToUniversalTime() -lt ([datetime]$item.FirstAdded).ToUniversalTime()) { $item.FirstAdded = $stamp }
    if ($Source -notin $item.Sources) { $item.Sources = @($item.Sources) + $Source }
    if ($Manual) {
        $item.Attempts = 0
        $item.NextTry = $item.LastAdded
        if (-not $Path) { $item.UnscopedManual = $true }
        elseif ($Path -notin $item.ManualPaths) { $item.ManualPaths = @($item.ManualPaths | Where-Object { $_ }) + $Path }
    }
    $item.Generation = [guid]::NewGuid().ToString('N')
}

function Get-TargetItemGeneration {
    param($Item)
    if ($Item.Generation) { return [string]$Item.Generation }
    [string]$Item.LastAdded
}

function Complete-TargetWork {
    param([hashtable]$Queue, [string[]]$Ran, [datetime]$RunStarted, [switch]$Full, [hashtable]$Generations)
    foreach ($key in $Ran) {
        $item = $Queue.Items[$key]
        if ($null -eq $item -or ([datetime]$item.LastAdded).ToUniversalTime() -gt $RunStarted.ToUniversalTime()) { continue }
        if ($null -ne $Generations -and $Generations[$key] -cne (Get-TargetItemGeneration $item)) { continue }
        $Queue.Items.Remove($key)
    }
    if ($Full -and $Queue.FullPendingSince -and ([datetime]$Queue.FullPendingSince).ToUniversalTime() -le $RunStarted.ToUniversalTime()) {
        $Queue.FullPendingSince = $null
        $Queue.FullGeneration = $null
        if ($Queue.Detector.LastError -eq 'queue-corrupt') {
            $Queue.Detector.LastError = $null
            $Queue.Detector.Reason = $null
            $Queue.Detector.Mode = 'inventory'
        }
    }
}

function Get-TargetTreeKey {
    param($Tree)
    if ($Tree.Kind -eq 'private') { return ('private:' + [string]$Tree.Entry['Name']) }
    [string]$Tree.Entry['Name']
}

function Update-TargetQueueOwners {
    param([hashtable]$Queue, [hashtable]$Config)
    $byKey = @{}
    foreach ($entry in @(Get-TreeEntries -Config $Config)) { $byKey[(Get-TargetTreeKey $entry)] = $entry }
    foreach ($key in @($Queue.Items.psbase.Keys)) {
        $entry = $byKey[$key]
        if ($null -eq $entry -or $entry.Stopped) { $Queue.Items.Remove($key); continue }
        if ($entry.Paused) { continue }
        $root = Get-TreeRegionRoot -TreeEntry $entry
        if ($null -eq $root) { continue }
        $owner = Get-TargetTreeKey $root
        $item = $Queue.Items[$key]
        if ($item.ManualPaths) {
            $validPaths = @(foreach ($requestPath in $item.ManualPaths) {
                $prefix = ConvertTo-PrefixKey $requestPath
                $nearest = $null
                foreach ($tree in $byKey.psbase.Values) {
                    if ($prefix.StartsWith($tree.Key, [StringComparison]::Ordinal) -and
                        ($null -eq $nearest -or $tree.Key.Length -gt $nearest.Key.Length)) { $nearest = $tree }
                }
                if ($null -eq $nearest -or $nearest.Stopped -or $nearest.Paused -or
                    -not (Test-Path -LiteralPath $requestPath -PathType Container -ErrorAction SilentlyContinue)) { continue }
                $requestRoot = Get-TreeRegionRoot -TreeEntry $nearest
                if ($requestRoot -and (Get-TargetTreeKey $requestRoot) -ieq $owner) { $requestPath }
            })
            if ($validPaths.Count -ne @($item.ManualPaths).Count) { $item.Generation = [guid]::NewGuid().ToString('N') }
            $item.ManualPaths = $validPaths
            if (-not $validPaths -and -not $item.UnscopedManual) {
                $item.Sources = @($item.Sources | Where-Object { $_ -ne 'manual' })
                if (-not $item.Sources) { $Queue.Items.Remove($key); continue }
            }
        }
        if ($owner -ieq $key) { continue }
        foreach ($source in $item.Sources) {
            if ($source -eq 'manual' -and $item.ManualPaths) {
                foreach ($requestPath in $item.ManualPaths) {
                    Add-TargetWork -Queue $Queue -StateKey $owner -Source manual -Now ([datetime]$item.LastAdded) -Manual -Path $requestPath
                }
                if (-not $item.UnscopedManual) { continue }
            }
            Add-TargetWork -Queue $Queue -StateKey $owner -Source $source -Now ([datetime]$item.LastAdded) -Manual:($source -eq 'manual')
        }
        if (([datetime]$item.FirstAdded) -lt ([datetime]$Queue.Items[$owner].FirstAdded)) { $Queue.Items[$owner].FirstAdded = $item.FirstAdded }
        $Queue.Items.Remove($key)
    }
    foreach ($map in @($Queue.Detector.Untrusted, $Queue.Detector.Tried)) {
        foreach ($key in @($map.psbase.Keys)) { if (-not $byKey.ContainsKey($key)) { $map.Remove($key) } }
    }
}

function Get-ChangeRunSnapshot {
    param([hashtable]$Config, [datetime]$Now, [scriptblock]$Prepare)
    $snapshot = Invoke-QueueUpdate -StateDir $Config.StateDir -Action {
        param($queued)
        if ($Prepare) { $null = & $Prepare $queued }
        $items = @{}
        $baselines = @{}
        foreach ($key in $queued.Items.psbase.Keys) {
            $items[$key] = Get-TargetItemGeneration $queued.Items[$key]
            $old = Get-InventoryBaseline -StateDir $Config.StateDir -StateKey $key
            if ($old.Generation -and -not $old.Trusted -and ([datetime]$old.Captured).ToUniversalTime() -le $Now.ToUniversalTime()) {
                $baselines[$key] = @{ Generation = $old.Generation; Signature = $old.Signature }
            }
        }
        @{ Queue = $queued; Items = $items; Baselines = $baselines }
    }
    $snapshot
}

function Complete-ChangeRun {
    param($Config, [datetime]$Now, $RunResult, $Snapshot, [switch]$Full, [switch]$RecordLockedFull, [string[]]$Attempted)
    $locked = 'locked' -in $RunResult.Skipped
    if ($locked -and -not $RecordLockedFull) { return }
    $null = Invoke-QueueUpdate -StateDir $Config.StateDir -Action {
        param($queued)
        if ($locked) {
            $queued.FullPendingSince = (Get-Date).ToString('o')
            $queued.FullGeneration = [guid]::NewGuid().ToString('N')
            return
        }
        if ($null -eq $Snapshot) { return }
        $coveredFull = $Full -and $RunResult.CompletedRegionPass -and
            $queued.FullPendingSince -ceq $Snapshot.Queue.FullPendingSince -and
            $queued.FullGeneration -ceq $Snapshot.Queue.FullGeneration
        $coveredKeys = @(foreach ($key in $RunResult.Ran) {
            if ($Snapshot.Baselines.ContainsKey($key)) {
                $expected = $Snapshot.Baselines[$key]
                $latest = Get-InventoryBaseline -StateDir $Config.StateDir -StateKey $key
                if ($latest.Generation -cne $expected.Generation -and -not $latest.Trusted) { continue }
                if ($null -ne $RunResult.InventorySignatures -and $RunResult.InventorySignatures[$key] -cne $expected.Signature) { continue }
            }
            $key
        })
        Complete-TargetWork -Queue $queued -Ran $coveredKeys -RunStarted $Now -Full:$coveredFull -Generations $Snapshot.Items
        if ($Attempted -and 'target-unavailable' -notin $RunResult.Skipped) {
            $interval = Get-SyncIntervalMinutes -Config $Config
            if ($interval -eq 0) { $interval = 1440 }
            Register-TargetAttempt -Queue $queued -Keys $Attempted -Now $Now -FullIntervalMinutes $interval -Generations $Snapshot.Items
        }
        Update-TargetQueueOwners -Queue $queued -Config $Config
    }
    if ($locked -or $null -eq $Snapshot) { return }
    $matched = @(foreach ($key in $RunResult.Ran) {
        if ($Snapshot.Baselines.ContainsKey($key) -and ($null -eq $RunResult.InventorySignatures -or
                $RunResult.InventorySignatures[$key] -ceq $Snapshot.Baselines[$key].Signature)) { $key }
    })
    Confirm-InventoryBaselines -StateDir $Config.StateDir -Ran $matched -BaselineGenerations $Snapshot.Baselines
}

function Get-DueTargets {
    param([hashtable]$Queue, [datetime]$Now)
    foreach ($key in $Queue.Items.psbase.Keys) {
        if (([datetime]$Queue.Items[$key].NextTry).ToUniversalTime() -le $Now.ToUniversalTime()) { $key }
    }
}

function Register-TargetAttempt {
    param([hashtable]$Queue, [string[]]$Keys, [datetime]$Now, [int]$FullIntervalMinutes, [hashtable]$Generations)
    foreach ($key in $Keys) {
        $item = $Queue.Items[$key]
        if ($null -eq $item -or ($null -ne $Generations -and $Generations[$key] -cne (Get-TargetItemGeneration $item))) { continue }
        $item.Attempts = [int]$item.Attempts + 1
        $delay = [Math]::Min($FullIntervalMinutes, 5 * [Math]::Pow(2, [Math]::Min(10, $item.Attempts - 1)))
        $item.NextTry = $Now.AddMinutes($delay).ToString('o')
    }
}
