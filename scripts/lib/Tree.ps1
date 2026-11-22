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

function Get-DirectoryKind {
    # 'pair' or 'private': the kind of the nearest entry whose Key is a prefix of the path's key
    # (itself included); 'pair' when no entry encloses the path.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Path)

    $key = ConvertTo-PrefixKey (ConvertTo-MirrorPath $Path)
    $best = $null
    foreach ($t in @(Get-TreeEntries -Config $Config)) {
        if (-not $key.StartsWith($t.Key, [StringComparison]::Ordinal)) { continue }
        if ($null -eq $best -or $t.Key.Length -gt $best.Key.Length) { $best = $t }
    }
    if ($null -eq $best) { return 'pair' }
    return $best.Kind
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

    $p = ConvertTo-MirrorPath $Path
    if ($p -notmatch '^[A-Za-z]:\\') { throw ("not a drive path: '{0}'" -f $Path) }
    $segs = @($p.Split('\') | Where-Object { $_.Length -gt 0 })
    for ($i = 0; $i -lt $segs.Count; $i++) {
        $enc = $false
        $name = $segs[$i]
        if ($i -eq 0) { $name = $name.Substring(0, 1) }
        else {
            $dir = ($segs[0..$i] -join '\')
            $enc = ((Get-DirectoryKind -Config $Config -Path $dir) -eq 'private')
        }
        @{ Name = $name; Encrypted = $enc }
    }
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
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Names)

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
    $r = Invoke-RcloneOutput -Arguments (@('cryptdecode', '--reverse', ($remote + ':'), '--') + $missing.ToArray())
    if ($r.ExitCode -ne 0) { throw ('crypt-names-failed: rclone cryptdecode exited with code {0}' -f $r.ExitCode) }

    $parsed = New-OrdinalTable
    foreach ($line in @($r.Output)) {
        $i = ([string]$line).IndexOf("`t")
        if ($i -lt 0) { continue }
        $parsed[([string]$line).Substring(0, $i).Trim()] = ([string]$line).Substring($i + 1).Trim()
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
