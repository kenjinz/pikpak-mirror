# The mirror tree: plain ("pair") and encrypted ("private") folders nest into one tree.
# Pure model, no rclone calls. Every path is compared through ConvertTo-MirrorPath + ConvertTo-PrefixKey,
# so case and a trailing '\' never matter. Windows PowerShell 5.1 compatible.

function Get-TreeEntries {
    # One hashtable per config entry of both lists (Pairs, PrivatePaths):
    #   Kind 'pair'|'private'; Entry (the config hashtable); Local (canonical path); Key (prefix key);
    #   Parent (nearest strictly-enclosing tree entry, or $null);
    #   Stopped / Paused (the entry's own flag or any ancestor's; an absent flag is $false).
    # Emitted unrolled; callers wrap in @() to get a (possibly empty) array.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)

    $items = New-Object System.Collections.Generic.List[hashtable]
    $lists = @(
        @{ Kind = 'pair'; Items = @($Config['Pairs']); PathKey = 'Local' },
        @{ Kind = 'private'; Items = @($Config['PrivatePaths']); PathKey = 'Path' }
    )
    foreach ($list in $lists) {
        foreach ($e in $list.Items) {
            if ($null -eq $e) { continue }
            $raw = [string]$e[$list.PathKey]
            if ([string]::IsNullOrWhiteSpace($raw)) { continue }
            $local = ConvertTo-MirrorPath $raw
            $items.Add(@{
                Kind    = $list.Kind
                Entry   = $e
                Local   = $local
                Key     = (ConvertTo-PrefixKey $local)
                Parent  = $null
                Stopped = $false
                Paused  = $false
            })
        }
    }

    foreach ($item in $items) {
        $best = $null
        foreach ($other in $items) {
            if ($other.Key.Length -ge $item.Key.Length) { continue }
            if (-not $item.Key.StartsWith($other.Key, [StringComparison]::Ordinal)) { continue }
            if ($null -eq $best -or $other.Key.Length -gt $best.Key.Length) { $best = $other }
        }
        $item.Parent = $best
    }

    foreach ($item in $items) {
        $stopped = $false
        $paused = $false
        for ($n = $item; $null -ne $n; $n = $n.Parent) {
            if ($n.Entry['Stopped']) { $stopped = $true }
            if ($n.Entry['Paused']) { $paused = $true }
        }
        $item.Stopped = $stopped
        $item.Paused = $paused
    }

    $items.ToArray()
}

function Get-TreeKindOf {
    # Internal: the kind of the nearest of -Entries (Get-TreeEntries items) whose Key is a prefix of -Key
    # (itself included); 'pair' when none encloses it.
    param([object[]]$Entries, [string]$Key)
    $best = $null
    foreach ($t in $Entries) {
        if ($null -eq $t) { continue }
        if (-not $Key.StartsWith($t.Key, [StringComparison]::Ordinal)) { continue }
        if ($null -eq $best -or $t.Key.Length -gt $best.Key.Length) { $best = $t }
    }
    if ($null -eq $best) { return 'pair' }
    return $best.Kind
}

function Get-DirectoryKind {
    # 'pair' or 'private': the kind of the nearest entry whose Key is a prefix of the path's key
    # (itself included); 'pair' when no entry encloses the path.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Path)

    Get-TreeKindOf -Entries @(Get-TreeEntries -Config $Config) -Key (ConvertTo-PrefixKey (ConvertTo-MirrorPath $Path))
}

function Get-PlainPlace {
    # Plain-text relative place of a local path under the mirror root: the drive letter, then the path's
    # segments, '/'-joined (H:\NewFolder\New folder -> H/NewFolder/New folder). This is a pair's Remote value.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $p = ConvertTo-MirrorPath $Path
    if ($p -notmatch '^[A-Za-z]:\\') { throw ("not a drive path: '{0}'" -f $Path) }
    $segs = @($p.Split('\') | Where-Object { $_.Length -gt 0 })
    $segs[0] = $segs[0].Substring(0, 1)
    return ($segs -join '/')
}

function Get-PlaceSegments {
    # One @{ Name; Encrypted } per segment of the path's place after the mirror root: the drive first
    # (the drive letter alone, like 'D', never encrypted), then each folder. A segment is encrypted when the directory ending
    # at that segment is of kind 'private'. Emitted unrolled; callers wrap in @().
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Path)

    Get-TreePlaceSegments -Entries @(Get-TreeEntries -Config $Config) -Path $Path
}

function Get-TreePlaceSegments {
    # Internal: Get-PlaceSegments against already built tree entries. Names are spelled by Get-TreeSpelledSegments.
    param([object[]]$Entries, [Parameter(Mandatory)][string]$Path)

    $names = @(Get-TreeSpelledSegments -Entries $Entries -Path $Path)
    $dir = ''
    for ($i = 0; $i -lt $names.Count; $i++) {
        $enc = $false
        if ($i -eq 0) { $dir = $names[0] + ':' }
        else {
            $dir = $dir + '\' + $names[$i]
            $enc = ((Get-TreeKindOf -Entries $Entries -Key (ConvertTo-PrefixKey $dir)) -eq 'private')
        }
        @{ Name = $names[$i]; Encrypted = $enc }
    }
}

function Get-TreeSpelledSegments {
    # The path's segments (the drive letter first) in the spelling the PikPak tree uses (folders.stopInside records a
    # new entry in it). rclone crypt names are case-sensitive, so one folder must always be spelled the same, whichever
    # entry's path names it:
    #   - a segment that is part of an enclosing entry's configured path (the path itself counts when it is an entry)
    #     takes the spelling of the outermost such entry: a folder is spelled by the entry it is the folder of, and
    #     everything above the top-level entry by that entry;
    #   - a folder between an enclosing entry and a deeper one (its spelling known only from the deeper path) takes
    #     its spelling on disk when the folder exists, else the deeper path's spelling;
    #   - a path deeper than every entry: its segments below the nearest entry likewise (disk, else as given).
    param([object[]]$Entries, [Parameter(Mandatory)][string]$Path)

    $p = ConvertTo-MirrorPath $Path
    if ($p -notmatch '^[A-Za-z]:\\') { throw ("not a drive path: '{0}'" -f $Path) }
    $segs = @($p.Split('\') | Where-Object { $_.Length -gt 0 })
    $key = ConvertTo-PrefixKey $p
    $chain = @($Entries | Where-Object { $null -ne $_ -and $key.StartsWith($_.Key, [StringComparison]::Ordinal) } |
        Sort-Object -Property @{ Expression = { $_.Key.Length } })
    $chainSegs = @(foreach ($c in $chain) { , @(([string]$c.Local).Split('\') | Where-Object { $_.Length -gt 0 }) })
    $out = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $segs.Count; $i++) {
        $src = -1
        for ($j = 0; $j -lt $chainSegs.Count; $j++) { if ($chainSegs[$j].Count -gt $i) { $src = $j; break } }
        $fromDisk = $false
        if ($src -lt 0) { $name = $segs[$i]; $fromDisk = ($chain.Count -gt 0) }
        else {
            $name = $chainSegs[$src][$i]
            $fromDisk = ($src -gt 0 -and $i -lt $chainSegs[$src].Count - 1)
        }
        if ($i -eq 0) { $out.Add($name.Substring(0, 1)); continue }
        if ($fromDisk) {
            $parent = ($out[0] + ':\' + (@($out | Select-Object -Skip 1) -join '\'))
            $name = Get-TreeDiskSpelling -Parent $parent -Name $name
        }
        $out.Add($name)
    }
    $out.ToArray()
}

function Get-TreeDiskSpelling {
    # Internal: the on-disk spelling of the folder -Name inside -Parent, or -Name when there is no such folder.
    param([string]$Parent, [string]$Name)
    try {
        $d = New-Object System.IO.DirectoryInfo $Parent
        if ($d.Exists) {
            foreach ($c in $d.GetDirectories($Name)) { if ($c.Name -ieq $Name) { return $c.Name } }
        }
    }
    catch { }
    $Name
}

function New-OrdinalTable {
    # rclone crypt names are case-sensitive ('Foo' and 'foo' are different folders), so these tables must be too.
    New-Object System.Collections.Hashtable ([System.StringComparer]::Ordinal)
}

$script:TreeCryptCache = New-OrdinalTable

function ConvertTo-EncryptedNames {
    # Plain folder names -> rclone crypt (standard) names, as a case-sensitive hashtable name -> encrypted name. rclone has
    # no 'cryptencode', so the names go through `cryptdecode --reverse <PrivateRemote>:` (the key stays in rclone.conf,
    # never on the command line). Results are cached for the life of the process; only uncached names are asked for.
    # Throws 'crypt-names-failed: <detail>' on a non-zero exit or when a name is missing from the output; the whole
    # output is validated before anything is cached, so a failure leaves the cache untouched.
    # -LogFile: rclone logs the call there (level INFO).
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Names, [string]$LogFile)

    $remote = [string]$Config.PrivateRemote
    if ([string]::IsNullOrWhiteSpace($remote)) { $remote = 'private' }

    # A missing or case-insensitive cache (e.g. reset to @{}) is replaced, never used.
    $ok = ($null -ne $script:TreeCryptCache)
    if ($ok) {
        $script:TreeCryptCache['pRoBe'] = 1
        $ok = -not $script:TreeCryptCache.ContainsKey('PROBE')
        $script:TreeCryptCache.Remove('pRoBe')
    }
    if (-not $ok) { $script:TreeCryptCache = New-OrdinalTable }

    $result = New-OrdinalTable
    $missing = New-Object System.Collections.Generic.List[string]
    $seen = New-OrdinalTable
    foreach ($n in $Names) {
        $key = $remote + "`t" + $n
        if ($script:TreeCryptCache.ContainsKey($key)) { $result[$n] = $script:TreeCryptCache[$key] }
        elseif (-not $seen.ContainsKey($n)) { $seen[$n] = $true; $missing.Add($n) }
    }
    if ($missing.Count -eq 0) { return $result }

    # '--' keeps a name that starts with '-' from being read as a flag.
    $logArgs = @()
    if (-not [string]::IsNullOrWhiteSpace($LogFile)) { $logArgs = @('--log-level', 'INFO', '--log-file', $LogFile) }
    $r = Invoke-RcloneOutput -Arguments (@('cryptdecode', '--reverse', ($remote + ':')) + $logArgs + @('--') + $missing.ToArray())
    if ($r.ExitCode -ne 0) { throw ('crypt-names-failed: rclone cryptdecode exited with code {0}' -f $r.ExitCode) }

    $parsed = New-OrdinalTable
    foreach ($line in @($r.Output)) {
        # '<name> <TAB> <encrypted>': exactly one space on each side of the tab, so a name keeps outer spaces.
        $s = ([string]$line).TrimEnd("`r", "`n")
        $i = $s.IndexOf("`t")
        if ($i -lt 0) { continue }
        $in = $s.Substring(0, $i)
        if ($in.EndsWith(' ')) { $in = $in.Substring(0, $in.Length - 1) }
        $out = $s.Substring($i + 1)
        if ($out.StartsWith(' ')) { $out = $out.Substring(1) }
        $parsed[$in] = $out
    }
    foreach ($n in $missing) {
        if (-not $parsed.ContainsKey($n) -or [string]::IsNullOrEmpty($parsed[$n])) {
            throw ("crypt-names-failed: no encrypted name returned for '{0}'" -f $n)
        }
    }
    foreach ($n in $missing) {
        $script:TreeCryptCache[$remote + "`t" + $n] = $parsed[$n]
        $result[$n] = $parsed[$n]
    }
    return $result
}

function ConvertFrom-EncryptedNames {
    # rclone crypt (standard) names -> plain names, as a case-sensitive hashtable encrypted name -> plain name holding
    # only the names that decrypt (a name that does not is answered '<name> <TAB> Failed to decrypt', exit 0, and left
    # out). `rclone cryptdecode <PrivateRemote>: -- <names>` (the key stays in rclone.conf) in calls of at most 100
    # distinct names, never logged to a file (the output holds decrypted names). No names, no call. Not cached.
    # Throws 'crypt-decode-failed: rclone cryptdecode exit code <n>' on a non-zero exit.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Names)

    $remote = [string]$Config.PrivateRemote
    if ([string]::IsNullOrWhiteSpace($remote)) { $remote = 'private' }

    $result = New-OrdinalTable
    $distinct = New-OrdinalTable
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($n in $Names) {
        if ([string]::IsNullOrEmpty($n) -or $distinct.ContainsKey($n)) { continue }
        $distinct[$n] = $true
        $list.Add($n)
    }
    for ($start = 0; $start -lt $list.Count; $start += 100) {
        $chunk = $list.GetRange($start, [Math]::Min(100, $list.Count - $start)).ToArray()
        # '--' keeps a name that starts with '-' from being read as a flag.
        $d = Invoke-RcloneOutput -Arguments (@('cryptdecode', ($remote + ':'), '--') + $chunk)
        if ([int]$d.ExitCode -ne 0) { throw ('crypt-decode-failed: rclone cryptdecode exit code {0}' -f $d.ExitCode) }
        foreach ($line in @($d.Output)) {
            # '<name> <TAB> <plain>': exactly one space on each side of the tab, so a plain name keeps outer spaces.
            $s = ([string]$line).TrimEnd("`r", "`n")
            $t = $s.IndexOf("`t")
            if ($t -lt 0) { continue }
            $in = $s.Substring(0, $t)
            if ($in.EndsWith(' ')) { $in = $in.Substring(0, $in.Length - 1) }
            $out = $s.Substring($t + 1)
            if ($out.StartsWith(' ')) { $out = $out.Substring(1) }
            if ($out -eq '' -or $out -ceq 'Failed to decrypt' -or -not $distinct.ContainsKey($in)) { continue }
            $result[$in] = $out
        }
    }
    return $result
}

function Get-RawTreePath {
    # The folder's place below MirrorRoot as PikPak spells it, segments joined with '/' (D/Parent/<encrypted Locked>):
    # the Get-TreePlaceSegments names, each encrypted one replaced by its encrypted name (from -Names, a name ->
    # encrypted name table, when given; else through ConvertTo-EncryptedNames). A path with no encrypted segment makes
    # no rclone call. Throws 'crypt-names-failed: ...' when a name cannot be had, as Get-RemotePlace does.
    # -Entries: Get-TreeEntries of -Config, if at hand.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$Path,
        [object[]]$Entries,
        [hashtable]$Names
    )
    if (-not $PSBoundParameters.ContainsKey('Entries')) { $Entries = @(Get-TreeEntries -Config $Config) }
    $segs = @(Get-TreePlaceSegments -Entries $Entries -Path $Path)
    $need = [string[]]@($segs | Where-Object { $_.Encrypted } | ForEach-Object { [string]$_.Name })
    if ($need.Count -gt 0) {
        if ($null -eq $Names) { $Names = ConvertTo-EncryptedNames -Config $Config -Names $need }
        foreach ($n in $need) {
            if (-not $Names.ContainsKey($n)) { throw ("crypt-names-failed: no encrypted name for '{0}'" -f $n) }
        }
    }
    (@($segs | ForEach-Object { if ($_.Encrypted) { [string]$Names[[string]$_.Name] } else { [string]$_.Name } })) -join '/'
}

function Get-TreePlaceRoot {
    # Internal: the entry a tree entry's place is built from. A private entry inside another private entry (a
    # same-kind nested entry) hangs off the top-most private entry of that chain; anything else is itself.
    param([Parameter(Mandatory)][hashtable]$TreeEntry)
    $root = $TreeEntry
    if ($root.Kind -eq 'private') {
        while ($null -ne $root.Parent -and $root.Parent.Kind -eq 'private') { $root = $root.Parent }
    }
    $root
}

function Get-TreePlaceParts {
    # Internal: what a tree entry's place is made of. @{ Root (Get-TreePlaceRoot); Segments (Get-TreePlaceSegments
    # of a pair root, or of a private root's parent directory); Leaf (a private root's own folder name);
    # Rel (the entry's path below a private root, split at '\'; empty for the root itself) }.
    param([Parameter(Mandatory)][hashtable]$TreeEntry, [object[]]$Entries)
    $root = Get-TreePlaceRoot -TreeEntry $TreeEntry
    if ($root.Kind -eq 'pair') {
        return @{ Root = $root; Segments = @(Get-TreePlaceSegments -Entries $Entries -Path $root.Local); Leaf = $null; Rel = @() }
    }
    $all = @(Get-TreePlaceSegments -Entries $Entries -Path $root.Local)
    if ($all.Count -lt 2) {
        throw ("place-invalid: encrypted folder '{0}' is a drive root and has no parent folder to place it in." -f $root.Local)
    }
    $rel = @()
    if (-not [object]::ReferenceEquals($root, $TreeEntry)) {
        # spelled like every other path of the tree (crypt encrypts these names too)
        $rel = @(Get-TreeSpelledSegments -Entries $Entries -Path $TreeEntry.Local | Select-Object -Skip $all.Count)
    }
    @{ Root = $root; Segments = @($all | Select-Object -First ($all.Count - 1)); Leaf = [string]$all[-1].Name; Rel = $rel }
}

function Get-RemotePlaceNames {
    # The plain folder names whose encrypted names a tree entry's place needs (its encrypted segments only).
    # Emitted unrolled; callers wrap in @().
    param([Parameter(Mandatory)][hashtable]$TreeEntry, [object[]]$Entries)
    $parts = Get-TreePlaceParts -TreeEntry $TreeEntry -Entries $Entries
    foreach ($s in $parts.Segments) { if ($s.Encrypted) { [string]$s.Name } }
}

function Get-RemotePlace {
    # The entry's bisync path (path2). A pair: <Remote>:<MirrorRoot>/<segments>, each encrypted segment written
    # with its encrypted name. A private entry whose parent directory is plain:
    # <PrivateRemote>,remote='<Remote>:<MirrorRoot>/<segments of the parent>':<leaf> (the named crypt remote, its
    # base overridden: the key never reaches a command line). A private entry inside another private entry: that
    # region root's place joined with the relative path (no extra names needed). Encrypted names are looked up
    # only for segments that need one: in -Names (a prefetched name -> encrypted name table) when given, else
    # through ConvertTo-EncryptedNames. Throws 'crypt-names-failed: ...' when a name cannot be had (-NamesError
    # is the message used for a name missing from -Names), 'place-invalid: ...' when the entry has no place (an
    # encrypted folder that is a drive root). -Entries: Get-TreeEntries of -Config, if at hand.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][hashtable]$TreeEntry,
        [object[]]$Entries,
        [hashtable]$Names,
        [string]$NamesError
    )
    if (-not $PSBoundParameters.ContainsKey('Entries')) { $Entries = @(Get-TreeEntries -Config $Config) }
    $parts = Get-TreePlaceParts -TreeEntry $TreeEntry -Entries $Entries
    $need = [string[]]@($parts.Segments | Where-Object { $_.Encrypted } | ForEach-Object { [string]$_.Name })
    if ($need.Count -gt 0) {
        if ($null -eq $Names) { $Names = ConvertTo-EncryptedNames -Config $Config -Names $need }
        foreach ($n in $need) {
            if (-not $Names.ContainsKey($n)) {
                if ($NamesError) { throw $NamesError }
                throw ("crypt-names-failed: no encrypted name for '{0}'" -f $n)
            }
        }
    }
    $mapped = @($parts.Segments | ForEach-Object { if ($_.Encrypted) { $Names[[string]$_.Name] } else { [string]$_.Name } })
    $base = Join-RemotePath ([string]$Config['Remote']) (@([string]$Config['MirrorRoot']) + $mapped)
    if ($parts.Root.Kind -eq 'pair') { return $base }

    $crypt = [string]$Config['PrivateRemote']
    if ([string]::IsNullOrWhiteSpace($crypt)) { $crypt = 'private' }
    $place = '{0},remote={1}:{2}' -f $crypt, (ConvertTo-RcloneQuoted $base), $parts.Leaf
    if ($parts.Rel.Count -gt 0) { $place = Join-RemoteChild -Base $place -Parts $parts.Rel }
    $place
}

function Get-EncryptedNameBatch {
    # Internal: one ConvertTo-EncryptedNames call for all of -Names. @{ Names (ordinal table of what could be had);
    # Error ($null, or the crypt-names-failed message: Names then holds only the names already cached) }.
    param([Parameter(Mandatory)][hashtable]$Config, [string[]]$Names)
    $list = [string[]]@($Names | Where-Object { $null -ne $_ })
    try { return @{ Names = (ConvertTo-EncryptedNames -Config $Config -Names $list); Error = $null } }
    catch {
        $msg = $_.Exception.Message
        if (-not $msg.StartsWith('crypt-names-failed')) { throw }
        $remote = [string]$Config['PrivateRemote']
        if ([string]::IsNullOrWhiteSpace($remote)) { $remote = 'private' }
        $t = New-OrdinalTable
        foreach ($n in $list) {
            $k = $remote + "`t" + $n
            if ($null -ne $script:TreeCryptCache -and $script:TreeCryptCache.ContainsKey($k)) { $t[$n] = $script:TreeCryptCache[$k] }
        }
        return @{ Names = $t; Error = $msg }
    }
}

function Test-TreeRegionRoot {
    # An active entry starts a region when it owns one explicitly, has no parent, or has a parent of another kind.
    param([Parameter(Mandatory)][hashtable]$TreeEntry)
    $ownRegion = $TreeEntry.Entry['OwnRegion']
    (-not $TreeEntry.Stopped) -and
        ($null -eq $TreeEntry.Parent -or $TreeEntry.Parent.Kind -ne $TreeEntry.Kind -or ($ownRegion -is [bool] -and $ownRegion))
}

function Get-TreeRegionRoot {
    # The tree entry whose region syncs -TreeEntry: itself when it is a region root, else the nearest enclosing entry
    # that is one (a same-kind nested entry without ownership inherits a region). $null when -TreeEntry is (effectively)
    # Stopped: nothing syncs it.
    param([Parameter(Mandatory)][hashtable]$TreeEntry)
    if ($TreeEntry.Stopped) { return $null }
    for ($n = $TreeEntry; $null -ne $n; $n = $n.Parent) {
        if (Test-TreeRegionRoot -TreeEntry $n) { return $n }
    }
    $null
}

function Get-AddTreePlan {
    # What adding -Path as -Kind records so no set-up folder below it changes kind (pure: no rclone, no disk).
    # -Found: Find-SetUpFolders items. Returns @{ Inside; Record; Problem }:
    #   Record: @(@{ Path; Kind; Id; Stopped }) per found folder (parent first: segment count, then ordinal ignoring
    #     case) whose kind differs from the kind it would get from the config plus the chosen folder plus the records
    #     so far; Stopped when it lies inside a (effectively) stopped entry. A found folder at a configured path is
    #     skipped.
    #   Inside: @(@{ Path; Kind; Name; State; Configured }) for every configured entry strictly under -Path (State
    #     'stopped' / 'paused' / 'syncing' from the effective flags, Name its config Name) and every record (State
    #     'added' or 'added-stopped', Name $null), sorted by Path (ordinal, ignoring case).
    #   Problem: $null, or why the add is refused (Record then empty): a found ID that a configured folder at another
    #     path has, or two found folders with one ID.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('pair', 'private')][string]$Kind,
        [AllowEmptyCollection()][object[]]$Found = @()
    )
    $chosen = ConvertTo-MirrorPath $Path
    $chosenKey = ConvertTo-PrefixKey $chosen
    $entries = @(Get-TreeEntries -Config $Config)
    $under = { param($k) $k.Length -gt $chosenKey.Length -and $k.StartsWith($chosenKey, [StringComparison]::Ordinal) }

    # found folders strictly below the chosen one, parent first
    $cands = New-Object System.Collections.Generic.List[hashtable]
    foreach ($f in @($Found)) {
        if ($null -eq $f -or [string]::IsNullOrWhiteSpace([string]$f.Path)) { continue }
        $local = ConvertTo-MirrorPath ([string]$f.Path)
        $key = ConvertTo-PrefixKey $local
        if (-not (& $under $key)) { continue }
        $id = $null
        if (-not [string]::IsNullOrEmpty([string]$f.Id)) { $id = ([string]$f.Id).ToLowerInvariant() }
        $cands.Add(@{ Path = $local; Key = $key; Kind = [string]$f.Kind; Id = $id; Segs = @($local.Split('\') | Where-Object { $_.Length -gt 0 }).Count })
    }
    $count = $cands.Count
    $sortKeys = New-Object 'string[]' $count
    $order = New-Object 'int[]' $count
    for ($n = 0; $n -lt $count; $n++) { $sortKeys[$n] = ('{0:D5}|{1}' -f $cands[$n].Segs, $cands[$n].Path); $order[$n] = $n }
    [Array]::Sort($sortKeys, $order, [StringComparer]::OrdinalIgnoreCase)
    $sorted = @(foreach ($n in $order) { $cands[$n] })

    $records = New-Object System.Collections.Generic.List[hashtable]
    $problem = $null
    $seen = @{}
    foreach ($c in $sorted) {
        if ($null -eq $c.Id) { continue }
        foreach ($t in $entries) {
            $eid = [string]$t.Entry['Id']
            if ([string]::IsNullOrEmpty($eid) -or $eid.ToLowerInvariant() -ne $c.Id -or $t.Key -eq $c.Key) { continue }
            $problem = "{0} has the same ID as '{1}'. Add {0} on its own first to choose what to do." -f $c.Path, [string]$t.Entry['Name']
            break
        }
        if ($null -ne $problem) { break }
        if ($seen.ContainsKey($c.Id)) {
            $problem = '{0} and {1} have the same ID. Add each on its own first to choose what to do.' -f $seen[$c.Id], $c.Path
            break
        }
        $seen[$c.Id] = $c.Path
    }

    if ($null -eq $problem) {
        $configuredKeys = @{}
        foreach ($t in $entries) { $configuredKeys[$t.Key] = $true }
        foreach ($c in $sorted) {
            if ($configuredKeys.ContainsKey($c.Key)) { continue }
            # the tree as it would be: the config, the chosen folder and the records so far
            $pairs = New-Object System.Collections.Generic.List[object]
            $privs = New-Object System.Collections.Generic.List[object]
            foreach ($e in @($Config['Pairs'])) { if ($null -ne $e) { $pairs.Add($e) } }
            foreach ($e in @($Config['PrivatePaths'])) { if ($null -ne $e) { $privs.Add($e) } }
            foreach ($r in (@(@{ Path = $chosen; Kind = $Kind; Stopped = $false }) + $records.ToArray())) {
                if ($r.Kind -eq 'private') { $privs.Add(@{ Path = $r.Path; Stopped = $r.Stopped }) }
                else { $pairs.Add(@{ Local = $r.Path; Stopped = $r.Stopped }) }
            }
            $tree = @(Get-TreeEntries -Config @{ Pairs = $pairs.ToArray(); PrivatePaths = $privs.ToArray() })
            if ((Get-TreeKindOf -Entries $tree -Key $c.Key) -eq $c.Kind) { continue }
            $stopped = $false
            foreach ($t in $tree) {
                if ($t.Stopped -and $c.Key.StartsWith($t.Key, [StringComparison]::Ordinal)) { $stopped = $true; break }
            }
            $records.Add(@{ Path = $c.Path; Kind = $c.Kind; Id = $c.Id; Stopped = $stopped })
        }
    }

    $inside = New-Object System.Collections.Generic.List[hashtable]
    foreach ($t in $entries) {
        if (-not (& $under $t.Key)) { continue }
        $state = 'syncing'
        if ($t.Stopped) { $state = 'stopped' } elseif ($t.Paused) { $state = 'paused' }
        $inside.Add(@{ Path = $t.Local; Kind = $t.Kind; Name = [string]$t.Entry['Name']; State = $state; Configured = $true })
    }
    foreach ($r in $records) {
        $state = 'added'
        if ($r.Stopped) { $state = 'added-stopped' }
        $inside.Add(@{ Path = $r.Path; Kind = $r.Kind; Name = $null; State = $state; Configured = $false })
    }
    $iCount = $inside.Count
    $iKeys = New-Object 'string[]' $iCount
    $iOrder = New-Object 'int[]' $iCount
    for ($n = 0; $n -lt $iCount; $n++) { $iKeys[$n] = [string]$inside[$n].Path; $iOrder[$n] = $n }
    [Array]::Sort($iKeys, $iOrder, [StringComparer]::OrdinalIgnoreCase)

    @{
        Inside  = @(foreach ($n in $iOrder) { $inside[$n] })
        Record  = $records.ToArray()
        Problem = $problem
    }
}

function Get-SyncRegions {
    # The Get-SyncFolders items (same order) that are region roots (Test-TreeRegionRoot). Each gets Excludes: one
    # @{ PcRel; EncLeaf; Encrypted } per entry strictly inside it that is another region root or is
    # (effectively) Stopped or Paused, skipping entries inside an excluded one, sorted by PcRel (ordinal, case-
    # insensitive). EncLeaf (the encrypted leaf name) is set only for an encrypted entry excluded from a plain
    # region. A region whose place or excludes could not get encrypted names has CryptError (the message), never
    # a throw. All names (places and leaves) are fetched in one batch. Emitted unrolled; callers wrap in @().
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)

    $entries = @(Get-TreeEntries -Config $Config)
    $plans = New-Object System.Collections.Generic.List[hashtable]
    $leafNames = New-Object System.Collections.Generic.List[string]
    foreach ($t in $entries) {
        if (-not (Test-TreeRegionRoot -TreeEntry $t)) { continue }
        $cands = @($entries | Where-Object {
                $_.Key.Length -gt $t.Key.Length -and $_.Key.StartsWith($t.Key, [StringComparison]::Ordinal) -and
                ($_.Stopped -or $_.Paused -or (Test-TreeRegionRoot -TreeEntry $_))
            })
        $items = New-Object System.Collections.Generic.List[hashtable]
        $tCount = @(Get-TreeSpelledSegments -Entries $entries -Path $t.Local).Count
        foreach ($c in $cands) {
            $inside = $false
            foreach ($o in $cands) {
                if ($o.Key.Length -lt $c.Key.Length -and $c.Key.StartsWith($o.Key, [StringComparison]::Ordinal)) { $inside = $true; break }
            }
            if ($inside) { continue }
            # spelled like the places (Get-TreeSpelledSegments): the encrypted leaf must be the one PikPak has
            $cNames = @(Get-TreeSpelledSegments -Entries $entries -Path $c.Local)
            $rel = (@($cNames | Select-Object -Skip $tCount) -join '\')
            $leaf = $null
            if ($t.Kind -eq 'pair' -and $c.Kind -eq 'private') { $leaf = [string]$cNames[-1]; $leafNames.Add($leaf) }
            $items.Add(@{ PcRel = $rel; Leaf = $leaf; Encrypted = ($c.Kind -eq 'private') })
        }
        # R2: ordinal, case-insensitive (never culture-sensitive)
        # An index array is sorted by the keys and the items rebuilt from it, whatever the items' array type.
        $count = $items.Count
        $keys = New-Object 'string[]' $count
        $order = New-Object 'int[]' $count
        for ($n = 0; $n -lt $count; $n++) { $keys[$n] = [string]$items[$n].PcRel; $order[$n] = $n }
        [Array]::Sort($keys, $order, [StringComparer]::OrdinalIgnoreCase)
        $sorted = New-Object System.Collections.Generic.List[hashtable]
        foreach ($n in $order) { $sorted.Add($items[$n]) }
        $plans.Add(@{ Tree = $t; Items = $sorted.ToArray() })
    }

    $built = Get-SyncFolderItems -Config $Config -Entries $entries -ExtraNames $leafNames.ToArray()
    foreach ($fi in $built.Items) {
        $plan = $null
        foreach ($p in $plans) { if ([object]::ReferenceEquals($p.Tree, $fi.Tree)) { $plan = $p; break } }
        if ($null -eq $plan) { continue }
        $folder = $fi.Folder
        $excludes = New-Object System.Collections.Generic.List[hashtable]
        foreach ($it in $plan.Items) {
            $enc = $null
            if ($null -ne $it.Leaf) {
                if ($built.Batch.Names.ContainsKey($it.Leaf)) { $enc = $built.Batch.Names[$it.Leaf] }
                elseif ($null -eq $folder.CryptError) {
                    $msg = $built.Batch.Error
                    if (-not $msg) { $msg = "crypt-names-failed: no encrypted name for '{0}'" -f $it.Leaf }
                    $folder.CryptError = $msg
                }
            }
            $excludes.Add(@{ PcRel = $it.PcRel; EncLeaf = $enc; Encrypted = [bool]$it.Encrypted })
        }
        $folder.Excludes = $excludes.ToArray()
        $folder
    }
}

function Set-RegionEncryptedMarker {
    # Gives every plain region of -Regions (Get-SyncRegions items) EncryptedMarker: the encrypted (crypt standard) name
    # of the encrypted-folder ID file, the name it has on PikPak (New-BisyncArgs then leaves out a stale encrypted copy
    # in the region's place by that name too). The name is constant for the key: asked of rclone when the config has
    # encrypted folders (ConvertTo-EncryptedNames), else, or when that fails, -Cached (the last name had, from state).
    # Fails closed: with encrypted folders configured and no name at all, every plain region without a CryptError
    # gets one (crypt-names-failed). Without encrypted folders and nothing cached, nothing is set. Returns the name
    # used ($null when none).
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [AllowEmptyCollection()][object[]]$Regions = @(), [string]$Cached)

    $pairs = @(@($Regions) | Where-Object { $null -ne $_ -and $_.Kind -eq 'pair' })
    $hasPrivate = @(@($Config['PrivatePaths']) | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_['Path']) }).Count -gt 0
    $plain = Get-FolderMarkerName -Kind 'private'
    $name = $null
    $err = $null
    if ($hasPrivate -and $pairs.Count -gt 0) {
        try { $name = [string](ConvertTo-EncryptedNames -Config $Config -Names @($plain))[$plain] }
        catch {
            if (-not $_.Exception.Message.StartsWith('crypt-names-failed')) { throw }
            $err = $_.Exception.Message
        }
    }
    if ([string]::IsNullOrEmpty($name)) { $name = $null; if (-not [string]::IsNullOrEmpty($Cached)) { $name = $Cached } }
    foreach ($r in $pairs) {
        if ($null -ne $name) { $r.EncryptedMarker = $name; continue }
        if ($hasPrivate -and [string]::IsNullOrEmpty([string]$r.CryptError)) {
            $msg = $err
            if (-not $msg) { $msg = "crypt-names-failed: no encrypted name for '{0}'" -f $plain }
            $r.CryptError = $msg
        }
    }
    $name
}
