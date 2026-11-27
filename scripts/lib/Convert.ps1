# Change a folder's kind: synced (a Pairs entry, plain remote) <-> encrypted (a PrivatePaths entry, crypt remote).
# Windows PowerShell 5.1 compatible. Requires Config, RcloneArgs, State, Runtime, Run, Status, ConfigWriter.
# This file is kept ASCII; non-ASCII characters are built with [char].
#
# The job (Invoke-MirrorFolderConversion), for one folder:
#   1. sync it a last time in its old form (Invoke-MirrorRun -OnlyFolders); anything but a clean success stops
#      the job with nothing changed;
#   2. save the new config and record the encrypted-folder confirmation for it; an encrypted folder that becomes
#      part of its synced folder again loses its .pikpak-encrypted.json (else no old copy is deleted);
#   3. forget the old form's sync state (state entry, notification memory, filter file, bisync listings);
#   4. when asked, delete the old copy in PikPak with `rclone purge` (exactly that folder, never a root);
#   5. sync the new form (Invoke-MirrorRun -OnlyFolders).
# Steps 2 to 4 hold the sync lock, so no run can start between the switch and the forgetting.

# Seconds the job waits for the sync lock after the last sync (a scheduled run may start in between).
$script:ConversionLockWaitSeconds = 30

function Get-BisyncSessionName {
    # The base name rclone bisync gives a folder pair's files in its workdir (<base>.path1.lst, .path2.lst,
    # their -new/-old/-err variants, .lck): each side as rclone sees it, with surrounding \ and / trimmed and every
    # whitespace, \, /, :, ? and * replaced by '_', joined with '..' (rclone bilib.SessionName/CanonicalPath).
    # Checked against a real workdir of this app: H:\Data\Photos\Album with
    # 'Pikpak remote:PC-Mirror/H/...' gives 'H__Data_Photos_Album..Pikpak_remote_PC-Mirror_H_...'.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Local, [Parameter(Mandatory)][AllowEmptyString()][string]$RemotePath)
    $canon = {
        param([string]$s)
        [regex]::Replace($s.Trim('\', '/'), '[\s\\/:?*]', '_')
    }
    $a = & $canon $Local
    $b = & $canon $RemotePath
    if ([string]::IsNullOrEmpty($a) -or [string]::IsNullOrEmpty($b)) { throw 'bisync session name: a side is empty' }
    $a + '..' + $b
}

# The longest name rclone bisync gives a listing file in its workdir is <session> + this suffix; Windows refuses a
# file name over $script:ListingNameLimit characters (UTF-16 units), so such a folder fails every run.
$script:BisyncListingSuffix = '.path1.lst-new'
$script:ListingNameLimit = 255

function Get-FolderSessionName {
    # rclone bisync's session name for a Get-SyncFolders item, or $null when it has no place (RemotePath $null).
    # A pair: Get-BisyncSessionName on its plain place. An encrypted folder: rclone names the session after the
    # crypt remote's name and the path after the base override, not the override itself
    # (<local>..<PrivateRemote>_<leaf>, pinned by tests/StopStartIntegration.Tests.ps1 with real rclone); the leaf is
    # the text after the last ':' of RemotePath.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][hashtable]$Folder)
    $remote = $Folder.RemotePath
    if ($null -eq $remote -or [string]::IsNullOrEmpty([string]$remote)) { return $null }
    $remote = [string]$remote
    if ([string]$Folder.Kind -eq 'private') {
        $leaf = $remote.Substring($remote.LastIndexOf(':') + 1)
        $remote = [string]$Config.PrivateRemote + ':' + $leaf
    }
    Get-BisyncSessionName -Local ([string]$Folder.Local) -RemotePath $remote
}

function Get-FolderListingNameLength {
    # The length (UTF-16 units, as Windows counts a file name) of the folder's longest bisync listing file name:
    # Get-FolderSessionName + $script:BisyncListingSuffix. $null when the folder has no place.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][hashtable]$Folder)
    $s = Get-FolderSessionName -Config $Config -Folder $Folder
    if ($null -eq $s) { return $null }
    [int]($s.Length + $script:BisyncListingSuffix.Length)
}

function Remove-BisyncListings {
    # Deletes the bisync files of exactly one session in -WorkDir: <Session>.path1.lst / .path2.lst (with any
    # -new, -old, -err, -dry... suffix), <Session>.lck and <Session>.<name>.que. Nothing else, so the files of
    # another folder pair stay even when its name starts with or contains this session. Returns the removed names.
    param([Parameter(Mandatory)][string]$WorkDir, [Parameter(Mandatory)][AllowEmptyString()][string]$Session)
    $i = $Session.IndexOf('..')
    if ($i -lt 1 -or ($i + 2) -ge $Session.Length -or $Session -match '[\\/:*?"<>|]') {
        throw ('bisync session name is not <path1>..<path2>: ' + $Session)
    }
    if (-not (Test-Path -LiteralPath $WorkDir -PathType Container)) { return }
    $pattern = '^' + [regex]::Escape($Session) + '\.(path[12]\.lst(-[a-z]+)*|lck|[a-z0-9]+\.que)$'
    $removed = New-Object System.Collections.Generic.List[string]
    foreach ($f in @(Get-ChildItem -LiteralPath $WorkDir -File -Force)) {
        if ($f.Name -notmatch $pattern) { continue }
        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
        $removed.Add($f.Name)
    }
    $removed.ToArray()
}

function Get-ConversionPathKey {
    # Prefix key of a local path in canonical spelling (as Test-MirrorConfig compares them).
    param([string]$Path)
    $n = $Path
    try { $n = ConvertTo-MirrorPath $Path } catch { }
    ConvertTo-PrefixKey $n
}

function New-ConversionPrivateName {
    # The Name a new encrypted folder at $Path gets, as the app's "Add encrypted folder" (folders.add) names it:
    # the folder's leaf (the drive letter for a drive root), made unique against '_holding' and the existing
    # encrypted folders' names with ' (2)', ' (3)'...
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Path)
    $p = ConvertTo-MirrorPath $Path
    $leaf = Split-Path -Path $p -Leaf
    if ([string]::IsNullOrEmpty($leaf) -or $leaf -match '[\\/:*?"<>|]') { $leaf = $p.Substring(0, 1).ToUpperInvariant() }
    $taken = @{ '_holding' = $true }
    foreach ($priv in @(@($Config['PrivatePaths']) | Where-Object { $_ })) { $taken[([string]$priv.Name).Trim().ToLowerInvariant()] = $true }
    $name = $leaf; $n = 2
    while ($taken.ContainsKey($name.ToLowerInvariant())) { $name = '{0} ({1})' -f $leaf, $n; $n++ }
    $name
}

function Get-ConversionCopyPlace {
    # Where a folder's old copy is, in PikPak's own words (rclone notation stays in the log lines): a synced
    # folder's copy as PikPak/PC-Mirror/<Remote>; an encrypted folder's copy sits at its tree place (the base of its
    # RemotePath, private,remote='<remote>:<place>':<rest>) with a scrambled name. No readable base: no place named.
    param([Parameter(Mandatory)][hashtable]$Folder)
    if ([string]$Folder.Kind -eq 'private') {
        $m = [regex]::Match([string]$Folder.RemotePath, "^[^,]+,remote='((?:[^']|'')*)':")
        if (-not $m.Success) { return 'in PikPak, with a scrambled name (only PikPak Sync can read it)' }
        $base = ($m.Groups[1].Value.Replace("''", "'") -replace '^[^:/]*:', '')
        return ('in PikPak under PikPak/{0}, with a scrambled name (only PikPak Sync can read it)' -f $base)
    }
    'in PikPak at ' + ([string]$Folder.RemotePath -replace '^[^:]*:', 'PikPak/')
}

function Get-ConversionStateKey {
    # Internal: the StateKey of a tree entry's folder (a pair's Name, private:<Name> of an encrypted folder).
    param([Parameter(Mandatory)][hashtable]$TreeEntry)
    $name = [string]$TreeEntry.Entry['Name']
    if ($TreeEntry.Kind -eq 'private') { return 'private:' + $name }
    $name
}

function Get-ConversionEntriesUnder {
    # Internal: the tree entries strictly under prefix key -Key, ordered by path (ordinal, ignoring case). Emitted
    # unrolled; callers wrap in @().
    param([object[]]$Entries, [Parameter(Mandatory)][string]$Key)
    $under = @($Entries | Where-Object { $null -ne $_ -and $_.Key.Length -gt $Key.Length -and $_.Key.StartsWith($Key, [StringComparison]::Ordinal) })
    if ($under.Count -lt 2) { return $under }
    # Each path tagged with its index after a NUL (never in a path, and lower than any character); only the string
    # array is sorted ([Array]::Sort with a separate items array sorts a copy of the items in Windows PowerShell).
    $tags = New-Object 'string[]' $under.Count
    for ($i = 0; $i -lt $under.Count; $i++) { $tags[$i] = [string]$under[$i].Local + [char]0 + $i }
    [Array]::Sort($tags, [StringComparer]::OrdinalIgnoreCase)
    foreach ($tag in $tags) { $under[[int]$tag.Substring($tag.LastIndexOf([char]0) + 1)] }
}

function Get-ConversionSyncKeys {
    # Internal (D11): the distinct StateKeys of the region roots of -Folder (a tree entry of -Entries), of its nearest
    # enclosing entry and of every entry strictly under it: the folder first, then the enclosing entry, then the ones
    # inside by path. An entry that is (effectively) stopped or paused gives none. Emitted unrolled.
    param([object[]]$Entries, [Parameter(Mandatory)][hashtable]$Folder)
    $list = @($Folder)
    if ($null -ne $Folder.Parent) { $list += @($Folder.Parent) }
    $list += @(Get-ConversionEntriesUnder -Entries $Entries -Key $Folder.Key)
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($t in $list) {
        if ($t.Stopped -or $t.Paused) { continue }
        $root = Get-TreeRegionRoot -TreeEntry $t
        if ($null -eq $root) { continue }
        $k = Get-ConversionStateKey -TreeEntry $root
        if (@($keys | Where-Object { $_ -ieq $k }).Count -eq 0) { $keys.Add($k) }
    }
    $keys.ToArray()
}

function Get-ConversionLink {
    # Internal: $true when -Path, or a directory between -From (exclusive) and it, is a link (a reparse point).
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$Path)
    $base = $From.TrimEnd('\')
    $rest = ''
    if ($Path.Length -gt $base.Length) { $rest = $Path.Substring($base.Length).Trim('\') }
    $cur = $base + '\'
    foreach ($seg in @($rest.Split('\') | Where-Object { $_.Length -gt 0 })) {
        $cur = [IO.Path]::Combine($cur, $seg)
        try {
            if (([IO.File]::GetAttributes($cur) -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $true }
        }
        catch { return $false }
    }
    $false
}

function Get-FolderConversionPlan {
    # What changing the folder at -Path to -To ('encrypted' | 'plain') does to the raw config -Config (folder tree
    # layout only). The folder is a configured folder or, when it is not set up, a directory inside one (D10): it then
    # gets an entry of its own, with the ID in its ID file. Returns @{
    #   From (the Get-SyncFolders item of the folder; for a folder that is not set up, of a virtual entry of its
    #   inherited kind added to a copy of the config); FromSetUp [bool]; Id (lower-case: the entry's, the ID file's, or
    #   a new one); NewConfig (raw config after the switch: the old entry, if any, replaced by NewEntry; nothing else
    #   changes, D9); NewKind ('pair' | 'private'); NewName; NewEntry; OldRegionKey / NewRegionKey (StateKey of the
    #   region that syncs the folder before / after); LastSyncKeys / NewSyncKeys (the regions the change touches, old /
    #   new config, D11); Moves (D8: the top-most set-up folders strictly inside, by path: @{ Id; Path; Kind; Name;
    #   FromFlags; ToFlags }); OldCopyPlace (Get-ConversionCopyPlace of From); Note ($null, or the sentence that says
    #   which folder then syncs it) }.
    # Throws a plain message when the change is not allowed. No PikPak request (cryptdecode for Get-SyncFolders only).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Path,
        [Parameter(Mandatory)][ValidateSet('encrypted', 'plain')][string]$To
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'No folder was given.' }
    if ([string]$Config['Layout'] -cne 'tree') {
        throw "Changing a folder's kind needs the folder tree in PikPak. Open PikPak Sync to reorganise PikPak first."
    }
    $toKind = 'pair'
    if ($To -eq 'encrypted') { $toKind = 'private' }
    $key = Get-ConversionPathKey $Path
    $entries = @(Get-TreeEntries -Config $Config)
    $own = $null; $outer = $null
    foreach ($t in $entries) {
        if ($t.Key -ceq $key) { $own = $t; continue }
        if ($key.StartsWith($t.Key, [StringComparison]::Ordinal) -and ($null -eq $outer -or $t.Key.Length -gt $outer.Key.Length)) { $outer = $t }
    }
    if ($null -eq $own -and $null -eq $outer) { throw ('{0} is not a folder you sync.' -f $Path) }
    $setUp = ($null -ne $own)

    $local = $null
    if (-not $setUp) {
        try { $local = ConvertTo-MirrorPath $Path } catch { throw ('{0} is not a folder you sync.' -f $Path) }
        $isDir = $false
        try { $isDir = [IO.Directory]::Exists($local) } catch { $isDir = $false }
        if (-not $isDir) { throw ("The folder {0} wasn't found." -f $Path) }
        if (Get-ConversionLink -From ([string]$outer.Local) -Path $local) { throw ('{0} is a link. PikPak Sync does not follow links.' -f $Path) }
    }

    # Already of that kind.
    if ($setUp -and $own.Kind -eq $toKind) {
        if ($toKind -eq 'private') { throw ('{0} is already an encrypted folder.' -f $Path) }
        throw ('{0} is already a synced folder.' -f $Path)
    }
    if (-not $setUp -and $outer.Kind -eq $toKind) {
        $on = [string]$outer.Entry['Name']
        if ($toKind -eq 'private') { throw ("{0} is inside the encrypted folder '{1}', so it is encrypted already." -f $Path, $on) }
        throw ("{0} is inside the synced folder '{1}', so it is readable in PikPak already." -f $Path, $on)
    }

    # Stopped or paused, by itself or an enclosing folder: named by the top-most one with its own flag.
    $topStopped = $null; $topPaused = $null
    $start = $own
    if (-not $setUp) { $start = $outer }
    for ($n = $start; $null -ne $n; $n = $n.Parent) {
        if ([bool]$n.Entry['Stopped']) { $topStopped = $n }
        if ([bool]$n.Entry['Paused']) { $topPaused = $n }
    }
    if ($null -ne $topStopped) { throw ('Start {0} first, then change it.' -f [string]$topStopped.Entry['Name']) }
    if ($null -ne $topPaused) { throw ('Resume {0} first, then change it.' -f [string]$topPaused.Entry['Name']) }

    # The old view: the config itself, or a copy holding a virtual entry of the inherited kind for a folder that is not
    # set up (spelled as the PikPak tree spells it, as folders.stopInside records one).
    $oldCfg = $Config
    $oldEntries = $entries
    $folderT = $own
    $entryPath = $null
    if ($setUp) {
        if ($own.Kind -eq 'pair') { $entryPath = [string]$own.Entry['Local'] } else { $entryPath = [string]$own.Entry['Path'] }
    }
    else {
        $entryPath = $local
        try {
            $segs = @(Get-TreeSpelledSegments -Entries $entries -Path $local)
            if ($segs.Count -gt 1) { $entryPath = $segs[0] + ':\' + (@($segs | Select-Object -Skip 1) -join '\') }
        }
        catch { $entryPath = $local }
        if ($outer.Kind -eq 'pair') { $virt = New-MirrorPair -Path $entryPath -Config $Config; $list = 'Pairs' }
        else { $virt = @{ Path = $entryPath; Name = (New-ConversionPrivateName -Config $Config -Path $entryPath) }; $list = 'PrivatePaths' }
        $oldCfg = @{} + $Config
        $oldCfg[$list] = @(@($Config[$list]) | Where-Object { $_ }) + @($virt)
        $oldEntries = @(Get-TreeEntries -Config $oldCfg)
        $folderT = @($oldEntries | Where-Object { [object]::ReferenceEquals($_.Entry, $virt) }) | Select-Object -First 1
    }
    $from = @(Get-SyncFolders -Config $oldCfg | Where-Object {
            [string]$_.Kind -eq $folderT.Kind -and (Get-ConversionPathKey ([string]$_.Local)) -ceq $folderT.Key
        }) | Select-Object -First 1
    if ($null -eq $from -or $null -ne $from.PlaceError -or $null -ne $from.CryptError) {
        throw ("{0} can't be changed now: its place in PikPak couldn't be worked out. Try again later." -f $Path)
    }

    # The ID: the entry's; for a folder that is not set up, the one in its ID file (refused as folders.stopInside
    # refuses it); else a new one.
    $id = $null
    if ($setUp) { $id = [string]$own.Entry['Id'] }
    else {
        $idFile = $null; $hasFile = $false
        try { $idFile = [IO.Path]::Combine($local, (Get-DirectoryIdFileName)); $hasFile = [IO.File]::Exists($idFile) } catch { $hasFile = $false }
        $found = $null
        if ($hasFile) {
            $read = $true
            try { $null = [IO.File]::ReadAllText($idFile, (New-Object Text.UTF8Encoding $false)) } catch { $read = $false }
            if (-not $read) { throw ("The ID file of {0} couldn't be read. Try again." -f $Path) }
            $found = Read-DirectoryId -Path $local
        }
        if ($null -ne $found -and $found.Set -and $null -ne $found.Kind -and $found.Kind -ne $folderT.Kind) {
            $was = 'a synced folder'
            if ($found.Kind -eq 'private') { $was = 'an encrypted folder' }
            throw ('The ID file of {0} says it was set up as {1}. Use Add a folder on it to keep that kind.' -f $Path, $was)
        }
        if ($null -ne $found) {
            $same = @($entries | Where-Object { -not [string]::IsNullOrEmpty([string]$_.Entry['Id']) -and [string]$_.Entry['Id'] -eq $found.Id }) | Select-Object -First 1
            if ($null -ne $same) { throw ("{0} has the same ID as '{1}'. Use Add a folder on it to choose what to do." -f $Path, [string]$same.Entry['Name']) }
            $id = [string]$found.Id
        }
    }
    if ([string]::IsNullOrWhiteSpace($id)) { $id = New-FolderId }
    $id = $id.ToLowerInvariant()

    # The set-up folders inside (D8): every entry whose nearest enclosing entry is the folder (in the old view, a
    # not-set-up directory between them counts as part of the folder).
    $inner = @(Get-ConversionEntriesUnder -Entries $oldEntries -Key $folderT.Key | Where-Object { [object]::ReferenceEquals($_.Parent, $folderT) })
    foreach ($t in $inner) {
        if ([string]::IsNullOrWhiteSpace([string]$t.Entry['Id'])) {
            throw ('A folder set up inside {0} has no ID yet. Let it sync once, then try again.' -f $Path)
        }
    }

    # The new config: the old entry (if any) replaced by the new one; nothing else changes (D9).
    $pairs = @(@($Config['Pairs']) | Where-Object { $_ })
    $privs = @(@($Config['PrivatePaths']) | Where-Object { $_ })
    if ($setUp) {
        $old = $own.Entry
        $pairs = @($pairs | Where-Object { -not [object]::ReferenceEquals($_, $old) })
        $privs = @($privs | Where-Object { -not [object]::ReferenceEquals($_, $old) })
    }
    if ($toKind -eq 'private') {
        $newEntry = @{ Path = $entryPath; Name = (New-ConversionPrivateName -Config $Config -Path $entryPath); Id = $id }
        $privs = @($privs) + @($newEntry)
    }
    else {
        $newEntry = New-MirrorPair -Path $entryPath -Config $Config
        $newEntry.Id = $id
        $pairs = @($pairs) + @($newEntry)
    }
    $new = @{} + $Config
    $new['Pairs'] = $pairs
    $new['PrivatePaths'] = $privs
    $newEntries = @(Get-TreeEntries -Config $new)
    $newT = @($newEntries | Where-Object { [object]::ReferenceEquals($_.Entry, $newEntry) }) | Select-Object -First 1

    $oldRoot = Get-TreeRegionRoot -TreeEntry $folderT
    $newRoot = Get-TreeRegionRoot -TreeEntry $newT
    $oldRegionKey = Get-ConversionStateKey -TreeEntry $oldRoot
    $newRegionKey = Get-ConversionStateKey -TreeEntry $newRoot
    $note = $null
    if ($newRegionKey -cne (Get-ConversionStateKey -TreeEntry $newT)) {
        $note = "{0} is then synced as part of '{1}'." -f [string]$from.Name, [string]$newRoot.Entry['Name']
    }

    $moves = @(foreach ($t in $inner) {
            $p = [string]$t.Local
            @{
                Id = ([string]$t.Entry['Id']).ToLowerInvariant(); Path = $p; Kind = [string]$t.Kind; Name = [string]$t.Entry['Name']
                FromFlags = (Get-PlaceFlags -Config $oldCfg -Path $p -Entries $oldEntries)
                ToFlags = (Get-PlaceFlags -Config $new -Path $p -Entries $newEntries)
            }
        })

    @{
        From = $from; FromSetUp = $setUp; Id = $id; NewConfig = $new; NewKind = $toKind; NewName = [string]$newEntry['Name']
        NewEntry = $newEntry; OldRegionKey = $oldRegionKey; NewRegionKey = $newRegionKey
        LastSyncKeys = [string[]]@(Get-ConversionSyncKeys -Entries $oldEntries -Folder $folderT)
        NewSyncKeys = [string[]]@(Get-ConversionSyncKeys -Entries $newEntries -Folder $newT)
        Moves = $moves; OldCopyPlace = (Get-ConversionCopyPlace -Folder $from); Note = $note
    }
}

function Resolve-ConversionPlaces {
    # The folder's place below MirrorRoot as PikPak spells it, before and after the change of -Plan
    # (Get-FolderConversionPlan): @{ OldRaw (against the tree entries of -Config, a loaded config); NewRaw (against
    # those of Plan.NewConfig) }. Every encrypted name both need comes from one ConvertTo-EncryptedNames call.
    # Throws 'crypt-names-failed: ...' when a name cannot be had.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][hashtable]$Plan)
    $oldEntries = @(Get-TreeEntries -Config $Config)
    $newEntries = @(Get-TreeEntries -Config $Plan.NewConfig)
    $oldPath = [string]$Plan.From.Local
    $newPath = [string]$Plan.NewEntry['Local']
    if ($Plan.NewKind -eq 'private') { $newPath = [string]$Plan.NewEntry['Path'] }
    $need = New-Object System.Collections.Generic.List[string]
    foreach ($s in @(@(Get-TreePlaceSegments -Entries $oldEntries -Path $oldPath) + @(Get-TreePlaceSegments -Entries $newEntries -Path $newPath))) {
        if ($s.Encrypted) { $need.Add([string]$s.Name) }
    }
    $names = ConvertTo-EncryptedNames -Config $Config -Names $need.ToArray()
    @{
        OldRaw = (Get-RawTreePath -Config $Config -Path $oldPath -Entries $oldEntries -Names $names)
        NewRaw = (Get-RawTreePath -Config $Plan.NewConfig -Path $newPath -Entries $newEntries -Names $names)
    }
}

function Test-ConversionConfig {
    # Validation errors of a raw config, checked the way Save-MirrorConfig will (a temp file, loaded and tested),
    # without touching the real config file. Emitted unrolled; callers wrap in @().
    param([Parameter(Mandatory)][hashtable]$Config)
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('pikpak-convert-{0}.psd1' -f [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($tmp, (ConvertTo-MirrorConfigText -Config $Config), (New-Object System.Text.UTF8Encoding $true))
        try { $loaded = Get-MirrorConfig -Path $tmp }
        catch { return ('the new settings could not be loaded: ' + $_.Exception.Message) }
        Test-MirrorConfig -Config $loaded
    }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

function Clear-FolderSyncState {
    # Forgets everything a run remembers about one folder (a Get-SyncFolders item of a loaded config): its
    # State.Pairs entry, its State.Notified keys ('<StateKey>|<kind>'), its filter file and its bisync listings.
    # The next run of a folder with this StateKey starts unseeded (--resync). -KeepFolders: folders whose
    # listings must survive (a session name shared with one of them is not deleted). Changes $State in memory;
    # the caller saves it. Returns what was removed, as text for the log.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)]$State, [Parameter(Mandatory)][hashtable]$Folder,
        [object[]]$KeepFolders = @())
    $done = New-Object System.Collections.Generic.List[string]
    $key = [string]$Folder.StateKey
    if ([string]::IsNullOrEmpty($key)) { throw 'folder without a state key' }
    if ($State.Pairs.ContainsKey($key)) { $State.Pairs.Remove($key); $done.Add('state ' + $key) }
    foreach ($k in @($State.Notified.Keys)) {
        $ks = [string]$k
        $bar = $ks.LastIndexOf('|')
        if ($bar -gt 0 -and $ks.Substring(0, $bar) -ieq $key) { $State.Notified.Remove($k); $done.Add('notification ' + $ks) }
    }
    $filter = Get-FolderFilterPath -Config $Config -Folder $Folder
    $keepFilters = @(@($KeepFolders | Where-Object { $_ }) | ForEach-Object { Get-FolderFilterPath -Config $Config -Folder $_ })
    if ((Test-Path -LiteralPath $filter -PathType Leaf) -and @($keepFilters | Where-Object { $_ -ieq $filter }).Count -eq 0) {
        Remove-Item -LiteralPath $filter -Force -ErrorAction Stop
        $done.Add('filter ' + $filter)
    }
    $session = Get-BisyncSessionName -Local ([string]$Folder.Local) -RemotePath ([string]$Folder.RemotePath)
    $keepSessions = @(@($KeepFolders | Where-Object { $_ }) | ForEach-Object { Get-BisyncSessionName -Local ([string]$_.Local) -RemotePath ([string]$_.RemotePath) })
    if (@($keepSessions | Where-Object { $_ -ieq $session }).Count -eq 0) {
        foreach ($n in @(Remove-BisyncListings -WorkDir (Join-Path $Config.StateDir 'bisync') -Session $session)) { $done.Add('listing ' + $n) }
    }
    $done.ToArray()
}

function Get-ConversionRunProblem {
    # Why a run of one folder (-Key) did not end successfully, in plain words; $null when it did (its StateKey
    # in Ran and no error reported).
    param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)][string]$Key)
    $ranIt = @(@($Result.Ran) | Where-Object { [string]$_ -ieq $Key }).Count -gt 0
    $errs = @(@($Result.Errors) | Where-Object { $_ })
    if ($ranIt -and $errs.Count -eq 0) { return $null }
    $skipped = @($Result.Skipped)
    if ($skipped -contains 'locked') { return 'a sync is already running' }
    if ($errs.Count -gt 0) { return [string]$errs[0] }
    if ($skipped -contains 'budget') { return 'the transfer limit is reached' }
    if (@($skipped | Where-Object { [string]$_ -ieq $Key }).Count -gt 0) { return 'the folder was not found on this PC' }
    'the sync did not finish'
}

function Invoke-MirrorFolderConversion {
    # Changes the folder at -Path to -To ('encrypted' | 'plain'); see the top of this file for the steps.
    # Returns [pscustomobject]@{ Changed; OldCopyDeleted; Message } and sends one toast with Message.
    # Before the config switch, an exception propagates (nothing was changed). After it, every outcome returns
    # Changed = $true with a message that says what happened to the old copy and what failed, if anything.
    # -Now is the job's start time; each step runs at -Now plus the time elapsed since the start.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('encrypted', 'plain')][string]$To,
        [switch]$DeleteOldCopy,
        [Parameter(Mandatory)][datetime]$Now
    )
    $start = Get-Date
    $at = { $Now + ((Get-Date) - $start) }
    $title = $script:MirrorToastTitle
    # The config the last sync runs with ($cfg) and the one the switch is planned from ($raw) come from the same
    # file contents: read the bytes, load both, and check the bytes did not change meanwhile.
    $file = (Resolve-Path -LiteralPath $ConfigPath).ProviderPath
    $fileBefore = [IO.File]::ReadAllBytes($file)
    $cfg = Get-MirrorConfig -Path $file
    $raw = Get-RawMirrorConfig -Path $file
    $sameFile = { [Convert]::ToBase64String($fileBefore) -ceq [Convert]::ToBase64String([IO.File]::ReadAllBytes($file)) }
    $finish = {
        param([bool]$Changed, [bool]$Deleted, [string]$Message)
        Send-MirrorToast -Title $title -Message $Message -Config $cfg
        [pscustomobject]@{ Changed = $Changed; OldCopyDeleted = $Deleted; Message = $Message }
    }
    $log = { param($m) try { Write-MirrorLog -Config $cfg -Message ('Change of kind: ' + $m) } catch { } }
    if (-not (& $sameFile)) { return (& $finish $false $false ('{0} was not changed: the settings were being changed. Try again.' -f $Path)) }
    try { $plan = Get-FolderConversionPlan -Config $raw -Path $Path -To $To -DeleteOldCopy:$DeleteOldCopy }
    catch { return (& $finish $false $false ('{0} was not changed. {1}' -f $Path, $_.Exception.Message)) }
    $name = [string]$plan.From.Name
    $oldKey = [string]$plan.From.StateKey
    $newKey = [string]$plan.NewStateKey
    $target = [string]$plan.OldRemote
    $place = [string]$plan.OldCopyPlace
    $notChanged = { param($why) & $finish $false $false ('{0} was not changed: {1}' -f $name, $why) }

    $errs = @(Test-ConversionConfig -Config $plan.NewConfig)
    if ($errs.Count -gt 0) { return (& $notChanged ('the new settings would not be valid ({0}).' -f ($errs -join ' '))) }
    $oldFolder = @(Get-SyncFolders -Config $cfg | Where-Object { [string]$_.StateKey -ceq $oldKey }) | Select-Object -First 1
    if ($null -eq $oldFolder) { return (& $notChanged 'it is not in the settings.') }

    # 1. Last sync in the old form.
    $r1 = Invoke-MirrorRun -Config $cfg -Now (& $at) -OnlyFolders @($oldKey)
    $why = Get-ConversionRunProblem -Result $r1 -Key $oldKey
    if ($null -ne $why) { return (& $notChanged ('it could not be synced one last time ({0}).' -f $why)) }

    # 2.-4. under the sync lock: no run can start between the switch and the forgetting.
    $lock = $null
    $deadline = (Get-Date).AddSeconds([int]$script:ConversionLockWaitSeconds)
    while ($true) {
        $lock = Enter-MirrorLock -StateDir $cfg.StateDir
        if ($null -ne $lock -or (Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds 500
    }
    if ($null -eq $lock) { return (& $notChanged 'a sync started in the meantime. Try again when it has finished.') }
    $switched = $false
    $deleted = $false
    $copyText = $null
    $problems = New-Object System.Collections.Generic.List[string]
    $newCfg = $null
    $cleaned = $false
    $markerLeft = $null
    try {
        if (-not (& $sameFile)) { return (& $notChanged 'the settings were changed in the meantime. Try again.') }
        # 2. Switch the config.
        $errs = @(Save-MirrorConfig -Path $ConfigPath -Config $plan.NewConfig)
        if ($errs.Count -gt 0) { return (& $notChanged ('the new settings could not be saved ({0}).' -f ($errs -join ' '))) }
        $switched = $true
        & $log ('{0} switched from {1} to {2} ({3})' -f $name, $oldKey, $newKey, $Path)

        # 2. (cont.) An encrypted folder that becomes part of its synced folder again loses its encrypted ID file
        # now: that synced folder leaves out every folder that has one (--exclude-if-present), so with the file
        # its files would never reach PikPak readable, and the old copy must not be deleted then.
        if ($plan.NewIsExisting) {
            $encFile = Join-Path ([string]$plan.From.Local) (Get-FolderMarkerName -Kind 'private')
            try {
                if (Remove-FolderMarkerFile -Path ([string]$plan.From.Local) -Kind 'private') { & $log ('{0} removed {1}' -f $name, $encFile) }
            }
            catch {
                $markerLeft = $_.Exception.Message
                & $log ('{0} removing {1} failed: {2}' -f $name, $encFile, $markerLeft)
                $problems.Add(("The file {0} couldn't be deleted ({1}); delete it yourself, or '{2}' keeps leaving this folder out." -f $encFile, $markerLeft, $plan.NewName))
            }
        }

        # 2. (cont.) Confirm the encrypted folders of the new config; 3. forget the old form's sync state (and any
        # leftover state under the new form's key when the new entry is new).
        try {
            $newCfg = Get-MirrorConfig -Path $ConfigPath
            $state = Get-MirrorState -StateDir $newCfg.StateDir
            $state.PrivateConfirmedHash = Get-PrivatePathsHash -Config $newCfg
            Save-MirrorState -StateDir $newCfg.StateDir -State $state
            $newFolders = @(Get-SyncFolders -Config $newCfg)
            $forget = @($oldFolder)
            if (-not $plan.NewIsExisting) {
                $f = @($newFolders | Where-Object { [string]$_.StateKey -ceq $newKey }) | Select-Object -First 1
                if ($null -ne $f) { $forget += $f }
            }
            $done = New-Object System.Collections.Generic.List[string]
            foreach ($f in $forget) {
                $keep = @($newFolders | Where-Object { [string]$_.StateKey -cne [string]$f.StateKey })
                foreach ($d in @(Clear-FolderSyncState -Config $newCfg -State $state -Folder $f -KeepFolders $keep)) { $done.Add($d) }
            }
            Save-MirrorState -StateDir $newCfg.StateDir -State $state
            if ($done.Count -gt 0) { & $log ('{0} forgot {1}' -f $name, ($done.ToArray() -join ', ')) }
            $cleaned = $true
        }
        catch {
            & $log ('{0} clearing the old sync state failed: {1}' -f $name, $_.Exception.Message)
            $problems.Add(('Clearing the old sync state failed ({0}).' -f $_.Exception.Message))
        }

        # 4. Delete the old copy when asked: only after a clean switch, and only the folder step 1 synced.
        if ($DeleteOldCopy) {
            $refused = $null
            if (-not $cleaned) { $refused = 'the old sync state could not be cleared' }
            elseif ($null -ne $markerLeft) { $refused = 'its encrypted ID file could not be deleted, so the synced folder would not upload it' }
            else {
                try {
                    if ([string]$oldFolder.RemotePath -cne $target) { throw 'the last sync used another PikPak folder' }
                    $checked = Assert-ConversionPurgeTarget -Config $newCfg -Folder $plan.From -KeepFolders $newFolders
                    if ($checked -cne $target) { throw 'the old copy is not the folder the last sync used' }
                }
                catch { $refused = $_.Exception.Message }
            }
            if ($null -ne $refused) {
                & $log ('{0} old copy {1} not deleted: {2}' -f $name, $target, $refused)
                $copyText = 'The old copy {0} was not deleted because {1}; delete it in PikPak yourself.' -f $place, $refused
            }
            else {
                try {
                    $ctx = @{ StateDir = $newCfg.StateDir; Now = (& $at); LogCounter = 0 }
                    $plog = New-RunLogFile -Context $ctx -Label ('purge-' + ($oldKey -replace ':', '-'))
                    & $log ('{0} deleting the old copy {1} (rclone purge, log {2})' -f $name, $target, $plog)
                    $p = Invoke-Rclone -Arguments @(New-PurgeArgs -Target $target -LogFile $plog)
                    & $log ('{0} delete of {1} ended with exit {2}' -f $name, $target, $p.ExitCode)
                    if ($p.ExitCode -eq 0) {
                        $deleted = $true
                        $copyText = "The old copy {0} was deleted; it is in PikPak's trash." -f $place
                    }
                    elseif ($p.ExitCode -eq 3) {
                        $deleted = $true
                        $copyText = 'There was no old copy {0} to delete.' -f $place
                    }
                    else {
                        $copyText = 'The old copy {0} could not be deleted (rclone exit {1}, see {2}); delete it in PikPak yourself.' -f $place, $p.ExitCode, $plog
                    }
                }
                catch {
                    & $log ('{0} delete of {1} failed: {2}' -f $name, $target, $_.Exception.Message)
                    $copyText = 'The old copy {0} may not have been deleted: the delete failed ({1}). Check PikPak and delete it yourself if it is still there.' -f $place, $_.Exception.Message
                }
            }
        }
    }
    catch {
        if (-not $switched) { throw }
        & $log ('{0} failed after the switch: {1}' -f $name, $_.Exception.Message)
        $problems.Add(('Something failed after the switch ({0}).' -f $_.Exception.Message))
    }
    finally { Exit-MirrorLock -Handle $lock }
    if ($null -eq $copyText) {
        if ($DeleteOldCopy) { $copyText = 'The old copy {0} was not deleted; delete it in PikPak yourself.' -f $place }
        else { $copyText = 'The old copy is still {0}.' -f $place }
    }

    # 5. First sync in the new form.
    $kindWord = 'normal'
    if ($plan.NewKind -eq 'private') { $kindWord = 'encrypted' }
    if (-not $cleaned) {
        # The old state was not cleared: a run now could treat the folder with stale state. It waits for the next sync.
        $syncText = 'The first {0} sync did not run because the old sync state could not be cleared; it runs at the next sync.' -f $kindWord
    }
    else { try {
        if ($null -eq $newCfg) { $newCfg = Get-MirrorConfig -Path $ConfigPath }
        $r5 = Invoke-MirrorRun -Config $newCfg -Now (& $at) -OnlyFolders @($newKey)
        $ranIt = @(@($r5.Ran) | Where-Object { [string]$_ -ieq $newKey }).Count -gt 0
        $noErr = @(@($r5.Errors) | Where-Object { $_ }).Count -eq 0
        if ($ranIt -and $noErr) { $syncText = 'It was synced in its new form.' }
        elseif (@($r5.Skipped) -contains 'locked') { $syncText = ('The first {0} sync did not run (a sync is running); it runs at the next sync.' -f $kindWord) }
        elseif (@($r5.Skipped) -contains 'budget' -and $noErr) { $syncText = 'Its upload continues at the next syncs (transfer limit).' }
        else { $syncText = 'The first {0} sync reported a problem: {1}' -f $kindWord, (Get-ConversionRunProblem -Result $r5 -Key $newKey) }
    }
    catch {
        & $log ('{0} first sync in the new form failed: {1}' -f $name, $_.Exception.Message)
        $syncText = 'The first {0} sync did not run ({1}); it runs at the next sync.' -f $kindWord, $_.Exception.Message
    } }

    if ($plan.NewIsExisting) { $kindText = "{0} is no longer encrypted; it is part of the synced folder '{1}' again." -f $name, $plan.NewName }
    elseif ($plan.NewKind -eq 'private') {
        $kindText = '{0} is now an encrypted folder.' -f $name
        if ($plan.NewName -cne $name) { $kindText = "{0} is now an encrypted folder (named '{1}')." -f $name, $plan.NewName }
    }
    else {
        $kindText = '{0} is now a synced folder, readable in PikPak.' -f $name
        if ($plan.NewName -cne $name) { $kindText = "{0} is now a synced folder (named '{1}'), readable in PikPak." -f $name, $plan.NewName }
    }
    & $finish $true $deleted ((@($kindText, $copyText) + @($problems.ToArray()) + @($syncText)) -join ' ')
}
