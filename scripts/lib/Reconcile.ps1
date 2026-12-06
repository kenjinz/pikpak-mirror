# Reconcile: finds where each mirrored directory is now, using the per-directory ID files.
# Windows PowerShell 5.1 compatible.

function Get-RegionDirectories {
    # The region's directories as relative paths ('\'-joined): '' for the region root first, then the rest sorted
    # parent-before-child (OrdinalIgnoreCase). Listed by rclone through the same filter file the sync uses, so
    # excluded folders (and folders that hold the other kind's top marker: .pikpak-encrypted.json for a pair region,
    # .pikpak-sync.json for an encrypted one) are not returned.
    # Throws 'dir-list-failed: <detail>' when rclone fails.
    param(
        [Parameter(Mandatory)]$Region,
        [Parameter(Mandatory)][string]$FilterFile
    )
    $args1 = @('lsf', '-R', '--dirs-only', '--filter-from', $FilterFile, '--ignore-case')
    if ([string]$Region.Kind -eq 'pair') { $args1 += @('--exclude-if-present', '.pikpak-encrypted.json') }
    else { $args1 += @('--exclude-if-present', '.pikpak-sync.json') }
    $args1 += [string]$Region.Local
    $r = Invoke-RcloneOutput -Arguments $args1
    if ([int]$r.ExitCode -ne 0) {
        # Invoke-RcloneOutput drops stderr, so the exit code and the folder are the detail.
        throw ('dir-list-failed: rclone lsf exit code {0} for {1}' -f $r.ExitCode, [string]$Region.Local)
    }
    $rels = New-Object System.Collections.Generic.List[string]
    foreach ($line in @($r.Output)) {
        $p = ([string]$line).TrimEnd('/', '\').Replace('/', '\')
        if ($p -ne '') { $rels.Add($p) }
    }
    # Separator -> U+0001 so that 'a' < 'a\b' < 'a b': every parent sorts before its children.
    $keyed = New-Object 'System.Collections.Generic.SortedDictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $rels) {
        $k = $p.Replace('\', [string][char]1)
        if (-not $keyed.ContainsKey($k)) { $keyed.Add($k, $p) }
    }
    @('') + @($keyed.Values)
}

function Get-IdIndexPath {
    param([Parameter(Mandatory)]$Config)
    [IO.Path]::Combine([string]$Config.StateDir, 'id-index.json')
}

function Get-IdIndex {
    # Where each directory ID was last seen on the PC: an ordinal hashtable ID -> @{ Path; Flags; Kind }, read from
    # <StateDir>\id-index.json. Path is the PC path; Flags one '0'/'1' per segment after the drive ('1' = that
    # segment is stored encrypted on PikPak); Kind 'pair'|'private'. An empty table when the file is missing; also
    # when it is unreadable (logged; the file is first copied to id-index.json.bad, as the next save overwrites it).
    # Malformed entries are dropped and logged (count and IDs). IDs are lower-cased. Never throws.
    param([Parameter(Mandatory)]$Config)
    $index = New-OrdinalTable
    $dropped = New-Object System.Collections.Generic.List[string]
    $file = Get-IdIndexPath -Config $Config
    if (-not [IO.File]::Exists($file)) { return $index }
    try {
        $text = [IO.File]::ReadAllText($file, (New-Object Text.UTF8Encoding $false))
        $j = $text | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $j) { throw 'the index file is empty' }
        foreach ($p in $j.PSObject.Properties) {
            $v = $p.Value
            if ($null -eq $v -or $v -isnot [System.Management.Automation.PSCustomObject]) { $dropped.Add([string]$p.Name); continue }
            $path = $v.PSObject.Properties['path']
            $flags = $v.PSObject.Properties['flags']
            $kind = $v.PSObject.Properties['kind']
            if ($null -eq $path -or $null -eq $flags -or $null -eq $kind) { $dropped.Add([string]$p.Name); continue }
            if ($null -eq $path.Value -or $null -eq $flags.Value -or $null -eq $kind.Value) { $dropped.Add([string]$p.Name); continue }
            $k = [string]$kind.Value
            $f = [string]$flags.Value
            if ($k -ne 'pair' -and $k -ne 'private') { $dropped.Add([string]$p.Name); continue }
            if ($f -notmatch '^[01]*$' -or [string]::IsNullOrWhiteSpace([string]$path.Value)) { $dropped.Add([string]$p.Name); continue }
            $index[([string]$p.Name).ToLowerInvariant()] = @{ Path = [string]$path.Value; Flags = $f; Kind = $k }
        }
    }
    catch {
        # The file can hold PC paths of encrypted folders, and a parse error quotes its content: log only the type.
        $why = $_.Exception.GetType().Name
        Copy-ReconcileBadFile -Path $file
        try { Write-MirrorLog -Config $Config -Message ('id-index unreadable, starting empty (the file was kept as a .bad copy): {0}' -f $why) } catch { }
        return (New-OrdinalTable)
    }
    if ($dropped.Count -gt 0) {
        # A dropped entry looks like a never-seen folder (it would be searched for or re-uploaded), so say so.
        try {
            Write-MirrorLog -Config $Config -Message ('id-index: dropped {0} malformed entr{1}: {2}' -f
                $dropped.Count, $(if ($dropped.Count -eq 1) { 'y' } else { 'ies' }), ($dropped -join ', '))
        }
        catch { }
    }
    $index
}

function Copy-ReconcileBadFile {
    # Internal: keeps an unreadable state file as <file>.bad (replacing an older one) before it is overwritten.
    param([string]$Path)
    try { [IO.File]::Copy($Path, $Path + '.bad', $true) } catch { }
}

function Save-IdIndex {
    # Writes the index to <StateDir>\id-index.json (UTF-8 without BOM): to a .tmp first, then moved over the file.
    # IDs are written lower-cased.
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Index)
    $doc = [ordered]@{}
    foreach ($id in @($Index.Keys | Sort-Object)) {
        $e = $Index[$id]
        $doc[([string]$id).ToLowerInvariant()] = [ordered]@{ path = [string]$e.Path; flags = [string]$e.Flags; kind = [string]$e.Kind }
    }
    $text = '{}'
    if ($doc.Count -gt 0) { $text = ($doc | ConvertTo-Json -Depth 4) }
    $file = Get-IdIndexPath -Config $Config
    $dir = [IO.Path]::GetDirectoryName($file)
    if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $enc = New-Object Text.UTF8Encoding $false
    $tmp = $file + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp, $text, $enc)
        if ([IO.File]::Exists($file)) { [IO.File]::Replace($tmp, $file, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $file) }
    }
    finally {
        if ([IO.File]::Exists($tmp)) { try { [IO.File]::Delete($tmp) } catch { } }
    }
}

function Get-IdSearchedPath {
    param([Parameter(Mandatory)]$Config)
    [IO.Path]::Combine([string]$Config.StateDir, 'id-searched.json')
}

function Get-IdSearched {
    # The directory IDs already searched for in PikPak and not found (Find-RemoteDirectoryIds), so they are not
    # searched again at every run (a folder still seeding, or whose sync keeps failing, stays unindexed): an ordinal
    # HashSet read from <StateDir>\id-searched.json (a JSON array of IDs). Kept beside id-index.json, not in it, so
    # the index file stays a plain ID -> entry map. Empty when the file is missing or unreadable (logged; the file is
    # first copied to id-searched.json.bad). IDs are lower-cased. Never throws.
    param([Parameter(Mandatory)]$Config)
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $file = Get-IdSearchedPath -Config $Config
    if (-not [IO.File]::Exists($file)) { return , $set }
    try {
        $j = [IO.File]::ReadAllText($file, (New-Object Text.UTF8Encoding $false)) | ConvertFrom-Json -ErrorAction Stop
        foreach ($id in @($j)) { if (Test-FolderId ([string]$id)) { [void]$set.Add(([string]$id).ToLowerInvariant()) } }
    }
    catch {
        $why = $_.Exception.Message
        Copy-ReconcileBadFile -Path $file
        try { Write-MirrorLog -Config $Config -Message ('id-searched unreadable, starting empty (kept as {0}.bad): {1}' -f $file, $why) } catch { }
        $set.Clear()
    }
    , $set
}

function Save-IdSearched {
    # Writes the searched set to <StateDir>\id-searched.json (UTF-8 without BOM, a sorted JSON array of lower-cased
    # IDs), via a .tmp.
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][AllowEmptyCollection()]$Searched)
    $ids = @(@($Searched) | ForEach-Object { ([string]$_).ToLowerInvariant() } | Sort-Object -Unique)
    $text = '[]'
    if ($ids.Count -gt 0) { $text = '[' + ((@($ids | ForEach-Object { '"' + [string]$_ + '"' })) -join ',') + ']' }
    $file = Get-IdSearchedPath -Config $Config
    $dir = [IO.Path]::GetDirectoryName($file)
    if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $tmp = $file + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding $false))
        if ([IO.File]::Exists($file)) { [IO.File]::Replace($tmp, $file, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $file) }
    }
    finally {
        if ([IO.File]::Exists($tmp)) { try { [IO.File]::Delete($tmp) } catch { } }
    }
}

function Get-PlaceFlags {
    # The flags string of a PC path: one '1' (encrypted) or '0' per segment after the drive.
    # -Entries: Get-TreeEntries of -Config, when the caller has them already (built once per run).
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Path, [object[]]$Entries)
    if ($PSBoundParameters.ContainsKey('Entries')) { $segs = @(Get-TreePlaceSegments -Entries $Entries -Path $Path) }
    else { $segs = @(Get-PlaceSegments -Config $Config -Path $Path) }
    $sb = New-Object System.Text.StringBuilder
    for ($i = 1; $i -lt $segs.Count; $i++) {
        if ($segs[$i].Encrypted) { [void]$sb.Append('1') } else { [void]$sb.Append('0') }
    }
    $sb.ToString()
}

function Test-ReconcileUnder {
    # Internal: true when prefix key $Key is one of $Roots (-OrSelf) or lies under one of them.
    param([string]$Key, $Roots, [switch]$OrSelf)
    foreach ($r in $Roots) {
        if ($Key.Length -gt $r.Length -and $Key.StartsWith($r, [StringComparison]::Ordinal)) { return $true }
        if ($OrSelf -and $Key -ceq $r) { return $true }
    }
    $false
}

function Get-ReconcileParentKey {
    # Internal: the prefix key of the parent folder ('c:\a\b\' -> 'c:\a\'), or $null for a drive root.
    param([string]$Key)
    $t = $Key.TrimEnd('\')
    $i = $t.LastIndexOf('\')
    if ($i -lt 0) { return $null }
    $t.Substring(0, $i + 1)
}

function Update-DirectoryIds {
    # Gives every listed directory of the run an ID file, and settles IDs carried by two PC folders (a copied folder),
    # deciding over all regions at once: every ID file is read first, each ID is decided over all its holders, then
    # the files are written. IDs are lower-cased (config Ids too).
    #   -Listings: @(@{ Region = <region>; Directories = <relative dirs from Get-RegionDirectories> }), in run order.
    #   -Entries:  Get-TreeEntries of -Config, when the caller has them already (otherwise built once here).
    #   Dirs:      @{ StateKey; Rel; Path; Id; Kind; Set; Flags; New; Minted } in listing order. Kind is the region's.
    #              Set for a set-up folder: the region root, and a listed directory that is a configured entry of the
    #              region's kind; its ID is its config entry's Id when it has one. New = the directory had no ID file
    #              before, or it got a new ID because it is a copy. Minted = its ID was created here (New-FolderId),
    #              so it cannot be in PikPak yet. No two Dirs entries of different folders share an ID.
    #   Problems:  @{ StateKey; Path; Id; Message; Kind } (Kind 'folder-duplicate-id' unless said otherwise).
    #   BlockedPaths: every PC path a blocked ID touches (see below): the blocked holders (and every listed directory
    #              under them) and the index paths of the blocked IDs, so the caller can hold back the regions there.
    # Keeper of an ID held by two or more folders: (a) the configured folder whose config Id it is; (b) else the
    # folder at the index's path for it; (c) else the first holder in listing order. Every other holder gets a new
    # ID, and so does every duplicated directory under it. Exception (decided before any keeper, order-independent):
    # a contested ID (all holders carried it from before this run, none pinned, the index has it at a third path)
    # blocks its holders and their subtrees, and the block spreads to every ID with a holder or index path inside a
    # blocked folder; nothing blocked is written or returned in Dirs. One Problem per top-most contested ID. A failed
    # write is a Problem for that directory.
    # An ID file set up as the other kind (set true, kind not the region's) is never overwritten, unless the
    # directory is the configured entry it belongs to (its config Id is that ID, or it has none: the owner changed
    # its kind) or the index has that ID at this very path (its entry was changed in place, e.g. an encrypted folder
    # made part of its synced folder again): a Problem (Kind 'folder-identity-mismatch') for its region, and neither it nor anything under it
    # is written, returned in Dirs, or taken as a holder.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Listings,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Index,
        [object[]]$Entries,
        [hashtable]$MarkerSnapshot,
        [hashtable]$OutsideKeepers,
        [switch]$PlanOnly
    )
    if (-not $PSBoundParameters.ContainsKey('Entries')) { $Entries = @(Get-TreeEntries -Config $Config) }
    $Entries = @($Entries | Where-Object { $null -ne $_ })
    # Config pins: an entry's config Id belongs to its configured folder.
    $pins = New-OrdinalTable
    $entryAt = New-OrdinalTable   # prefix key -> @{ Id (lower-cased or $null); Kind }
    foreach ($e in $Entries) {
        $eid = [string]$e.Entry['Id']
        if (Test-FolderId $eid) { $eid = $eid.ToLowerInvariant() } else { $eid = $null }
        if ($null -ne $eid -and -not $pins.ContainsKey($eid)) { $pins[$eid] = $e.Key }
        if (-not $entryAt.ContainsKey($e.Key)) { $entryAt[$e.Key] = @{ Id = $eid; Kind = [string]$e.Kind } }
    }
    foreach ($l in $Listings) {
        $rid = [string]$l.Region.Id
        if (Test-FolderId $rid) {
            $rid = $rid.ToLowerInvariant()
            if (-not $pins.ContainsKey($rid)) { $pins[$rid] = ConvertTo-PrefixKey ([string]$l.Region.Local) }
        }
    }
    $problems = New-Object System.Collections.Generic.List[object]
    $kindWord = @{ pair = 'a synced folder'; private = 'an encrypted folder' }

    # Read every ID file of the run.
    $all = New-Object System.Collections.Generic.List[object]
    $kindBlocked = New-Object System.Collections.Generic.List[string]
    foreach ($l in $Listings) {
        $region = $l.Region
        $local = [string]$region.Local
        $rkind = [string]$region.Kind
        $rid = [string]$region.Id
        if (Test-FolderId $rid) { $rid = $rid.ToLowerInvariant() } else { $rid = $null }
        # an encrypted region or one inside an encrypted folder: a Problem naming its paths is marked Encrypted
        $renc = ($rkind -eq 'private') -or [bool]$region.InEncrypted
        foreach ($rel in @($l.Directories)) {
            $rel = [string]$rel
            $path = $local
            if ($rel -ne '') { $path = [IO.Path]::Combine($local, $rel) }
            $key = ConvertTo-PrefixKey $path
            $file = if ($null -ne $MarkerSnapshot) { $MarkerSnapshot[$key].Marker }
                    else { Read-DirectoryId -Path $path }
            $pre = $null
            if ($null -ne $file) { $pre = [string]$file.Id }
            $isRoot = ($rel -eq '')
            $entry = $null
            if ($entryAt.ContainsKey($key) -and [string]$entryAt[$key].Kind -eq $rkind) { $entry = $entryAt[$key] }
            $setUp = $isRoot -or ($null -ne $entry)
            $id = $pre
            if ($isRoot -and $null -ne $rid) { $id = $rid }
            elseif ($null -ne $entry -and $null -ne $entry.Id) { $id = $entry.Id }
            if ($null -ne $file -and [bool]$file.Set -and -not [string]::IsNullOrEmpty([string]$file.Kind) -and [string]$file.Kind -ne $rkind) {
                # Its own configured folder (same ID, or an entry without one) changed kind, or the folder the index
                # has at this very path (its entry was changed, e.g. made part of its synced folder again): that is
                # the owner's call, not a folder moved in.
                $own = $setUp -and ($id -ceq $pre)
                if (-not $own -and $Index.ContainsKey($pre) -and (ConvertTo-PrefixKey ([string]$Index[$pre].Path)) -ceq $key) { $own = $true }
                if (-not $kindBlocked.Contains($key) -and -not $own) {
                    $kindBlocked.Add($key)
                    $w = [string]$kindWord[[string]$file.Kind]
                    if ([string]::IsNullOrEmpty($w)) { $w = [string]$file.Kind }
                    $problems.Add(@{
                            StateKey = [string]$region.StateKey; Path = $path; Id = $pre; Kind = 'folder-identity-mismatch'
                            Encrypted = ($renc -or [string]$file.Kind -eq 'private')
                            Message = ('The folder {0} was set up as {1} elsewhere; it was not changed. Open PikPak Sync to sort it out.' -f $path, $w)
                        })
                }
            }
            $all.Add(@{
                    StateKey = [string]$region.StateKey; Rel = $rel; Path = $path; Key = $key; Kind = $rkind; Encrypted = $renc
                    IsRoot = $isRoot; SetUp = $setUp; Pre = $pre; Id = $id; Existed = ($null -ne $file)
                    Carried = ($null -ne $pre -and $pre -ceq $id); Renew = $false; Alias = $null; Minted = $false
                })
        }
    }
    $items = New-Object System.Collections.Generic.List[object]
    $byKey = New-OrdinalTable
    $holders = New-OrdinalTable
    $holderOrder = New-Object System.Collections.Generic.List[string]
    foreach ($item in $all) {
        if (Test-ReconcileUnder -Key $item.Key -Roots $kindBlocked -OrSelf) { continue }
        $items.Add($item)
        $key = $item.Key
        $id = $item.Id
        if ($byKey.ContainsKey($key)) { $item.Alias = $byKey[$key]; continue }
        $byKey[$key] = $item
        if ($null -eq $id) { continue }
        if (-not $holders.ContainsKey($id)) {
            $holders[$id] = New-Object System.Collections.Generic.List[object]
            $holderOrder.Add($id)
        }
        $holders[$id].Add($item)
    }

    # Unsettled IDs: a monotone fixpoint, so the result does not depend on the listing order.
    # Contested: two or more holders, all carrying the ID from before this run, none at its config pin, and the index
    # has it at a path none of them is at. Every holder of a contested ID is blocked with its subtree; then, until
    # nothing changes, every ID with a holder or its index path inside a blocked folder has all its holders blocked.
    # Nothing blocked is written or returned in Dirs.
    $blocked = New-Object System.Collections.Generic.List[string]
    $contested = New-Object System.Collections.Generic.List[string]
    foreach ($id in $holderOrder) {
        $hs = $holders[$id]
        if ($hs.Count -lt 2) { continue }
        if (@($hs | Where-Object { -not $_.Carried }).Count -gt 0) { continue }
        if ($pins.ContainsKey($id) -and @($hs | Where-Object { $_.Key -ceq $pins[$id] }).Count -gt 0) { continue }
        if (-not $Index.ContainsKey($id)) { continue }
        $ik = ConvertTo-PrefixKey ([string]$Index[$id].Path)
        if (@($hs | Where-Object { $_.Key -ceq $ik }).Count -gt 0) { continue }
        $contested.Add($id)
        foreach ($h in $hs) { $blocked.Add($h.Key) }
    }
    do {
        $changed = $false
        foreach ($id in $holderOrder) {
            $hit = $false
            if ($Index.ContainsKey($id)) {
                $hit = Test-ReconcileUnder -Key (ConvertTo-PrefixKey ([string]$Index[$id].Path)) -Roots $blocked -OrSelf
            }
            if (-not $hit) {
                foreach ($h in $holders[$id]) { if (Test-ReconcileUnder -Key $h.Key -Roots $blocked -OrSelf) { $hit = $true } }
            }
            if (-not $hit) { continue }
            foreach ($h in $holders[$id]) {
                if (-not (Test-ReconcileUnder -Key $h.Key -Roots $blocked -OrSelf)) { $blocked.Add($h.Key); $changed = $true }
            }
        }
    } while ($changed)

    # One Problem per contested ID, except one whose holders all lie inside another contested ID's holders (only the
    # top-most is reported). Anchored at its holders sorted by path (OrdinalIgnoreCase): the first is Path, and the
    # message names the first two.
    foreach ($id in $contested) {
        $others = New-Object System.Collections.Generic.List[string]
        foreach ($o in $contested) {
            if ($o -ceq $id) { continue }
            foreach ($h in $holders[$o]) { $others.Add($h.Key) }
        }
        $inside = $true
        foreach ($h in $holders[$id]) { if (-not (Test-ReconcileUnder -Key $h.Key -Roots $others)) { $inside = $false } }
        if ($inside) { continue }
        # Insertion sort: [Array]::Sort(keys, items) called from PowerShell sorts a copy of the items.
        $sorted = New-Object System.Collections.Generic.List[object]
        foreach ($h in $holders[$id]) {
            $at = $sorted.Count
            while ($at -gt 0 -and [StringComparer]::OrdinalIgnoreCase.Compare([string]$sorted[$at - 1].Path, [string]$h.Path) -gt 0) { $at-- }
            $sorted.Insert($at, $h)
        }
        $problems.Add(@{
                StateKey = $sorted[0].StateKey; Path = $sorted[0].Path; Id = $id; Kind = 'folder-duplicate-id'
                Encrypted = ([bool]$sorted[0].Encrypted -or [bool]$sorted[1].Encrypted)
                Message = ('Two folders carry the same ID: {0} and {1}. Open PikPak Sync to choose.' -f $sorted[0].Path, $sorted[1].Path)
            })
    }

    # Every path a blocked ID touches: its holders (and the listed directories under them) and its index path.
    $blockedPaths = New-Object System.Collections.Generic.List[string]
    foreach ($it in $items) { if (Test-ReconcileUnder -Key $it.Key -Roots $blocked -OrSelf) { $blockedPaths.Add([string]$it.Path) } }
    foreach ($id in $holderOrder) {
        $hit = $false
        foreach ($h in $holders[$id]) { if (Test-ReconcileUnder -Key $h.Key -Roots $blocked -OrSelf) { $hit = $true } }
        if ($hit -and $Index.ContainsKey($id)) { $blockedPaths.Add([string]$Index[$id].Path) }
    }

    # Keepers: an ID is decided after the IDs of its holders' ancestors, so a copied folder is settled before the
    # directories under it.
    $renewed = New-Object System.Collections.Generic.List[string]
    if ($null -ne $OutsideKeepers) {
        foreach ($it in $items) {
            if ($it.Id -and $OutsideKeepers.ContainsKey($it.Id)) {
                $it.Renew = $true
                $renewed.Add($it.Key)
            }
        }
    }
    $state = New-OrdinalTable   # ID -> 'deciding' | 'done'
    $decide = $null
    $decide = {
        param([string]$Id)
        if ($state.ContainsKey($Id)) { return }
        $state[$Id] = 'deciding'
        $hs = @($holders[$Id] | Where-Object { -not (Test-ReconcileUnder -Key $_.Key -Roots $blocked -OrSelf) })
        foreach ($h in $hs) {
            $pk = Get-ReconcileParentKey $h.Key
            while ($null -ne $pk) {
                if ($byKey.ContainsKey($pk)) {
                    $aid = $byKey[$pk].Id
                    if ($null -ne $aid -and $holders[$aid].Count -gt 1) { & $decide $aid }
                }
                $pk = Get-ReconcileParentKey $pk
            }
        }
        $keeper = $null
        if ($pins.ContainsKey($Id)) {
            foreach ($h in $hs) { if ($h.Key -ceq $pins[$Id]) { $keeper = $h } }
        }
        if ($null -eq $keeper) {
            $cands = @($hs | Where-Object { -not (Test-ReconcileUnder -Key $_.Key -Roots $renewed) })
            if ($Index.ContainsKey($Id)) {
                $ik = ConvertTo-PrefixKey ([string]$Index[$Id].Path)
                foreach ($c in $cands) { if ($c.Key -ceq $ik) { $keeper = $c } }
            }
            if ($null -eq $keeper -and $cands.Count -gt 0) { $keeper = $cands[0] }
        }
        foreach ($h in $hs) {
            if ([object]::ReferenceEquals($h, $keeper)) { continue }
            $h.Renew = $true
            $renewed.Add($h.Key)
        }
        $state[$Id] = 'done'
    }
    foreach ($id in $holderOrder) {
        if ($holders[$id].Count -gt 1) { & $decide $id }
    }

    # Write, then build Dirs.
    $results = @{}
    for ($n = 0; $n -lt $items.Count; $n++) {
        $it = $items[$n]
        if ($null -ne $it.Alias -or (Test-ReconcileUnder -Key $it.Key -Roots $blocked -OrSelf)) { continue }
        $id = $it.Id
        $new = (-not $it.Existed)
        if ($null -eq $id -or $it.Renew) { $id = New-FolderId; $new = $true; $it.Minted = $true }
        try {
            if (-not $PlanOnly) { Write-DirectoryId -Path $it.Path -Id $id -Kind $it.Kind -Set $it.SetUp | Out-Null }
        }
        catch {
            $problems.Add(@{ StateKey = $it.StateKey; Path = $it.Path; Id = $id; Kind = 'folder-duplicate-id'; Encrypted = [bool]$it.Encrypted; Message = ('Could not write the folder ID in {0}.' -f $it.Path) })
            continue
        }
        $it.Final = $id
        $results[$n] = @{ Id = $id; New = [bool]$new; Minted = [bool]$it.Minted }
    }
    for ($n = 0; $n -lt $items.Count; $n++) {
        $it = $items[$n]
        if ($null -ne $it.Alias) {
            # The same folder listed by a second region: it shares the first listing's result.
            $src = $it.Alias
            if ($null -ne $src.Final) { $results[$n] = @{ Id = $src.Final; New = $false; Minted = $false } }
        }
    }
    $dirs = New-Object System.Collections.Generic.List[object]
    for ($n = 0; $n -lt $items.Count; $n++) {
        if (-not $results.ContainsKey($n)) { continue }
        $it = $items[$n]
        $dirs.Add(@{
                StateKey = $it.StateKey; Rel = $it.Rel; Path = $it.Path; Id = $results[$n].Id; Kind = $it.Kind
                Set = [bool]$it.SetUp; Flags = (Get-PlaceFlags -Config $Config -Path $it.Path -Entries $Entries); New = $results[$n].New
                Minted = $results[$n].Minted
            })
    }
    @{ Dirs = $dirs.ToArray(); Problems = $problems.ToArray(); BlockedPaths = $blockedPaths.ToArray() }
}

function Read-TargetIdSnapshot {
    param([string]$Path)
    $file = Join-Path $Path (Get-DirectoryIdFileName)
    try {
        $attr = [IO.File]::GetAttributes($file)
        if ($attr -band ([IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint)) {
            throw 'A directory ID file is not a regular file.'
        }
        $bytes = [IO.File]::ReadAllBytes($file)
    }
    catch [IO.FileNotFoundException] { return @{ File = $file; Marker = $null; Bytes = $null } }
    $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff)
    $marker = ConvertFrom-DirectoryIdText -Text $text
    if ($null -eq $marker -or -not $marker.Kind) { throw 'A directory ID file could not be validated.' }
    @{ File = $file; Marker = $marker; Bytes = $bytes; Attributes = $attr }
}

function Test-LocalIndexedMarkerPath {
    param([string]$Path)
    # Index files can be stale or tampered with. Refuse UNC/device paths, mapped network drives, and junctions
    # before opening a marker. Walk ancestors from the drive outward so a link cannot redirect the next check.
    if ($Path -notmatch '^[A-Za-z]:\\' -or $Path.Substring(2) -match '[%:*?"<>|]' -or
        (ConvertTo-MirrorPath $Path) -cne $Path) { return $false }
    $root = [IO.Path]::GetPathRoot($Path)
    $drive = New-Object IO.DriveInfo $root
    if ($drive.DriveType -notin @([IO.DriveType]::Fixed, [IO.DriveType]::Removable, [IO.DriveType]::Ram)) { return $false }
    $current = $root
    foreach ($segment in @($Path.Substring($root.Length).Split('\') | Where-Object { $_ })) {
        $current = Join-Path $current $segment
        $attr = [IO.File]::GetAttributes($current)
        if (-not ($attr -band [IO.FileAttributes]::Directory) -or ($attr -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    }
    $true
}

function Get-FirstRootRelocation {
    # Verify one indexed, configured root before moving it across sync regions. No tree search or marker writes.
    param([hashtable]$Config, [hashtable]$Region, [hashtable]$Index, [string]$LogFile)
    $id = ([string]$Region.Id).ToLowerInvariant()
    $old = $Index[$id]
    $from = [string]$old.Path
    $to = [string]$Region.Local
    try {
        if ($old.Kind -cne $Region.Kind -or $from -notmatch '^[A-Za-z]:\\[^\\]' -or
            $from.Substring(2) -match '[%:*?"<>|]|\.pikpak-move-' -or (ConvertTo-MirrorPath $from) -cne $from -or
            (Test-ReconcilePathsOverlap -A $from -B $to)) { return }
        if (-not (Test-LocalIndexedMarkerPath -Path ([IO.Path]::GetDirectoryName($from))) -or
            -not (Test-LocalIndexedMarkerPath -Path $to) -or (Test-Path -LiteralPath $from -ErrorAction Stop)) { return }
        $local = (Read-TargetIdSnapshot -Path $to).Marker
        if ($null -eq $local -or $local.Id -cne $id -or $local.Kind -cne $Region.Kind) { return }

        $entries = @(Get-TreeEntries -Config $Config)
        $fromKey = ConvertTo-PrefixKey $from
        $toKey = ConvertTo-PrefixKey $to
        $toFlags = Get-PlaceFlags -Config $Config -Path $to -Entries $entries
        foreach ($record in $Index.GetEnumerator()) {
            $recordKey = ConvertTo-PrefixKey ([string]$record.Value.Path)
            if ($recordKey.StartsWith($fromKey, [StringComparison]::Ordinal) -and
                (-not ([string]$record.Value.Flags).StartsWith([string]$old.Flags, [StringComparison]::Ordinal) -or
                    ($recordKey -ceq $fromKey -and $record.Key -cne $id))) { return }
        }
        foreach ($entry in $entries) {
            if ($entry.Key.StartsWith($fromKey, [StringComparison]::Ordinal) -or
                (($entry.Stopped -or $entry.Paused) -and $fromKey.StartsWith($entry.Key, [StringComparison]::Ordinal))) { return }
            $prior = $Index[([string]$entry.Entry['Id']).ToLowerInvariant()]
            $carried = $null
            if ($null -ne $prior) {
                $carried = Move-ReconcilePlace -Path $prior.Path -Flags $prior.Flags -FromPath $from -FromFlags $old.Flags -ToPath $to -ToFlags $toFlags
            }
            if ($null -ne $carried) {
                if ($entry.Paused -or $entry.Stopped -or (ConvertTo-PrefixKey $carried.Path) -cne $entry.Key) { return }
            }
            elseif ($entry.Key -cne $toKey -and $entry.Key.StartsWith($toKey, [StringComparison]::Ordinal) -and
                ($entry.Paused -or $entry.Stopped -or (Test-TreeRegionRoot -TreeEntry $entry))) {
                # A whole-root move must not fill the remote location of a separate destination folder.
                return
            }
        }

        $source = ConvertTo-RawPlace -Config $Config -Path $from -Flags $old.Flags -AsGiven
        $destination = ConvertTo-RawPlace -Config $Config -Path $to -Flags $toFlags -Entries $entries
        if ($source -ieq $destination -or $source.StartsWith($destination + '/', [StringComparison]::OrdinalIgnoreCase) -or
            $destination.StartsWith($source + '/', [StringComparison]::OrdinalIgnoreCase)) { return }
        $sourceMarker = $source
        $markerKind = 'synced'
        if ($Region.Kind -eq 'private') {
            $sourceMarker = '{0},remote={1}:' -f [string]$Config.PrivateRemote, (ConvertTo-RcloneQuoted $source)
            $markerKind = 'encrypted'
        }
        $observed = Get-RemoteMarker -RemotePath $sourceMarker -Kind $Region.Kind -LogFile $LogFile
        if ($observed.Failed) { return }
        $alreadyMoved = -not $observed.Found
        if ($alreadyMoved) {
            # Locate can move a plain copy itself. A restart after a successful move can also leave an old index.
            $probe = Invoke-RcloneOutput -Arguments @('lsf', $source, '--max-depth', '1')
            if ($probe.ExitCode -ne 3) { return }
            $observed = Get-RemoteMarker -RemotePath $Region.RemotePath -Kind $Region.Kind -LogFile $LogFile
        }
        if ($observed.Failed -or -not $observed.Found -or $observed.Marker.Id -ine $id -or
            $observed.Marker.Kind -cne $markerKind) { return }
        @{ Id = $id; FromPath = $from; FromFlags = $old.Flags; ToPath = $to; ToFlags = $toFlags; AlreadyMoved = $alreadyMoved }
    }
    catch { return }
}

function Resolve-TargetDirectoryIds {
    # Settle one already-listed region. The caller executes validated moves and commits the index after syncing.
    param($Config, $Region, [AllowEmptyCollection()][string[]]$Directories, [hashtable]$Index, $Searched)
    $failure = @{
        Deferred = $true; Kind = 'first-sync-deferred'; Dirs = @(); Moves = @(); Problems = @()
        Reason = 'The folder IDs could not be settled safely. This folder will be checked in a full sync.'
    }
    $snapshots = New-OrdinalTable
    $attempted = New-Object System.Collections.Generic.List[object]
    try {
        $entries = @(Get-TreeEntries -Config $Config)
        $root = ConvertTo-MirrorPath ([string]$Region.Local)
        $target = ConvertTo-PrefixKey $root
        $targetFlags = Get-PlaceFlags -Config $Config -Path $root -Entries $entries
        $excluded = @($entries | Where-Object {
            $_.Key -cne $target -and $_.Key.StartsWith($target, [StringComparison]::Ordinal) -and
            ($_.Stopped -or $_.Paused -or (Test-TreeRegionRoot -TreeEntry $_))
        } | ForEach-Object Key)
        $pins = New-OrdinalTable
        $pinAt = New-OrdinalTable
        foreach ($entry in $entries) {
            $id = [string]$entry.Entry['Id']
            if (-not (Test-FolderId $id)) { continue }
            $id = $id.ToLowerInvariant()
            $pins[$id] = $entry.Key
            $pinAt[$entry.Key] = $id
        }
        if (Test-FolderId ([string]$Region.Id)) {
            $id = ([string]$Region.Id).ToLowerInvariant()
            $pins[$id] = $target
            $pinAt[$target] = $id
        }

        # Resolve every relative path and read its marker once. Reject traversal and reparse points before reads.
        $safeDirs = New-OrdinalTable
        foreach ($rel in $Directories) {
            if ($rel -match '(^|\\)\.{1,2}(\\|$)|(^|\\)[^\\]*[. ](\\|$)|(^\\|\\$|\\\\)|[/:<>|"*?\x00-\x1f]') { return $failure }
            $path = $root
            foreach ($segment in (@('') + @($rel.Split('\') | Where-Object { $_ }))) {
                if ($segment) { $path = [IO.Path]::Combine($path, $segment) }
                $key = ConvertTo-PrefixKey $path
                if (Test-ReconcileUnder -Key $key -Roots $excluded -OrSelf) { return $failure }
                if (-not $safeDirs.ContainsKey($key)) {
                    $attr = [IO.File]::GetAttributes($path)
                    if (-not ($attr -band [IO.FileAttributes]::Directory) -or ($attr -band [IO.FileAttributes]::ReparsePoint)) {
                        return $failure
                    }
                    $safeDirs[$key] = $true
                }
            }
            if ($snapshots.ContainsKey($key)) { return $failure }
            $snapshots[$key] = Read-TargetIdSnapshot -Path $path
        }
        if (-not $snapshots.ContainsKey($target)) { return $failure }

        # Parked places can block a region even when no listed directory still carries their ID.
        $gone = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        $gonePaths = New-Object System.Collections.Generic.List[string]
        $parked = @($Index.Keys | Where-Object {
            $path = [string]$Index[$_].Path
            $path -match '\.pikpak-move-' -and (ConvertTo-PrefixKey $path).StartsWith($target, [StringComparison]::Ordinal)
        } | Sort-Object { ([string]$Index[$_].Path).Length })
        foreach ($id in $parked) {
            $old = $Index[$id]
            $path = [string]$old.Path
            $key = ConvertTo-PrefixKey $path
            if (Test-ReconcileUnder -Key $key -Roots $excluded -OrSelf) { continue }
            if (-not ([string]$old.Flags).StartsWith($targetFlags, [StringComparison]::Ordinal)) {
                $failure.Kind = 'move-deferred'
                return $failure
            }
            if (-not (Test-ReconcileUnder -Key $key -Roots $gonePaths -OrSelf)) {
                $raw = ConvertTo-RawPlace -Config $Config -Path $path -Flags $old.Flags -AsGiven
                $probe = Invoke-RcloneOutput -Arguments @('lsf', $raw, '--max-depth', '1')
                if ($null -eq $probe -or $probe.ExitCode -ne 3) { $failure.Kind = 'move-deferred'; return $failure }
                $gonePaths.Add($key)
            }
            $null = $gone.Add([string]$id)
        }

        $boundedIndex = New-OrdinalTable
        $outsideKeepers = New-OrdinalTable
        foreach ($key in $snapshots.Keys) {
            $marker = $snapshots[$key].Marker
            $id = if ($pinAt.ContainsKey($key)) { $pinAt[$key] } elseif ($null -ne $marker) { $marker.Id }
            if (-not $id) { continue }
            if ($Index.ContainsKey($id) -and -not $gone.Contains($id)) { $boundedIndex[$id] = $Index[$id] }
            if ($pins.ContainsKey($id) -and $pins[$id] -cne $key -and -not $snapshots.ContainsKey($pins[$id])) {
                $outsideKeepers[$id] = $true
                continue
            }
            if (-not $boundedIndex.ContainsKey($id) -or $outsideKeepers.ContainsKey($id)) { continue }
            $indexed = [string]$boundedIndex[$id].Path
            $indexedKey = ConvertTo-PrefixKey $indexed
            if ($indexedKey.StartsWith($target, [StringComparison]::Ordinal)) { continue }
            if ($pins.ContainsKey($id) -and $snapshots.ContainsKey($pins[$id])) {
                # Never mint a replacement for a pin belonging to this target. The full run settles its move.
                $failure.Kind = 'move-deferred'
                return $failure
            }
            # Only a matching marker at the indexed outside path proves the new holder is a copy.
            if (-not (Test-LocalIndexedMarkerPath -Path $indexed)) { $failure.Kind = 'move-deferred'; return $failure }
            $other = Read-TargetIdSnapshot -Path $indexed
            if ($null -eq $other.Marker -or $other.Marker.Id -cne $id -or $other.Marker.Kind -cne $boundedIndex[$id].Kind) {
                $failure.Kind = 'move-deferred'
                return $failure
            }
            $outsideKeepers[$id] = $true
        }

        $settled = Update-DirectoryIds -Config $Config -Listings @(@{ Region = $Region; Directories = $Directories }) `
            -Index $boundedIndex -Entries $entries -MarkerSnapshot $snapshots -OutsideKeepers $outsideKeepers -PlanOnly
        if ($settled.Problems.Count -gt 0) { $failure.Problems = $settled.Problems; return $failure }
        $plan = Get-ReconcilePlan -Dirs $settled.Dirs -Index $boundedIndex
        foreach ($id in $plan.Unknown) {
            if (-not $Searched.Contains($id) -and -not $gone.Contains($id)) { return $failure }
        }
        foreach ($dir in $settled.Dirs) {
            if (-not $boundedIndex.ContainsKey($dir.Id) -and ($Searched.Contains($dir.Id) -or $gone.Contains($dir.Id))) {
                $dir.New = $true
            }
        }
        foreach ($move in $plan.Moves) {
            if (-not ([string]$move.FromFlags).StartsWith($targetFlags, [StringComparison]::Ordinal) -or
                -not ([string]$move.ToFlags).StartsWith($targetFlags, [StringComparison]::Ordinal)) {
                $failure.Kind = 'move-deferred'
                return $failure
            }
            foreach ($path in @($move.FromPath, $move.ToPath)) {
                $key = ConvertTo-PrefixKey (ConvertTo-MirrorPath $path)
                if ($key -ceq $target -or -not $key.StartsWith($target, [StringComparison]::Ordinal) -or
                    (Test-ReconcileUnder -Key $key -Roots $excluded -OrSelf) -or
                    @($excluded | Where-Object { $_.StartsWith($key, [StringComparison]::Ordinal) }).Count -gt 0) {
                    $failure.Kind = 'move-deferred'
                    return $failure
                }
            }
        }

        foreach ($dir in $settled.Dirs) {
            $snapshot = $snapshots[(ConvertTo-PrefixKey $dir.Path)]
            if ($null -ne $snapshot.Marker -and $snapshot.Marker.Id -ceq $dir.Id -and
                $snapshot.Marker.Kind -ceq $dir.Kind -and $snapshot.Marker.Set -eq $dir.Set) { continue }
            $attempted.Add($snapshot)
            Write-DirectoryId -Path $dir.Path -Id $dir.Id -Kind $dir.Kind -Set $dir.Set | Out-Null
        }
        foreach ($dir in $settled.Dirs) { if ($dir.Minted) { $null = $Searched.Add([string]$dir.Id) } }
        return @{ Deferred = $false; Dirs = $settled.Dirs; Moves = $plan.Moves; Problems = @(); GoneParkedIds = [string[]]@($gone) }
    }
    catch {
        # Revert marker changes on a write failure. Even an unsuccessful rollback must prevent a bisync.
        for ($n = $attempted.Count - 1; $n -ge 0; $n--) {
            $old = $attempted[$n]
            try {
                if ([IO.File]::Exists($old.File)) { [IO.File]::SetAttributes($old.File, [IO.FileAttributes]::Normal) }
                if ($null -eq $old.Bytes) { [IO.File]::Delete($old.File) }
                else {
                    $tmp = $old.File + '.rollback-' + [guid]::NewGuid().ToString('N')
                    try {
                        [IO.File]::WriteAllBytes($tmp, $old.Bytes)
                        if ([IO.File]::Exists($old.File)) { [IO.File]::Replace($tmp, $old.File, [NullString]::Value) }
                        else { [IO.File]::Move($tmp, $old.File) }
                        [IO.File]::SetAttributes($old.File, $old.Attributes)
                    }
                    finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
                }
            }
            catch { $failure.Reason = 'The folder ID update could not be completely restored. This folder needs a full sync.' }
        }
        return $failure
    }
}

function ConvertTo-RawPlace {
    # The raw PikPak place of a PC path: '<Remote>:<MirrorRoot>/<drive>/<seg>/...', each segment whose flag is '1'
    # replaced by its encrypted name (one ConvertTo-EncryptedNames call for all of them; its 'crypt-names-failed'
    # throw propagates). Segments are spelled the way the sync's places are (Get-TreeSpelledSegments: the configured
    # entry's spelling, else the folder's on-disk spelling, else as given), because encrypted names are case-sensitive
    # and a mis-cased stored path must still give the name the sync created.
    # -AsGiven: every segment is spelled exactly as -Path gives it (no configured/on-disk respelling), for places
    # that are where a folder WAS (a move's From, a stored index path): the folder on disk now may be spelled
    # differently (a case-only rename), but PikPak still holds the old spelling.
    # -Entries: Get-TreeEntries of -Config, when the caller has them already (built once per run).
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Flags,
        [switch]$AsGiven,
        [object[]]$Entries
    )
    if ($AsGiven) {
        $p = ConvertTo-MirrorPath $Path
        if ($p -notmatch '^[A-Za-z]:\\') { throw ("not a drive path: '{0}'" -f $Path) }
        $segs = @($p.Split('\') | Where-Object { $_.Length -gt 0 })
        # Canonicalising an 8.3 short name (GetFullPath) also respells every existing segment the way the disk
        # has it now; a segment that only changed case (a case-only rename) keeps the spelling given.
        $given = @($Path.Replace('/', '\').Split('\') | Where-Object { $_.Length -gt 0 })
        if ($given.Count -eq $segs.Count) {
            for ($i = 1; $i -lt $segs.Count; $i++) { if ($segs[$i] -ieq $given[$i]) { $segs[$i] = $given[$i] } }
        }
    }
    else {
        if (-not $PSBoundParameters.ContainsKey('Entries')) { $Entries = @(Get-TreeEntries -Config $Config) }
        $segs = @(Get-TreeSpelledSegments -Entries $Entries -Path $Path)
    }
    if ($Flags.Length -ne $segs.Count - 1) {
        throw ("flags '{0}' do not match the {1} folder segments of '{2}'" -f $Flags, ($segs.Count - 1), $Path)
    }
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add($segs[0].Substring(0, 1))
    $names = New-Object System.Collections.Generic.List[string]
    for ($i = 1; $i -lt $segs.Count; $i++) {
        $parts.Add($segs[$i])
        if ($Flags[$i - 1] -eq '1') { $names.Add($segs[$i]) }
    }
    if ($names.Count -gt 0) {
        $enc = ConvertTo-EncryptedNames -Config $Config -Names $names.ToArray()
        for ($i = 1; $i -lt $segs.Count; $i++) {
            if ($Flags[$i - 1] -eq '1') { $parts[$i] = [string]$enc[$segs[$i]] }
        }
    }
    Join-RemotePath -Remote ([string]$Config.Remote) -Parts (@([string]$Config.MirrorRoot) + $parts.ToArray())
}

function Get-ReconcilePlan {
    # Which PikPak folders must move so PikPak mirrors the PC tree, from the run's directories and the index.
    #   -Dirs:  Update-DirectoryIds .Dirs (all regions): @{ Path; Id; Kind; Flags; New; ... }.
    #   -Index: Get-IdIndex (ID -> @{ Path; Flags; Kind }).
    # Returns @{ Moves = @(@{ Id; FromPath; FromFlags; ToPath; ToFlags; CaseOnly }); Unknown = @(<Id>) }, pure.
    # The moves must be executed strictly in plan order: each FromPath/FromFlags is ancestor-adjusted, i.e. where
    # the folder sits on PikPak after the earlier moves of the plan have run.
    # Directories are judged ancestor-first (by depth, across regions). A not-new indexed directory's index
    # path/flags are first translated through the most specific move already planned whose index path contains
    # them (the prefix swapped for that move's ToPath, flags = its ToFlags for the head segments plus the index
    # flags for the tail), giving where the folder sits now (EffFrom). It is skipped when EffFrom equals its
    # current path (exactly, case-sensitive) and flags; otherwise it is a move from EffFrom to the current place.
    # So a child carried along by its moved parent needs no move, one that went elsewhere does, and a directory
    # left behind at an unchanged path while its old parent moved away is moved back. CaseOnly: EffFrom and the
    # current path differ only in case and the flags are equal (a flags-only change is a real move). Skipped
    # without a move: a directory whose index Kind differs (a kind change is never reconciled) and everything
    # beneath it (the conversion handles that subtree). Unknown: IDs of directories that are neither new nor
    # indexed.
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Dirs,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Index
    )
    $moves = New-Object System.Collections.Generic.List[object]
    $unknown = New-Object System.Collections.Generic.List[string]
    $ordered = @(
        for ($n = 0; $n -lt $Dirs.Count; $n++) {
            $k = ConvertTo-PrefixKey ([string]$Dirs[$n].Path)
            [pscustomobject]@{ N = $n; Depth = ($k.Length - $k.Replace('\', '').Length); Dir = $Dirs[$n]; Key = $k }
        }
    ) | Sort-Object -Property Depth, N
    $planned = New-Object System.Collections.Generic.List[object]
    $converted = New-Object System.Collections.Generic.List[string]
    foreach ($o in $ordered) {
        $d = $o.Dir
        if ([bool]$d.New) { continue }
        $id = [string]$d.Id
        if (-not $Index.ContainsKey($id)) { $unknown.Add($id); continue }
        $e = $Index[$id]
        if ([string]$e.Kind -ne [string]$d.Kind) { $converted.Add($o.Key); continue }
        if (Test-ReconcileUnder -Key $o.Key -Roots $converted) { continue }
        $path = [string]$d.Path
        $flags = [string]$d.Flags
        $effPath = [string]$e.Path
        $effFlags = [string]$e.Flags
        $idxKey = ConvertTo-PrefixKey $effPath

        # Translate through the most specific planned move holding the index path.
        $best = $null
        foreach ($m in $planned) {
            if (-not ($idxKey.Length -gt $m.IdxKey.Length -and $idxKey.StartsWith($m.IdxKey, [StringComparison]::OrdinalIgnoreCase))) { continue }
            if ($null -eq $best -or $m.IdxKey.Length -gt $best.IdxKey.Length) { $best = $m }
        }
        if ($null -ne $best) {
            $tail = $effPath.TrimEnd('\').Substring($best.IdxKey.Length)
            $effPath = $best.ToPath.TrimEnd('\') + '\' + $tail
            $tailFlags = ''
            if ($effFlags.Length -ge $best.IdxSegs) { $tailFlags = $effFlags.Substring($best.IdxSegs) }
            $effFlags = $best.ToFlags + $tailFlags
        }
        if ($effPath -ceq $path -and $effFlags -ceq $flags) { continue }

        $moves.Add(@{
                Id = $id; FromPath = $effPath; FromFlags = $effFlags; ToPath = $path; ToFlags = $flags
                CaseOnly = ($effPath.Equals($path, [StringComparison]::OrdinalIgnoreCase) -and $effFlags -ceq $flags)
            })
        $planned.Add(@{
                IdxKey = $idxKey; IdxSegs = ($idxKey.Length - $idxKey.Replace('\', '').Length) - 1
                ToPath = $path; ToFlags = $flags
            })
    }
    @{ Moves = $moves.ToArray(); Unknown = $unknown.ToArray() }
}

function Find-RemoteDirectoryIds {
    # Searches PikPak for directory IDs the local index has never seen (a reinstall, a new PC): where is that folder
    # now? One recursive listing of every .pikpak-id file under <Remote>:<MirrorRoot> (the plain name, plus the
    # encrypted name from ConvertTo-EncryptedNames). When the encrypted name cannot be computed: with configured
    # PrivatePaths the search throws (an encrypted folder could be missed), without any it is a plain-only search
    # (logged; no cryptdecode is needed, every segment is plain). A listing that exits 3 (MirrorRoot not found) is an
    # empty result.
    # The candidate files are read in raw-path order (ordinal), so with the same ID in two files the first path wins,
    # whatever order rclone listed them in. A plain body is read with `rclone cat` on the plain remote, an encrypted
    # one through <PrivateRemote>,remote='<Remote>:<MirrorRoot>/<raw parent>':.pikpak-id. Only bodies whose id is in
    # -Ids (case-insensitive, reported lower-cased) with kind pair|private are kept. Reading stops
    # once every requested ID is found. A `cat` that fails is never taken for "not found": when, at the end, a
    # requested ID is still unfound and any file could not be read, it throws 'id-search-failed: <n> ID file(s) could
    # not be read'.
    # Only the matched files' paths are decoded (ConvertFrom-EncryptedNames: `rclone cryptdecode <PrivateRemote>: --
    # <segs>` in calls of at most 100 segments). A decoded segment ('<seg> <TAB> <decoded>') is stored encrypted (flag '1', PC name = decoded
    # name); one that fails ('<seg> <TAB> Failed to decrypt', exit 0) is plain (flag '0'). The PC path is
    # '<drive>:\seg\...', the drive letter as PikPak has it (never re-cased: a config with 'd:\...' places its
    # folders under 'd').
    # Returns an ordinal table ID -> @{ Path; Flags; Kind} (the index entry shape). Throws 'id-search-failed:
    # <detail>' as above, when the listing or a decode call fails.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Ids,
        [Parameter(Mandatory)][string]$LogFile
    )
    $found = New-OrdinalTable
    $wanted = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($i in @($Ids)) { if (-not [string]::IsNullOrEmpty($i) -and -not $wanted.ContainsKey($i)) { $wanted[$i] = $i.ToLowerInvariant() } }
    if ($wanted.Count -eq 0) { return $found }

    $idName = Get-DirectoryIdFileName
    $privateRemote = [string]$Config.PrivateRemote
    if ([string]::IsNullOrWhiteSpace($privateRemote)) { $privateRemote = 'private' }
    $base = Join-RemotePath -Remote ([string]$Config.Remote) -Parts @([string]$Config.MirrorRoot)

    $encName = $null
    $encError = $null
    try { $encName = [string](ConvertTo-EncryptedNames -Config $Config -Names @($idName))[$idName] }
    catch { $encName = $null; $encError = $_.Exception.Message }
    if ([string]::IsNullOrEmpty($encName)) {
        $encName = $null
        if ($null -eq $encError) { $encError = 'no encrypted name returned' }
        if (@($Config.PrivatePaths | Where-Object { $null -ne $_ }).Count -gt 0) {
            throw ('id-search-failed: the encrypted ID file name is unavailable: ' + $encError)
        }
        try { Write-MirrorLog -Config $Config -Message ('id-search: encrypted ID file name unavailable, searching plain ID files only: ' + $encError) } catch { }
    }

    $ls = @('lsf', '-R', '--files-only', '--include', ('**/' + $idName))
    if ($null -ne $encName) { $ls += @('--include', ('**/' + $encName)) }
    $ls += @($base, '--log-level', 'INFO', '--log-file', $LogFile)
    $r = Invoke-RcloneOutput -Arguments $ls
    if ([int]$r.ExitCode -eq 3) { return $found }   # directory not found: nothing is mirrored yet
    if ([int]$r.ExitCode -ne 0) { throw ('id-search-failed: rclone lsf exit code {0} for {1}' -f $r.ExitCode, $base) }

    # The ID files: raw segments, the drive letter first and the file name last. Sorted by raw path (ordinal).
    $files = New-Object System.Collections.Generic.List[object]
    foreach ($line in @($r.Output)) {
        $raw = ([string]$line).Trim().Trim('/')
        if ($raw -eq '') { continue }
        $segs = @($raw.Split('/'))
        if ($segs.Count -lt 2 -or $segs[0] -notmatch '\A[A-Za-z]\z') { continue }
        $leaf = $segs[$segs.Count - 1]
        $encrypted = ($null -ne $encName -and $leaf -ceq $encName)
        if (-not $encrypted -and $leaf -cne $idName) { continue }
        $files.Add(@{ Raw = $raw; Segs = $segs; Encrypted = $encrypted })
    }
    $byRaw = New-Object 'System.Collections.Generic.SortedDictionary[string,object]' ([StringComparer]::Ordinal)
    foreach ($f in $files) { $byRaw[[string]$f.Raw] = $f }
    $files = @($byRaw.Values)

    # Read in order; stop when every requested ID has its file.
    $hits = New-Object System.Collections.Generic.List[object]
    $matched = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $unread = 0
    foreach ($f in $files) {
        if ($matched.Count -ge $wanted.Count) { break }
        $segs = $f.Segs
        if ($f.Encrypted) {
            $parentRaw = ($segs[0..($segs.Count - 2)]) -join '/'
            $parentBase = Join-RemotePath -Remote ([string]$Config.Remote) -Parts @([string]$Config.MirrorRoot, $parentRaw)
            $target = '{0},remote={1}:{2}' -f $privateRemote, (ConvertTo-RcloneQuoted $parentBase), $idName
        }
        else { $target = Join-RemotePath -Remote ([string]$Config.Remote) -Parts @([string]$Config.MirrorRoot, [string]$f.Raw) }
        $c = Invoke-RcloneOutput -Arguments @('cat', $target, '--log-level', 'INFO', '--log-file', $LogFile)
        if ([int]$c.ExitCode -ne 0) {
            $unread++
            try { Write-MirrorLog -Config $Config -Message ('id-search: cannot read {0} (rclone cat exit code {1})' -f $f.Raw, $c.ExitCode) } catch { }
            continue
        }
        $body = ConvertFrom-DirectoryIdText -Text ((@($c.Output) | ForEach-Object { [string]$_ }) -join "`n")
        if ($null -eq $body -or -not $wanted.ContainsKey([string]$body.Id)) { continue }
        if ([string]$body.Kind -ne 'pair' -and [string]$body.Kind -ne 'private') { continue }
        $id = $wanted[[string]$body.Id]
        if (-not $matched.Add($id)) { continue }
        $hits.Add(@{ Id = $id; File = $f; Kind = [string]$body.Kind })
    }
    if ($matched.Count -lt $wanted.Count -and $unread -gt 0) {
        throw ('id-search-failed: {0} ID file(s) could not be read' -f $unread)
    }

    # Decode the matched paths' segments only (none when no encrypted name exists: everything is plain).
    $decoded = New-OrdinalTable
    if ($null -ne $encName) {
        $distinct = New-OrdinalTable
        $names = New-Object System.Collections.Generic.List[string]
        foreach ($m in $hits) {
            for ($k = 1; $k -lt $m.File.Segs.Count - 1; $k++) {
                $s = [string]$m.File.Segs[$k]
                if (-not $distinct.ContainsKey($s)) { $distinct[$s] = $true; $names.Add($s) }
            }
        }
        try { $decoded = ConvertFrom-EncryptedNames -Config $Config -Names $names.ToArray() }
        catch {
            $msg = $_.Exception.Message
            $pre = 'crypt-decode-failed: '
            if ($msg.StartsWith($pre, [StringComparison]::Ordinal)) { throw ('id-search-failed: ' + $msg.Substring($pre.Length)) }
            throw
        }
    }

    foreach ($m in $hits) {
        $segs = $m.File.Segs
        $pc = New-Object System.Collections.Generic.List[string]
        $flags = New-Object System.Text.StringBuilder
        for ($k = 1; $k -lt $segs.Count - 1; $k++) {
            $s = [string]$segs[$k]
            if ($decoded.ContainsKey($s)) { $pc.Add([string]$decoded[$s]); [void]$flags.Append('1') }
            else { $pc.Add($s); [void]$flags.Append('0') }
        }
        $path = [string]$segs[0] + ':\' + ($pc -join '\')
        $found[$m.Id] = @{ Path = $path; Flags = $flags.ToString(); Kind = $m.Kind }
    }
    $found
}

function Move-ReconcilePlace {
    # Internal: where a PC path + flags sits once the folder at $FromPath/$FromFlags is at $ToPath/$ToFlags, as
    # @{ Path; Flags }; $null when the path is neither $FromPath nor under it (prefix keys, case-insensitive).
    param([string]$Path, [string]$Flags, [string]$FromPath, [string]$FromFlags, [string]$ToPath, [string]$ToFlags)
    $key = ConvertTo-PrefixKey $Path
    $fromKey = ConvertTo-PrefixKey $FromPath
    if (-not $key.StartsWith($fromKey, [StringComparison]::Ordinal)) { return $null }
    $tail = $Path.TrimEnd('\').Substring($FromPath.TrimEnd('\').Length).TrimStart('\')
    $newPath = $ToPath.TrimEnd('\')
    if ($tail -ne '') { $newPath = $newPath + '\' + $tail }
    elseif ($newPath -match '\A[A-Za-z]:\z') { $newPath += '\' }
    $tailFlags = ''
    if ($Flags.Length -gt $FromFlags.Length) { $tailFlags = $Flags.Substring($FromFlags.Length) }
    @{ Path = $newPath; Flags = ($ToFlags + $tailFlags) }
}

function Move-ReconcileIndexPlaces {
    # Internal: rewrites every index entry at $FromPath or under it to the same place under $ToPath (flags too);
    # with -Remove the entries are deleted instead. Entries are replaced, never changed in place.
    param([hashtable]$Index, [string]$FromPath, [string]$FromFlags, [string]$ToPath, [string]$ToFlags, [switch]$Remove)
    foreach ($id in @($Index.Keys)) {
        $e = $Index[$id]
        $n = Move-ReconcilePlace -Path ([string]$e.Path) -Flags ([string]$e.Flags) -FromPath $FromPath -FromFlags $FromFlags -ToPath $ToPath -ToFlags $ToFlags
        if ($null -eq $n) { continue }
        if ($Remove) { $Index.Remove($id); continue }
        $Index[$id] = @{ Path = $n.Path; Flags = $n.Flags; Kind = [string]$e.Kind }
    }
}

function Test-ReconcileEncryptedMove {
    # True when a move touches an encrypted folder or anything inside one: a '1' flag (an encrypted segment on the way,
    # the folder itself included) in either place, or an encrypted-kind entry. Its log lines then name the folder only
    # by its Id (no PC path, no exception text).
    param([string]$FromFlags, [string]$ToFlags, [string]$Kind)
    ($Kind -eq 'private') -or ($FromFlags.IndexOf('1') -ge 0) -or ($ToFlags.IndexOf('1') -ge 0)
}

function Invoke-ReconcileMoves {
    # Executes a Get-ReconcilePlan's moves on PikPak, strictly in plan order, with server-side `rclone moveto` on the
    # plain remote (encrypted segments are moved by their encrypted names; the crypt remote is never used). Every
    # rclone call is logged to -LogFile. -Index is updated in place.
    # Per move (From/To = ConvertTo-RawPlace of the move's From*/To*):
    #   1. `lsf <From> --max-depth 1` exit 3 (source missing): Dropped; the index entry and the entries under its
    #      place are removed. The plan goes on.
    #   2. `lsf <To> --max-depth 1` exit 0: when the place (or a folder holding it) is the From of a LATER move, that
    #      folder is first parked at '<its place>.pikpak-move-<8 hex>' (the later moves and the index entries under
    #      it follow it there), so swaps and chains converge in one run; otherwise Failed 'folder-identity-mismatch'.
    #   3. `moveto <From> <To>` (CaseOnly: via '<To>.pikpak-move-<8 hex>', with the target checked once the source
    #      has left; a different folder found there sends the source back and fails 'folder-identity-mismatch').
    #      A failure is 'move-failed' (any parked folder is moved back first).
    #   4. On success the index entries at FromPath or under it are rewritten to ToPath (and ToFlags).
    # The first Failed move stops the run: the moves after it are returned as Deferred (their From may be stale).
    # From places (and the parked and temporary places derived from them) are spelled as given (ConvertTo-RawPlace
    # -AsGiven): they name where a folder was, whatever its spelling on disk now; To places take the tree spelling.
    # The target must be the occupant's raw place or lie under it (exact, checked before parking), else
    # 'folder-identity-mismatch' and nothing is parked.
    # A move back (of a parked folder, or of a case-only source) happens only when `lsf` finds its destination free
    # (exit 3); otherwise the folder stays at its temporary place and the index points there.
    # A temporary place is the raw place of the PC path '<path>.pikpak-move-<hex>' with the same flags, so an index
    # entry left there (a move back that failed or was not made) still names where the folder is. So a returned
    # move's FromPath (Failed, Deferred) may be such a temporary path.
    # Returns @{ Moved = @(<move>); Failed = @(@{ Move; Kind; Message }); Dropped = @(<move>); Deferred = @(<move>) }.
    # The moves returned are copies; the plan given is not changed. -Entries: Get-TreeEntries of -Config, when the
    # caller has them already (otherwise built once here).
    # -LogAsId: every log line names a folder only as 'folder Id <id>' and a failure by its exception's type name (no
    # PC path, raw place or exception text), for callers that may move folders inside an encrypted folder (the change
    # of kind). The rclone log file (-LogFile) is unchanged.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Index,
        [Parameter(Mandatory)][string]$LogFile,
        [object[]]$Entries,
        [switch]$LogAsId
    )
    if (-not $PSBoundParameters.ContainsKey('Entries')) { $Entries = @(Get-TreeEntries -Config $Config) }
    $moves = @(
        foreach ($p in @($Plan.Moves)) {
            if ($null -eq $p) { continue }
            @{
                Id = [string]$p.Id; FromPath = [string]$p.FromPath; FromFlags = [string]$p.FromFlags
                ToPath = [string]$p.ToPath; ToFlags = [string]$p.ToFlags; CaseOnly = [bool]$p.CaseOnly
            }
        }
    )
    $moved = New-Object System.Collections.Generic.List[object]
    $failed = New-Object System.Collections.Generic.List[object]
    $dropped = New-Object System.Collections.Generic.List[object]
    $deferred = New-Object System.Collections.Generic.List[object]
    $logArgs = @('--log-level', 'INFO', '--log-file', $LogFile)
    $mismatch = 'PikPak already has a folder at {0}; it was not replaced. Open PikPak Sync to sort it out.'
    $moveFail = 'PikPak could not move {0} to {1}. See the log: {2}'

    for ($k = 0; $k -lt $moves.Count; $k++) {
        $m = $moves[$k]
        $fail = $null
        $park = $null
        $kind = ''
        if ($Index.ContainsKey($m.Id)) { $kind = [string]$Index[$m.Id].Kind }
        try {
            $from = ConvertTo-RawPlace -Config $Config -Path $m.FromPath -Flags $m.FromFlags -AsGiven
            $to = ConvertTo-RawPlace -Config $Config -Path $m.ToPath -Flags $m.ToFlags -Entries $Entries
            $s = Invoke-RcloneOutput -Arguments (@('lsf', $from, '--max-depth', '1') + $logArgs)
            if ([int]$s.ExitCode -eq 3) {
                Move-ReconcileIndexPlaces -Index $Index -FromPath $m.FromPath -FromFlags $m.FromFlags -ToPath $m.FromPath -ToFlags $m.FromFlags -Remove
                if ($Index.ContainsKey($m.Id)) { $Index.Remove($m.Id) }
                $dropped.Add($m)
                $text = 'reconcile: {0} is no longer on PikPak ({1}); the move to {2} was dropped' -f $m.FromPath, $from, $m.ToPath
                if ($LogAsId -or (Test-ReconcileEncryptedMove -FromFlags $m.FromFlags -ToFlags $m.ToFlags -Kind $kind)) { $text = 'reconcile: folder Id {0} is no longer on PikPak; its move was dropped' -f $m.Id }
                try { Write-MirrorLog -Config $Config -Message $text } catch { }
                continue
            }
            if ([int]$s.ExitCode -ne 0) { throw ('rclone lsf exit code {0} for {1}' -f $s.ExitCode, $from) }
            $hex = [guid]::NewGuid().ToString('N').Substring(0, 8)

            if ($m.CaseOnly) {
                $tempPath = $m.ToPath.TrimEnd('\') + '.pikpak-move-' + $hex
                $temp = ConvertTo-RawPlace -Config $Config -Path $tempPath -Flags $m.ToFlags -AsGiven
                $r = Invoke-RcloneOutput -Arguments (@('moveto', $from, $temp) + $logArgs)
                if ([int]$r.ExitCode -ne 0) { throw ('rclone moveto exit code {0}' -f $r.ExitCode) }
                $t = Invoke-RcloneOutput -Arguments (@('lsf', $to, '--max-depth', '1') + $logArgs)
                $r2 = $null
                if ([int]$t.ExitCode -eq 3) { $r2 = Invoke-RcloneOutput -Arguments (@('moveto', $temp, $to) + $logArgs) }
                if ($null -eq $r2 -or [int]$r2.ExitCode -ne 0) {
                    # Send the source back, only onto a free place; otherwise (or when that fails) the index follows
                    # it to the temporary place.
                    $back = $false
                    $f = Invoke-RcloneOutput -Arguments (@('lsf', $from, '--max-depth', '1') + $logArgs)
                    if ([int]$f.ExitCode -eq 3) {
                        $b = Invoke-RcloneOutput -Arguments (@('moveto', $temp, $from) + $logArgs)
                        $back = ([int]$b.ExitCode -eq 0)
                    }
                    if (-not $back) {
                        $text = 'reconcile: {0} stays at {1}' -f $m.FromPath, $tempPath
                        if ($LogAsId -or (Test-ReconcileEncryptedMove -FromFlags $m.FromFlags -ToFlags $m.ToFlags -Kind $kind)) { $text = 'reconcile: folder Id {0} stays at its temporary place' -f $m.Id }
                        try { Write-MirrorLog -Config $Config -Message $text } catch { }
                        Move-ReconcileIndexPlaces -Index $Index -FromPath $m.FromPath -FromFlags $m.FromFlags -ToPath $tempPath -ToFlags $m.ToFlags
                    }
                    if ([int]$t.ExitCode -eq 0) { $fail = @{ Kind = 'folder-identity-mismatch'; Message = ($mismatch -f $m.ToPath) } }
                    elseif ($null -eq $r2) { throw ('rclone lsf exit code {0} for {1}' -f $t.ExitCode, $to) }
                    else { throw ('rclone moveto exit code {0}' -f $r2.ExitCode) }
                }
            }
            else {
                $t = Invoke-RcloneOutput -Arguments (@('lsf', $to, '--max-depth', '1') + $logArgs)
                if ([int]$t.ExitCode -eq 0) {
                    # Occupied: by a folder a later move takes away (the outermost such From)?
                    $toKey = ConvertTo-PrefixKey $m.ToPath
                    $occ = $null
                    for ($j = $k + 1; $j -lt $moves.Count; $j++) {
                        $c = $moves[$j]
                        $cKey = ConvertTo-PrefixKey $c.FromPath
                        if (-not $toKey.StartsWith($cKey, [StringComparison]::Ordinal)) { continue }
                        if (-not $m.ToFlags.StartsWith($c.FromFlags, [StringComparison]::Ordinal)) { continue }
                        if ($null -eq $occ -or $cKey.Length -lt (ConvertTo-PrefixKey $occ.FromPath).Length) { $occ = $c }
                    }
                    if ($null -eq $occ) { $fail = @{ Kind = 'folder-identity-mismatch'; Message = ($mismatch -f $m.ToPath) } }
                    else {
                        $park = @{ Id = $occ.Id; Path = $occ.FromPath; Flags = $occ.FromFlags; TempPath = ($occ.FromPath.TrimEnd('\') + '.pikpak-move-' + $hex) }
                        $park.Raw = ConvertTo-RawPlace -Config $Config -Path $park.Path -Flags $park.Flags -AsGiven
                        $park.TempRaw = ConvertTo-RawPlace -Config $Config -Path $park.TempPath -Flags $park.Flags -AsGiven
                        # The target must really be that place or lie under it (raw names, exact), or parking it
                        # would not clear the target.
                        if (-not ($to -ceq $park.Raw -or $to.StartsWith($park.Raw + '/', [StringComparison]::Ordinal))) {
                            $park = $null
                            $fail = @{ Kind = 'folder-identity-mismatch'; Message = ($mismatch -f $m.ToPath) }
                        }
                    }
                    if ($null -ne $park) {
                        $r = Invoke-RcloneOutput -Arguments (@('moveto', $park.Raw, $park.TempRaw) + $logArgs)
                        if ([int]$r.ExitCode -ne 0) { $park = $null; throw ('rclone moveto exit code {0}' -f $r.ExitCode) }
                        # The parked folder's index entries and the From of the moves still to run follow it.
                        Move-ReconcileIndexPlaces -Index $Index -FromPath $park.Path -FromFlags $park.Flags -ToPath $park.TempPath -ToFlags $park.Flags
                        for ($j = $k; $j -lt $moves.Count; $j++) {
                            $n = Move-ReconcilePlace -Path $moves[$j].FromPath -Flags $moves[$j].FromFlags -FromPath $park.Path -FromFlags $park.Flags -ToPath $park.TempPath -ToFlags $park.Flags
                            if ($null -ne $n) { $moves[$j].FromPath = $n.Path; $moves[$j].FromFlags = $n.Flags }
                        }
                        $from = ConvertTo-RawPlace -Config $Config -Path $m.FromPath -Flags $m.FromFlags -AsGiven
                    }
                }
                elseif ([int]$t.ExitCode -ne 3) { throw ('rclone lsf exit code {0} for {1}' -f $t.ExitCode, $to) }
                if ($null -eq $fail) {
                    $r = Invoke-RcloneOutput -Arguments (@('moveto', $from, $to) + $logArgs)
                    if ([int]$r.ExitCode -ne 0) { throw ('rclone moveto exit code {0}' -f $r.ExitCode) }
                    $park = $null
                }
            }
            if ($null -eq $fail) {
                Move-ReconcileIndexPlaces -Index $Index -FromPath $m.FromPath -FromFlags $m.FromFlags -ToPath $m.ToPath -ToFlags $m.ToFlags
                $moved.Add($m)
                continue
            }
        }
        catch {
            $fail = @{ Kind = 'move-failed'; Message = ($moveFail -f $m.FromPath, $m.ToPath, $LogFile) }
            $text = 'reconcile: moving {0} to {1} failed: {2}' -f $m.FromPath, $m.ToPath, $_.Exception.Message
            if ($LogAsId -or (Test-ReconcileEncryptedMove -FromFlags $m.FromFlags -ToFlags $m.ToFlags -Kind $kind)) { $text = 'reconcile: moving folder Id {0} failed ({1})' -f $m.Id, $_.Exception.GetType().Name }
            try { Write-MirrorLog -Config $Config -Message $text } catch { }
        }

        # Failed: move a parked folder back (and its entries and the later Froms with it), then stop.
        if ($null -ne $park) {
            $b = $null
            try {
                $f = Invoke-RcloneOutput -Arguments (@('lsf', $park.Raw, '--max-depth', '1') + $logArgs)
                if ([int]$f.ExitCode -eq 3) { $b = Invoke-RcloneOutput -Arguments (@('moveto', $park.TempRaw, $park.Raw) + $logArgs) }
            }
            catch { $b = $null }
            if ($null -ne $b -and [int]$b.ExitCode -eq 0) {
                Move-ReconcileIndexPlaces -Index $Index -FromPath $park.TempPath -FromFlags $park.Flags -ToPath $park.Path -ToFlags $park.Flags
                for ($j = $k; $j -lt $moves.Count; $j++) {
                    $n = Move-ReconcilePlace -Path $moves[$j].FromPath -Flags $moves[$j].FromFlags -FromPath $park.TempPath -FromFlags $park.Flags -ToPath $park.Path -ToFlags $park.Flags
                    if ($null -ne $n) { $moves[$j].FromPath = $n.Path; $moves[$j].FromFlags = $n.Flags }
                }
            }
            else {
                $text = 'reconcile: {0} stays parked at {1}' -f $park.Path, $park.TempPath
                if ($LogAsId -or (Test-ReconcileEncryptedMove -FromFlags ([string]$park.Flags + [string]$m.FromFlags) -ToFlags $m.ToFlags -Kind $kind)) { $text = 'reconcile: folder Id {0} stays parked at a temporary place' -f $park.Id }
                try { Write-MirrorLog -Config $Config -Message $text } catch { }
            }
        }
        $failed.Add(@{ Move = $m; Kind = $fail.Kind; Message = $fail.Message })
        for ($j = $k + 1; $j -lt $moves.Count; $j++) { $deferred.Add($moves[$j]) }
        break
    }
    @{ Moved = $moved.ToArray(); Failed = $failed.ToArray(); Dropped = $dropped.ToArray(); Deferred = $deferred.ToArray() }
}

function Get-RegionForPath {
    # The region of -Regions that holds the PC path -Path: the one whose Local is the path or its closest ancestor
    # (prefix keys, OrdinalIgnoreCase), so a nested region root wins over the region around it. $null when none.
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Regions,
        [Parameter(Mandatory)][string]$Path
    )
    $key = ConvertTo-PrefixKey $Path
    $best = $null
    $bestLen = -1
    foreach ($r in $Regions) {
        if ($null -eq $r -or [string]::IsNullOrEmpty([string]$r.Local)) { continue }
        $rk = ConvertTo-PrefixKey ([string]$r.Local)
        if ($rk.Length -gt $bestLen -and $key.StartsWith($rk, [StringComparison]::OrdinalIgnoreCase)) { $best = $r; $bestLen = $rk.Length }
    }
    $best
}

function Test-ReconcilePathsOverlap {
    # Internal: true when PC path $A is $B, or one lies under the other (prefix keys).
    param([string]$A, [string]$B)
    $ka = ConvertTo-PrefixKey $A
    $kb = ConvertTo-PrefixKey $B
    $ka.StartsWith($kb, [StringComparison]::Ordinal) -or $kb.StartsWith($ka, [StringComparison]::Ordinal)
}

function Invoke-RunReconcile {
    # The reconcile pass of a run (Invoke-MirrorRun), before any sync: PikPak is brought to the PC's folder tree by
    # server-side moves, so a folder moved or renamed on the PC is not uploaded again.
    #   -Regions:    the regions to list, in run order (with a place, the PC folder there, the read-only ID check
    #                passed), paused and unselected ones included, so a folder moved into one of them is seen.
    #   -AllRegions: every region of the config (Get-SyncRegions), to tell which region holds a path.
    #   -Index:      Get-IdIndex; updated in place (search results, moves) and saved once the moves are done.
    #   -Searched:   Get-IdSearched; updated in place (IDs searched for and not found, IDs created this run) and
    #                saved with the index.
    #   -Context:    the run's log context (New-RunLogFile).
    #   -Selected:   in a run of some folders, their StateKeys; $null for a full run.
    # A region syncs this run when it is one of -Regions, not paused, selected (when -Selected is given) and not
    # skipped by this pass.
    # 1. Per region: Update-FolderFilterFile, then Get-RegionDirectories through that filter file. A throw skips
    #    the region: 'crypt-names-failed' (its message), 'dir-list-failed', else 'other'.
    # 2. Update-DirectoryIds once over every listing (one set of tree entries for the whole pass). A Problem skips
    #    its region (its Kind, default 'folder-duplicate-id'); so does every region holding one of its BlockedPaths
    #    ('folder-duplicate-id', the message of the first same-ID Problem). The IDs it created (Minted) go into
    #    -Searched at once: they cannot be in PikPak, so they never trigger a search.
    # 3. Get-ReconcilePlan over every listed directory. Unknown IDs not in -Searched are searched in PikPak
    #    (Find-RemoteDirectoryIds), the results merged into the index (and removed from -Searched) and the plan made
    #    again; the IDs not found are added to -Searched. When the search fails nothing is added, the regions
    #    holding a searched ID are skipped ('id-search-failed') and it is tried again at the next run.
    # 4. A planned move is held back (not made) when the region holding its To place does not sync this run, in a
    #    run of some folders when the region holding its From place is not selected, or when its places overlap a
    #    held-back move's. Every region a held-back move touches that would sync is skipped ('move-deferred': it
    #    waits until both sides can sync, so nothing is deleted and uploaded again); repeated until nothing
    #    changes. The other moves run (Invoke-ReconcileMoves). A Failed move skips the regions holding its From and
    #    To places (its Kind and Message); a Deferred one those of its From and To ('move-deferred'). A Moved or
    #    Dropped move forces a resync of the regions holding its From and To places.
    # 5. A region holding an index entry at a temporary '.pikpak-move-' place with no PC folder there (a folder
    #    left parked by this run or an earlier one) is skipped ('move-deferred', logged): its sync would delete it.
    #    Unless no listed directory carries its ID and its region syncs: then `lsf <raw place> --max-depth 1` says
    #    whether PikPak still has it (exit 3: gone, the entry and those under it are dropped and nothing waits).
    # 6. Save-IdIndex and Save-IdSearched when anything changed them (a failed save is logged).
    # Returns @{ Skips = @{ <StateKey> = @{ Kind; Message; Log } } (the first reason per region); Forced =
    # HashSet of StateKeys (OrdinalIgnoreCase); Dirs = @{ <StateKey> = List of Update-DirectoryIds Dirs };
    # Filters = @{ <StateKey> = Update-FolderFilterFile result }; Moved = <count of moves made> }.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Regions,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$AllRegions,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Index,
        [Parameter(Mandatory)][AllowEmptyCollection()]$Searched,
        [Parameter(Mandatory)][hashtable]$Context,
        [AllowNull()][AllowEmptyCollection()][string[]]$Selected,
        [hashtable]$MarkerRecovery,
        [switch]$ExpandSelected
    )
    $skips = @{}
    $forced = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $dirsBy = @{}
    $filters = @{}
    $moved = 0
    $added = New-Object 'System.Collections.Generic.List[string]'
    $metrics = @{ Listed = 0; Dirs = 0; ListMs = 0; IdSearchIds = 0; IdSearchMs = 0; MovesPlanned = 0; MovesMade = 0; Expanded = 0 }
    $treeEntries = @(Get-TreeEntries -Config $Config)
    $sel = $null
    if ($null -ne $Selected) {
        $sel = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($k in $Selected) { [void]$sel.Add([string]$k) }
    }
    $syncing = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($r in $Regions) {
        if ($null -eq $r -or [bool]$r.Paused) { continue }
        if ($null -ne $sel -and -not $sel.Contains([string]$r.StateKey)) { continue }
        [void]$syncing.Add([string]$r.StateKey)
    }
    $skip = {
        # -Encrypted: the message may name an encrypted folder (a move that touches one), so the run logs it by kind only.
        param($Key, $Kind, $Message, $Log, $Encrypted)
        if (-not $skips.ContainsKey([string]$Key)) { $skips[[string]$Key] = @{ Kind = $Kind; Message = $Message; Log = $Log; Encrypted = [bool]$Encrypted } }
    }
    $newLog = {
        param($Label)
        $p = New-RunLogFile -Context $Context -Label $Label
        $d = [IO.Path]::GetDirectoryName($p)
        if (-not [IO.Directory]::Exists($d)) { [void][IO.Directory]::CreateDirectory($d) }
        $p
    }
    $log = { param($Message) try { Write-MirrorLog -Config $Config -Message ('reconcile: ' + $Message) } catch { } }
    $ownerOf = { param($Path) Get-RegionForPath -Regions $AllRegions -Path $Path }
    $isSyncing = { param($Region) ($null -ne $Region) -and $syncing.Contains([string]$Region.StateKey) -and -not $skips.ContainsKey([string]$Region.StateKey) }
    $deferredMsg = 'Some folders could not be moved in PikPak yet; {0} will sync after they are.'

    # 1. Listings.
    $listTime = New-Object Diagnostics.Stopwatch
    $listings = New-Object System.Collections.Generic.List[object]
    foreach ($r in $Regions) {
        $key = [string]$r.StateKey
        try {
            $f = Update-FolderFilterFile -Config $Config -Folder $r
            $filters[$key] = $f
            $metrics.Listed++
            $listTime.Start()
            try { $directories = @(Get-RegionDirectories -Region $r -FilterFile $f.Path) }
            finally { $listTime.Stop() }
            $metrics.Dirs += $directories.Count
            $listings.Add(@{ Region = $r; Directories = $directories })
        }
        catch {
            $msg = [string]$_.Exception.Message
            if ($msg.StartsWith('crypt-names-failed')) { & $skip $key 'crypt-names-failed' $msg $null; continue }
            if (Test-FolderLogEncrypted -Folder $r) { & $log ('listing {0} failed ({1})' -f (Get-FolderLogName -Folder $r), $_.Exception.GetType().Name) }
            else { & $log ('listing {0} failed: {1}' -f $r.Local, $msg) }
            if ($msg.StartsWith('dir-list-failed')) {
                & $skip $key 'dir-list-failed' ('{0}: its folders could not be listed, so nothing was synced. It is tried again at the next sync. ({1})' -f $r.Name, $msg) $null
            }
            else { & $skip $key 'other' ('Sync {0} failed: {1}' -f $r.Name, $msg) $null }
        }
    }
    $metrics.ListMs = $listTime.ElapsedMilliseconds

    if ($MarkerRecovery -and $listings.Count -gt 0) {
        $pending = Restore-ListedLocalMarkers $MarkerRecovery $listings.ToArray()
        for ($i = $listings.Count - 1; $i -ge 0; $i--) {
            $r = $listings[$i].Region
            if (-not $pending.ContainsKey([string]$r.StateKey)) { continue }
            & $skip $r.StateKey 'marker-recovery-deferred' 'A missing marker could not be checked safely.' $null
            $listings.RemoveAt($i)
        }
    }

    $changed = $false
    $carried = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    if ($listings.Count -gt 0) {
        # 2. IDs.
        $ud = Update-DirectoryIds -Config $Config -Listings $listings.ToArray() -Index $Index -Entries $treeEntries
        $dupMsg = $null
        $dupEnc = $false
        foreach ($p in @($ud.Problems)) {
            $kind = [string]$p.Kind
            if ([string]::IsNullOrEmpty($kind)) { $kind = 'folder-duplicate-id' }
            if ($null -eq $dupMsg -and $kind -eq 'folder-duplicate-id' -and ([string]$p.Message).StartsWith('Two folders')) { $dupMsg = [string]$p.Message; $dupEnc = [bool]$p.Encrypted }
            # Encrypted: its text names a folder that is (inside) an encrypted one; the run logs it by kind only
            & $skip ([string]$p.StateKey) $kind ([string]$p.Message) $null ([bool]$p.Encrypted)
        }
        if ($null -eq $dupMsg) { $dupMsg = 'Two folders carry the same ID. Open PikPak Sync to choose.' }
        foreach ($bp in @($ud.BlockedPaths)) {
            if ([string]::IsNullOrEmpty([string]$bp)) { continue }
            $o = $null
            try { $o = & $ownerOf ([string]$bp) } catch { $o = $null }
            if ($null -ne $o) { & $skip ([string]$o.StateKey) 'folder-duplicate-id' $dupMsg $null $dupEnc }
        }
        $dirs = @($ud.Dirs)
        foreach ($d in $dirs) {
            $k = [string]$d.StateKey
            if (-not $dirsBy.ContainsKey($k)) { $dirsBy[$k] = New-Object System.Collections.Generic.List[object] }
            $dirsBy[$k].Add($d)
            [void]$carried.Add([string]$d.Id)
            if ([bool]$d.Minted -and $Searched.Add(([string]$d.Id).ToLowerInvariant())) { $changed = $true }
        }
        $names = @{}
        foreach ($r in @(@($Regions) + @($AllRegions))) {
            if ($null -ne $r -and -not $names.ContainsKey([string]$r.StateKey)) { $names[[string]$r.StateKey] = [string]$r.Name }
        }

        # 3. Plan over every listed directory, with a PikPak search for the IDs the index has never seen (and that
        #    were not searched before).
        $plan = Get-ReconcilePlan -Dirs $dirs -Index $Index
        $toSearch = @(@($plan.Unknown) | Where-Object { -not $Searched.Contains([string]$_) })
        if ($toSearch.Count -gt 0) {
            $slog = & $newLog 'id-search'
            $metrics.IdSearchIds = $toSearch.Count
            try {
                $idTime = [Diagnostics.Stopwatch]::StartNew()
                try { $found = Find-RemoteDirectoryIds -Config $Config -Ids $toSearch -LogFile $slog }
                finally { $metrics.IdSearchMs = $idTime.ElapsedMilliseconds }
                $hit = $false
                foreach ($id in @($found.Keys)) { $Index[[string]$id] = $found[$id]; $hit = $true }
                foreach ($id in $toSearch) {
                    if ($found.ContainsKey([string]$id)) { [void]$Searched.Remove([string]$id) }
                    else { [void]$Searched.Add([string]$id) }
                }
                $changed = $true
                if ($hit) { $plan = Get-ReconcilePlan -Dirs $dirs -Index $Index }
            }
            catch {
                & $log ('the PikPak ID search failed; the folders holding {0} unknown ID(s) wait for the next sync: {1}' -f $toSearch.Count, $_.Exception.Message)
                $unknown = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
                foreach ($u in $toSearch) { [void]$unknown.Add([string]$u) }
                foreach ($d in $dirs) {
                    if (-not $unknown.Contains([string]$d.Id)) { continue }
                    $k = [string]$d.StateKey
                    $n = $k
                    if ($names.ContainsKey($k)) { $n = $names[$k] }
                    & $skip $k 'id-search-failed' ('{0}: some of its folders could not be looked up in PikPak, so nothing was synced. It is tried again at the next sync.' -f $n) $slog
                }
            }
        }

        # 4. Moves: hold back those that touch a region that does not sync, then make the others.
        $all = @(@($plan.Moves) | Where-Object { $null -ne $_ })
        $metrics.MovesPlanned = $all.Count
        if ($all.Count -gt 0) {
            if ($ExpandSelected -and $null -ne $sel) {
                $eligible = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
                foreach ($listing in $listings) {
                    $region = $listing.Region
                    $key = [string]$region.StateKey
                    if (-not $region.Paused -and -not $region.Stopped -and -not $skips.ContainsKey($key)) {
                        [void]$eligible.Add($key)
                    }
                }
                do {
                    $before = $added.Count
                    foreach ($move in $all) {
                        $from = & $ownerOf ([string]$move.FromPath)
                        $to = & $ownerOf ([string]$move.ToPath)
                        if ($null -eq $from -or $null -eq $to) { continue }
                        $fromKey = [string]$from.StateKey
                        $toKey = [string]$to.StateKey
                        if (-not $eligible.Contains($fromKey) -or -not $eligible.Contains($toKey)) { continue }
                        if (-not $syncing.Contains($fromKey) -and -not $syncing.Contains($toKey)) { continue }
                        foreach ($partner in @($fromKey, $toKey)) {
                            if ($sel.Add($partner)) { [void]$syncing.Add($partner); $added.Add($partner) }
                        }
                    }
                } while ($added.Count -gt $before)
                $metrics.Expanded = $added.Count
            }
            $held = New-Object 'bool[]' $all.Count
            do {
                $again = $false
                for ($i = 0; $i -lt $all.Count; $i++) {
                    if ($held[$i]) { continue }
                    $m = $all[$i]
                    $fromO = & $ownerOf ([string]$m.FromPath)
                    $toO = & $ownerOf ([string]$m.ToPath)
                    $why = $null
                    if (-not (& $isSyncing $toO)) { $why = 'the folder it goes to does not sync this run' }
                    elseif ($ExpandSelected -and $null -ne $sel -and $null -ne $fromO -and -not (& $isSyncing $fromO)) { $why = 'the folder it comes from does not sync this run' }
                    elseif ($null -ne $sel -and $null -ne $fromO -and -not $sel.Contains([string]$fromO.StateKey)) { $why = 'the folder it comes from is not part of this sync' }
                    else {
                        for ($j = 0; $j -lt $all.Count; $j++) {
                            if (-not $held[$j]) { continue }
                            $b = $all[$j]
                            foreach ($x in @([string]$m.FromPath, [string]$m.ToPath)) {
                                foreach ($y in @([string]$b.FromPath, [string]$b.ToPath)) {
                                    if ($null -eq $why -and (Test-ReconcilePathsOverlap -A $x -B $y)) { $why = 'it depends on a move that waits' }
                                }
                            }
                        }
                    }
                    if ($null -eq $why) { continue }
                    $held[$i] = $true
                    $again = $true
                    $mKind = ''
                    if ($Index.ContainsKey([string]$m.Id)) { $mKind = [string]$Index[[string]$m.Id].Kind }
                    if (Test-ReconcileEncryptedMove -FromFlags ([string]$m.FromFlags) -ToFlags ([string]$m.ToFlags) -Kind $mKind) {
                        & $log ('moving folder Id {0} waits: {1}' -f $m.Id, $why)
                    }
                    else { & $log ('moving {0} to {1} waits: {2}' -f $m.FromPath, $m.ToPath, $why) }
                    foreach ($o in @($fromO, $toO)) {
                        if (& $isSyncing $o) { & $skip ([string]$o.StateKey) 'move-deferred' ($deferredMsg -f $o.Name) $null }
                    }
                }
                # A region skipped above no longer syncs: moves into it are held back too.
                if (-not $again) {
                    for ($i = 0; $i -lt $all.Count; $i++) {
                        if (-not $held[$i] -and -not (& $isSyncing (& $ownerOf ([string]$all[$i].ToPath)))) { $again = $true }
                    }
                }
            } while ($again)
            $run = @(for ($i = 0; $i -lt $all.Count; $i++) { if (-not $held[$i]) { $all[$i] } })
            if ($run.Count -gt 0) {
                $mlog = & $newLog 'reconcile'
                $res = Invoke-ReconcileMoves -Config $Config -Plan @{ Moves = $run } -Index $Index -LogFile $mlog -Entries $treeEntries
                $changed = $true
                foreach ($f in @($res.Failed)) {
                    $fKind = ''
                    if ($Index.ContainsKey([string]$f.Move.Id)) { $fKind = [string]$Index[[string]$f.Move.Id].Kind }
                    $fEnc = Test-ReconcileEncryptedMove -FromFlags ([string]$f.Move.FromFlags) -ToFlags ([string]$f.Move.ToFlags) -Kind $fKind
                    foreach ($p in @([string]$f.Move.FromPath, [string]$f.Move.ToPath)) {
                        $o = & $ownerOf $p
                        if ($null -ne $o) { & $skip ([string]$o.StateKey) ([string]$f.Kind) ([string]$f.Message) $mlog $fEnc }
                    }
                }
                foreach ($m in @($res.Deferred)) {
                    foreach ($p in @([string]$m.FromPath, [string]$m.ToPath)) {
                        $o = & $ownerOf $p
                        if ($null -ne $o) { & $skip ([string]$o.StateKey) 'move-deferred' ($deferredMsg -f $o.Name) $mlog }
                    }
                }
                foreach ($m in @(@($res.Moved) + @($res.Dropped))) {
                    if ($null -eq $m) { continue }
                    foreach ($p in @([string]$m.FromPath, [string]$m.ToPath)) {
                        $o = & $ownerOf $p
                        if ($null -ne $o) { [void]$forced.Add([string]$o.StateKey) }
                    }
                }
                $moved = @($res.Moved).Count
                $metrics.MovesMade = $moved
                & $log ('{0} moved, {1} dropped, {2} failed, {3} deferred, {4} waiting (see {5})' -f $moved, @($res.Dropped).Count, @($res.Failed).Count, @($res.Deferred).Count, ($all.Count - $run.Count), $mlog)
            }
        }
    }

    # 5. A folder left at a temporary place (this run or an earlier one): the sync of the region around it would
    #    delete it there. When no listed directory carries its ID this run and its region would sync, its raw place
    #    is looked up in PikPak (`lsf --max-depth 1`, to the reconcile log): exit 3 = it is gone, so its entries are
    #    dropped and the region is not held back; anything else keeps the region waiting.
    $parkedMsg = $deferredMsg + ' See RECOVERY.md "A folder waits for a move".'
    $parkedLog = $null
    $parkedKnown = New-Object System.Collections.Generic.List[object]   # @{ Key; Gone } of the places looked up
    foreach ($id in @($Index.Keys | Sort-Object { ([string]$Index[$_].Path).Length })) {
        if (-not $Index.ContainsKey($id)) { continue }   # dropped with the folder it sat under
        $e = $Index[$id]
        $p = [string]$e.Path
        if ($p.IndexOf('.pikpak-move-', [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $there = $false
        try { $there = [IO.Directory]::Exists($p) } catch { $there = $false }
        if ($there) { continue }
        $o = $null
        try { $o = & $ownerOf $p } catch { $o = $null }
        if ($null -eq $o) { continue }
        $where = ''
        if ([string]$e.Kind -ne 'private' -and ([string]$e.Flags).IndexOf('1') -lt 0) { $where = ' at ' + $p }
        $oName = Get-FolderLogName -Folder $o

        $gone = $false
        $looked = $false
        if (-not $carried.Contains([string]$id) -and (& $isSyncing $o)) {
            $pkey = ConvertTo-PrefixKey $p
            $known = $null
            foreach ($k in $parkedKnown) { if ($pkey.StartsWith([string]$k.Key, [StringComparison]::Ordinal)) { $known = $k; break } }
            if ($null -ne $known) { $looked = $true; $gone = [bool]$known.Gone }
            else {
                try {
                    $raw = ConvertTo-RawPlace -Config $Config -Path $p -Flags ([string]$e.Flags) -AsGiven
                    if ($null -eq $parkedLog) { $parkedLog = & $newLog 'reconcile' }
                    $s = Invoke-RcloneOutput -Arguments @('lsf', $raw, '--max-depth', '1', '--log-level', 'INFO', '--log-file', $parkedLog)
                    $looked = $true
                    $gone = ([int]$s.ExitCode -eq 3)
                }
                catch {
                    $looked = $false
                    & $log ('looking up the parked folder (Id {0}) in PikPak failed ({1})' -f $id, $_.Exception.GetType().Name)
                }
                if ($looked) { $parkedKnown.Add(@{ Key = $pkey; Gone = $gone }) }
            }
        }
        if ($looked -and $gone) {
            Move-ReconcileIndexPlaces -Index $Index -FromPath $p -FromFlags ([string]$e.Flags) -ToPath $p -ToFlags ([string]$e.Flags) -Remove
            if ($Index.ContainsKey($id)) { $Index.Remove($id) }
            $changed = $true
            & $log ('a parked folder (Id {0}) is gone from PikPak; its entry was dropped' -f $id)
            continue
        }
        & $log ('{0} is still parked{1} in PikPak; {2} waits until it is moved back' -f $id, $where, $oName)
        & $skip ([string]$o.StateKey) 'move-deferred' ($parkedMsg -f $o.Name) $null
    }

    # 6. The index, before any sync runs.
    if ($changed) {
        foreach ($id in @($Searched)) { if ($Index.ContainsKey([string]$id)) { [void]$Searched.Remove([string]$id) } }
        try { Save-IdIndex -Config $Config -Index $Index; Save-IdSearched -Config $Config -Searched $Searched }
        catch { & $log ('saving the ID index failed: ' + $_.Exception.Message) }
    }
    @{ Skips = $skips; Forced = $forced; Dirs = $dirsBy; Filters = $filters; Moved = $moved; Added = $added.ToArray(); Metrics = $metrics }
}
