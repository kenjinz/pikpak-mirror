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

function Update-RegionDirectoryIds {
    # Gives every listed directory of a region an ID file and settles IDs carried by two PC folders (a copied folder).
    #   Dirs:     @{ Rel; Path; Id; Kind; Set; Flags; New } per directory, in listing order. Kind is the region's; Set
    #             only for the root, whose ID is the config entry's Id when it has one. New = the directory had no ID
    #             file before this call, or it was given a new ID because its folder is a copy.
    #   Problems: @{ Path; Id; Message } for a duplicate this call cannot settle.
    # -Seen is the run-wide ordinal table ID -> PC path of every directory handled so far (all regions); it is updated.
    # A duplicate ID (seen at two PC paths) is kept by the folder at the index's path for it; every other holder gets a
    # new ID, and so does every duplicated directory under it. When no holder is at the index's path, the first holder
    # in listing order keeps it, except when the index has it at a third path and the holders carry it from before this
    # call: then one Problem for the top-most duplicated directory, which is left untouched and left out of Dirs, with
    # the directories under it. A holder from an earlier region of the run that must give up its ID has its ID file
    # rewritten here (its region's Dirs were already returned; -Seen gets its new ID).
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Region,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Directories,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Index,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Seen
    )
    $kind = [string]$Region.Kind
    $local = [string]$Region.Local
    $cfgId = [string]$Region.Id
    if (-not (Test-FolderId $cfgId)) { $cfgId = $null }

    # Pass 1: what every directory carries now, and every holder of each ID (an earlier region's first).
    $items = New-Object System.Collections.Generic.List[object]
    $holders = New-OrdinalTable
    foreach ($rel in $Directories) {
        $path = $local
        if ($rel -ne '') { $path = [IO.Path]::Combine($local, $rel) }
        $file = Read-DirectoryId -Path $path
        $pre = $null
        if ($null -ne $file) { $pre = [string]$file.Id }
        $isRoot = ($rel -eq '')
        $id = $pre
        if ($isRoot -and $null -ne $cfgId) { $id = $cfgId }
        $item = @{
            Rel = [string]$rel; Path = $path; Key = (ConvertTo-PrefixKey $path); Id = $id; IsRoot = $isRoot
            Existed = ($null -ne $file); Carried = ($null -ne $pre -and $pre -ceq $id); Earlier = $false
        }
        $items.Add($item)
        if ($null -eq $id) { continue }
        if (-not $holders.ContainsKey($id)) {
            $holders[$id] = New-Object System.Collections.Generic.List[object]
            if ($Seen.ContainsKey($id)) {
                $sp = [string]$Seen[$id]
                $holders[$id].Add(@{ Path = $sp; Key = (ConvertTo-PrefixKey $sp); Carried = $true; Earlier = $true })
            }
        }
        $dupSelf = $false
        foreach ($h in $holders[$id]) { if ($h.Key -ceq $item.Key) { $dupSelf = $true } }
        if (-not $dupSelf) { $holders[$id].Add($item) }
    }

    # Pass 2: in listing order (parents first), so a copied folder is settled before the directories under it.
    $renewed = New-Object System.Collections.Generic.List[string]
    $blocked = New-Object System.Collections.Generic.List[string]
    $decided = New-OrdinalTable
    $dirs = New-Object System.Collections.Generic.List[object]
    $problems = New-Object System.Collections.Generic.List[object]
    foreach ($it in $items) {
        if (Test-ReconcileUnder -Key $it.Key -Roots $blocked -OrSelf) { continue }
        $id = $it.Id
        $new = (-not $it.Existed)
        $untouched = $false
        if ($null -eq $id) { $id = New-FolderId; $new = $true }
        elseif ($holders[$id].Count -gt 1) {
            $renew = $false
            if (Test-ReconcileUnder -Key $it.Key -Roots $renewed) { $renew = $true }
            else {
                if (-not $decided.ContainsKey($id)) {
                    $cands = @($holders[$id] | Where-Object {
                            -not (Test-ReconcileUnder -Key $_.Key -Roots $renewed -OrSelf) -and
                            -not (Test-ReconcileUnder -Key $_.Key -Roots $blocked -OrSelf) })
                    $dec = @{ KeeperKey = $null; Problem = $false; First = $null }
                    $indexed = $Index.ContainsKey($id)
                    $keeper = $null
                    if ($indexed) {
                        $ik = ConvertTo-PrefixKey ([string]$Index[$id].Path)
                        foreach ($c in $cands) { if ($c.Key -ceq $ik) { $keeper = $c } }
                    }
                    $allCarried = $true
                    foreach ($c in $cands) { if (-not $c.Carried) { $allCarried = $false } }
                    if ($null -ne $keeper) { $dec.KeeperKey = $keeper.Key }
                    elseif ($indexed -and $cands.Count -ge 2 -and $allCarried) { $dec.Problem = $true; $dec.First = $cands[0] }
                    elseif ($cands.Count -gt 0) { $dec.KeeperKey = $cands[0].Key }
                    # A holder from an earlier region that must give up the ID: its file is rewritten here.
                    foreach ($h in $holders[$id]) {
                        if (-not $h.Earlier -or $dec.Problem -or $h.Key -ceq $dec.KeeperKey) { continue }
                        $hf = Read-DirectoryId -Path $h.Path
                        if ($null -eq $hf -or $hf.Id -cne $id) { continue }
                        $hk = 'pair'
                        if ($hf.Kind -eq 'private') { $hk = 'private' }
                        $nid = New-FolderId
                        Write-DirectoryId -Path $h.Path -Id $nid -Kind $hk -Set ([bool]$hf.Set) | Out-Null
                        $Seen[$nid] = $h.Path
                        $renewed.Add($h.Key)
                        try { Write-MirrorLog -Config $Config -Message ('ids: {0} carried the ID of {1}; it got a new ID' -f $h.Path, $it.Path) } catch { }
                    }
                    $decided[$id] = $dec
                }
                $dec = $decided[$id]
                if ($dec.Problem) {
                    if ($it.Key -cne $dec.First.Key) {
                        $problems.Add(@{
                                Path = $it.Path; Id = $id
                                Message = ('Two folders carry the same ID: {0} and {1}. Open PikPak Sync to choose.' -f $dec.First.Path, $it.Path)
                            })
                        $blocked.Add($it.Key)
                        continue
                    }
                    $untouched = $true
                }
                elseif ($it.Key -cne $dec.KeeperKey) { $renew = $true; $renewed.Add($it.Key) }
            }
            if ($renew) { $id = New-FolderId; $new = $true }
        }
        if (-not $untouched) { Write-DirectoryId -Path $it.Path -Id $id -Kind $kind -Set $it.IsRoot | Out-Null }
        $Seen[$id] = $it.Path
        $dirs.Add(@{
                Rel = $it.Rel; Path = $it.Path; Id = $id; Kind = $kind; Set = [bool]$it.IsRoot
                Flags = (Get-PlaceFlags -Config $Config -Path $it.Path); New = [bool]$new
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
