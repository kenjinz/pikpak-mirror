# Single-copy recovery within the ordinary region sync. Never create a data directory.

function New-MarkerRecoveryContext {
    param($Config, $State, $Index, $Folders, $Selected)
    $at = @{}
    $pins = @{}
    foreach ($folder in $Folders) {
        $at[(ConvertTo-PrefixKey $folder.Local)] = $folder
        if ($folder.Id) { $pins[[string]$folder.Id] = $true }
    }
    $indexed = @{}
    foreach ($id in $Index.Keys) {
        $key = ConvertTo-PrefixKey ([string]$Index[$id].Path)
        # An ambiguous place cannot identify a survivor.
        if ($indexed.ContainsKey($key)) { $indexed[$key] = $null }
        else { $indexed[$key] = $id }
    }
    @{
        Config = $Config; State = $State; Index = $Index; At = $at; Pins = $pins; Indexed = $indexed
        Entries = @(Get-TreeEntries -Config $Config)
        Selected = @($Selected | Where-Object { -not $_.Paused -and -not $_.Stopped } | ForEach-Object StateKey)
    }
}

function Get-MarkerRecoveryLocalStatus {
    param([string]$Path)
    try {
        $attributes = [IO.File]::GetAttributes($Path)
        if ($attributes -band ([IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint)) { return 'unknown' }
        return 'present'
    }
    catch [IO.FileNotFoundException] { return 'absent' }
    catch { return 'unknown' }
}

function Get-SafeMarkerRecoveryDirectory {
    param([string]$Path)
    # The config and index can retain 8.3 aliases. Validate and use their canonical
    # directory without changing the spelling that identifies the bisync session.
    if ($Path -notmatch '^[A-Za-z]:\\' -or $Path.Substring(2) -match '[%:*?"<>|/]|(^|\\)\.{1,2}(\\|$)') { return }
    try {
        $canonical = ConvertTo-MirrorPath $Path
        if (Test-LocalIndexedMarkerPath -Path $canonical) { return $canonical }
    }
    catch { }
}

function Write-RecoveredMarker {
    param([string]$Path, [byte[]]$Bytes, [datetime]$LastWriteTimeUtc)
    $dir = Get-SafeMarkerRecoveryDirectory ([IO.Path]::GetDirectoryName($Path))
    if (-not $dir) { return $false }
    $destination = Join-Path $dir ([IO.Path]::GetFileName($Path))
    $temp = Join-Path $dir ('.pikpak-marker-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllBytes($temp, $Bytes)
        if ($PSBoundParameters.ContainsKey('LastWriteTimeUtc')) { [IO.File]::SetLastWriteTimeUtc($temp, $LastWriteTimeUtc) }
        [IO.File]::SetAttributes($temp, [IO.FileAttributes]::Hidden)
        # File.Move on .NET Framework fails if another writer created the destination.
        [IO.File]::Move($temp, $destination)
        return $true
    }
    catch { return $false }
    finally { try { [IO.File]::Delete($temp) } catch { } }
}

function Test-RecoveryMarkerBody {
    param($Candidate, [string]$Text)
    if ($Candidate.File -eq (Get-DirectoryIdFileName)) {
        $marker = ConvertFrom-DirectoryIdText -Text $Text
        if (-not $marker) { return $false }
        $json = $Text | ConvertFrom-Json -ErrorAction Stop
        return ($null -ne $marker -and $marker.Id -ieq $Candidate.Id -and
            $marker.Kind -ceq $Candidate.Kind -and $json.set -is [bool] -and $marker.Set -eq $Candidate.Set)
    }
    $marker = ConvertFrom-MarkerText $Text
    $folder = $Candidate.Folder
    $kind = if ($folder.Kind -eq 'private') { 'encrypted' } else { 'synced' }
    return (-not $marker.Invalid -and $marker.Id -ieq $Candidate.Id -and $marker.Kind -ceq $kind -and
        $marker.Name -ceq $folder.Name -and $marker.PikPak -ceq $folder.RemotePath)
}

function Get-RecoveryMarkerCandidate {
    param($Recovery, $Region, [string]$Path, [string]$Rel, [string]$File)
    $key = ConvertTo-PrefixKey $Path
    $id = $Recovery.Indexed[$key]
    if (-not $id) { return }
    $prior = $Recovery.Index[$id]
    if ($prior.Kind -cne $Region.Kind) { return }
    $folder = $Recovery.At[$key]
    if ($folder -and ($folder.Paused -or $folder.Stopped -or $folder.Kind -cne $Region.Kind -or
        ($folder.Id -and $folder.Id -ine $id))) { return }
    if ((-not $folder -or -not $folder.Id) -and $Recovery.Pins.ContainsKey([string]$id)) { return }
    if ($File -ne (Get-DirectoryIdFileName) -and (-not $folder -or -not $folder.Id)) { return }
    $pair = $Recovery.State.Pairs[$Region.StateKey]
    if ($pair -and $pair['AcceptRemoteId']) { return }
    if ((Get-PlaceFlags -Config $Recovery.Config -Path $Path -Entries $Recovery.Entries) -cne $prior.Flags) { return }
    $remote = [string]$Region.RemotePath
    if ($Rel) { $remote = Join-RemoteChild -Base $remote -Parts @($Rel.Replace('\', '/')) }
    @{
        Id = $id; Kind = $Region.Kind; Set = ($null -ne $folder -or -not $Rel); Folder = $folder; IsRoot = (-not $Rel)
        LastSuccess = (Get-PairLastSuccess -Pair $pair)
        File = $File; Path = $Path; Local = [IO.Path]::Combine($Path, $File); Remote = $remote
    }
}

function Restore-LocalMarkerCopy {
    param($Candidate)
    try {
        if (-not (Get-SafeMarkerRecoveryDirectory $Candidate.Path)) { return 'unsafe-directory' }
        if ($Candidate.LastSuccess -and
            [IO.Directory]::GetCreationTimeUtc($Candidate.Path) -gt ([datetime]$Candidate.LastSuccess).ToUniversalTime()) {
            return 'ineligible'
        }
    }
    catch { return 'unknown' }
    $status = Get-MarkerRecoveryLocalStatus $Candidate.Local
    if ($status -eq 'unknown') { return 'unreadable-local-marker' }
    if ($status -ne 'absent') { return $status }
    if ($Candidate.File -ne (Get-DirectoryIdFileName)) {
        $idPath = Join-Path $Candidate.Path (Get-DirectoryIdFileName)
        $idStatus = Get-MarkerRecoveryLocalStatus $idPath
        # If both local marker types were removed, the configured root's pin and
        # prior sync identify the indexed directory before reconcile can restore its ID.
        $knownRoot = $Candidate.IsRoot -and $Candidate.LastSuccess -and $Candidate.Folder.Id -ieq $Candidate.Id
        if (-not ($idStatus -eq 'absent' -and $knownRoot)) {
            if ($idStatus -ne 'present') { return 'unverified-directory-id' }
            $identity = Read-DirectoryId -Path $Candidate.Path
            if (-not $identity -or $identity.Id -ine $Candidate.Id -or $identity.Kind -cne $Candidate.Kind) {
                return 'unverified-directory-id'
            }
        }
        $other = if ($Candidate.Kind -eq 'private') { 'pair' } else { 'private' }
        if ((Get-MarkerRecoveryLocalStatus (Join-Path $Candidate.Path (Get-FolderMarkerName -Kind $other))) -ne 'absent') {
            return 'present'
        }
    }
    $target = Join-RemoteChild -Base $Candidate.Remote -Parts @($Candidate.File)
    try { $probe = Invoke-RcloneOutput -Arguments @('cat', $target) }
    catch { return 'unknown' }
    if ($probe.ExitCode -in @(3, 4)) { return 'absent' }
    if ($null -eq $probe -or $probe.ExitCode -ne 0) { return ('remote-read-failed-{0}' -f $probe.ExitCode) }
    $body = @($probe.Output) -join "`r`n"
    if (-not (Test-RecoveryMarkerBody $Candidate $body)) { return 'unverified-remote-marker' }
    if (Write-RecoveredMarker $Candidate.Local ([Text.Encoding]::UTF8.GetBytes($body))) { return 'restored' }
    return 'local-create-failed'
}

function Test-MarkerRecoveryDeferred {
    param($Recovery, $Candidate, [string]$Status)
    if ($Status -in @('present', 'absent', 'restored', 'ineligible')) { return $false }
    Write-MirrorLog -Config $Recovery.Config -Message ('Marker recovery deferred ({0}, {1}).' -f $Candidate.File, $Status)
    return $true
}

function Restore-LocalRootMarker {
    param($Recovery, $Region)
    $pair = $Recovery.State.Pairs[$Region.StateKey]
    if (-not $pair -or -not $pair['MarkerWritten'] -or $Region.StateKey -notin $Recovery.Selected) { return }
    $file = Get-FolderMarkerName -Kind $Region.Kind
    if ([IO.File]::Exists([IO.Path]::Combine([string]$Region.Local, $file))) { return }
    $candidate = Get-RecoveryMarkerCandidate $Recovery $Region $Region.Local '' $file
    if ($candidate) { $null = Test-MarkerRecoveryDeferred $Recovery $candidate (Restore-LocalMarkerCopy $candidate) }
}

function Restore-ListedLocalMarkers {
    param($Recovery, $Listings)
    $pending = New-Object System.Collections.Generic.List[object]
    $failed = @{}
    foreach ($listing in $Listings) {
        $region = $listing.Region
        foreach ($rel in $listing.Directories) {
            $path = [IO.Path]::Combine([string]$region.Local, [string]$rel)
            $key = ConvertTo-PrefixKey $path
            if (-not $Recovery.Indexed[$key]) { continue }
            $files = @(Get-DirectoryIdFileName)
            if ($rel -and $Recovery.At[$key]) { $files += Get-FolderMarkerName -Kind $region.Kind }
            foreach ($file in $files) {
                if ([IO.File]::Exists([IO.Path]::Combine($path, $file))) { continue }
                $candidate = Get-RecoveryMarkerCandidate $Recovery $region $path $rel $file
                if ($candidate) { $pending.Add(@{ Region = $region; Candidate = $candidate }) }
            }
        }
    }
    if ($pending.Count -eq 0) { return $failed }
    # If the same ID is still carried elsewhere in this scan, let reconcile settle the move or copy.
    $carriers = @{}
    foreach ($listing in $Listings) {
        foreach ($rel in $listing.Directories) {
            $path = [IO.Path]::Combine([string]$listing.Region.Local, [string]$rel)
            $marker = Read-DirectoryId -Path $path
            if ($marker) { $carriers[$marker.Id] = $true }
        }
    }
    foreach ($item in $pending) {
        $key = [string]$item.Region.StateKey
        $candidate = $item.Candidate
        if ($candidate.File -eq (Get-DirectoryIdFileName) -and $carriers.ContainsKey([string]$candidate.Id)) { continue }
        if ($key -notin $Recovery.Selected -or (Test-MarkerRecoveryDeferred $Recovery $candidate (Restore-LocalMarkerCopy $candidate))) {
            $failed[$key] = $true
        }
    }
    $failed
}

function Get-BisyncMarkerRemovals {
    # rclone v1.75.2 JSON log: require the observed Path2 deletion, the queued
    # Path1 deletion, and the completed move to this invocation's backup-dir1.
    param([string]$LogFile)
    if (-not [IO.File]::Exists($LogFile)) { return }
    $roots = @{}
    $removed = @{}
    $queued = @{}
    $backedUp = @{}
    foreach ($line in [IO.File]::ReadLines($LogFile, [Text.Encoding]::UTF8)) {
        if ($line -notmatch '\.pikpak-(id|sync\.json|encrypted\.json)|Synching Path1') { continue }
        try { $obj = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        $msg = [string]$obj.msg
        if ($obj.source -cmatch '^bisync/operations\.go:' -and $msg -cmatch '^Synching Path1 "([^"]+)" with Path2 "([^"]+)"$') {
            $roots['1'] = $Matches[1].Replace('\', '/').TrimEnd('/')
            $roots['2'] = $Matches[2].Replace('\', '/').TrimEnd('/')
            continue
        }
        if ($obj.level -ne 'info') { continue }
        if ($obj.source -cmatch '^operations/operations\.go:' -and $msg -ceq 'Moved into backup dir') {
            if ($obj.object) { $backedUp[([string]$obj.object).Replace('\', '/')] = $true }
            continue
        }
        if ($obj.source -cnotmatch '^bisync/deltas\.go:' -or
            $msg -cnotmatch '^- Path([12])\s+(File was deleted|Queue delete)\s+- (.+)$') { continue }
        $side = $Matches[1]
        $action = $Matches[2]
        $path = $Matches[3].Replace('\', '/')
        if ($side -eq '2' -and $action -eq 'File was deleted') { $removed[$path] = $true; continue }
        if ($side -ne '1' -or $action -ne 'Queue delete') { continue }
        $root = [string]$roots['1']
        if (-not $root) { continue }
        $prefix = if ($root.EndsWith(':')) { $root } else { $root + '/' }
        if (-not $path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $rel = $path.Substring($prefix.Length)
        $queued[$rel] = $true
    }
    foreach ($rel in $backedUp.Keys) {
        if ($removed.ContainsKey($rel) -and $queued.ContainsKey($rel) -and
            $rel -cmatch '(^|/)\.pikpak-(id|sync\.json|encrypted\.json)$' -and
            $rel -notmatch '(^|/)\.{1,2}(/|$)|(^/|//)|[:<>|"*?\x00-\x1f]') { $rel }
    }
}

function Get-RecoveryHoldingPath {
    param($Recovery, $Region, [string]$Day, [string]$Relative)
    $root = Join-Path (Join-Path $Recovery.Config.LocalHolding $Day) $Region.HoldLocal
    Join-Path $root ($Relative.Replace('/', '\'))
}

function Get-RecoveryHeldBytes {
    param($Candidate, [string]$Held)
    if ((Get-MarkerRecoveryLocalStatus $Held) -ne 'present') { return }
    $bytes = [IO.File]::ReadAllBytes($Held)
    if (Test-RecoveryMarkerBody $Candidate ([Text.Encoding]::UTF8.GetString($bytes))) { ,$bytes }
}

function Invoke-HeldMarkerRecovery {
    param($Candidate, [string]$Held, [byte[]]$Bytes, $Record)
    if (-not (Get-SafeMarkerRecoveryDirectory $Candidate.Path)) { return 'done' }
    $current = Get-MarkerRecoveryLocalStatus $Candidate.Local
    if ($current -eq 'absent' -and $Record.LocalRestored) { return 'done' }
    if ($current -ne 'absent') {
        if ($current -ne 'present') { return 'retry' }
        if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($Candidate.Local)) -cne [Convert]::ToBase64String($Bytes)) {
            return 'done'
        }
    }
    if ($Candidate.Folder -and $Candidate.File -ne (Get-DirectoryIdFileName)) {
        $other = if ($Candidate.Kind -eq 'private') { 'pair' } else { 'private' }
        if ((Get-MarkerRecoveryLocalStatus (Join-Path $Candidate.Path (Get-FolderMarkerName -Kind $other))) -ne 'absent') {
            return 'done'
        }
    }
    try { $parent = Invoke-RcloneOutput -Arguments @('lsf', $Candidate.Remote, '--max-depth', '1') }
    catch { return 'retry' }
    if ($parent.ExitCode -eq 3) { return 'done' }
    if ($null -eq $parent -or $parent.ExitCode -ne 0) { return 'retry' }
    if ($Candidate.File -iin @($parent.Output)) { return 'done' }
    if ($current -eq 'absent' -and -not (Write-RecoveredMarker $Candidate.Local $Bytes ([IO.File]::GetLastWriteTimeUtc($Held)))) {
        return 'retry'
    }
    if ($Record -is [hashtable]) { $Record['LocalRestored'] = $true }
    else { $Record | Add-Member -NotePropertyName LocalRestored -NotePropertyValue $true -Force }
    $target = Join-RemoteChild -Base $Candidate.Remote -Parts @($Candidate.File)
    try { $upload = Invoke-RcloneOutput -Arguments @('copyto', $Held, $target, '--ignore-existing') }
    catch { return 'retry' }
    if ($null -eq $upload -or $upload.ExitCode -ne 0) { return 'retry' }
    return 'done'
}

function Restore-CloudMarkerCopies {
    param($Recovery, $Region, $Directories, [string]$LogFile, [datetime]$Now, [string]$FilterHash)
    $removed = @(Get-BisyncMarkerRemovals $LogFile)
    if ($removed.Count -eq 0) { return }
    $dirs = @{}
    foreach ($dir in $Directories) { $dirs[[string]$dir.Rel] = $dir }
    $pair = $Recovery.State.Pairs[$Region.StateKey]
    $day = $Now.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $pending = New-Object System.Collections.Generic.List[object]
    foreach ($relative in $removed) {
        $i = $relative.LastIndexOf('/')
        $rel = if ($i -ge 0) { $relative.Substring(0, $i).Replace('/', '\') } else { '' }
        $file = $relative.Substring($i + 1)
        $dir = $dirs[$rel]
        if (-not $dir) { continue }
        if ($file -ne (Get-DirectoryIdFileName) -and $file -cne (Get-FolderMarkerName -Kind $Region.Kind)) { continue }
        $candidate = Get-RecoveryMarkerCandidate $Recovery $Region $dir.Path $rel $file
        if (-not $candidate -or $candidate.Id -ine $dir.Id) { continue }
        if (-not (Get-SafeMarkerRecoveryDirectory $candidate.Path)) { continue }
        $held = Get-RecoveryHoldingPath $Recovery $Region $day $relative
        $bytes = Get-RecoveryHeldBytes $candidate $held
        if (-not $bytes) { continue }
        $record = @{
            Day = $day; Relative = $relative; Id = $candidate.Id; Identity = (Get-FolderIdentity -Folder $Region)
            FilterHash = $FilterHash; Creation = [string][IO.Directory]::GetCreationTimeUtc($candidate.Path).Ticks
            Hash = (Get-FileHash -LiteralPath $held -Algorithm SHA256).Hash
        }
        $pending.Add($record)
        $pair['MarkerRecovery'] = $pending.ToArray()
        if ((Invoke-HeldMarkerRecovery $candidate $held $bytes $record) -ne 'retry') {
            $null = $pending.Remove($record)
            if ($pending.Count -eq 0) { $pair.Remove('MarkerRecovery') }
            else { $pair['MarkerRecovery'] = $pending.ToArray() }
        }
    }
}

function Resume-HeldMarkerRecoveries {
    param($Recovery, $Region)
    $pair = $Recovery.State.Pairs[$Region.StateKey]
    if (-not $pair -or -not $pair['MarkerRecovery']) { return $true }
    $pending = New-Object System.Collections.Generic.List[object]
    $identity = Get-FolderIdentity -Folder $Region
    $filter = Update-FolderFilterFile -Config $Recovery.Config -Folder $Region
    foreach ($record in $pair['MarkerRecovery']) {
        if ($record.Identity -cne $identity -or $record.FilterHash -cne $filter.Hash -or
            $record.Day -cnotmatch '^\d{4}-\d{2}-\d{2}$') { continue }
        $relative = [string]$record.Relative
        if ($relative -cnotmatch '(^|/)\.pikpak-(id|sync\.json|encrypted\.json)$' -or
            $relative -match '(^|/)\.{1,2}(/|$)|(^/|//)|[\\:<>|"*?\x00-\x1f]') { continue }
        $i = $relative.LastIndexOf('/')
        $rel = if ($i -ge 0) { $relative.Substring(0, $i).Replace('/', '\') } else { '' }
        $file = $relative.Substring($i + 1)
        if ($file -ne (Get-DirectoryIdFileName) -and $file -cne (Get-FolderMarkerName -Kind $Region.Kind)) { continue }
        $path = [IO.Path]::Combine([string]$Region.Local, $rel)
        $candidate = Get-RecoveryMarkerCandidate $Recovery $Region $path $rel $file
        if (-not $candidate -or $candidate.Id -ine $record.Id -or -not [IO.Directory]::Exists($path) -or
            -not (Get-SafeMarkerRecoveryDirectory $path) -or
            [string][IO.Directory]::GetCreationTimeUtc($path).Ticks -cne $record.Creation) { continue }
        $held = Get-RecoveryHoldingPath $Recovery $Region $record.Day $relative
        $bytes = Get-RecoveryHeldBytes $candidate $held
        if (-not $bytes -or (Get-FileHash -LiteralPath $held -Algorithm SHA256).Hash -cne $record.Hash) { continue }
        if ((Invoke-HeldMarkerRecovery $candidate $held $bytes $record) -eq 'retry') { $pending.Add($record) }
    }
    if ($pending.Count -eq 0) { $pair.Remove('MarkerRecovery'); return $true }
    $pair['MarkerRecovery'] = $pending.ToArray()
    return $false
}
