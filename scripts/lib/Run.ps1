# Sync orchestration: one scheduled run (bisync of encrypted folders and pairs, prune, notifications).
# Windows PowerShell 5.1 compatible. Requires Config, Filters, RcloneArgs, State, Runtime.
# This file is kept ASCII; non-ASCII characters are built with [char].

$script:MirrorToastTitle = 'PikPak Sync'

function ConvertTo-SafeFileName {
    param([string]$Name)
    $s = $Name
    foreach ($c in [IO.Path]::GetInvalidFileNameChars()) { $s = $s.Replace([string]$c, '_') }
    $s
}

function New-RunLogFile {
    # Unique per-invocation rclone log path: <StateDir>\logs\<yyyy-MM-dd>\<HHmmss>-<label>-<n>.log
    param([Parameter(Mandatory)][hashtable]$Context, [Parameter(Mandatory)][string]$Label)
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $dir = [IO.Path]::Combine($Context.StateDir, 'logs', $Context.Now.ToString('yyyy-MM-dd', $inv))
    $stamp = $Context.Now.ToString('HHmmss', $inv)
    $safe = ConvertTo-SafeFileName $Label
    do {
        $Context.LogCounter++
        $path = Join-Path $dir ('{0}-{1}-{2}.log' -f $stamp, $safe, $Context.LogCounter)
    } while (Test-Path -LiteralPath $path)
    $path
}

function New-SyncFolder {
    # One folder that a run syncs both ways with bisync: a synced folder (a Pairs entry, plain remote) or an
    # encrypted folder (a PrivatePaths entry, crypt remote). Keys: Kind ('pair'|'private'), Name, Local,
    # RemotePath (Get-RemotePlace; $null when its encrypted names could not be had, CryptError then says why),
    # StateKey (key in State.Pairs, notification keys, -Resync), HoldLocal (folder under <LocalHolding>\<day>),
    # HoldRemote (remote holding root; $null for an encrypted folder: it has no PikPak holding), Priority,
    # Remote (a pair's plain place, Get-PlainPlace of its Local; $null for an encrypted folder), Id (the folder
    # ID; $null when the entry has none), Paused / Stopped ([bool], effective: its own or an enclosing entry's),
    # Depth (number of enclosing entries), TopPriority (Priority of the top-most enclosing entry, itself when
    # top-level; 0 for an encrypted one), CryptError ($null or a crypt-names-failed message), PlaceError ($null or a
    # place-invalid message: the folder has no place at all, an encrypted folder at a drive root; RemotePath is
    # $null then), InEncrypted ([bool]: a folder above it in its place is encrypted). An encrypted
    # folder's state key and holding folder carry a 'private' prefix, so a synced folder and an encrypted folder
    # of the same Name never share anything.
    # Takes a Get-TreeEntries item (-TreeEntry), or a config entry (-Pair / -Private) whose tree entry is looked
    # up in -Config (or placed into it when the config does not hold that entry).
    # -Entries / -Names / -NamesError: prefetched tree entries and encrypted names (see Get-RemotePlace).
    [CmdletBinding(DefaultParameterSetName = 'Pair')]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory, ParameterSetName = 'Pair')][hashtable]$Pair,
        [Parameter(Mandatory, ParameterSetName = 'Private')][hashtable]$Private,
        [Parameter(Mandatory, ParameterSetName = 'Tree')][hashtable]$TreeEntry,
        [object[]]$Entries,
        [hashtable]$Names,
        [string]$NamesError
    )
    if ($PSCmdlet.ParameterSetName -ne 'Tree') {
        $entry = $Pair; $list = 'Pairs'
        if ($PSCmdlet.ParameterSetName -eq 'Private') { $entry = $Private; $list = 'PrivatePaths' }
        $Entries = @(Get-TreeEntries -Config $Config)
        $TreeEntry = @($Entries | Where-Object { [object]::ReferenceEquals($_.Entry, $entry) }) | Select-Object -First 1
        if ($null -eq $TreeEntry) {
            $c = @{} + $Config
            $c[$list] = @(@($Config[$list]) | Where-Object { $_ }) + @($entry)
            $Entries = @(Get-TreeEntries -Config $c)
            $TreeEntry = @($Entries | Where-Object { [object]::ReferenceEquals($_.Entry, $entry) }) | Select-Object -First 1
            if ($null -eq $TreeEntry) { throw 'the folder has no local path' }
        }
    }
    elseif (-not $PSBoundParameters.ContainsKey('Entries')) { $Entries = @(Get-TreeEntries -Config $Config) }

    $e = $TreeEntry.Entry
    $id = [string]$e['Id']
    if ([string]::IsNullOrWhiteSpace($id)) { $id = $null }
    $depth = 0
    $top = $TreeEntry
    while ($null -ne $top.Parent) { $top = $top.Parent; $depth++ }
    $topPriority = 0
    if ($top.Kind -eq 'pair') { $topPriority = [int]$top.Entry['Priority'] }

    $place = $null; $cryptError = $null; $placeError = $null
    $placeArgs = @{ Config = $Config; TreeEntry = $TreeEntry; Entries = $Entries }
    if ($PSBoundParameters.ContainsKey('Names')) { $placeArgs.Names = $Names; $placeArgs.NamesError = $NamesError }
    try { $place = Get-RemotePlace @placeArgs }
    catch {
        $msg = $_.Exception.Message
        if ($msg.StartsWith('place-invalid')) { $placeError = $msg }
        elseif ($msg.StartsWith('crypt-names-failed')) { $cryptError = $msg }
        else { throw }
    }

    # Inside an encrypted folder: a segment of its place above its own folder is encrypted (its ID file then names no
    # local path, see Get-MarkerLastPath).
    $segs = @(Get-TreePlaceSegments -Entries $Entries -Path $TreeEntry.Local)
    $inEncrypted = @($segs | Select-Object -First ([Math]::Max(0, $segs.Count - 1)) | Where-Object { $_.Encrypted }).Count -gt 0

    $f = @{
        Kind = $TreeEntry.Kind; Name = [string]$e['Name']; RemotePath = $place; Id = $id
        Paused = [bool]$TreeEntry.Paused; Stopped = [bool]$TreeEntry.Stopped
        Depth = $depth; TopPriority = $topPriority; CryptError = $cryptError; PlaceError = $placeError
        InEncrypted = $inEncrypted
    }
    if ($TreeEntry.Kind -eq 'private') {
        $f.Local = [string]$e['Path']
        $f.StateKey = 'private:' + $f.Name
        $f.HoldLocal = '_private\' + $f.Name
        $f.HoldRemote = $null
        $f.Priority = 0
        $f.Remote = $null
        return $f
    }
    $f.Local = [string]$e['Local']
    $f.StateKey = $f.Name
    $f.HoldLocal = $f.Name
    $f.HoldRemote = (Join-RemotePath $Config['Remote'] @($Config['HoldingRoot']))
    $f.Priority = [int]$e['Priority']
    $f.Remote = Get-PlainPlace -Path $TreeEntry.Local
    $f
}

function Test-FolderLogEncrypted {
    # True for an encrypted folder or a folder inside one: its name, path and error text stay out of every log.
    param([Parameter(Mandatory)]$Folder)
    ([string]$Folder['Kind'] -eq 'private') -or [bool]$Folder['InEncrypted']
}

function Get-FolderLogName {
    # How a log line names a folder: its Name for a pair; for an encrypted folder (or any folder inside one) only
    # 'encrypted folder (Id <id>)', or 'encrypted folder' when it has no Id: the log never holds its name.
    param([Parameter(Mandatory)]$Folder)
    if (-not (Test-FolderLogEncrypted -Folder $Folder)) { return [string]$Folder['Name'] }
    $id = [string]$Folder['Id']
    if ([string]::IsNullOrWhiteSpace($id)) { return 'encrypted folder' }
    'encrypted folder (Id {0})' -f $id
}

function Get-SyncFolderItems {
    # Internal (Get-SyncFolders, Get-SyncRegions): @{ Items = @(@{ Tree; Folder }) in Get-SyncFolders order;
    # Batch = Get-EncryptedNameBatch result }. Every encrypted name the places need, plus -ExtraNames, is
    # fetched in a single batch.
    param([Parameter(Mandatory)][hashtable]$Config, [object[]]$Entries, [string[]]$ExtraNames = @())
    if (-not $PSBoundParameters.ContainsKey('Entries')) { $Entries = @(Get-TreeEntries -Config $Config) }
    $need = New-Object System.Collections.Generic.List[string]
    foreach ($t in $Entries) {
        $names = @()
        try { $names = @(Get-RemotePlaceNames -TreeEntry $t -Entries $Entries) }
        catch { if (-not $_.Exception.Message.StartsWith('place-invalid')) { throw } }   # New-SyncFolder reports it
        foreach ($n in $names) { $need.Add($n) }
    }
    foreach ($n in @($ExtraNames)) { if ($null -ne $n) { $need.Add($n) } }
    $batch = Get-EncryptedNameBatch -Config $Config -Names $need.ToArray()

    $rows = New-Object System.Collections.Generic.List[hashtable]
    $i = 0
    foreach ($t in $Entries) {
        $f = New-SyncFolder -Config $Config -TreeEntry $t -Entries $Entries -Names $batch.Names -NamesError ([string]$batch.Error)
        $top = $t
        while ($null -ne $top.Parent) { $top = $top.Parent }
        $rows.Add(@{ Tree = $t; Folder = $f; TopName = [string]$top.Entry['Name']; TopKey = $top.Key; Index = $i })
        $i++
    }
    $sorted = @($rows.ToArray() | Sort-Object -Property @{ Expression = { $_.Folder.TopPriority } },
        @{ Expression = { $_.TopName } }, @{ Expression = { $_.TopKey } }, @{ Expression = { $_.Folder.Depth } },
        @{ Expression = { $_.Folder.Name } }, @{ Expression = { $_.Index } })
    @{ Items = $sorted; Batch = $batch }
}

function Get-SyncFolders {
    # Every configured folder (one per config entry, stopped ones included), as New-SyncFolder items: by
    # TopPriority (top-level encrypted folders 0, else the top-level synced folder's Priority), then the top-level
    # folder's Name, then Depth (a folder before the ones inside it). Never throws over encrypted names or a
    # missing place: such an item has RemotePath $null and CryptError or PlaceError. Emitted unrolled; callers wrap in @().
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)
    foreach ($row in (Get-SyncFolderItems -Config $Config).Items) { $row.Folder }
}

function Get-FolderFilterPath {
    # Where a folder's filter file is: a pair's <StateDir>\filters\<Name>.txt, an encrypted folder's
    # <StateDir>\filters\private\<Name>.txt.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][hashtable]$Folder)
    $dir = Join-Path $Config.StateDir 'filters'
    if ($Folder.Kind -eq 'private') { $dir = Join-Path $dir 'private' }
    Join-Path $dir ((ConvertTo-SafeFileName $Folder.Name) + '.txt')
}

function Update-FolderFilterFile {
    # Writes the folder's rclone filter rules (UTF-8, no BOM) to Get-FolderFilterPath: the excludes of its region
    # (New-RegionFilterRules, both kinds), then the global rules. The folder's region is the folder itself when it
    # has an Excludes key (a Get-SyncRegions item: what Invoke-MirrorRun passes); else (callers outside the run
    # that hold a Get-SyncFolders / New-SyncFolder item, e.g. to predict a filter hash) the Get-SyncRegions item
    # with the same StateKey, and a folder that is no region root has no excludes. Returns Path, Hash, Excludes
    # (the exclude rule lines only) and EncryptedExcludes (those of them that come from Encrypted exclude items: the
    # lines a newly encrypted folder adds, never a paused or stopped plain folder's).
    # Throws 'crypt-names-failed: ...' (New-RegionFilterRules) and then writes nothing when the region's rules
    # cannot be complete.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][hashtable]$Folder, [string]$Path)
    $region = $Folder
    if (-not $Folder.ContainsKey('Excludes')) {
        $region = @{ Kind = $Folder.Kind; Excludes = @() }
        foreach ($r in @(Get-SyncRegions -Config $Config)) {
            if ([string]$r.StateKey -ieq [string]$Folder.StateKey) { $region = $r; break }
        }
    }
    $rules = [string[]]@(New-RegionFilterRules -Region $region -GlobalRulesPath $Config.GlobalFiltersFile)
    # The exclude rules come first, before the global rules.
    $nGlobal = @(Get-GlobalFilterRules -GlobalRulesPath $Config.GlobalFiltersFile).Count
    $excludes = [string[]]@($rules | Select-Object -First ($rules.Count - $nGlobal))
    $encRegion = @{ Kind = $region['Kind']; Excludes = @(@($region['Excludes']) | Where-Object { $_ -and [bool]$_.Encrypted }) }
    $encExcludes = [string[]]@(New-RegionFilterRules -Region $encRegion -GlobalRulesPath $Config.GlobalFiltersFile -ExcludesOnly)
    if (-not $Path) { $Path = Get-FolderFilterPath -Config $Config -Folder $Folder }
    $dir = Split-Path -Path $path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::WriteAllLines($path, $rules, (New-Object Text.UTF8Encoding $false))
    [pscustomobject]@{ Path = $path; Hash = (Get-TextHash -Lines $rules); Excludes = $excludes; EncryptedExcludes = $encExcludes }
}

function Get-FolderIdentity {
    # Hash of the folder's mapping (<local>|<place>, canonical spelling, lower-case): its local path and its
    # RemotePath (the bisync path2, Get-RemotePlace: a pair's plain place or an encrypted folder's override
    # string, encrypted segments spelled with their encrypted names), the same for both kinds. When it changes
    # for a seeded folder, the bisync listings describe a different pair of folders and a resync is needed.
    # A folder without a RemotePath (its encrypted names could not be had) has no identity: it throws.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Folder)
    $place = [string]$Folder.RemotePath
    if ([string]::IsNullOrWhiteSpace($place)) { throw 'the folder has no remote place' }
    $local = (ConvertTo-MirrorPath ([string]$Folder.Local)).TrimEnd('\').ToLowerInvariant()
    Get-TextHash -Lines @(('{0}|{1}' -f $local, $place.ToLowerInvariant()))
}

function Get-UnknownPairNames {
    # Names (as given) that match no folder StateKey in the config (case-insensitive): a pair's Name or
    # private:<Name> of an encrypted folder. Emitted unrolled; callers wrap in @().
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [string[]]$Names = @(), [switch]$ConfigOnly)
    $known = if ($ConfigOnly) {
        @($Config.Pairs | Where-Object { $_ } | ForEach-Object { [string]$_.Name }) +
            @($Config.PrivatePaths | Where-Object { $_ } | ForEach-Object { 'private:' + [string]$_.Name })
    }
    else { @(Get-SyncFolders -Config $Config | ForEach-Object { [string]$_.StateKey }) }
    foreach ($n in @($Names) | Where-Object { $_ }) {
        $hit = $false
        foreach ($k in $known) { if ($k -ieq [string]$n) { $hit = $true; break } }
        if (-not $hit) { $n }
    }
}

function Test-FolderIdReadOnly {
    # The read-only part of Test-FolderIdBeforeSync (nothing is written): $null when the folder with an Id may
    # sync, else @{ Kind; Message } of the issue it is skipped with (a duplicate config Id, a marker of another ID
    # or an invalid one, a marker missing after MarkerWritten). The run checks this before its reconcile pass, so
    # a folder that fails it gets no ID files and no PikPak move.
    # -AllFolders: every configured folder that is not stopped, paused or not (a duplicate Id is checked against all of them).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Folder, [Parameter(Mandatory)][hashtable]$PairState,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$AllFolders
    )
    $id = [string]$Folder.Id
    $name = [string]$Folder.Name
    $others = @($AllFolders | Where-Object { [string]$_.StateKey -ine [string]$Folder.StateKey -and [string]$_.Id -ieq $id } |
        ForEach-Object { [string]$_.Name })
    if ($others.Count -gt 0) {
        $msg = '{0}: another folder ({1}) has the same ID, so nothing was synced. Open PikPak Sync to choose.' -f $name, ($others -join ', ')
        return @{ Kind = 'folder-duplicate-id'; Message = $msg }
    }
    $marker = Read-FolderMarker -Path $Folder.Local
    if ($null -ne $marker) {
        if ($marker.ContainsKey('Invalid') -or [string]$marker.Id -ine $id) {
            $owner = 'unknown'
            if (-not $marker.ContainsKey('Invalid') -and -not [string]::IsNullOrEmpty([string]$marker.Name)) { $owner = [string]$marker.Name }
            $msg = "{0}: the folder at {1} is a different folder (it belongs to '{2}'). Nothing was synced. Open PikPak Sync to sort it out." -f $name, $Folder.Local, $owner
            return @{ Kind = 'folder-identity-mismatch'; Message = $msg }
        }
    }
    elseif ([bool]$PairState['MarkerWritten']) {
        $msg = '{0}: the folder at {1} has lost its ID file, so it may be a different folder. Nothing was synced. Open PikPak Sync to sort it out.' -f $name, $Folder.Local
        return @{ Kind = 'folder-marker-missing'; Message = $msg }
    }
    $null
}

function Test-FolderIdBeforeSync {
    # The PC-side ID check of a folder with an Id, just before its sync. $null when it may sync: its marker was
    # then written or refreshed (Write-FolderMarker never changes an id) and MarkerWritten set in -PairState.
    # Else @{ Kind; Message } of the issue it is skipped with (Test-FolderIdReadOnly), and nothing was written.
    # -AllFolders: every configured folder that is not stopped, paused or not (a duplicate Id is checked against all of them).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Folder, [Parameter(Mandatory)][hashtable]$PairState,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$AllFolders, [Parameter(Mandatory)][datetime]$Now
    )
    $problem = Test-FolderIdReadOnly -Folder $Folder -PairState $PairState -AllFolders $AllFolders
    if ($null -ne $problem) { return $problem }
    $null = Write-FolderMarker -Folder $Folder -Now $Now
    $PairState['MarkerWritten'] = $true
    $null
}

function Test-RemoteFolderIdBeforeSync {
    # The PikPak-side ID check of a folder with an Id that is about to be merged (resync). $null when its PikPak
    # place has no marker or one with the same id; else @{ Kind; Message; KeyKind } of the issue it is skipped with.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Folder, [Parameter(Mandatory)][string]$LogFile)
    # rclone cannot open a log file in a folder that does not exist yet (it would fail with exit 1).
    $dir = [IO.Path]::GetDirectoryName($LogFile)
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $name = [string]$Folder.Name
    $r = Get-RemoteMarker -RemotePath ([string]$Folder.RemotePath) -Kind ([string]$Folder.Kind) -LogFile $LogFile
    if ($r.Failed) {
        $msg = "{0}: couldn't read the ID file in PikPak, so nothing was synced. It is tried again at the next sync." -f $name
        return @{ Kind = 'other'; Message = $msg; KeyKind = 'other-marker-read' }
    }
    if ($r.Found -and ($r.Marker.ContainsKey('Invalid') -or [string]$r.Marker.Id -ine [string]$Folder.Id)) {
        $owner = 'unknown'
        if (-not $r.Marker.ContainsKey('Invalid') -and -not [string]::IsNullOrEmpty([string]$r.Marker.Name)) { $owner = [string]$r.Marker.Name }
        $msg = "{0}: the PikPak copy at {1} belongs to another folder ('{2}'). Nothing was synced. Open PikPak Sync to sort it out." -f $name, $Folder.RemotePath, $owner
        return @{ Kind = 'folder-identity-mismatch'; Message = $msg; KeyKind = 'folder-identity-mismatch' }
    }
    $null
}

function Send-RunIssueToast {
    # Toasts a problem only when it was not already toasted today (State.Notified[Key] = day key of the last
    # toast), then remembers today. A suppressed toast is still logged so the problem stays findable.
    # -LogMessage: what the log keeps instead of -Message (an encrypted folder's issue: its Id and kind, no path or name).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$State, [Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$Message, [string]$LogMessage
    )
    $logText = $Message
    if (-not [string]::IsNullOrEmpty($LogMessage)) { $logText = $LogMessage }
    $today = Get-DayKey -Now $Now
    if ($State.Notified[$Key] -eq $today) {
        try { Write-MirrorLog -Config $Config -Message ('Notify (already shown today): ' + $logText) } catch { }
        return
    }
    Send-MirrorToast -Title $script:MirrorToastTitle -Message $Message -Config $Config -LogMessage $LogMessage
    $State.Notified[$Key] = $today
}

function Invoke-RegionSync {
    param([hashtable]$Config, [hashtable]$Folder, [string]$FilterFile, [hashtable]$PairState,
        [datetime]$Now, [long]$BudgetBytes, [bool]$Resync, [hashtable]$Context, [string]$Label, $Activity, [string]$Token,
        [hashtable]$Metrics, [System.Collections.Generic.List[string]]$ComparedKeys)
    if ($Resync -and $PairState['GuardedResync'] -eq $true) {
        $guard = Invoke-GuardedResync -Folder $Folder -FilterFile $FilterFile -Now $Now
        if (-not $guard.Ok) { return @{ GuardProblem = $guard.Reason } }
    }
    if ($Resync) {
        # PikPak cannot set modtimes, so keep a sentinel that already exists.
        $sentinel = Join-Path $Folder.Local 'RCLONE_TEST'
        if (-not (Test-Path -LiteralPath $sentinel)) { [IO.File]::WriteAllBytes($sentinel, [byte[]]@()) }
        $log = New-RunLogFile -Context $Context -Label ('sentinel-' + $Label)
        $result = Invoke-Rclone -Arguments @('copyto', $sentinel, (Join-RemoteChild -Base $Folder.RemotePath -Parts @('RCLONE_TEST')),
            '--ignore-existing', '--log-file', $log)
        if ($result.ExitCode -ne 0) { return @{ SentinelFailed = $true; Result = $result; Log = $log } }
    }
    $log = New-RunLogFile -Context $Context -Label ('bisync-' + $Label)
    $activityArgs = @{}
    if ($Activity -and $Token) {
        Start-ActivityFolder $Activity $Token $Folder.Name (Test-FolderLogEncrypted -Folder $Folder)
        $activityArgs.OnProgress = { param($obj) Update-ActivityFromLogObject $Activity $Token $obj }
        $activityArgs.OnProgressTick = { Save-ActivityFailures $Activity }
    }
    $bisyncArgs = @(New-BisyncArgs -Config $Config -Folder $Folder -FiltersFile $FilterFile -Date $Now `
        -BudgetBytes $BudgetBytes -Resync:$Resync -LogFile $log)
    $Metrics.Compared++
    $ComparedKeys.Add([string]$Folder.StateKey)
    if ($Resync) { $Metrics.Resynced++ }
    $result = Invoke-Rclone @activityArgs -Arguments $bisyncArgs
    $Metrics.Bytes += [long]$result.Bytes
    @{ Result = $result; Log = $log }
}

function Invoke-FirstRegionReconcile {
    # The caller holds the mirror lock and has checked both root markers.
    param([hashtable]$Config, [hashtable]$Folder, [string]$FilterPath, [hashtable]$Index, $Searched,
        [hashtable]$Context, [string]$Label, [hashtable]$MarkerRecovery, $State, [object[]]$Regions)
    $dirs = @(Get-RegionDirectories -Region $Folder -FilterFile $FilterPath)
    if ($MarkerRecovery) {
        $pending = Restore-ListedLocalMarkers $MarkerRecovery @(@{ Region = $Folder; Directories = $dirs })
        if ($pending.ContainsKey([string]$Folder.StateKey)) {
            return @{ Deferred = $true; Kind = 'marker-recovery-deferred'; Reason = 'A missing marker could not be checked safely.' }
        }
    }
    $movedRoot = 0
    $id = ([string]$Folder.Id).ToLowerInvariant()
    if ($id -and $Index.ContainsKey($id) -and $Index[$id].Path -ine $Folder.Local) {
        $log = New-RunLogFile -Context $Context -Label 'first-root-relocation'
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($log))
        $move = Get-FirstRootRelocation -Config $Config -Region $Folder -Index $Index -LogFile $log
        if ($null -ne $move) {
            # Both enclosing regions have stale listings. Leave their guarded merges for the next full run.
            $owners = @(
                Get-RegionForPath -Regions $Regions -Path $move.FromPath
                Get-RegionForPath -Regions $Regions -Path ([IO.Path]::GetDirectoryName($move.ToPath))
            ) | Where-Object { $_ -and $_.StateKey -ine $Folder.StateKey }
            foreach ($owner in $owners) {
                $key = [string]$owner.StateKey
                if (-not $State.Pairs.ContainsKey($key)) { $State.Pairs[$key] = @{} }
                $State.Pairs[$key]['ResyncPending'] = $true
                $State.Pairs[$key]['GuardedResync'] = $true
            }
            if (@($owners).Count -gt 0) { Save-MirrorState -StateDir $Config.StateDir -State $State }

            if (-not $move.AlreadyMoved) {
                $movedIndex = $Index.Clone()
                $result = Invoke-ReconcileMoves -Config $Config -Plan @{ Moves = @($move) } -Index $movedIndex -LogFile $log
                if ($result.Moved.Count -ne 1) {
                    return @{ Deferred = $true; Kind = 'move-deferred'; Reason = 'The existing PikPak copy could not be moved safely. This folder will be checked in a full sync.' }
                }
                $movedRoot = 1
            }
            Move-ReconcileIndexPlaces -Index $Index -FromPath $move.FromPath -FromFlags $move.FromFlags `
                -ToPath $move.ToPath -ToFlags $move.ToFlags
            Save-IdIndex -Config $Config -Index $Index
        }
    }
    $target = Resolve-TargetDirectoryIds -Config $Config -Region $Folder -Directories $dirs -Index $Index -Searched $Searched
    $target.MovedCount = $movedRoot
    if ($target.Deferred) {
        $issue = @($target.Problems | Where-Object { $_ } | Select-Object -First 1)
        if ($issue.Count -gt 0) {
            $target.Kind = [string]$issue[0].Kind
            $target.Reason = [string]$issue[0].Message
        }
        return $target
    }
    # Keep locally minted IDs and new config-pinned markers known across a later refusal or budget stop.
    # A pin whose marker already existed could only reach here if it was already known or settled by the resolver.
    $new = @($target.Dirs | Where-Object { $_.New -and -not $Index.ContainsKey([string]$_.Id) })
    foreach ($d in $new) { $null = $Searched.Add([string]$d.Id) }
    if ($new.Count -gt 0) { Save-IdSearched -Config $Config -Searched $Searched }
    if (@($target.Moves).Count -gt 0) {
        $log = New-RunLogFile -Context $Context -Label ('first-moves-' + $Label)
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($log))
        try {
            $moves = Invoke-ReconcileMoves -Config $Config -Plan $target -Index $Index -LogFile $log `
                -LogAsId:(Test-FolderLogEncrypted -Folder $Folder)
        }
        finally {
            # Moves can change the index even if later moves fail. Record their actual locations before any retry.
            Save-IdIndex -Config $Config -Index $Index
        }
        $target.MovedCount += @($moves.Moved).Count
        if (@($moves.Failed).Count -gt 0 -or @($moves.Deferred).Count -gt 0) {
            $target.Deferred = $true
            $target.Kind = 'move-deferred'
            $target.Reason = 'A move in PikPak could not finish. This folder will be checked in a full sync.'
        }
    }
    $target
}

function Invoke-MirrorRun {
    [CmdletBinding()]
    # -OnlyFolders: when not empty, only the folders whose StateKey is listed (case-insensitive) are synced; the
    # others are not attempted (their state and notification memory stay as they are), and the prune (6.) and
    # success bookkeeping (8.) are left to the next full run. -ExpandMoves requires a valid selection.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][datetime]$Now, [string[]]$ForceResync = @(),
        [string[]]$OnlyFolders = @(), [ValidateSet('repair', 'convert', 'changes')][string]$Scope, [switch]$ExpandMoves,
        [ValidateSet('full', 'first')][string]$Mode = 'full', [string]$FirstConfigPath)

    $runTime = [Diagnostics.Stopwatch]::StartNew()
    $ran = New-Object System.Collections.Generic.List[string]
    $only = @(@($OnlyFolders) | Where-Object { -not [string]::IsNullOrEmpty([string]$_) } | ForEach-Object { [string]$_ })
    $first = $Mode -eq 'first'
    if ($first) {
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $only = @($only | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $seen.Add($_) })
        if ($only.Count -eq 0) { throw 'First sync requires at least one folder key.' }
        if ($Scope -or $ExpandMoves -or @($ForceResync | Where-Object { $_ }).Count -gt 0) { throw 'First sync cannot be combined with repair, conversion or ordinary targeting.' }
    }
    $targetedRun = $ExpandMoves -or $Scope -eq 'changes'
    $partial = $targetedRun -or $only.Count -gt 0
    $scopeName = 'all'
    if ($first) { $scopeName = 'first' }
    elseif ($Scope) { $scopeName = $Scope }
    elseif ($partial) { $scopeName = 'some' }
    $metrics = @{
        Scope = $scopeName; Regions = 0; Selected = 0; ReconcileListed = 0; ReconcileDirs = 0
        ReconcileMs = 0; ReconcileListMs = 0; ReconcileIdSearchMs = 0; IdSearchIds = 0
        MovesMade = 0; Expanded = 0; Compared = 0; ComparedKeys = [string[]]@()
        Resynced = 0; Bytes = [long]0; RunMs = 0
    }
    $comparedKeys = New-Object 'System.Collections.Generic.List[string]'
    $inventorySignatures = @{}
    $skipped = New-Object System.Collections.Generic.List[string]
    $errors = New-Object System.Collections.Generic.List[string]
    $title = $script:MirrorToastTitle
    $issues = New-Object System.Collections.Generic.List[object]
    # Pair = the folder's Name; Private tells an encrypted folder from a synced folder of the same Name.
    $addIssue = { param($Pair, $Kind, $Message, $Log, $Private) $issues.Add(@{ Pair = $Pair; Kind = $Kind; Message = $Message; Log = $Log; Private = [bool]$Private }) }
    $monthPaused = $false
    $dayPaused = $false
    # Moved: folders moved in PikPak by the reconcile pass (5.) to match the PC.
    $movedCount = 0
    # OldCopies: what step 5b did (Invoke-PendingOldCopyDeletes: @{ Deleted; Waiting; Dropped }), $null when it did not run.
    $oldCopies = $null
    $completedRegionPass = $false
    $skipReasons = @{}
    $result = {
        $metrics.RunMs = $runTime.ElapsedMilliseconds
        $metrics.ComparedKeys = $comparedKeys.ToArray()
        $out = [ordered]@{ Ran = $ran.ToArray(); Skipped = $skipped.ToArray(); Errors = $errors.ToArray(); Moved = $movedCount
            OldCopies = $oldCopies; Metrics = $metrics; InventorySignatures = $inventorySignatures
            CompletedRegionPass = $completedRegionPass }
        if ($first) { $out['SkipReasons'] = $skipReasons }
        [pscustomobject]$out
    }
    # Notification memory: keys raised in this run, folders attempted, and global checks passed (see 9.).
    $raised = New-Object 'System.Collections.Generic.HashSet[string]'
    $attempted = New-Object 'System.Collections.Generic.HashSet[string]'
    $passedGlobal = New-Object 'System.Collections.Generic.HashSet[string]'
    $crashed = $false
    $notify = {
        # The key may be finer than the issue Kind (KeyKind), so a different failure is not silenced by an earlier one.
        # A folder's issue whose text may name an encrypted folder (the folder is encrypted or inside one, or
        # -Encrypted: the issue touches one) is logged as '<Get-FolderLogName>: <kind>' only; the toast keeps the text.
        param($Folder, $Kind, $Message, $KeyKind, $Encrypted)
        if ([string]::IsNullOrEmpty($KeyKind)) { $KeyKind = $Kind }
        $key = '{0}|{1}' -f $Folder, $KeyKind
        $null = $raised.Add($key)
        $logMsg = $null
        if ([string]$Folder -ne 'global') {
            $fo = $null
            foreach ($rg in @($regions)) { if ($null -ne $rg -and [string]$rg.StateKey -ieq [string]$Folder) { $fo = $rg; break } }
            if ($null -ne $fo -and ([bool]$Encrypted -or (Test-FolderLogEncrypted -Folder $fo))) { $logMsg = '{0}: {1}' -f (Get-FolderLogName -Folder $fo), $Kind }
            elseif ($null -eq $fo -and [bool]$Encrypted) { $logMsg = 'encrypted folder: {0}' -f $Kind }
        }
        Send-RunIssueToast -State $state -Config $Config -Now $Now -Key $key -Message $Message -LogMessage $logMsg
    }

    # 1. Lock.
    $lock = Enter-MirrorLock -StateDir $Config.StateDir
    if ($null -eq $lock) { $skipped.Add('locked'); return (& $result) }

    $runStatus = $null
    $activity = $null
    $runTokens = @{}
    $state = $null
    $index = $null
    $searched = $null
    $stopped = $false
    try {
        if ($targetedRun -and ($only.Count -eq 0 -or @($OnlyFolders | Where-Object { [string]::IsNullOrWhiteSpace($_) }).Count -gt 0)) {
            $skipped.Add('target-unavailable')
            return (& $result)
        }
        if ($first -and $FirstConfigPath) {
            $current = Get-MirrorConfig -Path $FirstConfigPath
            if ([string]$current.StateDir -ine [string]$Config.StateDir) { throw 'Sync settings changed before the run. Try again.' }
            $Config = $current
        }
        $runStatus = New-RunStatus -Started $Now -Scope $scopeName
        $null = Write-RunStatus -StateDir $Config.StateDir -Snapshot $runStatus
        if ($null -ne $runStatus) {
            $activity = New-ActivityJournal -StateDir $Config.StateDir -RunId $runStatus.RunId -Started $runStatus.Started
        }
        # A *.lck left in the bisync workdir is from an interrupted run: we hold the only lock.
        if (-not $first) { $null = Clear-StaleBisyncLocks -Config $Config }
        # 2. State and config validation.
        $state = Get-MirrorState -StateDir $Config.StateDir
        $cfgErrors = @(Test-MirrorConfig -Config $Config)
        if ($cfgErrors.Count -gt 0) {
            # One toast for all config errors: they share the key global|config-invalid.
            # The key carries a hash of the error set: a changed error notifies again, an unchanged one once a day.
            $cfgKey = 'config-invalid|' + (Get-TextHash -Lines @($cfgErrors | ForEach-Object { [string]$_ }))
            & $notify 'global' 'config-invalid' (@($cfgErrors | ForEach-Object { 'Config error: ' + $_ }) -join "`n") $cfgKey
            foreach ($e in $cfgErrors) {
                $errors.Add('config: ' + $e)
                & $addIssue $null 'config-invalid' $e $null
            }
            return (& $result)
        }
        $null = $passedGlobal.Add('config-invalid')

        # 3. Private paths must be confirmed.
        if ($state.PrivateConfirmedHash -ne (Get-PrivatePathsHash -Config $Config)) {
            $msg = 'Encrypted folders not confirmed {0} run Confirm-PrivatePaths.ps1' -f [char]0x2013
            & $notify 'global' 'private-unconfirmed' $msg
            $errors.Add($msg)
            & $addIssue $null 'private-unconfirmed' $msg $null
            return (& $result)
        }
        $null = $passedGlobal.Add('private-unconfirmed')

        # 4. Budget.
        $left = Get-BudgetLeft -State $state -Config $Config -Now $Now
        $pause = Get-BudgetPause -State $state -Config $Config -Now $Now
        if ($left.Month -le 0) {
            if (-not $state.BudgetPauseNotified) {
                Send-MirrorToast -Title $title -Message 'Monthly PikPak transfer budget used up; syncing paused until next month.' -Config $Config
                $state.BudgetPauseNotified = $true
            }
            $skipped.Add('budget')
            $monthPaused = $true
            return (& $result)
        }
        if ($pause -eq 'month') {
            # A run was stopped by the monthly limit: the rest of the month is paused, quietly (no toast).
            Write-MirrorLog -Config $Config -Message 'this month''s transfer budget is used up; syncing continues next month'
            $skipped.Add('budget')
            $monthPaused = $true
            return (& $result)
        }
        if ($pause -eq 'day') {
            # Today's share is used up (or a run was stopped by it; rclone stops before the limit, so bytes left
            # stay above 0): wait quietly for tomorrow (no toast, not a failure, not a success).
            Write-MirrorLog -Config $Config -Message "today's transfer budget is used up; syncing continues tomorrow"
            $skipped.Add('budget')
            $dayPaused = $true
            return (& $result)
        }
        $remaining = [long](Get-RunBudget -State $state -Config $Config -Now $Now)

        $ctx = @{ StateDir = $Config.StateDir; Now = $Now; LogCounter = 0 }

        # Layout gate: a config without Layout 'tree' is still on the older flat PikPak layout; syncing it with tree
        # places would upload everything again. Nothing is synced until the app has reorganised PikPak. Not a
        # failure (like a missing folder), but not a success either: the run is recorded as 'migration-needed'
        # (Result), LastSuccess is left alone, and the stale-success warning is raised here (this return skips the
        # success bookkeeping of step 8), so an install that stays gated is still told it has not synced.
        if ([string]$Config['Layout'] -cne 'tree') {
            $msg = 'PikPak needs to be reorganised for the new folder tree. Open PikPak Sync to start it.'
            & $notify 'global' 'layout-migration-needed' $msg
            $skipped.Add('layout')
            & $addIssue $null 'layout-migration-needed' $msg $null
            if (-not $partial) {
                if (Test-StaleSuccess -State $state -Config $Config -Now $Now) {
                    & $notify 'global' 'stale' ('No successful sync for {0}+ days' -f $Config.StaleRunDays)
                }
                $null = $passedGlobal.Add('stale')
            }
            return (& $result)
        }
        $null = $passedGlobal.Add('layout-migration-needed')

        # 5. One bisync loop over the sync regions (Get-SyncRegions: region roots only, each with its excludes;
        #    stopped entries and same-kind nested entries are part of an enclosing region, never synced alone).
        #    Order: the seeded regions, then the ones not seeded yet (a first upload, or one cut off by the
        #    budget), each in Get-SyncRegions order (TopPriority, top-level name, depth). A long seed so never
        #    holds back a region that is already in sync. An encrypted region is a synced folder whose PikPak side
        #    is the crypt remote: same flags, sentinel, resync, safety stops and state, under its own StateKey.
        # -AllFolders of the ID check: every configured entry that can sync, paused ones too (a duplicate Id is checked
        # against all of them). A stopped entry never syncs, so a stopped copy with the same Id holds nothing back;
        # two entries that can sync and share an Id are still both refused.
        $configured = @(Get-SyncFolders -Config $Config)
        $all = @($configured | Where-Object { -not $_.Stopped })
        $regions = @(Get-SyncRegions -Config $Config)
        $metrics.Regions = $regions.Count
        if ($targetedRun) {
            $activeKeys = @($regions | Where-Object { -not $_.Paused -and -not $_.Stopped } | ForEach-Object StateKey)
            if (@($only | Where-Object { $_ -notin $activeKeys }).Count -gt 0) {
                $skipped.Add('target-unavailable')
                return (& $result)
            }
        }
        $marker = Set-RegionEncryptedMarker -Config $Config -Regions $regions -Cached ([string]$state.EncryptedMarkerName)
        if (-not $first -and -not [string]::IsNullOrEmpty([string]$marker)) { $state.EncryptedMarkerName = [string]$marker }
        $isSeeded = {
            param($f)
            $e = $state.Pairs[$f.StateKey]
            ($null -ne $e) -and [bool]$e['Seeded']
        }
        $folders = @(@($regions | Where-Object { & $isSeeded $_ }) + @($regions | Where-Object { -not (& $isSeeded $_) }))
        # StateKey -> the filter file each region was synced with in this run (5b)
        $usedFilters = @{}
        if ($partial) {
            $folders = @($folders | Where-Object { $k = [string]$_.StateKey; @($only | Where-Object { $_ -ieq $k }).Count -gt 0 })
        }
        if ($first) {
            $folders = @($folders | Where-Object {
                $p = $state.Pairs[$_.StateKey]
                -not $_.Paused -and ($null -eq $p -or -not $p['Seeded'] -or $p['ResyncPending'] -or $p['GuardedResync'])
            })
            $eligible = @($folders | ForEach-Object StateKey)
            foreach ($key in $only) {
                if ($eligible -notcontains $key) {
                    $skipped.Add($key)
                    $skipReasons[$key] = 'The folder is no longer an eligible region waiting for first sync.'
                }
            }
            if ($folders.Count -eq 0) { return (& $result) }
        }
        $metrics.Selected = @($folders | Where-Object { -not $_.Paused }).Count
        if ($null -ne $runStatus) {
            try {
                $runStatus.Order = [string[]]@($folders | Where-Object { -not $_.Paused } | ForEach-Object {
                    $token = Get-RunFolderToken -Kind $_.Kind -Name $_.Name
                    $runTokens[[string]$_.StateKey] = $token
                    $token
                })
                $runStatus.Phase = 'reconciling'
                $null = Write-RunStatus -StateDir $Config.StateDir -Snapshot $runStatus
                foreach ($folder in $folders) {
                    Register-ActivityFolder $activity $runTokens[[string]$folder.StateKey] $folder.Name (Test-FolderLogEncrypted -Folder $folder)
                }
                Save-ActivityJournal $activity -Force
            }
            catch {
                # Token generation is for reporting only.
                Clear-RunStatus -StateDir $Config.StateDir -Snapshot $runStatus
                $runStatus = $null
                $runTokens = @{}
            }
        }
        # Reconcile first (Invoke-RunReconcile): every directory gets its ID file, folders moved on the PC are moved
        # in PikPak too (server side, before any bisync), and the regions it could not settle are skipped this run
        # (Skips). It lists every region with a place whose PC folder is there and passes the read-only ID check
        # (Test-FolderIdReadOnly, before anything is written: a folder that fails it is reported by the loop below
        # with that issue), paused and (in a run of some folders) unselected ones too, so a folder moved into one of
        # them is seen; only the selected regions that are not paused sync, and a move into a region that does not
        # sync is held back with its source region. A region a move touched gets ResyncPending in its state right
        # away (kept until a bisync of it succeeds, so a skip or a budget stop cannot lose it). After a region's
        # bisync succeeds its directories go into the ID index.
        $index = Get-IdIndex -Config $Config
        $recovery = New-MarkerRecoveryContext $Config $state $index $configured $folders
        $searched = Get-IdSearched -Config $Config
        $idProblems = @{}
        $rec = @{ Skips = @{}; Filters = @{}; Dirs = @{} }
        foreach ($rg in $folders) {
            if ($rg.StateKey -notin $recovery.Selected -or -not $rg.RemotePath) { continue }
            $recovered = $false
            try { $recovered = Resume-HeldMarkerRecoveries $recovery $rg }
            catch {
                try { Write-MirrorLog -Config $Config -Message ('Pending marker recovery deferred ({0}).' -f $_.Exception.GetType().Name) } catch { }
            }
            if (-not $recovered) {
                $idProblems[[string]$rg.StateKey] = @{
                    Kind = 'marker-recovery-deferred'; Message = 'A missing marker could not be checked safely.'
                }
            }
        }
        if (-not $first) {
            $toReconcile = New-Object System.Collections.Generic.List[object]
            foreach ($rg in $regions) {
                if ($idProblems.ContainsKey([string]$rg.StateKey)) { continue }
                if (-not [string]::IsNullOrEmpty([string]$rg.CryptError) -or -not [string]::IsNullOrEmpty([string]$rg.PlaceError)) { continue }
                if (-not (Test-Path -LiteralPath $rg.Local -PathType Container)) { continue }
                if (-not [string]::IsNullOrEmpty([string]$rg.Id)) {
                    $rps = $state.Pairs[[string]$rg.StateKey]
                    if ($null -eq $rps) { $rps = @{} }
                    $idp = Test-FolderIdReadOnly -Folder $rg -PairState $rps -AllFolders $all
                    if ($idp.Kind -eq 'folder-marker-missing') {
                        Restore-LocalRootMarker $recovery $rg
                        $idp = Test-FolderIdReadOnly -Folder $rg -PairState $rps -AllFolders $all
                    }
                    if ($null -ne $idp) { $idProblems[[string]$rg.StateKey] = $idp; continue }
                }
                $toReconcile.Add($rg)
            }
            $selected = $null
            if ($partial) { $selected = [string[]]@($folders | ForEach-Object { [string]$_.StateKey }) }
            $recTime = [Diagnostics.Stopwatch]::StartNew()
            try {
                $reconcileArgs = @{}
                if ($ExpandMoves) { $reconcileArgs.ExpandSelected = $true }
                $rec = Invoke-RunReconcile -Config $Config -Regions $toReconcile.ToArray() -AllRegions $regions -Index $index -Searched $searched -Context $ctx -Selected $selected -MarkerRecovery $recovery @reconcileArgs
            }
            finally { $metrics.ReconcileMs = $recTime.ElapsedMilliseconds }
            if ($null -ne $rec.Metrics) {
                $metrics.ReconcileListed = $rec.Metrics.Listed
                $metrics.ReconcileDirs = $rec.Metrics.Dirs
                $metrics.ReconcileListMs = [long]$rec.Metrics.ListMs
                $metrics.ReconcileIdSearchMs = [long]$rec.Metrics.IdSearchMs
                $metrics.IdSearchIds = $rec.Metrics.IdSearchIds
                $metrics.MovesMade = [int]$rec.Metrics.MovesMade
                $metrics.Expanded = [int]$rec.Metrics.Expanded
            }
            if ($ExpandMoves -and $rec.Added) {
                $partners = @($regions | Where-Object { $_.StateKey -in $rec.Added })
                $folders += $partners
                $only += $rec.Added
                $metrics.Selected += $partners.Count
                if ($null -ne $runStatus) {
                    try {
                        foreach ($partner in $partners) {
                            $token = Get-RunFolderToken -Kind $partner.Kind -Name $partner.Name
                            $runTokens[[string]$partner.StateKey] = $token
                            $runStatus.Order += $token
                            Register-ActivityFolder $activity $token $partner.Name (Test-FolderLogEncrypted -Folder $partner)
                        }
                        Save-ActivityJournal $activity -Force
                    }
                    catch { }
                }
            }
            foreach ($fk in @($rec.Forced)) {
                $fps = $state.Pairs[[string]$fk]
                # (No state entry: never synced, so it resyncs anyway.)
                if ($null -ne $fps) { $fps['ResyncPending'] = $true }
            }
            if ([int]$rec.Moved -gt 0) {
                $movedCount = [int]$rec.Moved
                $msg = 'Moved {0} folder(s) in PikPak to match your PC.' -f $movedCount
                Write-MirrorLog -Config $Config -Message $msg
                Send-MirrorToast -Title $title -Message $msg -Config $Config
            }
        }
        if ($null -ne $runStatus) {
            $runStatus.Phase = 'syncing'
            $null = Write-RunStatus -StateDir $Config.StateDir -Snapshot $runStatus
        }
        foreach ($folder in $folders) {
            if ($stopped) { break }
            $key = [string]$folder.StateKey
            $name = [string]$folder.Name
            $isPrivate = ($folder.Kind -eq 'private')
            $labelName = $name
            if ($isPrivate) { $labelName = 'private-' + $name }
            # A paused folder is not attempted at all: no issue, no notification, its memory stays as it is.
            if ($folder.Paused) { continue }
            $token = $runTokens[$key]
            # Its PikPak place needs encrypted names that could not be had: nothing is synced (never bisync with an
            # empty path).
            if (-not [string]::IsNullOrEmpty([string]$folder.CryptError)) {
                $null = $attempted.Add($key)
                $msg = [string]$folder.CryptError
                & $notify $key 'crypt-names-failed' $msg
                $skipped.Add($key)
                & $addIssue $name 'crypt-names-failed' $msg $null $isPrivate
                Complete-RunFolder -StateDir $Config.StateDir -Snapshot $runStatus -Token $token -Outcome 'failed'
                Complete-ActivityFolder $activity $token 'failed' $msg
                continue
            }
            # It has no place in PikPak at all (an encrypted folder at a drive root): nothing is synced.
            if (-not [string]::IsNullOrEmpty([string]$folder.PlaceError)) {
                $null = $attempted.Add($key)
                $msg = [string]$folder.PlaceError
                & $notify $key 'place-invalid' $msg
                $skipped.Add($key)
                & $addIssue $name 'place-invalid' $msg $null $isPrivate
                Complete-RunFolder -StateDir $Config.StateDir -Snapshot $runStatus -Token $token -Outcome 'failed'
                Complete-ActivityFolder $activity $token 'failed' $msg
                continue
            }
            if (-not (Test-Path -LiteralPath $folder.Local -PathType Container)) {
                $null = $attempted.Add($key)
                if ($isPrivate) { $msg = 'Encrypted folder missing, skipped: ' + $folder.Local }
                else { $msg = 'Folder missing, skipped: {0} ({1})' -f $name, $folder.Local }
                & $notify $key 'folder-missing' $msg
                $skipped.Add($key)
                & $addIssue $name 'folder-missing' $msg $null $isPrivate
                Complete-RunFolder -StateDir $Config.StateDir -Snapshot $runStatus -Token $token -Outcome 'skipped'
                Complete-ActivityFolder $activity $token 'skipped' $msg
                continue
            }
            # The folder at its path is not (or may not be) the one that was set up (Test-FolderIdReadOnly, checked
            # before the reconcile pass, which therefore left it alone): nothing is synced or deleted on either side.
            if ($idProblems.ContainsKey($key)) {
                $null = $attempted.Add($key)
                $problem = $idProblems[$key]
                & $notify $key $problem.Kind $problem.Message
                $errors.Add($problem.Message)
                & $addIssue $name $problem.Kind $problem.Message $null $isPrivate
                Complete-RunFolder -StateDir $Config.StateDir -Snapshot $runStatus -Token $token -Outcome 'failed'
                Complete-ActivityFolder $activity $token 'failed' $problem.Message
                continue
            }
            # The reconcile pass could not settle it (a listing, ID, search or move problem): no bisync this run, its
            # state stays as it is.
            if ($rec.Skips.ContainsKey($key)) {
                $null = $attempted.Add($key)
                $s = $rec.Skips[$key]
                & $notify $key $s.Kind $s.Message $null ([bool]$s.Encrypted)
                $skipped.Add($key)
                if ($s.Kind -ne 'crypt-names-failed') {
                    if ([string]::IsNullOrEmpty([string]$s.Log)) { $errors.Add([string]$s.Message) }
                    else { $errors.Add(('{0} ({1})' -f $s.Message, $s.Log)) }
                }
                & $addIssue $name $s.Kind $s.Message $s.Log $isPrivate
                Complete-RunFolder -StateDir $Config.StateDir -Snapshot $runStatus -Token $token -Outcome 'failed'
                Complete-ActivityFolder $activity $token 'failed' $s.Message
                continue
            }
            if ($remaining -le 0) { $stopped = $true; break }
            $folderOutcome = 'failed'
            $msg = $null
            if ($token) {
                $runStatus.Current = $token
                $null = Write-RunStatus -StateDir $Config.StateDir -Snapshot $runStatus
            }
            $null = $attempted.Add($key)
            $ps = $null
            $targetRec = $null
            try {
                $hasId = -not [string]::IsNullOrEmpty([string]$folder.Id)
                if ($first -and $hasId) {
                    $prior = $state.Pairs[$key]
                    if ($null -eq $prior) { $prior = @{} }
                    $problem = Test-FolderIdReadOnly -Folder $folder -PairState $prior -AllFolders $all
                    if ($problem.Kind -eq 'folder-marker-missing') {
                        Restore-LocalRootMarker $recovery $folder
                        $problem = Test-FolderIdReadOnly -Folder $folder -PairState $prior -AllFolders $all
                    }
                    if ($null -eq $problem) {
                        $mlog = New-RunLogFile -Context $ctx -Label ('marker-' + $labelName)
                        $problem = Test-RemoteFolderIdBeforeSync -Folder $folder -LogFile $mlog
                    }
                    if ($null -ne $problem) {
                        $msg = $problem.Message
                        & $notify $key $problem.Kind $msg
                        $errors.Add($msg)
                        & $addIssue $name $problem.Kind $msg $null $isPrivate
                        continue
                    }
                }
                # First, before any state is touched: a folder whose filter rules cannot be complete (encrypted
                # names missing for an excluded encrypted folder) throws crypt-names-failed and is skipped below.
                # (Written by the reconcile pass already; the listing used it.)
                if ($rec.Filters.ContainsKey($key)) { $filter = $rec.Filters[$key] }
                else { $filter = Update-FolderFilterFile -Config $Config -Folder $folder }
                # the filter file this region is synced with (5b measures its old copy check with the same one)
                $usedFilters[$key] = [string]$filter.Path
                $ps = $state.Pairs[$key]
                if ($null -eq $ps) { $ps = @{ Seeded = $false; FilterHash = $null; Identity = $null; LastExit = $null; LastRun = $null }; $state.Pairs[$key] = $ps }
                # The folder ID (an entry without Id skips this, as before): is the folder at this path still the
                # one that was set up? If not, nothing is synced or deleted on either side.
                if ($first) {
                    if ($ps['ResyncPending'] -ne $true -or $ps['GuardedResync'] -ne $true) {
                        $ps['ResyncPending'] = $true
                        $ps['GuardedResync'] = $true
                        Save-MirrorState -StateDir $Config.StateDir -State $state
                    }
                    $targetRec = Invoke-FirstRegionReconcile -Config $Config -Folder $folder -FilterPath $filter.Path `
                        -Index $index -Searched $searched -Context $ctx -Label $labelName -MarkerRecovery $recovery -State $state -Regions $regions
                    $movedCount += [int]$targetRec.MovedCount
                    if ($targetRec.Deferred) {
                        $msg = '{0}: {1}' -f $name, $targetRec.Reason
                        & $notify $key $targetRec.Kind $msg
                        $errors.Add($msg)
                        $skipped.Add($key)
                        & $addIssue $name $targetRec.Kind $msg $null $isPrivate
                        continue
                    }
                }
                if ($hasId) {
                    $problem = Test-FolderIdBeforeSync -Folder $folder -PairState $ps -AllFolders $all -Now $Now
                    if ($null -ne $problem) {
                        $msg = $problem.Message
                        & $notify $key $problem.Kind $problem.Message
                        $errors.Add($problem.Message)
                        & $addIssue $name $problem.Kind $problem.Message $null $isPrivate
                        continue
                    }
                }
                $seeded = [bool]$ps['Seeded']
                $identity = Get-FolderIdentity -Folder $folder
                # A missing identity (state from before identities existed) is adopted silently on the next success.
                $identityChanged = (-not [string]::IsNullOrEmpty([string]$ps['Identity'])) -and ($ps['Identity'] -ne $identity)
                $forced = @(@($ForceResync) | Where-Object { $_ -and ([string]$_ -ieq $key) }).Count -gt 0
                # A folder moved in PikPak into or out of it (this run or an earlier one): its bisync listings no
                # longer describe either side.
                if ([bool]$ps['ResyncPending'] -or $ps['GuardedResync'] -eq $true) { $forced = $true }
                $resync = (-not $seeded) -or ($ps['FilterHash'] -ne $filter.Hash) -or $identityChanged -or $forced
                $remotePath = [string]$folder.RemotePath
                # AcceptRemoteId: the owner chose "Use this folder anyway", so this resync (path1 wins) overwrites the
                # PikPak ID file with the PC one. Skipped once; cleared after the bisync unless a budget stop cut it off.
                $acceptRemote = [bool]$ps['AcceptRemoteId']
                if (-not $first -and $resync -and $hasId -and $acceptRemote) {
                    Write-MirrorLog -Config $Config -Message ('{0}: PikPak ID check skipped once (Use this folder anyway)' -f (Get-FolderLogName -Folder $folder))
                }
                if (-not $first -and $resync -and $hasId -and -not $acceptRemote) {
                    # A resync merges both sides: the PikPak place must not hold another folder's copy. A normal
                    # run does not read it (a changed remote marker is a change bisync sees anyway).
                    $mlog = New-RunLogFile -Context $ctx -Label ('marker-' + $labelName)
                    $problem = Test-RemoteFolderIdBeforeSync -Folder $folder -LogFile $mlog
                    if ($null -ne $problem) {
                        $msg = $problem.Message
                        $ilog = $null
                        $emsg = $problem.Message
                        if ($problem.Kind -eq 'other') { $ilog = $mlog; $emsg = '{0} ({1})' -f $problem.Message, $mlog }
                        & $notify $key $problem.Kind $problem.Message $problem.KeyKind
                        $errors.Add($emsg)
                        & $addIssue $name $problem.Kind $problem.Message $ilog $isPrivate
                        continue
                    }
                }
                # Each change toasts once (NotifiedIdentity/NotifiedFilterHash), not again on every run until the
                # resync succeeds, which can take several nights of budget stops.
                if ($identityChanged -and $ps['NotifiedIdentity'] -ne $identity) {
                    Send-MirrorToast -Title $title -Message ('{0} folder mapping changed: resyncing' -f $name) -Config $Config -LogMessage ('{0} folder mapping changed: resyncing' -f (Get-FolderLogName -Folder $folder))
                    $ps['NotifiedIdentity'] = $identity
                }
                # Plain copies only exist on the plain remote: the warning is for pairs. An encrypted folder's
                # filters change only with the global rules, which just resyncs it.
                # The advice is only right when a folder BECAME encrypted (an encrypted folder's exclusion was added;
                # a paused or stopped nested plain folder's exclusion does not count). When encryption was removed
                # from a folder (an exclusion went away) its plain copy is the one just uploaded on purpose, so no
                # toast. The excludes of the last good run are kept as text in FilterExcludes; when unknown (state
                # from before this existed) the toast stays, as it always was.
                if (-not $isPrivate -and $seeded -and $ps['FilterHash'] -ne $filter.Hash -and $ps['NotifiedFilterHash'] -ne $filter.Hash) {
                    $added = $true
                    if ($null -ne $ps['FilterExcludes']) {
                        $before = @(([string]$ps['FilterExcludes']) -split "`n" | Where-Object { $_ })
                        $added = (@(@($filter.EncryptedExcludes) | Where-Object { $_ -and $before -notcontains $_ }).Count -gt 0)
                    }
                    if ($added) {
                        $msg = 'Filters changed for {0}: delete any plain copy of newly encrypted folders under {1}' -f $name, $remotePath
                        $fLog = $null
                        if (Test-FolderLogEncrypted -Folder $folder) { $fLog = 'Filters changed for {0}: delete any plain copy of newly encrypted folders' -f (Get-FolderLogName -Folder $folder) }
                        Send-MirrorToast -Title $title -Message $msg -Config $Config -LogMessage $fLog
                    }
                    $ps['NotifiedFilterHash'] = $filter.Hash
                }
                if ($first) {
                    $session = Get-FolderSessionName -Config $Config -Folder $folder
                    $null = Clear-StaleBisyncLocks -Config $Config -Session $session
                }
                $sync = Invoke-RegionSync -Config $Config -Folder $folder -FilterFile $filter.Path -PairState $ps -Now $Now `
                    -BudgetBytes $remaining -Resync $resync -Context $ctx -Label $labelName -Activity $activity -Token $token -Metrics $metrics -ComparedKeys $comparedKeys
                if ($sync.GuardProblem) {
                    $msg = '{0}: the merge is waiting. {1}' -f $name, $sync.GuardProblem
                    & $notify $key 'first-sync-collisions' $msg
                    $errors.Add($msg)
                    & $addIssue $name 'first-sync-collisions' $msg $null $isPrivate
                    continue
                }
                $log = $sync.Log
                $r = $sync.Result
                if ($sync.SentinelFailed) {
                    $ps['LastSuccess'] = Get-PairLastSuccess -Pair $ps
                    $ps['LastOutcome'] = 'failed'
                    $ps['LastExit'] = $r.ExitCode; $ps['LastRun'] = $Now.ToString('o')
                    $msg = '{0}: creating remote RCLONE_TEST failed (exit {1}), see {2}' -f $name, $r.ExitCode, $log
                    & $notify $key 'sentinel-failed' $msg
                    $errors.Add($msg)
                    & $addIssue $name 'sentinel-failed' $msg $log $isPrivate
                    continue
                }
                if ($r.ExitCode -eq 0) {
                    $folderOutcome = 'synced'
                    $ps['LastSuccess'] = [datetime]::Now.ToString('o')
                }
                else {
                    $ps['LastSuccess'] = Get-PairLastSuccess -Pair $ps
                    if ($ps['Seeded'] -and -not $ps['LastSuccess']) { $ps['EverSynced'] = $true }
                    if ($r.ExitCode -eq 8 -or $r.BudgetHit) { $folderOutcome = 'budget-cut' }
                }
                $ps['LastOutcome'] = $folderOutcome
                Add-TransferredBytes -State $state -Bytes $r.Bytes -Now $Now
                if ($remaining -ne [long]::MaxValue) { $remaining -= [long]$r.Bytes }   # MaxValue: no limit
                $ps['LastExit'] = $r.ExitCode
                $ps['LastRun'] = $Now.ToString('o')
                if ($ps.ContainsKey('AcceptRemoteId') -and -not ($r.ExitCode -eq 8 -or $r.BudgetHit)) { $ps.Remove('AcceptRemoteId') }
                if ($r.ExitCode -eq 0) {
                    if (-not $resync -and $rec.Dirs.ContainsKey($key)) {
                        try { Restore-CloudMarkerCopies $recovery $folder $rec.Dirs[$key] $log $Now $filter.Hash }
                        catch {
                            try { Write-MirrorLog -Config $Config -Message ('Cloud marker recovery deferred ({0}).' -f $_.Exception.GetType().Name) } catch { }
                        }
                        if ($ps['MarkerRecovery']) {
                            try {
                                Invoke-QueueUpdate -StateDir $Config.StateDir -Action {
                                    param($queue)
                                    Add-TargetWork -Queue $queue -StateKey $key -Source recheck -Now ([datetime]::Now)
                                }
                            }
                            catch {
                                # The concrete retry remains in pair state for the next eligible sync.
                                try { Write-MirrorLog -Config $Config -Message ('Could not queue marker recovery ({0}).' -f $_.Exception.GetType().Name) } catch { }
                            }
                        }
                    }
                    if ($first) {
                        # Only commit observations from a successful sync. Move recovery was persisted separately.
                        $searchedChanged = $false
                        foreach ($id in @($targetRec.GoneParkedIds)) { if ($id) { $index.Remove([string]$id) } }
                        foreach ($d in $targetRec.Dirs) {
                            $index[[string]$d.Id] = @{ Path = [string]$d.Path; Flags = [string]$d.Flags; Kind = [string]$d.Kind }
                            if ($searched.Remove([string]$d.Id)) { $searchedChanged = $true }
                        }
                        try {
                            Save-IdIndex -Config $Config -Index $index
                            if ($searchedChanged) { Save-IdSearched -Config $Config -Searched $searched }
                        }
                        catch {
                            $folderOutcome = 'failed'
                            throw
                        }
                    }
                    $ps['Seeded'] = $true
                    if ($ps.ContainsKey('ResyncPending')) { $ps.Remove('ResyncPending') }
                    if ($ps.ContainsKey('GuardedResync')) { $ps.Remove('GuardedResync') }
                    $ps['FilterHash'] = $filter.Hash
                    $ps['FilterExcludes'] = (@($filter.Excludes) -join "`n")
                    $ps['Identity'] = $identity
                    # PikPak now holds its directories where the PC has them (the listing's own spelling and flags).
                    if ($rec.Dirs.ContainsKey($key)) {
                        foreach ($d in $rec.Dirs[$key]) { $index[[string]$d.Id] = @{ Path = [string]$d.Path; Flags = [string]$d.Flags; Kind = [string]$d.Kind } }
                    }
                    $ran.Add($key)
                    if (-not $first) {
                        try { $inventorySignatures[$key] = Get-InventorySignature -Region $folder -FilterHash $filter.Hash } catch { }
                    }
                }
                elseif ($r.ExitCode -eq 8 -or $r.BudgetHit) {
                    # Budget stop. Inside bisync the cutoff aborts the run (exit 7) and the listings are lost, so the
                    # next run must --resync (how seeding continues). Not an error: no toast, filter/identity kept.
                    $stopped = $true
                    $null = $attempted.Remove($key)   # cut off: its earlier problems are not judged solved
                    $ps['Seeded'] = $false
                    Write-MirrorLog -Config $Config -Message ('{0}: run budget reached, continues at the next sync' -f (Get-FolderLogName -Folder $folder))
                }
                elseif ($r.EmptyListing) {
                    $side = 'PC'
                    if ($r.EmptyListing -eq 'Path2') { $side = 'PikPak' }
                    $msg = '{0}: the {1} folder is empty, so nothing was synced or deleted. If that is a mistake, see README "A folder keeps failing".' -f $name, $side
                    & $notify $key 'folder-empty' $msg
                    $errors.Add(('{0} ({1})' -f $msg, $log))
                    & $addIssue $name 'folder-empty' $msg $log $isPrivate
                }
                elseif ($r.TooManyDeletes) {
                    # Repair (--resync) merges both sides, so it brings the deleted files back; deleting on purpose
                    # needs a higher limit for one sync.
                    $msg = ("{0}: more than {1}% of the folder would be deleted, so nothing was synced. To get the files back, use Repair. " +
                        "If you deleted them on purpose, raise 'Stop and ask me if a sync would delete more than' in Settings, Advanced, " +
                        "for one sync, then set it back.") -f $name, $Config.MaxDeletePercent
                    & $notify $key 'delete-safety' $msg
                    $errors.Add(('{0} ({1})' -f $msg, $log))
                    & $addIssue $name 'delete-safety' $msg $log $isPrivate
                }
                elseif (@($r.StuckUploads | Where-Object { $_ }).Count -gt 0) {
                    # A hard kill left PikPak holding a hidden unfinished upload of these names. Resync automatically
                    # next run (everything else still syncs); only the stuck names keep failing until renamed.
                    $names = @($r.StuckUploads | Where-Object { $_ })
                    $list = (@($names | Select-Object -First 3) -join ', ')
                    if ($names.Count -gt 3) { $list += ', ' + [char]0x2026 }
                    $msg = '{0}: PikPak is still holding an unfinished upload of {1} from an interrupted sync. See README "Stuck uploads".' -f $name, $list
                    & $notify $key 'stuck-upload' $msg
                    $errors.Add(('{0} ({1})' -f $msg, $log))
                    & $addIssue $name 'stuck-upload' $msg $log $isPrivate
                    $ps['Seeded'] = $false
                }
                elseif ($r.NeedsResync) {
                    $msg = '{0} needs a repair run: see README "A folder keeps failing".' -f $name
                    & $notify $key 'needs-repair' $msg
                    $errors.Add(('{0} ({1})' -f $msg, $log))
                    & $addIssue $name 'needs-repair' $msg $log $isPrivate
                }
                else {
                    $msg = 'Sync {0} failed (exit {1}), see {2}' -f $name, $r.ExitCode, $log
                    & $notify $key 'other' $msg ('other-exit' + $r.ExitCode)
                    $errors.Add($msg)
                    & $addIssue $name 'other' $msg $log $isPrivate
                }
            }
            catch {
                if ($null -ne $ps -and $folderOutcome -eq 'failed') { $ps['LastOutcome'] = 'failed' }
                if ($_.Exception.Message.StartsWith('crypt-names-failed')) {
                    # Same as a folder whose own place lacks names: nothing is synced, its state stays as it is.
                    $msg = [string]$_.Exception.Message
                    & $notify $key 'crypt-names-failed' $msg
                    $skipped.Add($key)
                    & $addIssue $name 'crypt-names-failed' $msg $null $isPrivate
                    continue
                }
                $msg = 'Sync {0} failed: {1}' -f $name, $_.Exception.Message
                & $notify $key 'other' $msg 'other-exception'
                $errors.Add($msg)
                & $addIssue $name 'other' $msg $null $isPrivate
            }
            finally {
                Complete-RunFolder -StateDir $Config.StateDir -Snapshot $runStatus -Token $token -Outcome $folderOutcome
                $activityReason = if ($folderOutcome -eq 'failed') { $msg } else { '' }
                Complete-ActivityFolder $activity $token $folderOutcome $activityReason
            }
        }
        # A full check can cover its request while individual regions still need attention.
        $completedRegionPass = -not $stopped
        if ($stopped) {
            $skipped.Add('budget')
            # Remember which limit was the binding (smaller) one, so the rest of that day / month is paused.
            $after = Get-BudgetLeft -State $state -Config $Config -Now $Now
            if ($after.Month -le $after.Day) {
                $state.MonthStopped = Get-MonthKey -Now $Now
                if ($null -ne $runStatus) { $runStatus.Budget = 'monthly' }
            }
            else {
                $state.DayStopped = Get-DayKey -Now $Now
                if ($null -ne $runStatus) { $runStatus.Budget = 'daily' }
            }
        }
        if ($null -ne $runStatus) {
            $runStatus.Phase = 'finishing'
            $null = Write-RunStatus -StateDir $Config.StateDir -Snapshot $runStatus
        }

        # 5b. Old copies of folders whose kind was changed (State.PendingOldCopies): each is deleted in PikPak once the
        #     region that now syncs the folder synced in this run (in $ran: a budget cut or a failure is not) and both
        #     sides measure the same, after the guards (Invoke-PendingOldCopyDeletes). Also in a run of some folders.
        #     A failure here never fails the run; it is logged by its type only (no path, no name).
        if (-not $first -and $null -ne $state.PendingOldCopies -and $state.PendingOldCopies.Count -gt 0) {
            try {
                # the reconcile pass's filter files, then the ones the loop synced with (a region whose file the loop
                # wrote itself is not in $rec.Filters)
                $filterFiles = @{}
                foreach ($fk in @($rec.Filters.Keys)) { $filterFiles[[string]$fk] = [string]$rec.Filters[$fk].Path }
                foreach ($fk in @($usedFilters.Keys)) { $filterFiles[[string]$fk] = [string]$usedFilters[$fk] }
                $oldCopies = Invoke-PendingOldCopyDeletes -Config $Config -State $state -Ran $ran.ToArray() -Regions $regions -FilterFiles $filterFiles -Context $ctx -Now $Now
            }
            catch {
                try { Write-MirrorLog -Config $Config -Message ('deleting old copies failed ({0}); tried again at the next sync' -f $_.Exception.GetType().Name) } catch { }
            }
        }

        # 6. Prune holding areas (exit 3 = directory not found yet, which is fine), then old logs: at most once a
        #    day (State.LastPruneDay), and again at the next run when a prune failed.
        #    Encrypted regions have no PikPak holding (no --backup-dir2), so there is no encrypted holding to prune.
        if (-not $partial -and $state.LastPruneDay -ne (Get-DayKey -Now $Now)) {
            $targets = @(
                (Join-RemotePath $Config.Remote @($Config.HoldingRoot)),
                $Config.LocalHolding
            )
            $n = 0
            $pruneFailed = $false
            foreach ($target in $targets) {
                $n++
                $log = New-RunLogFile -Context $ctx -Label ('prune-' + $n)
                $r = Invoke-Rclone -Arguments @(New-PruneArgs -Target $target -Now $Now -Days ([int]$Config.HoldingDays) -LogFile $log)
                if ($r.ExitCode -ne 0 -and $r.ExitCode -ne 3) {
                    $pruneFailed = $true
                    $msg = 'Pruning {0} failed (exit {1}), see {2}' -f $target, $r.ExitCode, $log
                    & $notify 'global' 'prune-failed' $msg
                    $errors.Add($msg)
                    & $addIssue $null 'prune-failed' $msg $log
                }
            }
            $null = $passedGlobal.Add('prune-failed')
            Remove-OldLogs -Config $Config -Now $Now
            if (-not $pruneFailed) { $state.LastPruneDay = Get-DayKey -Now $Now }
        }

        # 7. Monthly quota warning.
        $used = [long]0
        if ($state.Month -eq (Get-MonthKey -Now $Now)) { $used = [long]$state.TransferredBytes }
        $monthly = [double]$Config.MonthlyBudgetGB * 1073741824
        if ($monthly -gt 0 -and -not $state.QuotaWarned -and ($used / $monthly * 100) -ge [double]$Config.QuotaWarnPercent) {
            $pct = [int][Math]::Floor($used / $monthly * 100)
            Send-MirrorToast -Title $title -Message ('PikPak transfer at {0}% of the monthly budget.' -f $pct) -Config $Config
            $state.QuotaWarned = $true
        }

        # 8. Success bookkeeping (a run of some folders only says nothing about the others).
        if (-not $partial) {
            if ($errors.Count -eq 0) { $state.LastSuccess = $Now.ToString('o') }
            if (Test-StaleSuccess -State $state -Config $Config -Now $Now) {
                & $notify 'global' 'stale' ('No successful sync for {0}+ days' -f $Config.StaleRunDays)
            }
            $null = $passedGlobal.Add('stale')
        }
        return (& $result)
    }
    catch {
        $crashed = $true
        # An unexpected failure must never leave a stale "ok" behind; the exception still propagates.
        & $addIssue $null 'other' $_.Exception.Message $null
        throw
    }
    finally {
        # 9. Always persist the ID index and state, and release the lock.
        $snapshotResult = 'ok'
        if ($crashed -or @($issues | Where-Object { $_.Kind -notin @('folder-missing', 'layout-migration-needed') }).Count -gt 0) { $snapshotResult = 'failed' }
        elseif ($monthPaused) { $snapshotResult = 'month-paused' }
        elseif ($dayPaused) { $snapshotResult = 'day-paused' }
        elseif ($skipped.Contains('layout')) { $snapshotResult = 'migration-needed' }
        elseif ($stopped) { $snapshotResult = 'budget-stopped' }
        elseif ($skipped.Contains('target-unavailable')) { $snapshotResult = 'partial' }
        elseif ($issues.Count -gt 0) { $snapshotResult = 'partial' }
        try {
            $metrics.RunMs = $runTime.ElapsedMilliseconds
            try {
                Write-MirrorLog -Config $Config -Message ('metrics: scope={0} regions={1} listed={2} dirs={3} reconcileMs={4} idSearch={5} compared={6} resynced={7} bytes={8} runMs={9} listMs={10} idSearchMs={11} movesMade={12} expanded={13}' -f
                    $metrics.Scope, $metrics.Regions, $metrics.ReconcileListed, $metrics.ReconcileDirs, $metrics.ReconcileMs,
                    $metrics.IdSearchIds, $metrics.Compared, $metrics.Resynced, $metrics.Bytes, $metrics.RunMs,
                    $metrics.ReconcileListMs, $metrics.ReconcileIdSearchMs, $metrics.MovesMade, $metrics.Expanded)
            }
            catch { }
            if (-not $first -and $null -ne $index) {
                try {
                    Save-IdIndex -Config $Config -Index $index
                    if ($null -ne $searched) {
                        # an ID with an index entry is no longer one searched for and not found
                        foreach ($sid in @($searched)) { if ($index.ContainsKey([string]$sid)) { [void]$searched.Remove([string]$sid) } }
                        Save-IdSearched -Config $Config -Searched $searched
                    }
                }
                catch { try { Write-MirrorLog -Config $Config -Message ('saving the ID index failed: ' + $_.Exception.Message) } catch { } }
            }
            if ($null -ne $state -and -not $skipped.Contains('target-unavailable')) {
                # Forget solved problems: a folder that was attempted and did not raise a kind this run, a global
                # check that was passed without raising. Not after a crash (unknown outcome); untouched keys stay.
                if (-not $crashed) {
                    foreach ($k in @($state.Notified.Keys)) {
                        $ks = [string]$k
                        if ($raised.Contains($ks)) { continue }
                        if ($ks.StartsWith('global|')) {
                            # global keys may carry a suffix (config-invalid|<hash>): the check is the part before it
                            $check = $ks.Substring(7).Split('|')[0]
                            if ($passedGlobal.Contains($check)) { $state.Notified.Remove($k) }
                            continue
                        }
                        $bar = $ks.LastIndexOf('|')
                        if ($bar -lt 0) { continue }
                        if ($attempted.Contains($ks.Substring(0, $bar))) { $state.Notified.Remove($k) }
                    }
                }
                # A paused run attempted nothing: it keeps the last real run's problems on Home.
                if (($monthPaused -or $dayPaused) -and $null -ne $state.LastRunInfo) {
                    foreach ($x in @(@($state.LastRunInfo['Issues']) | Where-Object { $null -ne $_ })) { $issues.Add($x) }
                }
                elseif ($partial -and $null -ne $state.LastRunInfo) {
                    # A run of some folders keeps the last run's problems of every other folder, and its global
                    # problems of a kind this run did not raise again (a prune failure, say).
                    $globalKinds = @($issues | Where-Object { $null -eq $_.Pair } | ForEach-Object { [string]$_.Kind })
                    foreach ($x in @(@($state.LastRunInfo['Issues']) | Where-Object { $null -ne $_ })) {
                        if ($null -eq $x.Pair) {
                            if ($globalKinds -notcontains [string]$x.Kind) { $issues.Add($x) }
                            continue
                        }
                        $xk = [string]$x.Pair
                        if ([bool]$x.Private) { $xk = 'private:' + $xk }
                        if ($first) {
                            if (@($attempted | Where-Object { $_ -ieq $xk }).Count -eq 0) { $issues.Add($x) }
                        }
                        elseif (@($only | Where-Object { $_ -ieq $xk }).Count -eq 0) { $issues.Add($x) }
                    }
                }
                $res = 'ok'
                if ($monthPaused) { $res = 'month-paused' }
                elseif ($dayPaused) { $res = 'day-paused' }
                elseif ($skipped.Contains('layout')) { $res = 'migration-needed' }
                elseif (@($issues | Where-Object { $_.Kind -ne 'folder-missing' -and $_.Kind -ne 'layout-migration-needed' }).Count -gt 0) { $res = 'failed' }
                elseif ($skipped.Contains('budget')) { $res = 'budget-stopped' }
                $state.LastRunInfo = @{ Started = $Now.ToString('o'); Finished = (Get-Date).ToString('o'); Result = $res; Issues = $issues.ToArray() }
                Save-MirrorState -StateDir $Config.StateDir -State $state
            }
        }
        catch {
            $snapshotResult = 'failed'
            throw
        }
        finally {
            Complete-ActivityRun $activity $snapshotResult
            try { Complete-RunStatus -StateDir $Config.StateDir -Snapshot $runStatus -Result $snapshotResult }
            finally { Exit-MirrorLock -Handle $lock }
        }
    }
}
