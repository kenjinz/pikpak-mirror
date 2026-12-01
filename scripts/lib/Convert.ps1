# Change a folder's kind: synced (a Pairs entry, plain remote) <-> encrypted (a PrivatePaths entry, crypt remote).
# Windows PowerShell 5.1 compatible. Requires Config, RcloneArgs, State, Runtime, Run, Status, ConfigWriter.
# This file is kept ASCII; non-ASCII characters are built with [char].
#
# The job (Invoke-MirrorFolderConversion), for one folder (D2; nothing is deleted before the new copy is verified):
#   1. plan (Get-FolderConversionPlan, no PikPak request), the new settings checked, the old and new raw places;
#   2. PikPak's free space must hold the upload (the folder without the set-up folders inside, which are moved) plus
#      $script:ConversionSpaceMarginBytes;
#   3. the last sync of every region the change touches (LastSyncKeys); anything but a clean run changes nothing;
#   4.-8. under the sync lock: the set-up folders inside are moved server-side to their new places (moved back on
#      any failure), the new config is saved, the new kind's marker and ID file are written, the sync state is
#      updated and the old copy recorded as pending (State.PendingOldCopies);
#   9. the folder-list backup is published;
#  10. the first sync of the touched regions (NewSyncKeys); a run deletes the old copy once it is verified
#      (Invoke-PendingOldCopyDeletes, step 5b of Invoke-MirrorRun), this one or a later one.
# Log lines name the folder by its config Id only.

# Seconds the job waits for the sync lock after the last sync (a scheduled run may start in between).
$script:ConversionLockWaitSeconds = 30
# Free space PikPak must keep beyond the bytes a change of kind uploads (D7).
$script:ConversionSpaceMarginBytes = 128MB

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
    # rclone's own session name (an encrypted folder's is named after the crypt remote, Get-FolderSessionName).
    $session = Get-FolderSessionName -Config $Config -Folder $Folder
    $keepSessions = @(@($KeepFolders | Where-Object { $_ }) | ForEach-Object { Get-FolderSessionName -Config $Config -Folder $_ } | Where-Object { $_ })
    if ($null -ne $session -and @($keepSessions | Where-Object { $_ -ieq $session }).Count -eq 0) {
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

function Format-ConversionSize {
    # A size for the owner: '{0:0.0} GB' (invariant culture) from 1 GB up, else whole MB ('{0} MB', at least 1);
    # nothing (0 or less) is '0 MB'.
    param([Parameter(Mandatory)][long]$Bytes)
    if ($Bytes -le 0) { return '0 MB' }
    if ($Bytes -ge 1GB) { return [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.0} GB', ($Bytes / 1GB)) }
    $mb = [long][math]::Round($Bytes / 1MB)
    if ($mb -lt 1) { $mb = 1 }
    [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0} MB', $mb)
}

function Get-ConversionUploadBytes {
    # The bytes a change of kind uploads (D7): `rclone size --json <Path>` through the global filters
    # (--filter-from <GlobalFiltersFile>, matched ignoring case as the sync matches them), leaving out each PC path of
    # -Exclude below -Path (--exclude /<rel>/**, first, so no global rule takes it back in: the set-up folders inside
    # are moved, not uploaded). Throws 'size-failed: ...' (no path in the text).
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Path, [string[]]$Exclude = @())
    $base = (ConvertTo-MirrorPath $Path).TrimEnd('\')
    $place = $base
    if ($place -match '\A[A-Za-z]:\z') { $place += '\' }
    $a = New-Object System.Collections.Generic.List[string]
    foreach ($x in @('size', $place, '--json')) { $a.Add($x) }
    foreach ($e in @(@($Exclude) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })) {
        $p = (ConvertTo-MirrorPath ([string]$e)).TrimEnd('\')
        if ($p.Length -le $base.Length + 1 -or -not $p.StartsWith($base + '\', [StringComparison]::OrdinalIgnoreCase)) { continue }
        $a.Add('--exclude'); $a.Add((ConvertTo-RcloneFilterPath -RelativePath $p.Substring($base.Length + 1)) + '/**')
    }
    $g = [string]$Config['GlobalFiltersFile']
    if (-not [string]::IsNullOrWhiteSpace($g) -and [IO.File]::Exists($g)) { $a.Add('--filter-from'); $a.Add($g) }
    $a.Add('--ignore-case')
    $r = Invoke-RcloneOutput -Arguments $a.ToArray()
    if ([int]$r.ExitCode -ne 0) { throw ('size-failed: exit {0}' -f $r.ExitCode) }
    $o = $null
    try { $o = ConvertFrom-Json -InputObject (@($r.Output) -join "`n") -ErrorAction Stop } catch { $o = $null }
    $bytes = [long]0
    if ($null -eq $o -or $null -eq $o.bytes -or -not [long]::TryParse([string]$o.bytes, [ref]$bytes)) { throw 'size-failed: unreadable rclone size output' }
    $bytes
}

function Get-RemoteFreeBytes {
    # PikPak's free space: `rclone about --json <Remote>:`, total - used. Throws 'about-failed: exit <n>' (or
    # 'about-failed: unreadable output').
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)
    $r = Invoke-RcloneOutput -Arguments @('about', '--json', ([string]$Config.Remote + ':'))
    if ([int]$r.ExitCode -ne 0) { throw ('about-failed: exit {0}' -f $r.ExitCode) }
    $json = (@($r.Output) -join "`n")
    $i = $json.IndexOf('{'); $k = $json.LastIndexOf('}')
    $o = $null
    if ($i -ge 0 -and $k -gt $i) { try { $o = ConvertFrom-Json -InputObject $json.Substring($i, $k - $i + 1) -ErrorAction Stop } catch { $o = $null } }
    $total = [long]0; $used = [long]0
    if ($null -eq $o -or $null -eq $o.PSObject.Properties['total'] -or $null -eq $o.PSObject.Properties['used'] -or
        -not [long]::TryParse([string]$o.total, [ref]$total) -or -not [long]::TryParse([string]$o.used, [ref]$used)) {
        throw 'about-failed: unreadable output'
    }
    [long]($total - $used)
}

function Save-ConversionIdIndex {
    # Internal: Save-IdIndex that never throws. A failure is logged by its type only; the moves made in PikPak stand
    # (the next runs' listings record where the folders are).
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)]$Index)
    try { Save-IdIndex -Config $Config -Index $Index }
    catch {
        $t = $_.Exception.GetType().Name
        try { Write-MirrorLog -Config $Config -Message ('Change of kind: saving the ID index failed ({0})' -f $t) } catch { }
    }
}

function Undo-ConversionInsideMoves {
    # Internal: moves the set-up folders -Moved (moves Invoke-ReconcileMoves returned as Moved) back to where they were,
    # in reverse order (flags swapped, the To spelled by the tree entries of -Config, the config before the change).
    # The index is read and saved here. $true when every one went back.
    param([Parameter(Mandatory)][hashtable]$Config, [object[]]$Moved = @(), [Parameter(Mandatory)][string]$LogFile)
    $list = @(@($Moved) | Where-Object { $null -ne $_ })
    if ($list.Count -eq 0) { return $true }
    $back = @(for ($i = $list.Count - 1; $i -ge 0; $i--) {
            $m = $list[$i]
            @{ Id = [string]$m.Id; FromPath = [string]$m.ToPath; FromFlags = [string]$m.ToFlags; ToPath = [string]$m.ToPath; ToFlags = [string]$m.FromFlags; CaseOnly = $false }
        })
    $index = Get-IdIndex -Config $Config
    $ok = $false
    try {
        $r = Invoke-ReconcileMoves -Config $Config -Plan @{ Moves = $back } -Index $index -LogFile $LogFile -Entries @(Get-TreeEntries -Config $Config) -LogAsId
        $ok = (@($r.Failed).Count -eq 0 -and @($r.Deferred).Count -eq 0 -and @($r.Dropped).Count -eq 0)
    }
    catch { $ok = $false }
    finally { Save-ConversionIdIndex -Config $Config -Index $index }
    $ok
}

function Move-ConversionInsideFolders {
    # Moves the set-up folders inside the changed folder (-Plan's Moves, D8) server-side to their places under the new
    # kind: Invoke-ReconcileMoves (FromPath = ToPath = Path, CaseOnly $false, To spelled by the tree entries of
    # Plan.NewConfig) on the ID index. A source missing in PikPak (never synced) is dropped, no failure. On any Failed or
    # Deferred move, the ones moved are moved back (Undo-ConversionInsideMoves). The index is saved in every case.
    # -Config: the loaded config before the change. Returns @{ Ok [bool]; Moved [int]; Message (why not Ok, may name
    # PC paths: for the toast, never the log); Done (the moves made, for an undo); MovedBack ([bool]; $false when a
    # folder moved before the failure could not be moved back) }.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][hashtable]$Plan, [Parameter(Mandatory)][string]$LogFile)
    $moves = @(foreach ($p in @($Plan.Moves)) {
            if ($null -eq $p) { continue }
            @{ Id = [string]$p.Id; FromPath = [string]$p.Path; FromFlags = [string]$p.FromFlags; ToPath = [string]$p.Path; ToFlags = [string]$p.ToFlags; CaseOnly = $false }
        })
    if ($moves.Count -eq 0) { return @{ Ok = $true; Moved = 0; Message = $null; Done = @(); MovedBack = $true } }
    $index = Get-IdIndex -Config $Config
    $r = $null
    $err = $null
    try {
        $r = Invoke-ReconcileMoves -Config $Config -Plan @{ Moves = $moves } -Index $index -LogFile $LogFile -Entries @(Get-TreeEntries -Config $Plan.NewConfig) -LogAsId
    }
    catch { $err = $_.Exception.GetType().Name }
    finally { Save-ConversionIdIndex -Config $Config -Index $index }
    if ($null -ne $err) { return @{ Ok = $false; Moved = 0; Message = ('the move failed ({0})' -f $err); Done = @(); MovedBack = $true } }
    $done = @(@($r.Moved) | Where-Object { $null -ne $_ })
    if (@($r.Failed).Count -eq 0 -and @($r.Deferred).Count -eq 0) { return @{ Ok = $true; Moved = $done.Count; Message = $null; Done = $done; MovedBack = $true } }
    $msg = 'not every folder could be moved'
    $f = @($r.Failed) | Select-Object -First 1
    if ($null -ne $f -and -not [string]::IsNullOrEmpty([string]$f.Message)) { $msg = ([string]$f.Message).TrimEnd('.') }
    $back = Undo-ConversionInsideMoves -Config $Config -Moved $done -LogFile $LogFile
    @{ Ok = $false; Moved = $done.Count; Message = $msg; Done = @(); MovedBack = [bool]$back }
}

function Set-ConversionFilterExcludes {
    # After a change of kind: each synced (plain) region among -Keys (StateKeys, ignoring case) that has a state entry
    # gets FilterExcludes = its exclude lines under -Config (New-RegionFilterRules -ExcludesOnly, the same lines a run
    # stores), so its next run finds no "newly encrypted" exclude and sends no "delete any plain copy" toast: the
    # change deletes that old copy itself once verified (D10). Best effort: a region whose rules cannot be had
    # (crypt-names-failed) or a failed region list leaves the state as it is.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)]$State, [string[]]$Keys = @())
    $want = @(@($Keys) | Where-Object { -not [string]::IsNullOrEmpty([string]$_) })
    if ($want.Count -eq 0) { return }
    $regions = @()
    try { $regions = @(Get-SyncRegions -Config $Config) } catch { return }
    foreach ($rg in $regions) {
        if ($null -eq $rg -or [string]$rg.Kind -ne 'pair') { continue }
        $rk = [string]$rg.StateKey
        if (@($want | Where-Object { [string]$_ -ieq $rk }).Count -eq 0) { continue }
        $ps = $State.Pairs[$rk]
        if ($null -eq $ps) { continue }
        try { $ps['FilterExcludes'] = (@(New-RegionFilterRules -Region $rg -GlobalRulesPath ([string]$Config.GlobalFiltersFile) -ExcludesOnly) -join "`n") }
        catch { }
    }
}

function Invoke-MirrorFolderConversion {
    # Changes the folder at -Path to -To ('encrypted' | 'plain'); see the top of this file for the steps.
    # -DeleteOldCopy: record the old copy so that a run deletes it once the new copy is verified.
    # Returns [pscustomobject]@{ Changed; OldCopyDeleted; OldCopyPending; Message } and sends one toast with Message
    # (its log copy: 'Change of kind of folder Id <id>: changed|not changed'). Before the config switch, a refusal
    # returns Changed = $false ('<Name> was not changed: <why>') and an unexpected exception propagates. After it, every
    # outcome returns Changed = $true with a message that says what happened to the old copy and what failed.
    # -Now is the job's start time; each step runs at -Now plus the time elapsed since the start.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('encrypted', 'plain')][string]$To,
        [switch]$DeleteOldCopy,
        [Parameter(Mandatory)][datetime]$Now,
        $ActivityJob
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
    # Logs name the folder by its Id only (D12); a type, never an exception's text (it may hold a path).
    $idText = 'unknown'
    $conversionOutcome = 'unchanged'
    $conversionOldCopy = ''
    $log = { param($m) try { Write-MirrorLog -Config $cfg -Message ('Change of kind: folder Id {0} {1}' -f $idText, $m) } catch { } }
    $finish = {
        param([bool]$Changed, [string]$Message, [bool]$Deleted, [bool]$Pending)
        Set-ConversionActivity $ActivityJob -Phase done -Outcome $conversionOutcome -OldCopy $conversionOldCopy
        $word = 'not changed'
        if ($Changed) { $word = 'changed' }
        Send-MirrorToast -Title $title -Message $Message -Config $cfg -LogMessage ('Change of kind of folder Id {0}: {1}' -f $idText, $word)
        [pscustomobject]@{ Changed = $Changed; OldCopyDeleted = $Deleted; OldCopyPending = $Pending; Message = $Message }
    }
    $name = $Path
    $notChanged = { param($why) & $finish $false ('{0} was not changed: {1}' -f $name, $why) $false $false }

    # 1. Plan, settings check, places.
    if (-not (& $sameFile)) { return (& $notChanged 'the settings were being changed. Try again.') }
    try { $plan = Get-FolderConversionPlan -Config $raw -Path $Path -To $To }
    catch { return (& $notChanged $_.Exception.Message) }
    $idText = [string]$plan.Id
    $name = [string]$plan.From.Name
    Set-ConversionActivity $ActivityJob -Phase checking -Name $name
    $place = [string]$plan.OldCopyPlace
    $oldKind = [string]$plan.From.Kind
    $errs = @(Test-ConversionConfig -Config $plan.NewConfig)
    if ($errs.Count -gt 0) {
        & $log 'not changed: the new settings would not be valid'
        return (& $notChanged ('the new settings would not be valid ({0}).' -f ($errs -join ' ')))
    }
    try { $places = Resolve-ConversionPlaces -Config $cfg -Plan $plan }
    catch {
        & $log ('not changed: its places in PikPak could not be worked out ({0})' -f $_.Exception.GetType().Name)
        return (& $notChanged "its place in PikPak couldn't be worked out. Try again later.")
    }

    # 2. Free space (D7): the new copy is uploaded before the old one is deleted.
    $exclude = [string[]]@(@($plan.Moves) | Where-Object { $_ } | ForEach-Object { [string]$_.Path })
    try {
        $upload = Get-ConversionUploadBytes -Config $cfg -Path ([string]$plan.From.Local) -Exclude $exclude
        $free = Get-RemoteFreeBytes -Config $cfg
    }
    catch {
        & $log ('not changed: the free space check failed ({0})' -f $_.Exception.GetType().Name)
        return (& $notChanged "PikPak's free space couldn't be checked. Try again.")
    }
    $need = [long]$upload + [long]$script:ConversionSpaceMarginBytes
    if ([long]$free -lt $need) {
        & $log ('not changed: not enough free space in PikPak ({0} bytes free, {1} needed)' -f $free, $need)
        return (& $notChanged ('there is not enough free space in PikPak ({0} free, {1} needed: the new copy is uploaded before the old one is deleted). Free up space in PikPak first.' -f
                (Format-ConversionSize -Bytes ([math]::Max([long]0, [long]$free))), (Format-ConversionSize -Bytes $need)))
    }

    # 3. Last sync of every region the change touches (D11).
    $lastKeys = [string[]]@(@($plan.LastSyncKeys) | Where-Object { $_ })
    if ($lastKeys.Count -gt 0) {
        Set-ConversionActivity $ActivityJob -Phase last-sync
        $r1 = Invoke-MirrorRun -Config $cfg -Now (& $at) -OnlyFolders $lastKeys -Scope convert
        foreach ($k in $lastKeys) {
            $why = Get-ConversionRunProblem -Result $r1 -Key $k
            if ($null -ne $why) {
                & $log 'not changed: the last sync did not finish cleanly'
                return (& $notChanged ('it could not be synced one last time ({0}).' -f $why))
            }
        }
    }

    # 4.-8. Under the sync lock: no run can start between the moves, the switch and the state.
    $lock = $null
    $deadline = (Get-Date).AddSeconds([int]$script:ConversionLockWaitSeconds)
    while ($true) {
        $lock = Enter-MirrorLock -StateDir $cfg.StateDir
        if ($null -ne $lock -or (Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds 500
    }
    if ($null -eq $lock) {
        & $log 'not changed: a sync started in the meantime'
        return (& $notChanged 'a sync started in the meantime. Try again when it has finished.')
    }
    $switched = $false
    $moved = 0
    $markerProblem = $null
    $cleaned = $false
    $recorded = $false
    $problems = New-Object System.Collections.Generic.List[string]
    $newCfg = $null
    try {
        if (-not (& $sameFile)) {
            & $log 'not changed: the settings were changed in the meantime'
            return (& $notChanged 'the settings were changed in the meantime. Try again.')
        }
        # 5. The set-up folders inside keep their kind and are moved in PikPak (D8), not uploaded again.
        Set-ConversionActivity $ActivityJob -Phase switching
        $done = @()
        $mlog = $null
        if (@($plan.Moves | Where-Object { $_ }).Count -gt 0) {
            $mlog = New-RunLogFile -Context @{ StateDir = $cfg.StateDir; Now = (& $at); LogCounter = 0 } -Label 'convert-moves'
            $mv = Move-ConversionInsideFolders -Config $cfg -Plan $plan -LogFile $mlog
            if (-not $mv.Ok) {
                & $log ('not changed: the folders set up inside it could not be moved in PikPak (log {0})' -f [IO.Path]::GetFileName([string]$mlog))
                if (-not $mv.MovedBack) {
                    $conversionOutcome = 'attention'
                    & $log ('moving the set-up folders inside it back failed (log {0})' -f [IO.Path]::GetFileName([string]$mlog))
                    return (& $notChanged ("the folders set up inside it couldn't be moved in PikPak ({0}), and some that were already moved couldn't be moved back. The settings were not changed, but PikPak needs sorting out: open PikPak Sync (log: {1})." -f $mv.Message, $mlog))
                }
                return (& $notChanged ("the folders set up inside it couldn't be moved in PikPak ({0}). Nothing was changed." -f $mv.Message))
            }
            $moved = [int]$mv.Moved
            $done = @($mv.Done)
            & $log ('moved {0} set-up folder(s) inside it in PikPak' -f $moved)
        }

        # 6. Switch the config.
        $saveErr = $null
        try {
            $errs = @(Save-MirrorConfig -Path $ConfigPath -Config $plan.NewConfig)
            if ($errs.Count -gt 0) { $saveErr = ($errs -join ' ') }
        }
        catch { $saveErr = $_.Exception.Message }
        if ($null -ne $saveErr) {
            & $log 'not changed: the new settings could not be saved'
            if ($done.Count -gt 0 -and -not (Undo-ConversionInsideMoves -Config $cfg -Moved $done -LogFile $mlog)) {
                $conversionOutcome = 'attention'
                & $log ('moving the set-up folders inside it back failed (log {0})' -f [IO.Path]::GetFileName([string]$mlog))
                $saveErr += '; the folders set up inside it could not all be moved back in PikPak, open PikPak Sync to sort it out'
            }
            return (& $notChanged ('the new settings could not be saved ({0}).' -f $saveErr))
        }
        $switched = $true
        Set-ConversionActivity $ActivityJob -Phase switching -Switched
        $newKindWord = 'synced'
        if ($plan.NewKind -eq 'private') { $newKindWord = 'encrypted' }
        & $log ('switched to {0}' -f $newKindWord)

        $newCfg = Get-MirrorConfig -Path $ConfigPath
        $newFolders = @(Get-SyncFolders -Config $newCfg)
        $newPath = [string]$plan.NewEntry['Local']
        if ($plan.NewKind -eq 'private') { $newPath = [string]$plan.NewEntry['Path'] }
        $newKey = Get-ConversionPathKey $newPath
        $newItem = @($newFolders | Where-Object { [string]$_.Kind -eq $plan.NewKind -and (Get-ConversionPathKey ([string]$_.Local)) -ceq $newKey }) | Select-Object -First 1

        # 7. The new kind's top marker (the other kind's deleted) and the ID file, before the first sync (D13).
        $mfile = $newPath
        try {
            if ($null -eq $newItem) { throw 'the changed folder is not in the new settings' }
            $mfile = Join-Path ([string]$newItem.Local) (Get-FolderMarkerName -Kind $plan.NewKind)
            $null = Write-FolderMarker -Folder $newItem -Now (& $at)
            $mfile = Join-Path ([string]$newItem.Local) (Get-DirectoryIdFileName)
            $null = Write-DirectoryId -Path ([string]$newItem.Local) -Id ([string]$plan.Id) -Kind $plan.NewKind -Set $true
        }
        catch {
            $markerProblem = @{ File = $mfile; Type = $_.Exception.GetType().Name }
            & $log ('writing its marker or ID file failed ({0})' -f $markerProblem.Type)
        }

        # 8. State: confirmation, the old state forgotten, every touched region resynced, the pending old copy.
        try {
            $state = Get-MirrorState -StateDir $newCfg.StateDir
            $state.PrivateConfirmedHash = Get-PrivatePathsHash -Config $newCfg
            $forget = New-Object System.Collections.Generic.List[object]
            if ([string]$plan.OldRegionKey -ieq [string]$plan.From.StateKey) { $forget.Add($plan.From) }
            if ($null -ne $newItem -and [string]$plan.NewRegionKey -ieq [string]$newItem.StateKey) { $forget.Add($newItem) }
            $forgot = 0
            foreach ($f in $forget) {
                $keep = @($newFolders | Where-Object { [string]$_.StateKey -cne [string]$f.StateKey })
                $forgot += @(Clear-FolderSyncState -Config $newCfg -State $state -Folder $f -KeepFolders $keep).Count
            }
            foreach ($k in @($plan.NewSyncKeys)) {
                $it = @($newFolders | Where-Object { [string]$_.StateKey -ieq [string]$k }) | Select-Object -First 1
                $sk = [string]$k
                if ($null -ne $it) { $sk = [string]$it.StateKey }
                $ps = $state.Pairs[$sk]
                if ($null -eq $ps) { $ps = @{ Seeded = $false; FilterHash = $null; Identity = $null; LastExit = $null; LastRun = $null }; $state.Pairs[$sk] = $ps }
                $ps['ResyncPending'] = $true
                # A "Use this folder anyway" flag from before the change is stale: the next resync checks PikPak again.
                if ($ps.ContainsKey('AcceptRemoteId')) { $ps.Remove('AcceptRemoteId') }
                # The new mapping is the one expected: no "mapping changed" toast at the first sync.
                if ($null -ne $it) { try { $ps['Identity'] = Get-FolderIdentity -Folder $it } catch { } }
            }
            # The new excludes are the change's own: no "delete any plain copy" toast (this job deletes it, D10).
            Set-ConversionFilterExcludes -Config $newCfg -State $state -Keys ([string[]]@($plan.NewSyncKeys))
            # A pending old copy at the new place is the folder's live copy now (changed back): never delete it.
            Remove-PendingOldCopy -State $state -Raw ([string]$places.NewRaw)
            if ($DeleteOldCopy -and $null -eq $markerProblem -and [string]$places.OldRaw -ine [string]$places.NewRaw) {
                Add-PendingOldCopy -State $state -Raw ([string]$places.OldRaw) -Id ([string]$plan.Id) -Name ([string]$plan.NewName) -Kind $oldKind -Now (& $at)
                $recorded = $true
            }
            Save-MirrorState -StateDir $newCfg.StateDir -State $state
            if ($recorded) { Set-ConversionActivity $ActivityJob -Phase switching -OldCopy pending }
            if ($forgot -gt 0) { & $log ('forgot {0} item(s) of its old sync state' -f $forgot) }
            if ($recorded) { & $log 'old copy recorded: deleted once the new copy is verified' }
            $cleaned = $true
        }
        catch {
            $recorded = $false
            & $log ('updating the sync state failed ({0})' -f $_.Exception.GetType().Name)
            $problems.Add(('Clearing the old sync state failed ({0}).' -f $_.Exception.Message))
        }
    }
    catch {
        if (-not $switched) { throw }
        & $log ('failed after the switch ({0})' -f $_.Exception.GetType().Name)
        $problems.Add(('Something failed after the switch ({0}).' -f $_.Exception.Message))
    }
    finally { Exit-MirrorLock -Handle $lock }

    # 9. The folder-list backup (D14): it must not keep the path of a folder that is now encrypted.
    $bcfg = $newCfg
    if ($null -eq $bcfg) { $bcfg = $cfg }
    try {
        $b = Publish-ConfigBackup -ConfigPath $ConfigPath -Config $bcfg -Now (& $at)
        if ($null -ne $b -and -not [string]::IsNullOrEmpty([string]$b.Error)) { & $log 'folder list backup not uploaded; it is tried again later' }
    }
    catch { & $log ('folder list backup failed ({0})' -f $_.Exception.GetType().Name) }

    # 10. First sync of the touched regions; its step 5b deletes the old copy once verified.
    $kindWord = 'normal'
    if ($plan.NewKind -eq 'private') { $kindWord = 'encrypted' }
    $newKeys = [string[]]@(@($plan.NewSyncKeys) | Where-Object { $_ })
    # what the first sync's step 5b did with the old copies (Invoke-PendingOldCopyDeletes result; $null: unknown)
    $oldCopies = $null
    $firstSynced = $false
    if (-not $cleaned) {
        # The old state was not cleared: a run now could treat the folder with stale state. It waits for the next sync.
        $syncText = 'The first {0} sync did not run because the old sync state could not be cleared; it runs at the next sync.' -f $kindWord
    }
    else {
        try {
            Set-ConversionActivity $ActivityJob -Phase first-sync
            if ($null -eq $newCfg) { $newCfg = Get-MirrorConfig -Path $ConfigPath }
            $syncText = 'It was synced in its new form.'
            $firstSynced = $newKeys.Count -eq 0
            if ($newKeys.Count -gt 0) {
                $r2 = Invoke-MirrorRun -Config $newCfg -Now (& $at) -OnlyFolders $newKeys -Scope convert
                if ($null -ne $r2 -and $null -ne $r2.PSObject.Properties['OldCopies']) { $oldCopies = $r2.OldCopies }
                $probs = @(@(foreach ($k in $newKeys) { Get-ConversionRunProblem -Result $r2 -Key $k }) | Where-Object { $null -ne $_ })
                $noErr = @(@($r2.Errors) | Where-Object { $_ }).Count -eq 0
                $firstSynced = $probs.Count -eq 0
                if ($probs.Count -eq 0) { $syncText = 'It was synced in its new form.' }
                elseif (@($r2.Skipped) -contains 'locked') { $syncText = ('The first {0} sync did not run (a sync is running); it runs at the next sync.' -f $kindWord) }
                elseif (@($r2.Skipped) -contains 'budget' -and $noErr) { $syncText = 'Its upload continues at the next syncs (transfer limit).' }
                else { $syncText = 'The first {0} sync reported a problem: {1}' -f $kindWord, $probs[0] }
            }
        }
        catch {
            & $log ('first sync in the new form failed ({0})' -f $_.Exception.GetType().Name)
            $syncText = 'The first {0} sync did not run ({1}); it runs at the next sync.' -f $kindWord, $_.Exception.Message
        }
    }

    # The old copy, from the state after the first sync: still recorded = pending; gone = deleted only when the first
    # sync's step 5b says it deleted this folder's old copy (a guard or a missing place drops a record unpurged).
    Set-ConversionActivity $ActivityJob -Phase finishing
    $deleted = $false
    $pending = $false
    $gone = $false
    if ($recorded) {
        $pending = $true
        try {
            $st = Get-MirrorState -StateDir $cfg.StateDir
            $pending = ($null -ne $st.PendingOldCopies -and $st.PendingOldCopies.ContainsKey(([string]$places.OldRaw).ToLowerInvariant()))
            if (-not $pending) {
                $deletedIds = @()
                if ($null -ne $oldCopies) { $deletedIds = @(@($oldCopies.Deleted) | Where-Object { $_ }) }
                $deleted = @($deletedIds | Where-Object { [string]$_ -ieq [string]$plan.Id }).Count -gt 0
                $gone = -not $deleted
            }
        }
        catch { $pending = $true }
    }
    if ($null -ne $markerProblem -and $DeleteOldCopy) {
        $copyText = "The old copy {0} was not deleted because {1} couldn't be written ({2}); fix that file, then delete the old copy in PikPak yourself." -f $place, $markerProblem.File, $markerProblem.Type
    }
    elseif ($deleted) { $copyText = "The old copy {0} was deleted after the new copy was checked; it is in PikPak's trash." -f $place }
    elseif ($gone) { $copyText = 'The old copy {0} was not deleted (a safety check refused it, or it is gone already). See RECOVERY.md, "An old copy was not deleted", before you delete anything.' -f $place }
    elseif ($pending) { $copyText = 'The old copy {0} is deleted once the new copy is complete and checked; the upload continues at the next syncs.' -f $place }
    elseif ($DeleteOldCopy -and -not $cleaned) { $copyText = 'The old copy {0} was not deleted because the old sync state could not be cleared; delete it in PikPak yourself.' -f $place }
    else { $copyText = 'The old copy is still {0}.' -f $place }
    if ($null -ne $markerProblem -and -not $DeleteOldCopy) {
        $problems.Add(("{0} couldn't be written ({1}); fix that file." -f $markerProblem.File, $markerProblem.Type))
    }

    if ($plan.NewKind -eq 'private') {
        $kindText = '{0} is now an encrypted folder.' -f $name
        if ($plan.NewName -cne $name) { $kindText = "{0} is now an encrypted folder (named '{1}')." -f $name, $plan.NewName }
    }
    else {
        $kindText = '{0} is now a synced folder, readable in PikPak.' -f $name
        if ($plan.NewName -cne $name) { $kindText = "{0} is now a synced folder (named '{1}'), readable in PikPak." -f $name, $plan.NewName }
    }
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add($kindText)
    if (-not [string]::IsNullOrEmpty([string]$plan.Note)) { $parts.Add([string]$plan.Note) }
    if ($moved -gt 0) { $parts.Add(('{0} folder(s) set up inside it kept their kind and were moved in PikPak, not uploaded again.' -f $moved)) }
    $parts.Add($copyText)
    foreach ($p in $problems) { $parts.Add($p) }
    $parts.Add($syncText)
    $conversionOutcome = if ($firstSynced -and $null -eq $markerProblem -and $problems.Count -eq 0) { 'changed' } else { 'follow-up' }
    if ($gone -or ($DeleteOldCopy -and -not $pending -and -not $deleted)) { $conversionOutcome = 'follow-up' }
    $conversionOldCopy = if ($deleted) { 'removed' } elseif ($pending) { 'pending' }
        elseif ($DeleteOldCopy) { 'unverified' } else { 'kept' }
    & $finish $true ($parts.ToArray() -join ' ') $deleted $pending
}

# ----- Old copies: deleted once the new copy is verified ------------------------------------------------------------
# A change of kind records the folder's old place in State.PendingOldCopies (Add-PendingOldCopy); a run deletes it
# (Invoke-PendingOldCopyDeletes) only after the region that now syncs the folder synced in that run and both sides
# measure the same, and only when the guards hold: nothing configured lives at or below the place, the place's own
# top marker (if any) is the folder's. Logs name the folder by its config Id only (never a PC path, Name or raw place).

function Get-ConfiguredRawPlaces {
    # Where each configured folder sits in PikPak: @(@{ Folder = <Get-SyncFolders item>; Raw = <Get-RawTreePath> }),
    # emitted unrolled (wrap in @()). The encrypted names are fetched in one call first. A failed lookup throws what it
    # throws ('crypt-names-failed: ...', which may name a folder: a caller logs only a message without a name).
    # -SkipStopped leaves out every (effectively) stopped folder; -Kind keeps only folders of that kind (default both).
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [string]$LogFile, [switch]$SkipStopped,
        [ValidateSet('pair', 'private')][string]$Kind)
    $entries = @(Get-TreeEntries -Config $Config)
    $configured = @(Get-SyncFolders -Config $Config | Where-Object {
            ([string]::IsNullOrEmpty($Kind) -or $_.Kind -eq $Kind) -and -not ($SkipStopped -and $_.Stopped)
        })
    $need = New-Object System.Collections.Generic.List[string]
    foreach ($f in $configured) {
        foreach ($seg in @(Get-TreePlaceSegments -Entries $entries -Path ([string]$f.Local))) { if ($seg.Encrypted) { $need.Add([string]$seg.Name) } }
    }
    $names = $null
    if ($need.Count -gt 0) { $names = ConvertTo-EncryptedNames -Config $Config -Names $need.ToArray() -LogFile $LogFile }
    foreach ($f in $configured) {
        @{ Folder = $f; Raw = (Get-RawTreePath -Config $Config -Path ([string]$f.Local) -Entries $entries -Names $names) }
    }
}

function New-RemoteCheckError {
    # Internal: the exception of a check that could not be made: message 'remote-check-failed: <What>' (no path, no
    # name); Data['Detail'] is the line the app's log keeps (it names raw places only).
    param([Parameter(Mandatory)][string]$What, [Parameter(Mandatory)][string]$Detail)
    $e = New-Object System.InvalidOperationException ('remote-check-failed: ' + $What)
    $e.Data['Detail'] = $Detail
    $e
}

function Find-ConfiguredInsideRawPlace {
    # Whether a folder that is configured on this PC lives inside the place -RawPath (below MirrorRoot, as PikPak spells
    # it): @{ Inside = [bool]; TopId = [string] or $null }. Inside when a configured folder's place (Get-ConfiguredRawPlaces,
    # ignoring case) is below -RawPath, or one recursive listing of <Remote>:<MirrorRoot>/<RawPath> finds a plain ID file
    # (.pikpak-sync.json) or an encrypted top marker (under its encrypted name) at a configured folder's place or
    # carrying a configured folder's Id. A plain marker is read with `cat` through the plain remote; an encrypted one
    # through the crypt rooted at the marker's own folder (<PrivateRemote>,remote='<place>':.pikpak-encrypted.json), so
    # no command line names a decrypted folder. A place that is not there (exit 3) holds nothing.
    # -AllowStopped: a stopped configured folder (own flag or a folder above it) neither matches a place nor an Id.
    # -IgnoreTop: the top markers at -RawPath itself (listed too, with '/<name>' includes) are read only to fill TopId
    # (the Id they carry; '' for an unreadable marker; the Ids joined with '|' when the two disagree), never counted as
    # inside. Without it the listing and the reads are exactly the app's delete check (Assert-GuiNothingSyncedInside).
    # A failed listing or read throws 'remote-check-failed: <what>' (New-RemoteCheckError: no path, no name); a failed
    # name lookup of the configured places throws what Get-ConfiguredRawPlaces throws, with Data['Stage'] = 'places'.
    # -Runner: how rclone runs (a scriptblock taking the argument list and returning @{ ExitCode; Output }); default
    # Invoke-RcloneOutput (the app passes its own).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$RawPath,
        [string]$LogFile,
        [switch]$AllowStopped,
        [switch]$IgnoreTop,
        [scriptblock]$Runner,
        [object[]]$ProtectedPlaces
    )
    if ($null -eq $Runner) { $Runner = { param([string[]]$A) Invoke-RcloneOutput -Arguments $A } }
    $remote = [string]$Config['Remote']
    $mirrorRoot = [string]$Config['MirrorRoot']
    $crypt = [string]$Config['PrivateRemote']
    $plainName = Get-FolderMarkerName -Kind 'pair'
    $encName = Get-FolderMarkerName -Kind 'private'
    $inside = @{ Inside = $true; TopId = $null }

    # Stop-and-delete supplies the entries outside the confirmed stopped subtree, including independent stopped entries.
    $scoped = $PSBoundParameters.ContainsKey('ProtectedPlaces')
    $places = $ProtectedPlaces
    if (-not $scoped) {
        try { $places = @(Get-ConfiguredRawPlaces -Config $Config -LogFile $LogFile -SkipStopped:$AllowStopped) }
        catch {
            try { $_.Exception.Data['Stage'] = 'places' } catch { }
            throw
        }
    }
    foreach ($p in $places) {
        if (([string]$p.Raw).StartsWith($RawPath + '/', [StringComparison]::OrdinalIgnoreCase)) { return $inside }
    }

    $encMarker = $null
    $checkEncryptedMarkers = -not $scoped -or @($places | Where-Object { $_.Folder.Id }).Count -gt 0
    if ($checkEncryptedMarkers) {
        try { $encMarker = [string](ConvertTo-EncryptedNames -Config $Config -Names @($encName) -LogFile $LogFile)[$encName] }
        catch { $encMarker = $null }
        if ([string]::IsNullOrEmpty($encMarker)) {
            throw (New-RemoteCheckError 'the encrypted marker name could not be had' 'Checking an encrypted folder in PikPak failed: the encrypted marker name could not be had.')
        }
    }
    $base = Join-RemotePath $remote @($mirrorRoot, $RawPath)
    $lsf = @('lsf', '-R', '--files-only', '--include', ('**/' + $plainName))
    if ($checkEncryptedMarkers) { $lsf += @('--include', ('**/' + $encMarker)) }
    # Include the top markers explicitly when reading their IDs or when checking for another owner's marker there.
    if ($IgnoreTop -or $scoped) {
        $lsf += @('--include', ('/' + $plainName))
        if ($checkEncryptedMarkers) { $lsf += @('--include', ('/' + $encMarker)) }
    }
    $list = & $Runner ($lsf + @($base))
    # exit 3: the folder is not there (any more), so nothing is inside it
    if ($list.ExitCode -eq 3) { return @{ Inside = $false; TopId = $null } }
    if ($list.ExitCode -ne 0) {
        throw (New-RemoteCheckError ('the listing failed (exit {0})' -f $list.ExitCode) ('Listing {0} in PikPak failed (exit {1})' -f $base, $list.ExitCode))
    }
    $markers = New-Object System.Collections.Generic.List[object]
    $tops = New-Object System.Collections.Generic.List[string]
    foreach ($line in @($list.Output)) {
        $f = ([string]$line).Trim()
        $kind = $null; $dir = $null
        if ($f -ceq $plainName) { $kind = 'plain'; $dir = '' }
        elseif (($IgnoreTop -or $scoped) -and $checkEncryptedMarkers -and $f -ceq $encMarker) { $kind = 'encrypted'; $dir = '' }
        elseif ($f.EndsWith('/' + $plainName, [StringComparison]::Ordinal)) { $kind = 'plain'; $dir = $f.Substring(0, $f.Length - $plainName.Length - 1) }
        elseif ($checkEncryptedMarkers -and $f.EndsWith('/' + $encMarker, [StringComparison]::Ordinal)) { $kind = 'encrypted'; $dir = $f.Substring(0, $f.Length - $encMarker.Length - 1) }
        if ($null -eq $kind) { continue }
        # -IgnoreTop: the top markers are read below for TopId only, never counted
        if ($IgnoreTop -and $dir -eq '') { if (-not $tops.Contains($kind)) { $tops.Add($kind) }; continue }
        $raw = $RawPath
        if ($dir -ne '') { $raw = $RawPath + '/' + $dir }
        $markers.Add(@{ Kind = $kind; Raw = $raw })
    }
    foreach ($m in $markers) {
        foreach ($p in $places) { if (([string]$p.Raw).Equals([string]$m.Raw, [StringComparison]::OrdinalIgnoreCase)) { return $inside } }
    }
    $readMarker = {
        param([string]$Kind, [string]$Raw)
        if ($Kind -eq 'plain') { $src = Join-RemotePath $remote @($mirrorRoot, $Raw, $plainName) }
        else { $src = '{0},remote={1}:{2}' -f $crypt, (ConvertTo-RcloneQuoted (Join-RemotePath $remote @($mirrorRoot, $Raw))), $encName }
        $r = & $Runner @('cat', $src)
        $res = ConvertTo-RemoteMarkerResult -Result $r
        if ($res.Failed) {
            throw (New-RemoteCheckError ('reading a marker failed (exit {0})' -f $r.ExitCode) ('Reading a marker at {0} in PikPak failed (exit {1})' -f (Join-RemotePath $remote @($mirrorRoot, $Raw)), $r.ExitCode))
        }
        $res
    }
    foreach ($m in $markers) {
        $res = & $readMarker $m.Kind $m.Raw
        if ($res.Found -and -not $res.Marker.ContainsKey('Invalid')) {
            $mid = [string]$res.Marker.Id
            # $places already leaves out the stopped folders when -AllowStopped
            foreach ($p in $places) {
                $fid = [string]$p.Folder.Id
                if (-not [string]::IsNullOrEmpty($fid) -and $fid -ieq $mid) { return $inside }
            }
        }
    }

    $topId = $null
    if ($IgnoreTop) {
        $ids = New-Object System.Collections.Generic.List[string]
        foreach ($k in $tops) {
            $res = & $readMarker $k $RawPath
            if (-not $res.Found) { continue }
            if ($res.Marker.ContainsKey('Invalid')) { $ids.Add('') } else { $ids.Add(([string]$res.Marker.Id).ToLowerInvariant()) }
        }
        $distinct = @($ids | Select-Object -Unique)
        if ($distinct.Count -eq 1) { $topId = [string]$distinct[0] }
        elseif ($distinct.Count -gt 1) { $topId = ($distinct -join '|') }
    }
    @{ Inside = $false; TopId = $topId }
}

function Test-RegionCopyComplete {
    # Whether both sides of a region (a Get-SyncRegions item) hold the same: `rclone size --json` of its PC folder and of
    # its PikPak place, each with --filter-from -FilterFile (the region's filter file) and the region's
    # --exclude-if-present flags (Get-RegionExcludeIfPresentArgs) and --ignore-case (bisync matches its filters
    # ignoring case: a THUMBS.DB the sync leaves out must not be counted), as its sync sees them. @{ Ok; Pc; PikPak; Why }:
    # Pc / PikPak are Get-PlaceSize results ($null: not there); Ok when both are there and Count and Bytes are equal.
    # A failed measure is Ok $false with Why = the exception's type name (its message names the place).
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Region, [Parameter(Mandatory)][string]$FilterFile, [string]$LogFile)
    $extra = [string[]](@('--filter-from', $FilterFile, '--ignore-case') + @(Get-RegionExcludeIfPresentArgs -Folder $Region))
    $pc = $null
    $pk = $null
    try {
        $pc = Get-PlaceSize -Place ([string]$Region.Local) -LogFile $LogFile -Extra $extra
        $pk = Get-PlaceSize -Place ([string]$Region.RemotePath) -LogFile $LogFile -Extra $extra
    }
    catch { return @{ Ok = $false; Pc = $pc; PikPak = $pk; Why = $_.Exception.GetType().Name } }
    $ok = ($null -ne $pc) -and ($null -ne $pk) -and ([long]$pc.Count -eq [long]$pk.Count) -and ([long]$pc.Bytes -eq [long]$pk.Bytes)
    @{ Ok = [bool]$ok; Pc = $pc; PikPak = $pk; Why = $null }
}

function Invoke-PendingOldCopyDeletes {
    # One pass over State.PendingOldCopies (changed in memory; the caller saves the state). Per record (sorted by key):
    # 1. no configured entry has its Id: dropped, toast (the folder is no longer set up);
    # 2. the entry is (effectively) stopped or paused, or the StateKey of its region root (Get-TreeRegionRoot) is not in
    #    -Ran (the regions whose bisync succeeded in this run; a budget cut is not in it): kept, quietly;
    # 3. the region's two sides do not measure the same (Test-RegionCopyComplete, with the region's filter file from
    #    -FilterFiles, StateKey -> path): kept, logged;
    # 4. the guards: the place is a folder below MirrorRoot (Test-RemoteRawPath, 2 segments or more), it is not and does
    #    not hold the place of any configured folder (stopped ones included), no configured folder's marker is below it
    #    and its own top marker (if any) carries the folder's Id (Find-ConfiguredInsideRawPlace -IgnoreTop). Not so:
    #    dropped, toast; the check fails: kept, logged, tried again at the next sync;
    # 5. `rclone purge <Remote>:<MirrorRoot>/<raw>` through the plain remote, never a crypt override: exit 0 deleted
    #    (toast), exit 3 gone already (dropped, no toast), else kept, logged.
    # Returns @{ Deleted; Waiting; Dropped }, each the records' Ids (string[]). Every log line names the folder by its
    # Id only; a toast names it (-LogMessage keeps the Id-only text in the log). -Now is the run's time.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)]$State,
        [AllowEmptyCollection()][string[]]$Ran = @(),
        [AllowEmptyCollection()][object[]]$Regions = @(),
        [hashtable]$FilterFiles = @{},
        [Parameter(Mandatory)][hashtable]$Context,
        [Parameter(Mandatory)][datetime]$Now
    )
    $deleted = New-Object System.Collections.Generic.List[string]
    $waiting = New-Object System.Collections.Generic.List[string]
    $dropped = New-Object System.Collections.Generic.List[string]
    $result = { @{ Deleted = [string[]]$deleted.ToArray(); Waiting = [string[]]$waiting.ToArray(); Dropped = [string[]]$dropped.ToArray() } }
    $pending = $State.PendingOldCopies
    if ($null -eq $pending -or $pending.Count -eq 0) { return (& $result) }

    $title = $script:MirrorToastTitle
    if ([string]::IsNullOrEmpty($title)) { $title = 'PikPak Sync' }
    $log = { param([string]$Message) try { Write-MirrorLog -Config $Config -Message $Message } catch { } }
    $toast = {
        param([string]$Text, [string]$Name, [string]$Who)
        Send-MirrorToast -Title $title -Message ($Text -f $Name) -LogMessage ($Text -f $Who) -Config $Config
    }
    $goneText = 'The old copy of {0} in PikPak was not deleted: the folder is no longer set up. Delete it in PikPak yourself if you don''t need it.'
    $guardText = 'The old copy of {0} in PikPak was not deleted: a folder you sync is inside it or uses its place, or it holds another folder''s ID file. Do not delete it as it is: see RECOVERY.md, "An old copy was not deleted".'
    $doneText = 'The old copy of {0} was deleted from PikPak after its new copy was checked. It is in PikPak''s trash.'
    $side = {
        param($Size)
        if ($null -eq $Size) { return 'not there' }
        '{0} files, {1} bytes' -f $Size.Count, $Size.Bytes
    }

    $entries = @(Get-TreeEntries -Config $Config)
    foreach ($k in @(@($pending.Keys) | ForEach-Object { [string]$_ } | Sort-Object)) {
        $rec = $pending[$k]
        $id = [string]$rec['Id']
        $name = [string]$rec['Name']
        $raw = [string]$rec['Raw']
        $who = 'folder Id ' + $id

        # 1. Still set up?
        $entry = $null
        if (-not [string]::IsNullOrEmpty($id)) {
            $entry = @($entries | Where-Object { -not [string]::IsNullOrEmpty([string]$_.Entry['Id']) -and [string]$_.Entry['Id'] -ieq $id }) | Select-Object -First 1
        }
        if ($null -eq $entry) {
            $pending.Remove($k)
            $dropped.Add($id)
            & $toast $goneText $name $who
            continue
        }

        # 2. Synced in this run? (A paused folder is left out of its region's sync, so its new copy is not checked.)
        $root = $null
        if (-not ($entry.Stopped -or $entry.Paused)) { $root = Get-TreeRegionRoot -TreeEntry $entry }
        if ($null -eq $root) { $waiting.Add($id); continue }
        $rkey = Get-ConversionStateKey -TreeEntry $root
        if (@(@($Ran) | Where-Object { [string]$_ -ieq $rkey }).Count -eq 0) { $waiting.Add($id); continue }

        # 3. The new copy is complete.
        $region = @($Regions | Where-Object { $null -ne $_ -and [string]$_.StateKey -ieq $rkey }) | Select-Object -First 1
        $filter = $null
        foreach ($fk in @($FilterFiles.Keys)) { if ([string]$fk -ieq $rkey) { $filter = [string]$FilterFiles[$fk]; break } }
        if ($null -eq $region -or [string]::IsNullOrEmpty($filter)) {
            & $log ('old copy of {0} waits: the new copy is not complete yet (not measured)' -f $who)
            $waiting.Add($id)
            continue
        }
        $check = Test-RegionCopyComplete -Region $region -FilterFile $filter
        if (-not $check.Ok) {
            $detail = [string]$check.Why
            if ([string]::IsNullOrEmpty($detail)) { $detail = 'PC {0}; PikPak {1}' -f (& $side $check.Pc), (& $side $check.PikPak) }
            & $log ('old copy of {0} waits: the new copy is not complete yet ({1})' -f $who, $detail)
            $waiting.Add($id)
            continue
        }

        # 4. The guards (D6).
        $refuse = (-not (Test-RemoteRawPath -RawPath $raw)) -or @($raw.Split('/')).Count -lt 2
        if (-not $refuse) {
            try {
                foreach ($p in @(Get-ConfiguredRawPlaces -Config $Config)) {
                    $praw = [string]$p.Raw
                    if ($praw.Equals($raw, [StringComparison]::OrdinalIgnoreCase) -or $praw.StartsWith($raw + '/', [StringComparison]::OrdinalIgnoreCase)) { $refuse = $true; break }
                }
                if (-not $refuse) {
                    $found = Find-ConfiguredInsideRawPlace -Config $Config -RawPath $raw -IgnoreTop
                    if ($found.Inside -or ($null -ne $found.TopId -and [string]$found.TopId -ine $id)) { $refuse = $true }
                }
            }
            catch {
                & $log ('old copy of {0}: the check failed ({1}); tried again at the next sync' -f $who, $_.Exception.GetType().Name)
                $waiting.Add($id)
                continue
            }
        }
        if ($refuse) {
            $pending.Remove($k)
            $dropped.Add($id)
            & $toast $guardText $name $who
            continue
        }

        # 5. Delete it (PikPak's trash), through the plain remote.
        $target = Join-RemotePath ([string]$Config['Remote']) @([string]$Config['MirrorRoot'], $raw)
        $plog = New-RunLogFile -Context $Context -Label 'purge-old-copy'
        $exit = $null
        try { $exit = [int](Invoke-Rclone -Arguments ([string[]](New-PurgeArgs -Target $target -LogFile $plog))).ExitCode }
        catch {
            & $log ('deleting the old copy of {0} failed ({1})' -f $who, $_.Exception.GetType().Name)
            $waiting.Add($id)
            continue
        }
        if ($exit -eq 0) {
            $pending.Remove($k)
            $deleted.Add($id)
            & $toast $doneText $name $who
        }
        elseif ($exit -eq 3) {
            $pending.Remove($k)
            $dropped.Add($id)
        }
        else {
            & $log ('deleting the old copy of {0} failed (exit {1}, see {2})' -f $who, $exit, $plog)
            $waiting.Add($id)
        }
    }
    & $result
}
