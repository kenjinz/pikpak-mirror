function Get-InventoryHash {
    param([string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-InventoryFileStem {
    param([string]$StateKey)
    (Get-InventoryHash $StateKey.ToLowerInvariant()).Substring(0, 16)
}

function Get-InventorySignature {
    param($Region, [string]$FilterHash)
    Get-InventoryHash (ConvertTo-Json -Compress -InputObject @(
        ([string]$Region.Local).ToLowerInvariant(), [string]$Region.Id, [string]$Region.Kind, $FilterHash
    ))
}

function Get-RegionInventory {
    param($Config, $Region, [string]$FilterPath, [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $failure = @{ Complete = $false; Reason = 'list-failed'; Dirs = @{}; Files = 0; Ms = 0 }
    try {
        $args1 = @('lsf', '-R', '--csv', '--format', 'pst', '--time-format', 'unixnano', '--filter-from', $FilterPath, '--ignore-case')
        $args1 += @(Get-RegionExcludeIfPresentArgs -Folder $Region)
        $args1 += [string]$Region.Local
        $listing = Invoke-RcloneOutput -Arguments $args1 -TimeoutSeconds $TimeoutSeconds
        if ($listing.TimedOut) { $failure.Reason = 'too-large'; return $failure }
        if ($listing.ExitCode -ne 0) { return $failure }

        Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
        $reader = [IO.StringReader]::new(($listing.Output -join "`n"))
        $csv = [Microsoft.VisualBasic.FileIO.TextFieldParser]::new($reader)
        $dirs = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
        $files = 0
        try {
            $csv.SetDelimiters(',')
            $csv.TrimWhiteSpace = $false
            while (-not $csv.EndOfData) {
                if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { $failure.Reason = 'too-large'; return $failure }
                $fields = $csv.ReadFields()
                if ($fields.Length -ne 3 -or -not $fields[0]) { return $failure }
                $isDir = $fields[0].EndsWith('/')
                $relative = $fields[0].TrimEnd('/')
                $split = $relative.LastIndexOf('/')
                $parent = ''
                if ($split -ge 0) { $parent = $relative.Substring(0, $split) }
                if (-not $dirs.ContainsKey($parent)) { $dirs[$parent] = New-Object 'System.Collections.Generic.List[string]' }
                $leaf = $relative.Substring($split + 1)
                if ($isDir) {
                    # Directory timestamps reflect excluded activity as well.
                    $dirs[$parent].Add('d' + $leaf)
                }
                else {
                    if ($fields[1] -notmatch '^[0-9]+$' -or $fields[2] -notmatch '^-?[0-9]+$') { return $failure }
                    $dirs[$parent].Add('f' + $fields[1] + ':' + $fields[2] + ':' + $leaf)
                    $files++
                }
            }
        }
        finally { $csv.Dispose() }
        $digests = [hashtable]::new([StringComparer]::Ordinal)
        foreach ($parent in $dirs.psbase.Keys) {
            $rows = $dirs[$parent]
            $rows.Sort([StringComparer]::Ordinal)
            # NUL cannot occur in a Windows name.
            $digests[$parent] = Get-InventoryHash ($rows -join [char]0)
        }
        return @{ Complete = $true; Reason = $null; Dirs = $digests; Files = $files; Ms = $timer.ElapsedMilliseconds }
    }
    catch { return $failure }
    finally { $failure.Ms = $timer.ElapsedMilliseconds }
}

function Compare-RegionInventory {
    param($Old, $New)
    $keys = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($dir in $Old.Dirs.psbase.Keys) { [void]$keys.Add($dir) }
    foreach ($dir in $New.Dirs.psbase.Keys) { [void]$keys.Add($dir) }
    $changed = 0
    foreach ($dir in $keys) { if ($Old.Dirs[$dir] -cne $New.Dirs[$dir]) { $changed++ } }
    @{ Changed = ($changed -gt 0); Dirs = $changed }
}

function Get-InventoryBaseline {
    param([string]$StateDir, [string]$StateKey)
    $path = Join-Path $StateDir ('changes\inv\' + (Get-InventoryFileStem $StateKey) + '.json')
    if (-not [IO.File]::Exists($path)) { return $null }
    try {
        $raw = Read-ChangeJson $path
        if ($raw['StateKey'] -ine $StateKey -or -not $raw['Signature'] -or $raw['Generation'] -notmatch '^[a-f0-9]{32}$' -or
            -not $raw['Captured'] -or $raw['Trusted'] -isnot [bool] -or $raw['Dirs'] -isnot [Collections.IDictionary]) { throw 'Invalid baseline.' }
        $null = [datetime]$raw['Captured']
        if ($raw['LastScan']) { $null = [datetime]$raw['LastScan'] }
        $dirs = [hashtable]::new([StringComparer]::Ordinal)
        foreach ($key in $raw['Dirs'].psbase.Keys) {
            if ($raw['Dirs'][$key] -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid inventory digest.' }
            $dirs[$key] = $raw['Dirs'][$key]
        }
        @{
            StateKey = $raw['StateKey']; Signature = $raw['Signature']; Generation = $raw['Generation']
            Captured = $raw['Captured']; LastScan = $raw['LastScan']; Trusted = $raw['Trusted']; Dirs = $dirs
            Files = [int]$raw['Files']; Ms = [long]$raw['Ms']
        }
    }
    catch { Copy-BadChangeFile $path; @{ Corrupt = $true } }
}

function Save-InventoryBaseline {
    param([string]$StateDir, [hashtable]$Baseline)
    $path = Join-Path $StateDir ('changes\inv\' + (Get-InventoryFileStem $Baseline.StateKey) + '.json')
    Write-ChangeJson $path $Baseline
}

function Confirm-InventoryBaselines {
    param([string]$StateDir, [string[]]$Ran, [hashtable]$BaselineGenerations)
    if (-not $Ran -or -not $BaselineGenerations.Count) { return }
    $guard = Enter-QueueLock -StateDir $StateDir
    if ($null -eq $guard) { throw [IO.IOException]::new('Change queue is busy.') }
    try {
        foreach ($key in $Ran) {
            $expected = $BaselineGenerations[$key]
            if ($null -eq $expected) { continue }
            $baseline = Get-InventoryBaseline -StateDir $StateDir -StateKey $key
            if ($baseline.Generation -ceq $expected.Generation -and $baseline.Signature -ceq $expected.Signature -and -not $baseline.Trusted) {
                $baseline.Trusted = $true
                Save-InventoryBaseline -StateDir $StateDir -Baseline $baseline
            }
        }
    }
    finally { $guard.Dispose() }
}

function Get-InventoryRegions {
    param($Config, $State)
    $regions = @(Get-SyncRegions -Config $Config)
    $null = Set-RegionEncryptedMarker -Config $Config -Regions $regions -Cached ([string]$State.EncryptedMarkerName)
    $regions | Where-Object { -not $_.Paused -and -not $_.Stopped }
}

function Invoke-InventoryScan {
    param([hashtable]$Config, [hashtable]$Queue, [datetime]$Now, [int]$BudgetSeconds = 60, [int]$MinAgeMinutes = 15, [int]$RegionCapSeconds = 300)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $stateDir = [string]$Config.StateDir
    $state = Get-MirrorState -StateDir $stateDir
    $changed = New-Object 'System.Collections.Generic.List[string]'
    $untrusted = @{}
    $scanned = $files = $echo = 0
    $candidates = @(foreach ($region in @(Get-InventoryRegions -Config $Config -State $state)) {
        $key = [string]$region.StateKey
        $last = [datetime]::MinValue
        if ($Queue.Detector.Tried[$key]) {
            $last = [datetime]$Queue.Detector.Tried[$key]
        }
        else {
            $lastBaseline = Get-InventoryBaseline -StateDir $stateDir -StateKey $key
            if ($lastBaseline.LastScan) { $last = [datetime]$lastBaseline.LastScan }
        }
        if ($last.ToUniversalTime() -le $Now.ToUniversalTime().AddMinutes(-$MinAgeMinutes)) { @{ Region = $region; Last = $last } }
    })
    foreach ($candidate in @($candidates | Sort-Object { $_.Last.ToUniversalTime() })) {
        if ($timer.Elapsed.TotalSeconds -ge $BudgetSeconds) { break }
        $region = $candidate.Region
        $key = [string]$region.StateKey
        $old = Get-InventoryBaseline -StateDir $stateDir -StateKey $key
        $scanned++
        # Isolate a listing's filter from sync and from another caller doing an inventory.
        $file = Join-Path $stateDir ('changes\filters\' + (Get-InventoryFileStem $key) + '-' + [guid]::NewGuid().ToString('N') + '.txt')
        $reason = $null
        try {
            $filter = Update-FolderFilterFile -Config $Config -Folder $region -Path $file
            $signature = Get-InventorySignature -Region $region -FilterHash $filter.Hash
            $inventory = Get-RegionInventory -Config $Config -Region $region -FilterPath $filter.Path -TimeoutSeconds $RegionCapSeconds
            if (-not $inventory.Complete) {
                $reason = 'list-failed'
                if ($inventory.Reason -eq 'too-large') { $reason = 'too-large' }
            }
        }
        catch { $reason = 'list-failed' }
        finally { try { [IO.File]::Delete($file) } catch { } }
        if ($reason) {
            $untrusted[$key] = $reason
            $null = Invoke-QueueUpdate -StateDir $stateDir -Action {
                param($stored)
                $stored.Detector.Untrusted[$key] = $reason
                $stored.Detector.Tried[$key] = $Now.ToString('o')
            }
            continue
        }
        $files += $inventory.Files
        $trusted = $old -and $old.Trusted -and $old.Signature -ceq $signature
        $source = $null
        if (-not $trusted) { $source = 'recheck' }
        elseif ((Compare-RegionInventory -Old $old -New $inventory).Changed) { $source = 'pc-change' }
        $baseline = @{
            StateKey = $key; Signature = $signature; Generation = [guid]::NewGuid().ToString('N')
            Captured = $Now.ToString('o'); LastScan = $Now.ToString('o'); Trusted = [bool]$trusted
            Dirs = $inventory.Dirs; Files = $inventory.Files; Ms = $inventory.Ms
        }
        $savedWork = $false
        $inventoryGuard = Enter-QueueLock -StateDir $stateDir
        if ($null -eq $inventoryGuard) { throw [IO.IOException]::new('Change queue is busy.') }
        try {
            $latest = Get-InventoryBaseline -StateDir $stateDir -StateKey $key
            if ($latest.Generation -cne $old.Generation -or [bool]$latest.Trusted -ne [bool]$old.Trusted) { continue }
            $stored = Get-TargetQueue -StateDir $stateDir
            if ($source) {
                Add-TargetWork -Queue $stored -StateKey $key -Source $source -Now $Now
                $changed.Add($key)
            }
            $stored.Detector.Untrusted.Remove($key)
            $stored.Detector.Tried[$key] = $Now.ToString('o')
            Save-TargetQueue -StateDir $stateDir -Queue $stored
            $savedWork = [bool]$source
            try { Save-InventoryBaseline -StateDir $stateDir -Baseline $baseline }
            catch {
                $untrusted[$key] = 'baseline-write-failed'
                $stored.Detector.Untrusted[$key] = 'baseline-write-failed'
                $stored.Detector.Tried.Remove($key)
                Save-TargetQueue -StateDir $stateDir -Queue $stored
            }
        }
        finally { $inventoryGuard.Dispose() }
        if ($savedWork) {
            Add-TargetWork -Queue $Queue -StateKey $key -Source $source -Now $Now
            $lastSync = $state.Pairs[$key].LastSuccess
            if ($source -eq 'pc-change' -and $lastSync) {
                $minutes = ($Now.ToUniversalTime() - ([datetime]$lastSync).ToUniversalTime()).TotalMinutes
                if ($minutes -ge 0 -and $minutes -le 10) { $echo++ }
            }
        }
    }
    @{ Scanned = $scanned; Files = $files; Ms = $timer.ElapsedMilliseconds; Changed = $changed.ToArray(); Untrusted = $untrusted; Echo = $echo; Persisted = $true }
}

function Measure-RegionInventory {
    param([hashtable]$Config)
    $state = Get-MirrorState -StateDir $Config.StateDir
    foreach ($region in @(Get-InventoryRegions -Config $Config -State $state)) {
        $file = [IO.Path]::GetTempFileName()
        try {
            $filter = Update-FolderFilterFile -Config $Config -Folder $region -Path $file
            $inv = Get-RegionInventory -Config $Config -Region $region -FilterPath $filter.Path
            $name = $region.Name
            if (Test-FolderLogEncrypted -Folder $region) { $name = 'encrypted folder' }
            [pscustomobject]@{ Name = $name; Files = $inv.Files; Ms = $inv.Ms; Complete = $inv.Complete }
        }
        finally { [IO.File]::Delete($file) }
    }
}
