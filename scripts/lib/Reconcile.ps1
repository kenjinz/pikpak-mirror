# Reconcile: finds where each mirrored directory is now, using the per-directory ID files.
# Windows PowerShell 5.1 compatible.

function Get-RegionDirectories {
    # The region's directories as relative paths ('\'-joined): '' for the region root first, then the rest sorted
    # parent-before-child (OrdinalIgnoreCase). Listed by rclone through the same filter file the sync uses, so
    # excluded folders (and, for a pair region, folders that hold .pikpak-encrypted.json) are not returned.
    # Throws 'dir-list-failed: <detail>' when rclone fails.
    param(
        [Parameter(Mandatory)]$Region,
        [Parameter(Mandatory)][string]$FilterFile
    )
    $args1 = @('lsf', '-R', '--dirs-only', '--filter-from', $FilterFile, '--ignore-case')
    if ([string]$Region.Kind -eq 'pair') { $args1 += @('--exclude-if-present', '.pikpak-encrypted.json') }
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
    # when it is unreadable (logged). Malformed entries are dropped and logged (count and IDs). Never throws.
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
            $index[[string]$p.Name] = @{ Path = [string]$path.Value; Flags = $f; Kind = $k }
        }
    }
    catch {
        try { Write-MirrorLog -Config $Config -Message ('id-index unreadable, starting empty: ' + $_.Exception.Message) } catch { }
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

function Save-IdIndex {
    # Writes the index to <StateDir>\id-index.json (UTF-8 without BOM): to a .tmp first, then moved over the file.
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Index)
    $doc = [ordered]@{}
    foreach ($id in @($Index.Keys | Sort-Object)) {
        $e = $Index[$id]
        $doc[[string]$id] = [ordered]@{ path = [string]$e.Path; flags = [string]$e.Flags; kind = [string]$e.Kind }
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

function Get-PlaceFlags {
    # The flags string of a PC path: one '1' (encrypted) or '0' per segment after the drive.
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Path)
    $segs = @(Get-PlaceSegments -Config $Config -Path $Path)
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
    # the files are written.
    #   -Listings: @(@{ Region = <region>; Directories = <relative dirs from Get-RegionDirectories> }), in run order.
    #   Dirs:      @{ StateKey; Rel; Path; Id; Kind; Set; Flags; New } in listing order. Kind is the region's; Set only
    #              for a region root, whose ID is its config entry's Id when it has one. New = the directory had no
    #              ID file before, or it got a new ID because it is a copy. No two Dirs entries of different folders
    #              share an ID.
    #   Problems:  @{ StateKey; Path; Id; Message }.
    # Keeper of an ID held by two or more folders: (a) the configured folder whose config Id it is; (b) else the
    # folder at the index's path for it; (c) else the first holder in listing order. Every other holder gets a new
    # ID, and so does every duplicated directory under it. Exception (decided before any keeper): when no folder is
    # pinned or indexed for the ID, the index has it at a third path, and all holders carried it from before this
    # run, nothing is written in any holder or under it; one Problem names the top-most later holder (left out of
    # Dirs with its subtree); the first holder stays in Dirs. Holders of an ID the index places inside such an
    # unsettled pair are unsettled too (not written, not in Dirs). This pre-pass runs parents first, so the result does
    # not depend on the listing order. A failed write is a Problem for that directory.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Listings,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Index
    )
    # Config pins: an entry's config Id belongs to its configured folder.
    $pins = New-OrdinalTable
    foreach ($e in @(Get-TreeEntries -Config $Config)) {
        $eid = [string]$e.Entry['Id']
        if ((Test-FolderId $eid) -and -not $pins.ContainsKey($eid)) { $pins[$eid] = $e.Key }
    }
    foreach ($l in $Listings) {
        $rid = [string]$l.Region.Id
        if ((Test-FolderId $rid) -and -not $pins.ContainsKey($rid)) { $pins[$rid] = ConvertTo-PrefixKey ([string]$l.Region.Local) }
    }

    # Read every ID file of the run.
    $items = New-Object System.Collections.Generic.List[object]
    $byKey = New-OrdinalTable
    $holders = New-OrdinalTable
    $holderOrder = New-Object System.Collections.Generic.List[string]
    foreach ($l in $Listings) {
        $region = $l.Region
        $local = [string]$region.Local
        $rid = [string]$region.Id
        if (-not (Test-FolderId $rid)) { $rid = $null }
        foreach ($rel in @($l.Directories)) {
            $rel = [string]$rel
            $path = $local
            if ($rel -ne '') { $path = [IO.Path]::Combine($local, $rel) }
            $key = ConvertTo-PrefixKey $path
            $file = Read-DirectoryId -Path $path
            $pre = $null
            if ($null -ne $file) { $pre = [string]$file.Id }
            $isRoot = ($rel -eq '')
            $id = $pre
            if ($isRoot -and $null -ne $rid) { $id = $rid }
            $item = @{
                StateKey = [string]$region.StateKey; Rel = $rel; Path = $path; Key = $key; Kind = [string]$region.Kind
                IsRoot = $isRoot; Pre = $pre; Id = $id; Existed = ($null -ne $file)
                Carried = ($null -ne $pre -and $pre -ceq $id); Renew = $false; Alias = $null
            }
            $items.Add($item)
            if ($byKey.ContainsKey($key)) { $item.Alias = $byKey[$key]; continue }
            $byKey[$key] = $item
            if ($null -eq $id) { continue }
            if (-not $holders.ContainsKey($id)) {
                $holders[$id] = New-Object System.Collections.Generic.List[object]
                $holderOrder.Add($id)
            }
            $holders[$id].Add($item)
        }
    }

    # Pre-pass: the duplicates nobody can settle, before any keeper is chosen.
    $blocked = New-Object System.Collections.Generic.List[string]
    $firstKeys = New-Object System.Collections.Generic.List[string]
    $laterKeys = New-Object System.Collections.Generic.List[string]
    $candidateProblems = New-Object System.Collections.Generic.List[object]
    # Parents first, so the outcome does not depend on the listing order: before an ID is judged, the IDs of every
    # folder above its holders (and above and at its index path) are judged, since their blocks decide which holders
    # count and whether the index path is inside an unsettled pair.
    $judged = New-OrdinalTable
    $judge = $null
    $judgeAbove = {
        param([string]$Key, [bool]$Self)
        $pk = $Key
        if (-not $Self) { $pk = Get-ReconcileParentKey $Key }
        while ($null -ne $pk) {
            if ($byKey.ContainsKey($pk)) {
                $aid = $byKey[$pk].Id
                if ($null -ne $aid) { & $judge $aid }
            }
            $pk = Get-ReconcileParentKey $pk
        }
    }
    $judge = {
        param([string]$Id)
        if ($judged.ContainsKey($Id)) { return }
        $judged[$Id] = $true
        foreach ($h in $holders[$Id]) { & $judgeAbove $h.Key $false }
        $ik = $null
        if ($Index.ContainsKey($Id)) {
            $ik = ConvertTo-PrefixKey ([string]$Index[$Id].Path)
            & $judgeAbove $ik $true
        }
        if ($holders[$Id].Count -lt 2 -or $null -eq $ik) { return }
        $hs = @($holders[$Id] | Where-Object { -not (Test-ReconcileUnder -Key $_.Key -Roots $blocked -OrSelf) })
        if ($hs.Count -lt 2) { return }
        if ($pins.ContainsKey($Id) -and @($hs | Where-Object { $_.Key -ceq $pins[$Id] }).Count -gt 0) { return }
        if (@($hs | Where-Object { $_.Key -ceq $ik }).Count -gt 0) { return }
        if (@($hs | Where-Object { -not $_.Carried }).Count -gt 0) { return }
        # Index path inside an unsettled pair: left to the sweep below (unsettled, no Problem of its own).
        if (Test-ReconcileUnder -Key $ik -Roots $blocked -OrSelf) { return }
        foreach ($h in $hs) { $blocked.Add($h.Key) }
        $firstKeys.Add($hs[0].Key)
        for ($i = 1; $i -lt $hs.Count; $i++) {
            $laterKeys.Add($hs[$i].Key)
            $candidateProblems.Add(@{ Item = $hs[$i]; First = $hs[0]; Id = $Id })
        }
    }
    foreach ($id in $holderOrder) { & $judge $id }
    # An ID the index places inside an unsettled pair is unsettled too: its holders outside the pair are not written
    # and not returned, so no later step can move a folder out of the pair. Repeated until nothing changes.
    do {
        $changed = $false
        foreach ($id in $holderOrder) {
            if (-not $Index.ContainsKey($id)) { continue }
            $ik = ConvertTo-PrefixKey ([string]$Index[$id].Path)
            if (-not (Test-ReconcileUnder -Key $ik -Roots $blocked -OrSelf)) { continue }
            foreach ($h in $holders[$id]) {
                if (Test-ReconcileUnder -Key $h.Key -Roots $blocked -OrSelf) { continue }
                $blocked.Add($h.Key)
                $laterKeys.Add($h.Key)
                $changed = $true
            }
        }
    } while ($changed)
    $problems = New-Object System.Collections.Generic.List[object]
    foreach ($c in $candidateProblems) {
        # Only the top-most: a later holder inside another blocked folder is covered by that folder's Problem.
        if (Test-ReconcileUnder -Key $c.Item.Key -Roots $blocked) { continue }
        $problems.Add(@{
                StateKey = $c.Item.StateKey; Path = $c.Item.Path; Id = $c.Id
                Message = ('Two folders carry the same ID: {0} and {1}. Open PikPak Sync to choose.' -f $c.First.Path, $c.Item.Path)
            })
    }

    # Keepers: an ID is decided after the IDs of its holders' ancestors, so a copied folder is settled before the
    # directories under it.
    $renewed = New-Object System.Collections.Generic.List[string]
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
    $entries = @{}
    $used = New-OrdinalTable
    $failed = New-OrdinalTable
    for ($n = 0; $n -lt $items.Count; $n++) {
        $it = $items[$n]
        if ($null -ne $it.Alias -or (Test-ReconcileUnder -Key $it.Key -Roots $blocked -OrSelf)) { continue }
        $id = $it.Id
        $new = (-not $it.Existed)
        if ($null -eq $id -or $it.Renew) { $id = New-FolderId; $new = $true }
        try { Write-DirectoryId -Path $it.Path -Id $id -Kind $it.Kind -Set $it.IsRoot | Out-Null }
        catch {
            $failed[$it.Key] = $true
            $problems.Add(@{ StateKey = $it.StateKey; Path = $it.Path; Id = $id; Message = ('Could not write the folder ID in {0}.' -f $it.Path) })
            continue
        }
        $it.Final = $id
        $used[$id] = $true
        $entries[$n] = @{ Id = $id; New = [bool]$new }
    }
    for ($n = 0; $n -lt $items.Count; $n++) {
        $it = $items[$n]
        if ($null -ne $it.Alias) {
            # The same folder listed by a second region: it shares the first listing's result.
            $src = $it.Alias
            if ($null -ne $src.Final) { $entries[$n] = @{ Id = $src.Final; New = $false } }
            continue
        }
        if ($entries.ContainsKey($n) -or $failed.ContainsKey($it.Key)) { continue }
        # Untouched (blocked): a first holder and the folders under it stay in Dirs with the ID they carry, unless
        # they are also inside a later holder, or their ID is already used by another Dirs entry.
        if ($null -eq $it.Pre) { continue }
        if (-not (Test-ReconcileUnder -Key $it.Key -Roots $firstKeys -OrSelf)) { continue }
        if (Test-ReconcileUnder -Key $it.Key -Roots $laterKeys -OrSelf) { continue }
        if ($used.ContainsKey($it.Pre)) { continue }
        $used[$it.Pre] = $true
        $entries[$n] = @{ Id = $it.Pre; New = $false }
    }
    $dirs = New-Object System.Collections.Generic.List[object]
    for ($n = 0; $n -lt $items.Count; $n++) {
        if (-not $entries.ContainsKey($n)) { continue }
        $it = $items[$n]
        $dirs.Add(@{
                StateKey = $it.StateKey; Rel = $it.Rel; Path = $it.Path; Id = $entries[$n].Id; Kind = $it.Kind
                Set = [bool]$it.IsRoot; Flags = (Get-PlaceFlags -Config $Config -Path $it.Path); New = $entries[$n].New
            })
    }
    @{ Dirs = $dirs.ToArray(); Problems = $problems.ToArray() }
}

function ConvertTo-RawPlace {
    # The raw PikPak place of a PC path: '<Remote>:<MirrorRoot>/<drive>/<seg>/...', each segment whose flag is '1'
    # replaced by its encrypted name (one ConvertTo-EncryptedNames call for all of them; its 'crypt-names-failed'
    # throw propagates). Segments are spelled the way the sync's places are (Get-TreeSpelledSegments: the configured
    # entry's spelling, else the folder's on-disk spelling, else as given), because encrypted names are case-sensitive
    # and a mis-cased stored path must still give the name the sync created.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Flags
    )
    $segs = @(Get-TreeSpelledSegments -Entries @(Get-TreeEntries -Config $Config) -Path $Path)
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
