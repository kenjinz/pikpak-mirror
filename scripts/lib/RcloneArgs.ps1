# rclone argument builders. Windows PowerShell 5.1 compatible.
# Each returns the argument list (rclone subcommand first) emitted unrolled; callers wrap with @().
# Flags and their values are separate elements. Comparison is size+modtime; never --checksum.

function Join-RemotePath {
    # <remote>:<root>/<rel> with forward slashes; empty parts are skipped.
    param([string]$Remote, [string[]]$Parts)
    $segs = @($Parts | Where-Object { -not [string]::IsNullOrEmpty($_) } | ForEach-Object { ([string]$_).Replace('\', '/').Trim('/') })
    '{0}:{1}' -f $Remote, ($segs -join '/')
}

function Split-RemoteSpec {
    # Splits <remote>:<path> at the first ':' that is not inside single quotes, so a remote with an override
    # (private,remote='pikpak:PC-Mirror/D':Private) keeps its quoted colon. A doubled quote ('') inside a quoted
    # value toggles out and straight back in, so it needs no special case.
    param([Parameter(Mandatory)][string]$Path)
    $inQuote = $false
    for ($i = 0; $i -lt $Path.Length; $i++) {
        $c = $Path[$i]
        if ($c -eq "'") { $inQuote = -not $inQuote }
        elseif ($c -eq ':' -and -not $inQuote) {
            if ($i -lt 1) { break }
            return @{ Remote = $Path.Substring(0, $i); Path = $Path.Substring($i + 1) }
        }
    }
    throw ('not a remote path: ' + $Path)
}

function ConvertTo-RcloneQuoted {
    # A value for an rclone connection-string override: single-quoted, every ' doubled.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    "'" + $Value.Replace("'", "''") + "'"
}

function Join-RemoteChild {
    # <remote>:<path> plus more parts, the same as Join-RemotePath of the remote with the path and the parts.
    param([Parameter(Mandatory)][string]$Base, [string[]]$Parts)
    $s = Split-RemoteSpec -Path $Base
    Join-RemotePath $s.Remote (@($s.Path) + @($Parts))
}

function Get-RegionFilterArgs {
    # The rclone filter flags a sync folder (a Get-SyncFolders / Get-SyncRegions item) is synced with, emitted
    # unrolled: New-BisyncArgs adds them, and the old-copy check (Test-RegionCopyComplete) measures with the same ones.
    # Only the top check file counts: ones in subfolders are left over from folders that were synced on their own.
    # These are flags because a changed filters file forces a --resync.
    # A synced folder never uploads an encrypted folder moved into it (one carries .pikpak-encrypted.json);
    # the path excludes in its filters file only cover the encrypted folders where the config says they are.
    # On PikPak that file is stored under its encrypted name (EncryptedMarker, Set-RegionEncryptedMarker): a stale
    # encrypted copy left in the synced folder's place (its config entry removed) is never downloaded as gibberish.
    # The mirror image: an encrypted folder never uploads (encrypted) a set-up synced folder moved into it (one
    # carries .pikpak-sync.json). Through the crypt remote the PikPak side sees the plain name as well.
    param([Parameter(Mandatory)][hashtable]$Folder)
    '--filter'; '+ /RCLONE_TEST'; '--filter'; '- RCLONE_TEST'
    if ($Folder.Kind -eq 'pair') {
        '--exclude-if-present'; '.pikpak-encrypted.json'
        if (-not [string]::IsNullOrEmpty([string]$Folder['EncryptedMarker'])) { '--exclude-if-present'; [string]$Folder['EncryptedMarker'] }
    }
    else {
        '--exclude-if-present'; '.pikpak-sync.json'
    }
}

function Test-RemoteOverrideSpec {
    # Internal: $true when the remote part of -Target carries a connection-string override (a ',' or a quote), split
    # like rclone does (Split-RemoteSpec); a target that does not split is judged by the text before its first ':'
    # (an unbalanced quote there keeps rclone from splitting it at all).
    param([Parameter(Mandatory)][string]$Target)
    $remote = $null
    try { $remote = [string](Split-RemoteSpec -Path $Target).Remote }
    catch {
        $i = $Target.IndexOf(':')
        if ($i -ge 1) { $remote = $Target.Substring(0, $i) }
        elseif ($Target.IndexOf("'") -ge 0) { $remote = $Target }
    }
    ($null -ne $remote) -and $remote.IndexOfAny([char[]]@(',', "'")) -ge 0
}

function New-MaxTransferArgs {
    # The rclone transfer limit for a Get-RunBudget number; nothing when no limit is set ([long]::MaxValue).
    param([Parameter(Mandatory)][long]$BudgetBytes, [Parameter(Mandatory)][string]$CutoffMode)
    if ($BudgetBytes -eq [long]::MaxValue) { return }
    '--max-transfer', ($BudgetBytes.ToString([Globalization.CultureInfo]::InvariantCulture) + 'B'), '--cutoff-mode', $CutoffMode
}

function Get-BisyncMaxDelete {
    # The --max-delete value of a sync folder (text): MaxDeletePercent, plus the share of files in its last bisync
    # listing that are check files in subfolders. The sync no longer sees those (Get-RegionFilterArgs), and rclone
    # counts a file that left its listing as deleted: without this, a small folder would stop over deletions nobody
    # made. The next listing holds none, so this is for one run.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][hashtable]$Folder)
    $max = [string]$Config.MaxDeletePercent
    $session = Get-FolderSessionName -Config $Config -Folder $Folder
    if ($null -eq $session) { return $max }
    $base = Join-Path (Join-Path $Config.StateDir 'bisync') $session
    # --recover falls back to the -old listing when the current one is missing.
    $file = @('.path1.lst', '.path1.lst-old' | ForEach-Object { $base + $_ } | Where-Object { [IO.File]::Exists($_) }) | Select-Object -First 1
    if (-not $file) { return $max }
    $text = [IO.File]::ReadAllText($file)
    if ($text.IndexOf('/RCLONE_TEST"', [StringComparison]::OrdinalIgnoreCase) -lt 0) { return $max }
    $nested = [regex]::Matches($text, '(?im)^- .*/RCLONE_TEST"\r?$').Count
    $all = [regex]::Matches($text, '(?m)^- ').Count
    if ($nested -eq 0) { return $max }
    [string][Math]::Min(100, [int]$max + [Math]::Floor(100 * $nested / $all))
}

function New-BisyncArgs {
    # One sync folder (a Get-SyncFolders item): a synced folder or an encrypted folder, same flags for both.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][hashtable]$Folder,
        [Parameter(Mandatory)][string]$FiltersFile,
        [Parameter(Mandatory)][datetime]$Date,
        [Parameter(Mandatory)][long]$BudgetBytes,
        [switch]$Resync,
        [switch]$Force,
        [Parameter(Mandatory)][string]$LogFile
    )

    $day = $Date.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $remote = [string]$Folder.RemotePath
    $holdLocal = Join-Path (Join-Path $Config.LocalHolding $day) $Folder.HoldLocal
    # An encrypted folder has no PikPak holding (HoldRemote $null): no --backup-dir2, PikPak's trash takes it.
    $holdRemote = $null
    if (-not [string]::IsNullOrEmpty([string]$Folder.HoldRemote)) {
        $holdRemote = Join-RemoteChild -Base ([string]$Folder.HoldRemote) -Parts @($day, [string]$Folder.Name)
    }

    $a = New-Object System.Collections.Generic.List[string]
    $a.AddRange([string[]]@('bisync', $Folder.Local, $remote))
    $a.AddRange([string[]]@(
        '--compare', 'size,modtime',
        '--conflict-resolve', 'path1',
        '--conflict-loser', 'num',
        '--max-delete', (Get-BisyncMaxDelete -Config $Config -Folder $Folder),
        '--backup-dir1', $holdLocal
    ))
    if ($null -ne $holdRemote) { $a.AddRange([string[]]@('--backup-dir2', $holdRemote)) }
    $a.AddRange([string[]]@(New-MaxTransferArgs -BudgetBytes $BudgetBytes -CutoffMode 'cautious'))
    $a.AddRange([string[]]@(
        '--filters-file', $FiltersFile,
        '--ignore-case',
        '--workdir', (Join-Path $Config.StateDir 'bisync'),
        '--max-lock', '2h',
        '--check-access',
        '--resilient',
        '--recover',
        '--use-json-log',
        '--stats', '2s',
        '--stats-log-level', 'NOTICE',
        '--log-level', 'INFO',
        '--log-file', $LogFile
    ))
    # Moved-in folders of the other kind are never uploaded (Get-RegionFilterArgs says how).
    $a.AddRange([string[]]@(Get-RegionFilterArgs -Folder $Folder))
    if ($Resync) { $a.Add('--resync') }
    if ($Force) { $a.Add('--force') }
    $a.ToArray()
}

function New-PruneArgs {
    # Deletes every holding-date folder except the newest $Days ones (Now's date and the $Days-1 days before).
    # Retention is judged by the yyyy-MM-dd folder name the item was moved into, never by the file's own
    # modtime (a moved 2-year-old photo must survive its 30 days in holding).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Target,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][int]$Days,
        [Parameter(Mandatory)][string]$LogFile
    )
    if ([string]::IsNullOrWhiteSpace($Target)) { throw 'prune target is empty' }
    # A remote target is split like rclone does (Split-RemoteSpec, quotes kept); a remote part with an override
    # (',' or a quote: private,remote='pikpak:...':X) is refused. A local holding folder (D:\.pikpak-holding) splits at
    # its drive colon and passes this check.
    if (Test-RemoteOverrideSpec -Target $Target) { throw ('refusing to prune through a remote override: ' + $Target) }
    if ($Target -match '^[^:]+:$') { throw ('refusing to prune a bare remote root: ' + $Target) }
    if ($Target -match '^[A-Za-z]:\\?$') { throw ('refusing to prune a drive root: ' + $Target) }
    if ($Days -lt 1) { throw ('prune Days must be at least 1 (got {0})' -f $Days) }

    $inv = [Globalization.CultureInfo]::InvariantCulture
    $dates = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $Days; $i++) { $dates.Add($Now.Date.AddDays(-$i).ToString('yyyy-MM-dd', $inv)) }
    $exclude = '/{' + ($dates.ToArray() -join ',') + '}/**'
    [string[]]@('delete', $Target, '--exclude', $exclude, '--rmdirs', '--log-level', 'INFO', '--log-file', $LogFile)
}

function New-PurgeArgs {
    # Deletes one remote folder and everything in it (PikPak moves it to its trash): the old copy of a folder whose
    # kind was changed (Invoke-PendingOldCopyDeletes, after its guards) or an encrypted folder deleted from the app
    # (Invoke-GuiActionPrivateDeleteRemote, after Assert-GuiNothingSyncedInside); the caller checks that the target is
    # exactly that folder, through the plain remote. Refused here, whatever the caller: an empty target, anything that
    # is not <remote>:<path> (a local path, a drive letter), a remote with an override (a ',' or a quote in the remote
    # part, split like rclone does with Split-RemoteSpec: never purge through a crypt override), a bare remote root,
    # and a path with an empty, '.' or '..' segment or a segment with leading or trailing spaces.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Target,
        [Parameter(Mandatory)][string]$LogFile
    )
    if ([string]::IsNullOrWhiteSpace($Target)) { throw 'refusing to purge: the target is empty' }
    if (Test-RemoteOverrideSpec -Target $Target) { throw ('refusing to purge through a remote override: ' + $Target) }
    $spec = $null
    try { $spec = Split-RemoteSpec -Path $Target } catch { $spec = $null }
    if ($null -eq $spec) { throw ('refusing to purge: not a remote path: ' + $Target) }
    $remote = [string]$spec.Remote
    if ($remote -match '^[A-Za-z]$' -or $remote.Trim() -ne $remote -or $remote -match '[\/]') {
        throw ('refusing to purge: not a remote path: ' + $Target)
    }
    $path = [string]$spec.Path
    if ($path.Trim().Trim('/').Trim() -eq '') { throw ('refusing to purge a bare remote root: ' + $Target) }
    if ($path.Contains('\')) { throw ('refusing to purge: a remote path uses /: ' + $Target) }
    foreach ($seg in $path.Split('/')) {
        if ($seg.Trim() -eq '' -or $seg -eq '.' -or $seg -eq '..' -or $seg.Trim() -ne $seg) {
            throw ('refusing to purge: unusual path segment in ' + $Target)
        }
    }
    [string[]]@('purge', $Target, '--log-level', 'INFO', '--log-file', $LogFile)
}
