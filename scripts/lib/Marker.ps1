# Folder identity marker: a small hidden JSON file in each synced folder holding the folder's ID.

$script:MarkerSyncedName = '.pikpak-sync.json'
$script:MarkerEncryptedName = '.pikpak-encrypted.json'

function Get-FolderMarkerName {
    param([Parameter(Mandatory)][ValidateSet('pair', 'private')][string]$Kind)
    if ($Kind -eq 'private') { return $script:MarkerEncryptedName }
    $script:MarkerSyncedName
}

function New-FolderId { [guid]::NewGuid().ToString('D') }

function Test-FolderId {
    param([string]$Id)
    if ([string]::IsNullOrEmpty($Id)) { return $false }
    # \A and \z: '$' would also accept a trailing newline.
    $Id -match '\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z'
}

function ConvertFrom-MarkerText {
    # @{ Id; Kind; Name; PikPak; LastPath; Updated } or @{ Invalid = $true }.
    param([string]$Text)
    $j = $null
    try { if (-not [string]::IsNullOrWhiteSpace($Text)) { $j = $Text | ConvertFrom-Json -ErrorAction Stop } } catch { $j = $null }
    if ($null -eq $j -or $null -eq $j.PSObject.Properties['app'] -or [string]$j.app -ne 'pikpak-mirror') { return @{ Invalid = $true } }
    $get = {
        param($n)
        $p = $j.PSObject.Properties[$n]
        if ($null -eq $p -or $null -eq $p.Value) { return $null }
        if ($p.Value -is [datetime]) { return ([datetime]$p.Value).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
        [string]$p.Value
    }
    $id = & $get 'id'
    if (-not (Test-FolderId $id)) { return @{ Invalid = $true } }
    @{ Id = $id; Kind = (& $get 'kind'); Name = (& $get 'name'); PikPak = (& $get 'pikpak'); LastPath = (& $get 'lastPath'); Updated = (& $get 'updated') }
}

function Read-FolderMarker {
    # $null when no marker file exists; else the parsed marker plus File and FileKind. Encrypted wins when both exist.
    param([Parameter(Mandatory)][string]$Path)
    $enc = Join-Path $Path $script:MarkerEncryptedName
    $syn = Join-Path $Path $script:MarkerSyncedName
    $file = $null; $fileKind = $null
    if ([IO.File]::Exists($enc)) { $file = $enc; $fileKind = 'private' }
    elseif ([IO.File]::Exists($syn)) { $file = $syn; $fileKind = 'pair' }
    if ($null -eq $file) { return $null }
    $text = $null
    try { $text = [IO.File]::ReadAllText($file, (New-Object Text.UTF8Encoding $false)) }
    catch { return @{ Invalid = $true; File = $file } }
    $m = ConvertFrom-MarkerText $text
    $m['File'] = $file
    if (-not $m.ContainsKey('Invalid')) { $m['FileKind'] = $fileKind }
    $m
}

function Get-MarkerLastPath {
    # The lastPath a folder's marker holds: its local path, or $null for a folder inside an encrypted folder
    # (InEncrypted, New-SyncFolder): its marker syncs to PikPak and the path would name the encrypted folder in plain text.
    param([Parameter(Mandatory)]$Folder)
    if ([bool]$Folder.InEncrypted) { return $null }
    [string]$Folder.Local
}

function ConvertTo-MarkerText {
    param([Parameter(Mandatory)]$Folder, [Parameter(Mandatory)][datetime]$Now)
    $kind = 'synced'
    if ([string]$Folder.Kind -eq 'private') { $kind = 'encrypted' }
    $o = [ordered]@{
        app     = 'pikpak-mirror'
        version = 1
        id      = [string]$Folder.Id
        kind    = $kind
        name    = [string]$Folder.Name
        pikpak  = [string]$Folder.RemotePath
    }
    $last = Get-MarkerLastPath -Folder $Folder
    if ($null -ne $last) { $o['lastPath'] = $last }
    $o['updated'] = $Now.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $o | ConvertTo-Json
}

function Write-FolderMarker {
    # $true when it wrote; $false when the marker already matched (only Hidden is re-set).
    param([Parameter(Mandatory)]$Folder, [Parameter(Mandatory)][datetime]$Now, [switch]$Force)
    if ([string]::IsNullOrWhiteSpace([string]$Folder.Id)) { throw 'The folder has no ID, so no marker can be written.' }
    $kind = [string]$Folder.Kind
    $dir = [string]$Folder.Local
    $file = Join-Path $dir (Get-FolderMarkerName -Kind $kind)
    $otherKind = 'private'
    if ($kind -eq 'private') { $otherKind = 'pair' }
    $other = Join-Path $dir (Get-FolderMarkerName -Kind $otherKind)
    $markerKind = 'synced'
    if ($kind -eq 'private') { $markerKind = 'encrypted' }

    $existing = Read-FolderMarker -Path $dir
    if ($null -ne $existing -and -not $existing.ContainsKey('Invalid')) {
        if ($existing.Id -ne [string]$Folder.Id -and -not $Force) {
            throw ("The folder {0} already has a different ID ({1})." -f $dir, $existing.Id)
        }
        if ($existing.FileKind -eq $kind -and $existing.Id -eq [string]$Folder.Id -and $existing.Kind -eq $markerKind -and
            $existing.Name -eq [string]$Folder.Name -and $existing.PikPak -eq [string]$Folder.RemotePath -and
            [string]$existing.LastPath -eq [string](Get-MarkerLastPath -Folder $Folder)) {
            [IO.File]::SetAttributes($file, ([IO.File]::GetAttributes($file) -bor [IO.FileAttributes]::Hidden))
            return $false
        }
    }

    $text = ConvertTo-MarkerText -Folder $Folder -Now $Now
    # Written to <file>.tmp first, then moved over the marker: a crash never leaves a half-written marker.
    $tmp = $file + '.tmp'
    try {
        if ([IO.File]::Exists($tmp)) { [IO.File]::SetAttributes($tmp, [IO.FileAttributes]::Normal); [IO.File]::Delete($tmp) }
        [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding $false))
        if ([IO.File]::Exists($file)) {
            [IO.File]::SetAttributes($file, [IO.FileAttributes]::Normal)
            [IO.File]::Replace($tmp, $file, [NullString]::Value)
        }
        else { [IO.File]::Move($tmp, $file) }
    }
    finally {
        if ([IO.File]::Exists($tmp)) { try { [IO.File]::Delete($tmp) } catch { } }
    }
    [IO.File]::SetAttributes($file, [IO.FileAttributes]::Hidden)
    if ([IO.File]::Exists($other)) {
        [IO.File]::SetAttributes($other, [IO.FileAttributes]::Normal)
        [IO.File]::Delete($other)
    }
    $true
}

function Remove-FolderMarkerFile {
    # Deletes the marker file of one kind in $Path (hidden or not). $true when there was one; throws when it can't.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][ValidateSet('pair', 'private')][string]$Kind)
    $file = Join-Path $Path (Get-FolderMarkerName -Kind $Kind)
    if (-not [IO.File]::Exists($file)) { return $false }
    [IO.File]::SetAttributes($file, [IO.FileAttributes]::Normal)
    [IO.File]::Delete($file)
    $true
}

function Find-NestedMarkers {
    # Every marker below $Path (not $Path itself). Never follows reparse points; gives up after $MaxSeconds.
    # Complete is $false when it gave up or a directory could not be read.
    param([Parameter(Mandatory)][string]$Path, [int]$MaxSeconds = 20)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $limit = [long]$MaxSeconds * 1000
    $items = New-Object System.Collections.Generic.List[object]
    $flag = [IO.FileAttributes]::ReparsePoint
    $top = New-Object IO.DirectoryInfo $Path
    $stack = New-Object System.Collections.Generic.Stack[IO.DirectoryInfo]
    $stack.Push($top)
    $complete = $true
    while ($stack.Count -gt 0) {
        if ($sw.ElapsedMilliseconds -ge $limit) { return @{ Items = $items.ToArray(); Complete = $false } }
        $dir = $stack.Pop()
        try { $entries = $dir.GetFileSystemInfos() } catch { $complete = $false; continue }
        $has = $false
        foreach ($i in $entries) {
            if ($i -is [IO.FileInfo]) {
                if ($i.Name -ieq $script:MarkerSyncedName -or $i.Name -ieq $script:MarkerEncryptedName) { $has = $true }
            }
            elseif (($i.Attributes -band $flag) -eq 0) { $stack.Push($i) }
        }
        if ($has -and $dir.FullName -ne $top.FullName) {
            $m = Read-FolderMarker -Path $dir.FullName
            if ($null -ne $m) { $items.Add(@{ Path = $dir.FullName; Marker = $m }) }
        }
    }
    @{ Items = $items.ToArray(); Complete = $complete }
}

function Find-SetUpFolders {
    # Every folder set up below $Path (not $Path itself): @{ Items = @(@{ Path (full); Kind 'pair'|'private';
    # Id (lower-case, or $null); Name (the top marker's name, or $null) }); Complete }. A directory's .pikpak-id
    # decides when it is readable and has a kind: set:true is set up as that kind, set:false is not set up (even
    # with a top marker). Without one, a valid top marker decides (its kind field, else its file name). Never
    # follows reparse points; gives up after $MaxSeconds. Complete is $false when it gave up or a directory could
    # not be read.
    param([Parameter(Mandatory)][string]$Path, [int]$MaxSeconds = 20)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $limit = [long]$MaxSeconds * 1000
    $items = New-Object System.Collections.Generic.List[object]
    $flag = [IO.FileAttributes]::ReparsePoint
    $idName = Get-DirectoryIdFileName
    $top = New-Object IO.DirectoryInfo $Path
    $stack = New-Object System.Collections.Generic.Stack[IO.DirectoryInfo]
    $stack.Push($top)
    $complete = $true
    while ($stack.Count -gt 0) {
        if ($sw.ElapsedMilliseconds -ge $limit) { return @{ Items = $items.ToArray(); Complete = $false } }
        $dir = $stack.Pop()
        try { $entries = $dir.GetFileSystemInfos() } catch { $complete = $false; continue }
        $hasId = $false
        $hasMarker = $false
        foreach ($i in $entries) {
            if ($i -is [IO.FileInfo]) {
                if ($i.Name -ieq $idName) { $hasId = $true }
                elseif ($i.Name -ieq $script:MarkerSyncedName -or $i.Name -ieq $script:MarkerEncryptedName) { $hasMarker = $true }
            }
            elseif (($i.Attributes -band $flag) -eq 0) { $stack.Push($i) }
        }
        if ($dir.FullName -eq $top.FullName -or -not ($hasId -or $hasMarker)) { continue }
        $marker = $null
        if ($hasMarker) {
            $marker = Read-FolderMarker -Path $dir.FullName
            if ($null -ne $marker -and $marker.ContainsKey('Invalid')) { $marker = $null }
        }
        $name = $null
        if ($null -ne $marker) { $name = $marker.Name }
        $idFile = $null
        if ($hasId) {
            # An ID file that exists but cannot be read might say set:false or the other kind: never guess from the
            # top marker, leave the folder out and report the scan incomplete. One that reads but is invalid falls back.
            $idText = $null
            try { $idText = [IO.File]::ReadAllText((Join-Path $dir.FullName $idName), (New-Object Text.UTF8Encoding $false)) }
            catch { $complete = $false; continue }
            $idFile = ConvertFrom-DirectoryIdText -Text $idText
        }
        if ($null -ne $idFile -and $null -ne $idFile.Kind) {
            if ($idFile.Set) { $items.Add(@{ Path = $dir.FullName; Kind = [string]$idFile.Kind; Id = [string]$idFile.Id; Name = $name }) }
            continue
        }
        if ($null -eq $marker) { continue }
        $kind = 'pair'
        $mk = [string]$marker.Kind
        if ($mk -eq 'encrypted' -or ($mk -ne 'synced' -and $marker.FileKind -eq 'private')) { $kind = 'private' }
        $id = $null
        if (-not [string]::IsNullOrEmpty([string]$marker.Id)) { $id = ([string]$marker.Id).ToLowerInvariant() }
        $items.Add(@{ Path = $dir.FullName; Kind = $kind; Id = $id; Name = $name })
    }
    @{ Items = $items.ToArray(); Complete = $complete }
}

$script:TreeLevelLimit = 200
$script:TreeLevelSeconds = 10

function Get-FolderTreeLevel {
    # One level of a PC folder for the Home tree view: the directories directly under -Path, never files.
    # @{ Path (canonical); Missing; Unreadable; Complete; More; Children = @(@{ Name; Path; Missing; Unreadable; Link;
    # HasChildren; Synced; RecordedKind }) }, children in name order (OrdinalIgnoreCase). A child that is a configured
    # entry or on the way to one (its key equals or is a prefix of an entry's key) is "forced": always listed, never
    # counted by -Limit, and added as Missing when its directory is gone or was not listed (path missing or unreadable,
    # or the listing gave up). The other children are capped: the first -Limit by name, More counts the rest. A
    # reparse point is a Link (never entered, HasChildren false). A child in -Skip (path compare) is left out.
    # HasChildren: at least one subdirectory (Unreadable and false when that cannot be read). Synced: the child's ID
    # file ID is in -Index (as Get-IdIndex gives it) at this path. RecordedKind: the ID file's kind when it says
    # set:true and the child is not itself a configured entry. The Stopwatch is checked every 256 listed items and
    # before each per-child read; past -MaxSeconds the listing stops and the remaining reads are skipped (HasChildren
    # true, Synced false), both with Complete $false. Never throws on an IO error and never logs.
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$Path,
        [hashtable]$Index,
        [string[]]$Skip = @(),
        [int]$Limit = $script:TreeLevelLimit,
        [int]$MaxSeconds = $script:TreeLevelSeconds
    )
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $limitMs = [long]$MaxSeconds * 1000
    $flag = [IO.FileAttributes]::ReparsePoint
    $pathC = ConvertTo-MirrorPath $Path
    $pathKey = ConvertTo-PrefixKey $pathC

    $skipKeys = New-Object System.Collections.Generic.HashSet[string] ([StringComparer]::Ordinal)
    foreach ($s in @($Skip)) {
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        try { $null = $skipKeys.Add((ConvertTo-PrefixKey (ConvertTo-MirrorPath $s))) } catch { }
    }

    # Configured entries: exact keys, and the first segment below -Path of every entry strictly under it.
    $entryKeys = New-Object System.Collections.Generic.HashSet[string] ([StringComparer]::Ordinal)
    $forcedSegs = @{}
    foreach ($t in @(Get-TreeEntries -Config $Config)) {
        $null = $entryKeys.Add($t.Key)
        if ($t.Key.Length -le $pathKey.Length -or -not $t.Key.StartsWith($pathKey, [StringComparison]::Ordinal)) { continue }
        $seg = $t.Local.Substring($pathKey.Length).Split('\')[0]
        if ($seg.Length -eq 0) { continue }
        $lk = $seg.ToLowerInvariant()
        if (-not $forcedSegs.ContainsKey($lk)) { $forcedSegs[$lk] = $seg }
    }

    $complete = $true
    $unreadable = $false
    $missing = -not [IO.Directory]::Exists($pathC)
    $forced = New-Object System.Collections.Generic.List[hashtable]
    $plain = New-Object System.Collections.Generic.List[hashtable]
    $forcedListed = New-Object System.Collections.Generic.HashSet[string] ([StringComparer]::Ordinal)
    if (-not $missing) {
        try {
            $en = (New-Object IO.DirectoryInfo $pathC).EnumerateDirectories().GetEnumerator()
            try {
                $n = 0
                while ($true) {
                    if (($n -band 255) -eq 0 -and $sw.ElapsedMilliseconds -ge $limitMs) { $complete = $false; break }
                    if (-not $en.MoveNext()) { break }
                    $n++
                    $d = $en.Current
                    $name = $d.Name
                    $lk = $name.ToLowerInvariant()
                    if ($skipKeys.Contains($pathKey + $lk + '\')) { continue }
                    $link = $false
                    try { $link = (($d.Attributes -band $flag) -ne 0) } catch { }
                    $c = @{ Name = $name; Key = ($pathKey + $lk + '\'); Missing = $false; Link = $link }
                    if ($forcedSegs.ContainsKey($lk)) { $forced.Add($c); $null = $forcedListed.Add($lk) } else { $plain.Add($c) }
                }
            }
            finally { $en.Dispose() }
        }
        catch {
            $unreadable = $true
            $complete = $false
            $forced.Clear()
            $forcedListed.Clear()
            $plain.Clear()
        }
    }

    foreach ($lk in @($forcedSegs.Keys)) {
        if ($forcedListed.Contains($lk)) { continue }
        if ($skipKeys.Contains($pathKey + $lk + '\')) { continue }
        # not listed (gone, unreadable path, or the listing gave up): a forced child all the same
        $seg = $forcedSegs[$lk]
        $cp = [IO.Path]::Combine($pathC, $seg)
        $gone = -not [IO.Directory]::Exists($cp)
        $link = $false
        if (-not $gone) { try { $link = (((New-Object IO.DirectoryInfo $cp).Attributes -band $flag) -ne 0) } catch { } }
        $forced.Add(@{ Name = $seg; Key = ($pathKey + $lk + '\'); Missing = $gone; Link = $link })
    }

    $cmp = [Comparison[hashtable]] { param($x, $y) [string]::Compare($x.Name, $y.Name, [StringComparison]::OrdinalIgnoreCase) }
    $plain.Sort($cmp)
    $keep = [Math]::Max(0, $Limit)
    $more = 0
    $all = New-Object System.Collections.Generic.List[hashtable]
    $all.AddRange($forced)
    for ($i = 0; $i -lt $plain.Count; $i++) {
        if ($i -lt $keep) { $all.Add($plain[$i]) } else { $more++ }
    }
    $all.Sort($cmp)

    $children = New-Object System.Collections.Generic.List[object]
    foreach ($c in $all) {
        $cp = [IO.Path]::Combine($pathC, $c.Name)
        $row = @{ Name = $c.Name; Path = $cp; Missing = [bool]$c.Missing; Unreadable = $false; Link = [bool]$c.Link
            HasChildren = $false; Synced = $false; RecordedKind = $null }
        if (-not $row.Missing -and -not $row.Link) {
            if ($sw.ElapsedMilliseconds -ge $limitMs) {
                $complete = $false
                $row.HasChildren = $true
            }
            else {
                try {
                    $e = (New-Object IO.DirectoryInfo $cp).EnumerateDirectories().GetEnumerator()
                    try { $row.HasChildren = [bool]$e.MoveNext() } finally { $e.Dispose() }
                }
                catch { $row.Unreadable = $true; $row.HasChildren = $false }
                $idf = Read-DirectoryId -Path $cp
                if ($null -ne $idf) {
                    if ($null -ne $Index -and $Index.ContainsKey($idf.Id)) {
                        $ik = $null
                        try { $ik = ConvertTo-PrefixKey (ConvertTo-MirrorPath ([string]$Index[$idf.Id]['Path'])) } catch { }
                        $row.Synced = ($null -ne $ik -and $ik -ceq $c.Key)
                    }
                    if ($idf.Set -and $null -ne $idf.Kind -and -not $entryKeys.Contains($c.Key)) { $row.RecordedKind = [string]$idf.Kind }
                }
            }
        }
        $children.Add($row)
    }

    @{ Path = $pathC; Missing = $missing; Unreadable = $unreadable; Complete = $complete; More = $more; Children = $children.ToArray() }
}

function Get-RemoteMarker {
    # @{ Found; Marker; Failed } from 'rclone cat <RemotePath>/<marker name>': exit 0 found, 3 or 4 not found, else failed.
    param(
        [Parameter(Mandatory)][string]$RemotePath,
        [Parameter(Mandatory)][ValidateSet('pair', 'private')][string]$Kind,
        [Parameter(Mandatory)][string]$LogFile
    )
    $target = $RemotePath.TrimEnd('/') + '/' + (Get-FolderMarkerName -Kind $Kind)
    $r = Invoke-RcloneOutput -Arguments @('cat', $target, '--log-level', 'INFO', '--log-file', $LogFile)
    ConvertTo-RemoteMarkerResult -Result $r
}

function ConvertTo-RemoteMarkerResult {
    # @{ Found; Marker; Failed } from the result of 'rclone cat <place>/<marker name>' (an object with ExitCode and
    # Output): exit 0 found, 3 or 4 not found, anything else failed.
    param([Parameter(Mandatory)]$Result)
    if ($Result.ExitCode -eq 0) { return @{ Found = $true; Marker = (ConvertFrom-MarkerText (@($Result.Output) -join "`n")); Failed = $false } }
    if ($Result.ExitCode -eq 3 -or $Result.ExitCode -eq 4) { return @{ Found = $false; Marker = $null; Failed = $false } }
    @{ Found = $false; Marker = $null; Failed = $true }
}

# ----- Downloading an encrypted folder ---------------------------------------------------------------

function Test-EncryptedFolderName {
    # $true for a name that is exactly one folder directly in the encrypted remote: not empty, not _holding
    # (the encrypted holding area), no path or wildcard characters, not '.' or '..', no outer spaces.
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    if ($Name.Trim() -ne $Name -or $Name -eq '.' -or $Name -eq '..') { return $false }
    if ($Name -ieq '_holding') { return $false }
    if ($Name.IndexOfAny([char[]]@('\', '/', ':', '*', '?', '"', '<', '>', '|')) -ge 0) { return $false }
    $true
}

function Test-RemoteRawPath {
    # $true for a place below the mirror root as PikPak spells it (D/Parent/<scrambled>): not empty, every segment of
    # the '/'-split is non-empty, not '.' or '..', has no outer spaces and none of \ : * ? " < > |.
    param([string]$RawPath)
    if ([string]::IsNullOrWhiteSpace($RawPath)) { return $false }
    foreach ($seg in $RawPath.Split('/')) {
        if ($seg -eq '' -or $seg -eq '.' -or $seg -eq '..' -or $seg.Trim() -ne $seg) { return $false }
        if ($seg.IndexOfAny([char[]]@('\', ':', '*', '?', '"', '<', '>', '|')) -ge 0) { return $false }
    }
    $true
}

function Get-DownloadTargetProblem {
    # Why a download of an encrypted folder must not go to $Target, or $null: a target in (or equal to) a synced
    # folder would be uploaded readable by that folder's next sync, unless it is in an encrypted folder there.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Target)
    $key = { param($p) $n = $p; try { $n = ConvertTo-MirrorPath $p } catch { }; ConvertTo-PrefixKey $n }
    $t = & $key $Target
    foreach ($priv in @(@($Config['PrivatePaths']) | Where-Object { $_ })) {
        if ($t.StartsWith((& $key ([string]$priv.Path)))) { return $null }
    }
    foreach ($pair in @(@($Config['Pairs']) | Where-Object { $_ })) {
        if ($t.StartsWith((& $key ([string]$pair.Local)))) {
            return ('This folder is inside the synced folder {0}, so the download would be uploaded readable. Choose a folder outside your synced folders.' -f $pair.Name)
        }
    }
    $null
}

function Invoke-EncryptedFolderCopy {
    # Downloads the encrypted folder at <Remote>:<MirrorRoot>/<RawPath> (the place below the mirror root as PikPak
    # spells it) to $Target (a new or empty folder on this PC) with `rclone copy`, under the sync lock and inside
    # today's transfer budget. The source is a crypt rooted at the folder itself (<PrivateRemote>,remote='<place>':),
    # so no command line, log line or notification holds a decrypted name. The encrypted top marker, RCLONE_TEST and
    # every .pikpak-id are left out. Toasts the outcome (naming the target only) and returns
    # @{ Ok; Status = 'locked' | 'budget' | 'done' | 'partial' | 'failed'; Message }. Ok is $true for done/partial.
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$RawPath,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][datetime]$Now
    )
    if (-not (Test-RemoteRawPath -RawPath $RawPath)) { throw 'That is not the place of an encrypted folder in PikPak.' }
    if ($Target -notmatch '^[A-Za-z]:\\') { throw ("'{0}' is not a folder on a drive of this PC." -f $Target) }
    $inside = Get-DownloadTargetProblem -Config $Config -Target $Target
    if ($null -ne $inside) { throw $inside }
    $title = $script:MirrorToastTitle
    $out = {
        param($ok, $status, $text)
        try { Send-MirrorToast -Title $title -Message $text -Config $Config } catch { }
        @{ Ok = $ok; Status = $status; Message = $text }
    }
    $lock = Enter-MirrorLock -StateDir $Config.StateDir
    if ($null -eq $lock) {
        return (& $out $false 'locked' 'Downloading the encrypted folder has to wait: a sync is running. Try again when it has finished.')
    }
    try {
        $state = Get-MirrorState -StateDir $Config.StateDir
        $budget = [long](Get-RunBudget -State $state -Config $Config -Now $Now)
        if ($budget -le 0) {
            return (& $out $false 'budget' "Downloading the encrypted folder waits for tomorrow: today's transfer limit is reached.")
        }
        $ctx = @{ StateDir = $Config.StateDir; Now = $Now; LogCounter = 0 }
        $log = New-RunLogFile -Context $ctx -Label 'download-encrypted'
        $place = Join-RemotePath ([string]$Config.Remote) @([string]$Config.MirrorRoot, $RawPath)
        $source = '{0},remote={1}:' -f [string]$Config.PrivateRemote, (ConvertTo-RcloneQuoted $place)
        $args2 = [string[]]@('copy', $source, $Target,
            '--exclude', ('/' + $script:MarkerEncryptedName), '--exclude', '/RCLONE_TEST', '--exclude', '.pikpak-id') + [string[]]@(New-MaxTransferArgs -BudgetBytes $budget -CutoffMode 'soft') + [string[]]@(
            '--use-json-log', '--stats', '30s', '--stats-log-level', 'NOTICE', '--log-level', 'INFO', '--log-file', $log)
        try { Write-MirrorLog -Config $Config -Message ('Downloading the encrypted folder at {0} to {1} (log {2})' -f $place, $Target, $log) } catch { }
        $r = Invoke-Rclone -Arguments $args2
        Add-TransferredBytes -State $state -Bytes ([long]$r.Bytes) -Now $Now
        Save-MirrorState -StateDir $Config.StateDir -State $state
        try { Write-MirrorLog -Config $Config -Message ('Download of the encrypted folder at {0} ended with exit {1}, {2} bytes' -f $place, $r.ExitCode, $r.Bytes) } catch { }
        if ($r.BudgetHit) {
            return (& $out $true 'partial' ('Part of the encrypted folder is downloaded to {0}. Download it again tomorrow; it carries on where it stopped.' -f $Target))
        }
        if ($r.ExitCode -ne 0) { return (& $out $false 'failed' 'Downloading the encrypted folder failed. See the log.') }
        & $out $true 'done' ('The encrypted folder is downloaded to {0}.' -f $Target)
    }
    finally { Exit-MirrorLock -Handle $lock }
}
