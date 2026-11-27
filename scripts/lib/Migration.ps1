# One-time migration from the old layout (a pair's free-form Remote, encrypted folders under PC-Private) to the
# mirror tree layout: the planner (Get-MigrationPlan, read-only), the size snapshot (Get-PlaceSize) and the executor
# (Invoke-MirrorMigration: server-side moves, each verified, then the config switch). Every rclone call is logged to
# the -LogFile it is given. Windows PowerShell 5.1 compatible.

function Get-MigrationLogArgs {
    # The rclone flags that log a call to -LogFile (level INFO); none without a log file.
    param([string]$LogFile)
    if ([string]::IsNullOrWhiteSpace($LogFile)) { return @() }
    @('--log-level', 'INFO', '--log-file', $LogFile)
}

function Write-MigrationPlanLog {
    # Best effort: one line to -LogFile (UTF-8, no BOM). Never throws.
    param([string]$LogFile, [string]$Message, [string]$Tag = 'migration-plan')
    if ([string]::IsNullOrWhiteSpace($LogFile)) { return }
    try {
        $line = '{0} {1}: {2}{3}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Tag, $Message, [Environment]::NewLine
        [IO.File]::AppendAllText($LogFile, $line, (New-Object Text.UTF8Encoding $false))
    }
    catch { }
}

function Get-MigrationCryptBase {
    # The folder the named crypt remote sits on, from `rclone config show <PrivateRemote>` ('remote = <x>:<path>'):
    # @{ Remote; Path } (Split-RemoteSpec), or $null when there is no such remote section. Throws
    # 'migration-key-unreadable: ...' when the section exists but its base cannot be read.
    param([Parameter(Mandatory)][string]$PrivateRemote, [string]$LogFile)
    $r = Invoke-RcloneOutput -Arguments (@('config', 'show', $PrivateRemote) + @(Get-MigrationLogArgs $LogFile))
    if ($r.ExitCode -ne 0) { return $null }
    foreach ($line in @($r.Output)) {
        if ([string]$line -match '^\s*remote\s*=\s*(.+?)\s*$') {
            try {
                $spec = Split-RemoteSpec -Path $Matches[1]
                return @{ Remote = [string]$spec.Remote; Path = ([string]$spec.Path).Replace('\', '/').Trim('/') }
            }
            catch { throw ("migration-key-unreadable: the base of the encrypted remote '{0}' is not a remote path." -f $PrivateRemote) }
        }
    }
    throw ("migration-key-unreadable: the encrypted remote '{0}' has no base folder (no 'remote =' line)." -f $PrivateRemote)
}

function ConvertTo-MigrationDateTime {
    # An rclone lsjson ModTime ('2026-11-20T10:11:12.123456789+01:00') as a local DateTime, or $null.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value }
    $s = ([string]$Value).Trim() -replace '(\.\d{7})\d+', '$1'
    $dto = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($s, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$dto)) {
        return $dto.LocalDateTime
    }
    $null
}

function Get-MigrationPlan {
    # What the migration must do, computed read-only:
    #   @{ Moves = @(@{ StateKey; Name; Kind 'pair'|'private'; From; To; FromMeasure; ToMeasure });
    #      Rewrites = @(@{ Name; Old; New });
    #      Unconnected = @(@{ RawName; Name });
    #      Holding = $null | @{ RawName; Newest } }
    # Moves are in sync order, so a folder comes before the folders inside it. A pair moves from
    # <Remote>:<MirrorRoot>/<its stored Remote> to its place in the tree layout (Get-PlainPlace of its Local, under an
    # encrypted entry the raw place); an encrypted folder from <Remote>:<PC-Private base>/<enc(Name)> to
    # <Remote>:<MirrorRoot>/<raw parent>/<enc(leaf)> (the leaf is the PC folder's name, which may differ from Name).
    # A move whose From equals its To is left out; so is a pair with no stored Remote (nothing to move from; it still
    # gets a Rewrite). Rewrites: every pair whose stored Remote differs from Get-PlainPlace of its Local.
    # Unconnected: the folders PC-Private holds (decrypted names, through <PrivateRemote>:) that no configured encrypted
    # folder owns, never _holding. Holding: the old encrypted holding (_holding) when it exists and holds files, with the
    # modification time of its newest file (local time); else $null.
    # Throws 'migration-key-unreadable: ...' (the crypt remote or PC-Private cannot be read),
    # 'migration-crypt-failed: ...' (encrypted names cannot be computed) and 'migration-place-invalid: ...' (a folder
    # has no place in the tree). -LogFile gets a line per outcome.
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [string]$LogFile)

    $remote = [string]$Config['Remote']
    $mirror = [string]$Config['MirrorRoot']
    $privRemote = [string]$Config['PrivateRemote']
    if ([string]::IsNullOrWhiteSpace($privRemote)) { $privRemote = 'private' }
    $privEntries = @(@($Config['PrivatePaths']) | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_['Path']) })

    # A copy of the config as it will be after migration: Layout 'tree', every pair's Remote derived from its Local.
    $tree = @{} + $Config
    $tree['Layout'] = 'tree'
    $tree['Pairs'] = @(foreach ($p in @($Config['Pairs'])) {
            if ($null -eq $p) { continue }
            $c = @{} + $p
            if (-not [string]::IsNullOrWhiteSpace([string]$p['Local'])) { $c['Remote'] = Get-PlainPlace -Path ([string]$p['Local']) }
            $c
        })

    # 1. What PC-Private holds (read-only).
    $base = $null
    $dirs = @()
    $base = Get-MigrationCryptBase -PrivateRemote $privRemote -LogFile $LogFile
    if ($null -eq $base -and $privEntries.Count -gt 0) {
        $msg = "migration-key-unreadable: the encrypted remote '{0}' is not set up (rclone config show failed)." -f $privRemote
        Write-MigrationPlanLog -LogFile $LogFile -Message $msg
        throw $msg
    }
    if ($null -ne $base) {
        if ($base.Remote -cne $remote) {
            $msg = "migration-key-unreadable: the encrypted remote '{0}' sits on '{1}:{2}', not on the plain remote '{3}', so its folders cannot be moved server-side." -f $privRemote, $base.Remote, $base.Path, $remote
            Write-MigrationPlanLog -LogFile $LogFile -Message $msg
            throw $msg
        }
        $ls = Invoke-RcloneOutput -Arguments (@('lsf', '--dirs-only', ($privRemote + ':')) + @(Get-MigrationLogArgs $LogFile))
        if ($ls.ExitCode -eq 0) {
            $dirs = @(@($ls.Output) | ForEach-Object { ([string]$_).Trim().TrimEnd('/') } | Where-Object { $_.Length -gt 0 })
        }
        elseif ($ls.ExitCode -ne 3) {   # 3 = the folder does not exist (nothing was ever moved there)
            $msg = "migration-key-unreadable: rclone could not list '{0}:' (exit code {1})." -f $privRemote, $ls.ExitCode
            Write-MigrationPlanLog -LogFile $LogFile -Message $msg
            throw $msg
        }
    }

    # 2. Encrypted names: everything the plan needs in one batch (the rest is answered from the cache).
    $configured = New-OrdinalTable
    foreach ($e in $privEntries) { $configured[[string]$e['Name']] = $true }
    $unconnectedNames = @($dirs | Where-Object { -not $configured.ContainsKey($_) -and $_ -cne '_holding' })
    $hasHolding = ($dirs -ccontains '_holding')
    $fail = {
        param($ex)
        $m = [string]$ex.Exception.Message
        if ($m.StartsWith('crypt-names-failed')) {
            $m = 'migration-crypt-failed: ' + ($m -replace '^crypt-names-failed:\s*', '')
            Write-MigrationPlanLog -LogFile $LogFile -Message $m
            throw $m
        }
        throw $ex
    }
    $folders = @()
    $enc = New-OrdinalTable
    $entries = @(Get-TreeEntries -Config $tree)
    try {
        $want = New-Object System.Collections.Generic.List[string]
        foreach ($e in $privEntries) { $want.Add([string]$e['Name']) }
        foreach ($t in $entries) {
            if ($t.Kind -ne 'private') { continue }
            $spelled = @(Get-TreeSpelledSegments -Entries $entries -Path $t.Local)
            if ($spelled.Count -gt 1) { $want.Add([string]$spelled[-1]) }
        }
        foreach ($n in $unconnectedNames) { $want.Add($n) }
        if ($hasHolding) { $want.Add('_holding') }
        if ($want.Count -gt 0) { $enc = ConvertTo-EncryptedNames -Config $tree -Names $want.ToArray() -LogFile $LogFile }
        $folders = @(Get-SyncFolders -Config $tree)
    }
    catch { & $fail $_ }

    # 3. Moves and rewrites.
    $moves = New-Object System.Collections.Generic.List[hashtable]
    $rewrites = New-Object System.Collections.Generic.List[hashtable]
    try {
        foreach ($f in $folders) {
            if (-not [string]::IsNullOrEmpty([string]$f.CryptError)) {
                $m = 'migration-crypt-failed: ' + ([string]$f.CryptError -replace '^crypt-names-failed:\s*', '')
                Write-MigrationPlanLog -LogFile $LogFile -Message $m
                throw $m
            }
            if (-not [string]::IsNullOrEmpty([string]$f.PlaceError)) {
                $m = 'migration-place-invalid: ' + ([string]$f.PlaceError -replace '^place-invalid:\s*', '')
                Write-MigrationPlanLog -LogFile $LogFile -Message $m
                throw $m
            }
            if ($f.Kind -eq 'pair') {
                $old = $null
                foreach ($p in @($Config['Pairs'])) { if ($null -ne $p -and [string]$p['Name'] -ceq [string]$f.Name) { $old = $p; break } }
                $oldRemote = ''
                if ($null -ne $old) { $oldRemote = [string]$old['Remote'] }
                $derived = [string]$f.Remote
                if ($oldRemote -cne $derived) { $rewrites.Add(@{ Name = [string]$f.Name; Old = $oldRemote; New = $derived }) }
                if ([string]::IsNullOrWhiteSpace($oldRemote)) { continue }
                $from = Join-RemotePath $remote @($mirror, $oldRemote)
                $to = [string]$f.RemotePath
                if ($from -ceq $to) { continue }
                $moves.Add(@{ StateKey = [string]$f.StateKey; Name = [string]$f.Name; Kind = 'pair'; From = $from; To = $to; FromMeasure = $from; ToMeasure = $to })
                continue
            }

            # An encrypted folder: PC-Private/enc(Name) -> <raw parent>/enc(leaf).
            $t = @($entries | Where-Object { $_.Kind -eq 'private' -and [string]$_.Entry['Name'] -ceq [string]$f.Name }) | Select-Object -First 1
            $spelled = @(Get-TreeSpelledSegments -Entries $entries -Path $t.Local)
            $leaf = [string]$spelled[-1]
            $parentPath = Split-Path -Path ([string]$t.Local) -Parent
            $flags = Get-PlaceFlags -Config $tree -Path $parentPath -Entries $entries
            $parentRaw = ConvertTo-RawPlace -Config $tree -Path $parentPath -Flags $flags -Entries $entries
            $to = Join-RemoteChild -Base $parentRaw -Parts @([string]$enc[$leaf])
            $from = Join-RemotePath $remote @($base.Path, [string]$enc[[string]$f.Name])
            if ($from -ceq $to) { continue }
            $moves.Add(@{
                    StateKey = [string]$f.StateKey; Name = [string]$f.Name; Kind = 'private'; From = $from; To = $to
                    FromMeasure = (Join-RemotePath $privRemote @([string]$f.Name)); ToMeasure = [string]$f.RemotePath
                })
        }
    }
    catch { & $fail $_ }

    # 4. Unconnected folders and the old encrypted holding.
    $unconnected = @(foreach ($n in $unconnectedNames) { @{ RawName = [string]$enc[$n]; Name = $n } })
    $holding = $null
    if ($hasHolding) {
        $lj = Invoke-RcloneOutput -Arguments (@('lsjson', '-R', '--files-only', ($privRemote + ':_holding')) + @(Get-MigrationLogArgs $LogFile))
        if ($lj.ExitCode -eq 0) {
            $json = (@($lj.Output) -join "`n")
            $rows = @()
            if (-not [string]::IsNullOrWhiteSpace($json)) {
                # Windows PowerShell 5.1 emits a JSON array as one object: keep it in a variable, then wrap.
                try { $parsed = ConvertFrom-Json -InputObject $json -ErrorAction Stop; $rows = @($parsed) }
                catch {
                    $msg = "migration-key-unreadable: the listing of '{0}:_holding' is not readable." -f $privRemote
                    Write-MigrationPlanLog -LogFile $LogFile -Message $msg
                    throw $msg
                }
            }
            $newest = $null
            foreach ($row in $rows) {
                if ($null -eq $row) { continue }
                $mt = ConvertTo-MigrationDateTime -Value $row.ModTime
                if ($null -eq $mt) { $mt = Get-Date }   # a file with an unreadable time counts as kept until now
                if ($null -eq $newest -or $mt -gt $newest) { $newest = $mt }
            }
            if ($null -ne $newest) { $holding = @{ RawName = [string]$enc['_holding']; Newest = $newest } }
        }
        elseif ($lj.ExitCode -ne 3) {
            $msg = "migration-key-unreadable: rclone could not list '{0}:_holding' (exit code {1})." -f $privRemote, $lj.ExitCode
            Write-MigrationPlanLog -LogFile $LogFile -Message $msg
            throw $msg
        }
    }

    Write-MigrationPlanLog -LogFile $LogFile -Message ('{0} move(s), {1} config rewrite(s), {2} unconnected folder(s), old encrypted holding: {3}' -f $moves.Count, $rewrites.Count, $unconnected.Count, ($null -ne $holding))
    @{ Moves = $moves.ToArray(); Rewrites = $rewrites.ToArray(); Unconnected = $unconnected; Holding = $holding }
}

function Get-PlaceSize {
    # The file count and total bytes of a place, from `rclone size --json <Place>`: @{ Count = <long>; Bytes = <long> }.
    # $null when the place does not exist (rclone exit code 3). Any other failure (or output that is not
    # {"count":N,"bytes":M}) throws 'migration-measure-failed: <place>'. The place is one rclone argument, untouched,
    # so an encrypted place spelled as a crypt override (private,remote='...':<leaf>) works as it does for a sync.
    # -Extra: more rclone arguments, added after --json (a region's --filter-from and --exclude-if-present flags).
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Place, [string]$LogFile, [string[]]$Extra = @())

    $r = Invoke-RcloneOutput -Arguments (@('size', $Place, '--json') + @($Extra | Where-Object { $null -ne $_ }) + @(Get-MigrationLogArgs $LogFile))
    if ($r.ExitCode -eq 3) {
        Write-MigrationPlanLog -LogFile $LogFile -Tag 'migration-size' -Message ('{0}: not found' -f $Place)
        return $null
    }
    $fail = {
        param($why)
        $m = 'migration-measure-failed: {0} ({1})' -f $Place, $why
        Write-MigrationPlanLog -LogFile $LogFile -Tag 'migration-size' -Message $m
        throw $m
    }
    if ($r.ExitCode -ne 0) { & $fail ('rclone size exit code {0}' -f $r.ExitCode) }
    $o = $null
    try { $o = ConvertFrom-Json -InputObject (@($r.Output) -join "`n") -ErrorAction Stop } catch { $o = $null }
    if ($null -eq $o -or $null -eq $o.count -or $null -eq $o.bytes) { & $fail 'unreadable rclone size output' }
    $count = [long]0
    $bytes = [long]0
    if (-not ([long]::TryParse([string]$o.count, [ref]$count) -and [long]::TryParse([string]$o.bytes, [ref]$bytes))) {
        & $fail 'unreadable rclone size output'
    }
    Write-MigrationPlanLog -LogFile $LogFile -Tag 'migration-size' -Message ('{0}: {1} file(s), {2} byte(s)' -f $Place, $count, $bytes)
    @{ Count = $count; Bytes = $bytes }
}

function Test-MigrationPlace {
    # $true when the raw place exists (`rclone lsf <Place> --max-depth 1` exit 0), $false when it does not (exit 3).
    # Any other exit throws 'migration-read-failed: ...'.
    param([Parameter(Mandatory)][string]$Place, [string]$LogFile)
    $r = Invoke-RcloneOutput -Arguments (@('lsf', $Place, '--max-depth', '1') + @(Get-MigrationLogArgs $LogFile))
    if ($r.ExitCode -eq 0) { return $true }
    if ($r.ExitCode -eq 3) { return $false }
    throw ('migration-read-failed: {0} (rclone lsf exit code {1})' -f $Place, $r.ExitCode)
}

function Get-MigrationDirNames {
    # Directory names (no trailing '/') from `rclone lsf --dirs-only` output lines.
    param([AllowNull()][object[]]$Lines)
    @(@($Lines) | Where-Object { $null -ne $_ } | ForEach-Object { ([string]$_).Trim().TrimEnd('/') } | Where-Object { $_.Length -gt 0 })
}

function Format-MigrationSize {
    param($Size)
    if ($null -eq $Size) { return 'not found' }
    '{0} files, {1} bytes' -f $Size.Count, $Size.Bytes
}

function Test-MigrationSizeEqual {
    param($Before, $After)
    ($null -ne $Before) -and ($null -ne $After) -and ([long]$Before.Count -eq [long]$After.Count) -and ([long]$Before.Bytes -eq [long]$After.Bytes)
}

function Invoke-MigrationMoveTo {
    # One server-side `rclone moveto`; $null when it worked, else the stop message.
    param([string]$Name, [string]$From, [string]$To, [string]$LogFile)
    $r = Invoke-RcloneOutput -Arguments (@('moveto', $From, $To) + @(Get-MigrationLogArgs $LogFile))
    Write-MigrationPlanLog -LogFile $LogFile -Tag 'migration' -Message ('moveto {0} -> {1}: exit code {2}' -f $From, $To, $r.ExitCode)
    if ($r.ExitCode -eq 0) { return $null }
    'Moving {0} from {1} to {2} failed (rclone exit code {3}). Nothing else was changed; see {4}.' -f $Name, $From, $To, $r.ExitCode, $LogFile
}

function Get-MigrationMismatchMessage {
    param([string]$Name, $Before, $After, [string]$LogFile)
    '{0} was moved but its size does not match (before: {1}; after: {2}). Nothing else was changed; see {3}.' -f $Name, (Format-MigrationSize $Before), (Format-MigrationSize $After), $LogFile
}

function Get-MigrationInterruptedMessage {
    # Both places are there after a move that was started (its size was saved): never the "remove or rename" advice,
    # one of them may be the only copy of some files.
    param([string]$Name, [string]$From, [string]$To, [string]$LogFile)
    'An earlier move of {0} was interrupted; both {1} and {2} hold files. Nothing was changed; see {3}.' -f $Name, $From, $To, $LogFile
}

function Invoke-MigrationVerifiedMove {
    # One verified move (step 6/7 of Invoke-MirrorMigration). Returns $null when the folder is at -To (moved now, or by
    # an earlier run), or when there is nothing to move (both places missing and the folder was never synced:
    # -NotSeeded), else the stop message. Never moves onto a place that exists. The old place is measured (through
    # -FromMeasure) and that size, with Name/To/ToMeasure, is saved in -Migration.Measured[-Key] (through -SaveState)
    # before the move, so a re-run that finds the source gone and the target there verifies the target against it
    # instead of trusting it.
    param(
        [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To,
        [Parameter(Mandatory)][string]$FromMeasure, [Parameter(Mandatory)][string]$ToMeasure,
        [Parameter(Mandatory)][hashtable]$Migration, [Parameter(Mandatory)][scriptblock]$SaveState, [string]$LogFile,
        [switch]$NotSeeded
    )
    $measured = $Migration.Measured
    $src = Test-MigrationPlace -Place $From -LogFile $LogFile
    $dst = Test-MigrationPlace -Place $To -LogFile $LogFile
    if ($src -and $dst) {
        if ($measured.ContainsKey($Key)) {
            # R14: rclone keeps the empty source directory when it moves a folder file by file. An old place that holds
            # no file, with the new place matching the saved size, is a move that finished before it was recorded.
            $left = Get-PlaceSize -Place $FromMeasure -LogFile $LogFile
            if ($null -eq $left -or [long]$left.Count -gt 0) { return (Get-MigrationInterruptedMessage -Name $Name -From $From -To $To -LogFile $LogFile) }
            $after = Get-PlaceSize -Place $ToMeasure -LogFile $LogFile
            if (-not (Test-MigrationSizeEqual $measured[$Key] $after)) { return (Get-MigrationMismatchMessage -Name $Name -Before $measured[$Key] -After $after -LogFile $LogFile) }
            Write-MigrationPlanLog -LogFile $LogFile -Tag 'migration' -Message ('{0}: already at {1} (the empty old folder {2} was left alone)' -f $Name, $To, $From)
            return $null
        }
        return ('PikPak already has a folder at {0}; nothing was replaced. Remove or rename it in PikPak, then try again.' -f $To)
    }
    if (-not $src) {
        if (-not $dst) {
            # A saved size means a move began and real data was measured: never "never synced".
            if ($NotSeeded -and -not $measured.ContainsKey($Key)) {
                # Never synced (R7): nothing to move; the first sync uploads it at its new place.
                Write-MigrationPlanLog -LogFile $LogFile -Tag 'migration' -Message ('{0}: never synced and not in PikPak, nothing to move' -f $Name)
                return $null
            }
            return ('{0} is missing in PikPak ({1}).' -f $Name, $From)
        }
        # Moved by an earlier run that stopped before recording it.
        if ($measured.ContainsKey($Key)) {
            $after = Get-PlaceSize -Place $ToMeasure -LogFile $LogFile
            if (-not (Test-MigrationSizeEqual $measured[$Key] $after)) { return (Get-MigrationMismatchMessage -Name $Name -Before $measured[$Key] -After $after -LogFile $LogFile) }
        }
        Write-MigrationPlanLog -LogFile $LogFile -Tag 'migration' -Message ('{0}: already at {1}' -f $Name, $To)
        return $null
    }
    $before = Get-PlaceSize -Place $FromMeasure -LogFile $LogFile
    if ($null -eq $before) { return ('{0} is missing in PikPak ({1}).' -f $Name, $From) }
    $measured[$Key] = @{ Count = [long]$before.Count; Bytes = [long]$before.Bytes; Name = $Name; To = $To; ToMeasure = $ToMeasure }
    & $SaveState
    $failed = Invoke-MigrationMoveTo -Name $Name -From $From -To $To -LogFile $LogFile
    if ($null -ne $failed) { return $failed }
    $after = Get-PlaceSize -Place $ToMeasure -LogFile $LogFile
    if (-not (Test-MigrationSizeEqual $before $after)) { return (Get-MigrationMismatchMessage -Name $Name -Before $before -After $after -LogFile $LogFile) }
    $null
}

function Invoke-MigrationCaseMove {
    # A plain folder whose old and new places differ only in capital letters. PikPak may treat both spellings as one
    # folder, so "source present / target present" cannot be told apart: the folder goes to a temporary name next to
    # the new place first (<To>.pikpak-move-<8 hex of the StateKey>, the same name on every run), then to the new
    # place, each step verified against the size measured before the first (a re-run that finds the temporary name
    # verifies it before continuing from it). A folder that is (still) at the new place under a separate spelling is
    # never merged into: the move stops there with the folder kept at the temporary name. Returns $null or the stop
    # message.
    param(
        [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To,
        [Parameter(Mandatory)][hashtable]$Migration, [Parameter(Mandatory)][scriptblock]$SaveState, [string]$LogFile,
        [switch]$NotSeeded
    )
    $measured = $Migration.Measured
    $temp = $To + '.pikpak-move-' + (Get-TextHash -Lines @($Key.ToLowerInvariant())).Substring(0, 8)
    $before = $null
    if (Test-MigrationPlace -Place $temp -LogFile $LogFile) {
        if (Test-MigrationPlace -Place $From -LogFile $LogFile) {
            if (-not $measured.ContainsKey($Key)) { return ('PikPak already has a folder at {0}; nothing was replaced. Remove or rename it in PikPak, then try again.' -f $temp) }
            # R14: an old place that holds no file is the empty directory rclone keeps after a file-by-file move; the
            # folder is at the temporary name, verified below, and the empty old folder is left alone.
            $left = Get-PlaceSize -Place $From -LogFile $LogFile
            if ($null -eq $left -or [long]$left.Count -gt 0) { return (Get-MigrationInterruptedMessage -Name $Name -From $From -To $temp -LogFile $LogFile) }
            Write-MigrationPlanLog -LogFile $LogFile -Tag 'migration' -Message ('{0}: the empty old folder {1} was left alone' -f $Name, $From)
        }
        # Resumed at the temporary name: it must hold what the old place held.
        $mid = Get-PlaceSize -Place $temp -LogFile $LogFile
        if ($measured.ContainsKey($Key)) {
            $before = $measured[$Key]
            if (-not (Test-MigrationSizeEqual $before $mid)) { return (Get-MigrationMismatchMessage -Name $Name -Before $before -After $mid -LogFile $LogFile) }
        }
        else {
            $before = $mid
            $measured[$Key] = @{ Count = [long]$mid.Count; Bytes = [long]$mid.Bytes; Name = $Name; To = $To; ToMeasure = $To }
            & $SaveState
        }
    }
    else {
        if (-not (Test-MigrationPlace -Place $From -LogFile $LogFile)) {
            if (-not (Test-MigrationPlace -Place $To -LogFile $LogFile)) {
                if ($NotSeeded -and -not $measured.ContainsKey($Key)) {
                    Write-MigrationPlanLog -LogFile $LogFile -Tag 'migration' -Message ('{0}: never synced and not in PikPak, nothing to move' -f $Name)
                    return $null
                }
                return ('{0} is missing in PikPak ({1}).' -f $Name, $From)
            }
            if ($measured.ContainsKey($Key)) {
                $after = Get-PlaceSize -Place $To -LogFile $LogFile
                if (-not (Test-MigrationSizeEqual $measured[$Key] $after)) { return (Get-MigrationMismatchMessage -Name $Name -Before $measured[$Key] -After $after -LogFile $LogFile) }
            }
            return $null
        }
        $before = Get-PlaceSize -Place $From -LogFile $LogFile
        if ($null -eq $before) { return ('{0} is missing in PikPak ({1}).' -f $Name, $From) }
        $measured[$Key] = @{ Count = [long]$before.Count; Bytes = [long]$before.Bytes; Name = $Name; To = $To; ToMeasure = $To }
        & $SaveState
        $failed = Invoke-MigrationMoveTo -Name $Name -From $From -To $temp -LogFile $LogFile
        if ($null -ne $failed) { return $failed }
        $mid = Get-PlaceSize -Place $temp -LogFile $LogFile
        if (-not (Test-MigrationSizeEqual $before $mid)) { return (Get-MigrationMismatchMessage -Name $Name -Before $before -After $mid -LogFile $LogFile) }
    }
    # The folder is at the temporary name now, verified.
    if (Test-MigrationPlace -Place $To -LogFile $LogFile) {
        return ('PikPak already has a folder at {0}; nothing was replaced. {1} is kept at {2} for now. Remove or rename the folder at {0} in PikPak, then try again.' -f $To, $Name, $temp)
    }
    $failed = Invoke-MigrationMoveTo -Name $Name -From $temp -To $To -LogFile $LogFile
    if ($null -ne $failed) { return $failed }
    $after = Get-PlaceSize -Place $To -LogFile $LogFile
    if (-not (Test-MigrationSizeEqual $before $after)) { return (Get-MigrationMismatchMessage -Name $Name -Before $before -After $after -LogFile $LogFile) }
    $null
}

function Test-MigrationPathOverlap {
    # $true when two raw places are the same or one is inside the other, per path segment and ignoring case.
    param([string]$A, [string]$B)
    $a = $A.TrimEnd('/').ToLowerInvariant()
    $b = $B.TrimEnd('/').ToLowerInvariant()
    ($a -eq $b) -or $a.StartsWith($b + '/') -or $b.StartsWith($a + '/')
}

function Find-MigrationNesting {
    # The first two moves that cannot be done one at a time, or $null:
    #  - @{ Kind = 'old'; Outer; Inner }: their old places sit one inside the other (or are the same); moving the outer
    #    one would carry the inner one's files along and leave it "missing";
    #  - @{ Kind = 'new'; Mover; Other }: Mover's new place is Other's old place, inside it or above it; moving one
    #    would carry the other's files along (or land on live data).
    # Places are compared per path segment, ignoring case (PikPak may). Each move: @{ Name; From; To }.
    param([AllowNull()][object[]]$Moves)
    $list = @(@($Moves) | Where-Object { $null -ne $_ })
    for ($i = 0; $i -lt $list.Count; $i++) {
        for ($j = 0; $j -lt $list.Count; $j++) {
            if ($i -eq $j) { continue }
            $o = ([string]$list[$i].From).TrimEnd('/').ToLowerInvariant()
            $n = ([string]$list[$j].From).TrimEnd('/').ToLowerInvariant()
            if ($n -eq $o -and $j -lt $i) { continue }   # the same place: reported once
            if ($n -eq $o -or $n.StartsWith($o + '/')) { return @{ Kind = 'old'; Outer = $list[$i]; Inner = $list[$j] } }
        }
    }
    for ($i = 0; $i -lt $list.Count; $i++) {
        for ($j = 0; $j -lt $list.Count; $j++) {
            if ($i -eq $j) { continue }
            if (Test-MigrationPathOverlap ([string]$list[$i].To) ([string]$list[$j].From)) { return @{ Kind = 'new'; Mover = $list[$i]; Other = $list[$j] } }
        }
    }
    $null
}

function ConvertTo-MigrationMessage {
    # A plain message for a 'migration-...' failure (or any other error) of Invoke-MirrorMigration.
    param([string]$Message, [string]$LogFile)
    $detail = $Message -replace '^migration-[a-z-]+:\s*', ''
    if ($Message.StartsWith('migration-key-unreadable')) { return ('Your encrypted folders in PikPak could not be read, so nothing was moved: {0}' -f $detail) }
    if ($Message.StartsWith('migration-crypt-failed')) { return ('The encrypted folder names could not be worked out, so nothing was moved: {0}' -f $detail) }
    if ($Message.StartsWith('migration-place-invalid')) { return ('A folder has no place in the new PikPak folder tree, so nothing was moved: {0}' -f $detail) }
    if ($Message.StartsWith('migration-measure-failed')) { return ('A folder in PikPak could not be measured ({0}). Nothing further was changed; see {1}.' -f $detail, $LogFile) }
    if ($Message.StartsWith('migration-read-failed')) { return ('PikPak could not be read ({0}). Nothing further was changed; see {1}.' -f $detail, $LogFile) }
    'The reorganisation stopped: {0} Nothing further was changed; see {1}.' -f $Message, $LogFile
}

function Invoke-MirrorMigration {
    # The one-time move of PikPak from the old layout to the mirror tree, server-side only, resumable:
    #  1. Layout 'tree' already: 'Already done.' (a State.Migration left by an interruption after the config save is
    #     removed, under the sync lock when it is free).
    #  2. The sync lock (Enter-MirrorLock), held to the end and always released.
    #  3. Key check (R2/R5), when the config has PrivatePaths or the plain PC-Private exists: the crypt remote must be
    #     set up and `lsf --dirs-only <PrivateRemote>:` must succeed and list as many folders as the plain listing
    #     (a wrong key hides the names it cannot decrypt instead of failing).
    #     A crypt remote whose base is the top of a remote is refused (that root could otherwise be purged).
    #  4. The plan (Get-MigrationPlan). Moves that cannot be done one at a time stop here (Find-MigrationNesting over
    #     the moves and the unconnected folders' moves to _unconnected: old places nested, or a new place on, in or
    #     above another move's old place).
    #  5. -Preview (R6): the plan, nothing else. Then every unconnected folder needs 'keep' or 'delete' in -Decisions
    #     (by RawName), an old encrypted holding needs -Decisions['_holding'] = 'delete'.
    #  6. Each move not in State.Migration.Done: verified (Invoke-MigrationVerifiedMove; a pair whose places differ only
    #     in case: Invoke-MigrationCaseMove), then recorded in Done and saved. A folder never synced (no state entry or
    #     not Seeded) that is at neither place has nothing to move and counts as done (R7).
    #  7. Unconnected: 'keep' -> <MirrorRoot>/_unconnected/<RawName> (verified; an interrupted keep, no longer listed in
    #     PC-Private, is verified from its saved size, R8); 'delete' -> purge of that folder only. 7b: the
    #     old holding folder purged (only that folder).
    #  8. PC-Private is kept as the key's home (owner decision 2026-11-25), never deleted: of files (at any depth) it may
    #     hold only the encrypted folder-list backup (its encrypted name), which is never touched; any other file stops the
    #     migration. Empty folders left in it are removed with `rmdirs --leave-root` (R15).
    #  9. (R3) State: every moved or rewritten folder gets ResyncPending and its new Get-FolderIdentity (no "mapping
    #     changed" toast), saved with State.Migration still there; then the config (Rewrites, Layout 'tree') through
    #     Save-MirrorConfig; then State.Migration is removed.
    # Returns @{ Ok; Done (StateKeys moved, by this run or earlier ones); Message; Plan }. A failure is Ok = $false with
    # a plain message and nothing further changed; it never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [AllowNull()][hashtable]$Decisions = @{},
        [datetime]$Now = (Get-Date),
        [Parameter(Mandatory)][string]$LogFile,
        [switch]$Preview
    )
    if ($null -eq $Decisions) { $Decisions = @{} }
    $done = New-Object System.Collections.Generic.List[string]
    $plan = $null
    $out = { param([bool]$Ok, [string]$Message) @{ Ok = $Ok; Done = [string[]]$done.ToArray(); Message = $Message; Plan = $plan } }
    $note = { param([string]$m) Write-MigrationPlanLog -LogFile $LogFile -Tag 'migration' -Message $m }
    $decision = { param([string]$k) if ($Decisions.ContainsKey($k)) { [string]$Decisions[$k] } else { '' } }

    $cfg = $null
    try { $cfg = Get-MirrorConfig -Path $ConfigPath }
    catch { return (& $out $false ('The settings could not be read: {0}' -f $_.Exception.Message)) }

    # 1. Already done.
    if ([string]$cfg['Layout'] -ceq 'tree') {
        $lock = Enter-MirrorLock -StateDir $cfg.StateDir
        if ($null -ne $lock) {
            try {
                $st = Get-MirrorState -StateDir $cfg.StateDir
                if ($null -ne $st.Migration) {
                    $st.Migration = $null
                    Save-MirrorState -StateDir $cfg.StateDir -State $st
                    & $note 'the config is already on the tree layout: leftover migration progress removed'
                }
            }
            catch { & $note ('leftover migration progress not removed: ' + $_.Exception.Message) }
            finally { Exit-MirrorLock $lock }
        }
        return (& $out $true 'Already done.')
    }

    # 2. Lock.
    $lock = Enter-MirrorLock -StateDir $cfg.StateDir
    if ($null -eq $lock) { return (& $out $false 'A sync is running. Try again when it has finished.') }
    try {
        & $note ('started {0} (preview: {1})' -f $Now.ToString('o'), [bool]$Preview)
        $remote = [string]$cfg['Remote']
        $mirror = [string]$cfg['MirrorRoot']
        $privRemote = [string]$cfg['PrivateRemote']
        if ([string]::IsNullOrWhiteSpace($privRemote)) { $privRemote = 'private' }
        $privEntries = @(@($cfg['PrivatePaths']) | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_['Path']) })
        $logArgs = @(Get-MigrationLogArgs $LogFile)

        # 3. Key check.
        $keyMessage = 'Your recovery key does not open your encrypted folders in PikPak, so nothing was moved.'
        $base = $null
        try { $base = Get-MigrationCryptBase -PrivateRemote $privRemote -LogFile $LogFile }
        catch { & $note $_.Exception.Message; return (& $out $false $keyMessage) }
        if ($null -ne $base -and [string]::IsNullOrWhiteSpace(([string]$base.Path).Trim('/'))) {
            $msg = "Your encrypted remote '{0}' sits at the top of {1}: instead of in a folder, so it cannot be moved or removed safely. Nothing was moved." -f $privRemote, $base.Remote
            & $note $msg
            return (& $out $false $msg)
        }
        $basePath = 'PC-Private'
        if ($null -ne $base) { $basePath = [string]$base.Path }
        $plainBase = Join-RemotePath $remote @($basePath)
        $pl = Invoke-RcloneOutput -Arguments (@('lsf', '--dirs-only', $plainBase) + $logArgs)
        if ($pl.ExitCode -ne 0 -and $pl.ExitCode -ne 3) {
            return (& $out $false ('PikPak could not be read ({0}, rclone exit code {1}), so nothing was moved. See {2}.' -f $plainBase, $pl.ExitCode, $LogFile))
        }
        $plainExists = ($pl.ExitCode -eq 0)
        if ($privEntries.Count -gt 0 -or $plainExists) {
            if ($null -eq $base) { & $note ("the encrypted remote '{0}' is not set up" -f $privRemote); return (& $out $false $keyMessage) }
            if ([string]$base.Remote -cne $remote) {
                return (& $out $false ('Your encrypted folders are kept on another remote ({0}:{1}), so they cannot be moved inside PikPak. Nothing was moved.' -f $base.Remote, $base.Path))
            }
            $pr = Invoke-RcloneOutput -Arguments (@('lsf', '--dirs-only', ($privRemote + ':')) + $logArgs)
            $keyOk = $false
            if ($plainExists) {
                $plainCount = @(Get-MigrationDirNames $pl.Output).Count
                $privCount = @(Get-MigrationDirNames $pr.Output).Count
                $keyOk = ($pr.ExitCode -eq 0 -and $privCount -eq $plainCount)
                if (-not $keyOk) { & $note ('key check: {0} lists {1} folder(s), {2}: lists {3} (exit code {4})' -f $plainBase, $plainCount, $privRemote, $privCount, $pr.ExitCode) }
            }
            else {
                # No PC-Private at all: nothing encrypted to open (a configured folder that is not there stops at its move).
                $keyOk = ($pr.ExitCode -eq 3 -or ($pr.ExitCode -eq 0 -and @(Get-MigrationDirNames $pr.Output).Count -eq 0))
                if (-not $keyOk) { & $note ('key check: {0}: exit code {1}' -f $privRemote, $pr.ExitCode) }
            }
            if (-not $keyOk) { return (& $out $false $keyMessage) }
        }

        # 4. Plan, and moves that cannot be done one at a time (each unconnected folder counted as kept: it may be).
        try { $plan = Get-MigrationPlan -Config $cfg -LogFile $LogFile }
        catch { & $note $_.Exception.Message; return (& $out $false (ConvertTo-MigrationMessage -Message $_.Exception.Message -LogFile $LogFile)) }
        $unconnectedBase = Join-RemotePath $remote @($mirror, '_unconnected')
        $allMoves = @(@($plan.Moves) + @(foreach ($u in @($plan.Unconnected)) {
                    @{ Name = [string]$u.Name; From = (Join-RemotePath $remote @($basePath, [string]$u.RawName)); To = (Join-RemoteChild -Base $unconnectedBase -Parts @([string]$u.RawName)) }
                }))
        $nest = Find-MigrationNesting -Moves $allMoves
        if ($null -ne $nest) {
            if ($nest.Kind -eq 'old') {
                $msg = '{0} is stored inside {1} in PikPak ({2} is inside {3}), so they cannot be moved one at a time. Nothing was moved.' -f $nest.Inner.Name, $nest.Outer.Name, $nest.Inner.From, $nest.Outer.From
            }
            else {
                $msg = 'The new place of {0} ({1}) overlaps the old place of {2} ({3}) in PikPak, so they cannot be moved one at a time. Nothing was moved.' -f $nest.Mover.Name, $nest.Mover.To, $nest.Other.Name, $nest.Other.From
            }
            & $note $msg
            return (& $out $false $msg)
        }

        # 5. Preview (R6: before the decisions, so the app can ask them); then the decisions.
        if ($Preview) { return (& $out $true ('{0} folder(s) to move.' -f @($plan.Moves).Count)) }
        foreach ($u in @($plan.Unconnected)) {
            $d = & $decision ([string]$u.RawName)
            if ($d -cne 'keep' -and $d -cne 'delete') {
                return (& $out $false 'Choose what to do with the encrypted folders that are not connected to this PC.')
            }
        }
        if ($null -ne $plan.Holding -and (& $decision '_holding') -cne 'delete') {
            $day = ([datetime]$plan.Holding.Newest).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
            return (& $out $false ('Confirm that the deleted encrypted files kept until {0} may be removed.' -f $day))
        }

        # The folders' new identities, worked out before anything moves (a failure here changes nothing).
        $marks = New-Object System.Collections.Generic.List[string]
        foreach ($m in @($plan.Moves)) { if ($marks -notcontains [string]$m.StateKey) { $marks.Add([string]$m.StateKey) } }
        foreach ($rw in @($plan.Rewrites)) { if ($marks -notcontains [string]$rw.Name) { $marks.Add([string]$rw.Name) } }
        $treeCfg = @{} + $cfg
        $treeCfg['Layout'] = 'tree'
        $treeCfg['Pairs'] = @(foreach ($p in @($cfg['Pairs'])) {
                if ($null -eq $p) { continue }
                $c = @{} + $p
                foreach ($rw in @($plan.Rewrites)) { if ([string]$p['Name'] -ceq [string]$rw.Name) { $c['Remote'] = [string]$rw.New } }
                $c
            })
        $identity = @{}
        foreach ($f in @(Get-SyncFolders -Config $treeCfg)) {
            if ($marks -notcontains [string]$f.StateKey) { continue }
            try { $identity[[string]$f.StateKey] = Get-FolderIdentity -Folder $f }
            catch { return (& $out $false ('The new place of {0} could not be worked out, so nothing was moved: {1}' -f $f.Name, $_.Exception.Message)) }
        }

        # Progress.
        $state = Get-MirrorState -StateDir $cfg.StateDir
        if ($null -eq $state.Migration) { $state.Migration = @{ Done = [string[]]@(); Measured = @{} } }
        $mig = $state.Migration
        if ($null -eq $mig.Measured) { $mig.Measured = @{} }
        foreach ($k in @($mig.Done)) { if (-not [string]::IsNullOrEmpty([string]$k) -and $done -notcontains [string]$k) { $done.Add([string]$k) } }
        $saveState = {
            $mig.Done = [string[]]$done.ToArray()
            Save-MirrorState -StateDir $cfg.StateDir -State $state
        }

        # 6. Moves.
        foreach ($m in @($plan.Moves)) {
            $key = [string]$m.StateKey
            if ($done -contains $key) { continue }
            $from = [string]$m.From; $to = [string]$m.To
            $ps = $state.Pairs[$key]
            $notSeeded = ($null -eq $ps) -or (-not [bool]$ps['Seeded'])
            if ($m.Kind -eq 'pair' -and $from -ieq $to) {
                $stop = Invoke-MigrationCaseMove -Name ([string]$m.Name) -Key $key -From $from -To $to -Migration $mig -SaveState $saveState -LogFile $LogFile -NotSeeded:$notSeeded
            }
            else {
                $stop = Invoke-MigrationVerifiedMove -Name ([string]$m.Name) -Key $key -From $from -To $to `
                    -FromMeasure ([string]$m.FromMeasure) -ToMeasure ([string]$m.ToMeasure) -Migration $mig -SaveState $saveState -LogFile $LogFile -NotSeeded:$notSeeded
            }
            if ($null -ne $stop) { & $note $stop; return (& $out $false $stop) }
            $done.Add($key)
            if ($mig.Measured.ContainsKey($key)) { $mig.Measured.Remove($key) }
            & $saveState
            & $note ('{0}: done ({1})' -f $m.Name, $to)
        }

        # 7. Unconnected encrypted folders. First (R8) a 'keep' move started by an earlier run: the folder is no longer
        # listed in PC-Private, so it is verified at its new place against the size saved before its move.
        $listed = @(@($plan.Unconnected) | ForEach-Object { 'unconnected:' + [string]$_.RawName })
        foreach ($k in @($mig.Measured.Keys)) {
            if (-not ([string]$k).StartsWith('unconnected:') -or $listed -contains [string]$k) { continue }
            $saved = $mig.Measured[$k]
            $name = [string]$saved['Name']
            if ([string]::IsNullOrEmpty($name)) { $name = ([string]$k).Substring(12) }
            $to = [string]$saved['To']
            $toMeasure = [string]$saved['ToMeasure']
            if ([string]::IsNullOrEmpty($to) -or [string]::IsNullOrEmpty($toMeasure)) {
                $stop = 'An earlier move of {0} was interrupted and where it went is not known. Nothing was changed; see {1}.' -f $name, $LogFile
                & $note $stop
                return (& $out $false $stop)
            }
            if (-not (Test-MigrationPlace -Place $to -LogFile $LogFile)) {
                $stop = '{0} is missing in PikPak ({1}).' -f $name, $to
                & $note $stop
                return (& $out $false $stop)
            }
            $after = Get-PlaceSize -Place $toMeasure -LogFile $LogFile
            if (-not (Test-MigrationSizeEqual $saved $after)) {
                $stop = Get-MigrationMismatchMessage -Name $name -Before $saved -After $after -LogFile $LogFile
                & $note $stop
                return (& $out $false $stop)
            }
            $mig.Measured.Remove($k)
            & $saveState
            & $note ('{0}: already at {1}' -f $name, $to)
        }
        foreach ($u in @($plan.Unconnected)) {
            $raw = [string]$u.RawName
            $from = Join-RemotePath $remote @($basePath, $raw)
            if ((& $decision $raw) -ceq 'delete') {
                $r = Invoke-RcloneOutput -Arguments (@('purge', $from) + $logArgs)
                & $note ('purge {0}: exit code {1}' -f $from, $r.ExitCode)
                if ($r.ExitCode -ne 0 -and $r.ExitCode -ne 3) {
                    return (& $out $false ('Deleting the encrypted folder {0} from PikPak failed (rclone exit code {1}). Nothing else was changed; see {2}.' -f $u.Name, $r.ExitCode, $LogFile))
                }
                continue
            }
            $toMeasure = '{0},remote={1}:{2}' -f $privRemote, (ConvertTo-RcloneQuoted $unconnectedBase), [string]$u.Name
            $stop = Invoke-MigrationVerifiedMove -Name ([string]$u.Name) -Key ('unconnected:' + $raw) -From $from -To (Join-RemoteChild -Base $unconnectedBase -Parts @($raw)) `
                -FromMeasure (Join-RemotePath $privRemote @([string]$u.Name)) -ToMeasure $toMeasure -Migration $mig -SaveState $saveState -LogFile $LogFile
            if ($null -ne $stop) { & $note $stop; return (& $out $false $stop) }
            if ($mig.Measured.ContainsKey('unconnected:' + $raw)) { $mig.Measured.Remove('unconnected:' + $raw); & $saveState }
        }

        # 7b. The old encrypted holding (the owner confirmed it, step 4).
        if ($null -ne $plan.Holding) {
            $hold = Join-RemotePath $remote @($basePath, [string]$plan.Holding.RawName)
            $r = Invoke-RcloneOutput -Arguments (@('purge', $hold) + $logArgs)
            & $note ('purge {0}: exit code {1}' -f $hold, $r.ExitCode)
            if ($r.ExitCode -ne 0 -and $r.ExitCode -ne 3) {
                return (& $out $false ('Deleting the kept deleted encrypted files from PikPak failed (rclone exit code {0}). Nothing else was changed; see {1}.' -f $r.ExitCode, $LogFile))
            }
        }

        # 8. PC-Private stays as the key's home (owner decision 2026-11-25, R15): it is never deleted. Of files (counted at
        # every depth) it may hold only the encrypted folder-list backup, which is never touched. Empty folders left in it
        # are removed (`rmdirs --leave-root` never deletes a file); a folder that still holds a file stops the run.
        $fl = Invoke-RcloneOutput -Arguments (@('lsf', '-R', '--files-only', $plainBase) + $logArgs)
        if ($fl.ExitCode -ne 0 -and $fl.ExitCode -ne 3) {
            return (& $out $false ('PikPak could not be read ({0}, rclone exit code {1}). Nothing else was changed; see {2}.' -f $plainBase, $fl.ExitCode, $LogFile))
        }
        if ($fl.ExitCode -eq 0) {
            $filesLeft = @(@($fl.Output) | Where-Object { $null -ne $_ } | ForEach-Object { ([string]$_) -replace '[\r\n]+$', '' } | Where-Object { $_.Length -gt 0 })
            $backupName = [string]$script:BackupEncryptedName
            if ([string]::IsNullOrEmpty($backupName)) { $backupName = '.pikpak-sync-encrypted.json' }
            $backupEnc = ''
            if (@($filesLeft | Where-Object { $_ -notmatch '/' }).Count -gt 0) {
                $backupEnc = [string](ConvertTo-EncryptedNames -Config @{ PrivateRemote = $privRemote } -Names @($backupName) -LogFile $LogFile)[$backupName]
            }
            # The backup is the one file at the top; a name with a '/' is a file inside a folder.
            $strays = @($filesLeft | Where-Object { $_ -match '/' -or $_ -cne $backupEnc })
            if ($strays.Count -gt 0) {
                $stop = 'PC-Private ({0}) still holds {1} file(s), so it was kept. Nothing else was changed; see {2}.' -f $plainBase, $strays.Count, $LogFile
                & $note $stop
                return (& $out $false $stop)
            }
            $dl = Invoke-RcloneOutput -Arguments (@('lsf', '--dirs-only', $plainBase) + $logArgs)
            if ($dl.ExitCode -ne 0 -and $dl.ExitCode -ne 3) {
                return (& $out $false ('PikPak could not be read ({0}, rclone exit code {1}). Nothing else was changed; see {2}.' -f $plainBase, $dl.ExitCode, $LogFile))
            }
            if ($dl.ExitCode -eq 0 -and @(Get-MigrationDirNames $dl.Output).Count -gt 0) {
                $r = Invoke-RcloneOutput -Arguments (@('rmdirs', $plainBase, '--leave-root') + $logArgs)
                & $note ('rmdirs {0} --leave-root: exit code {1}' -f $plainBase, $r.ExitCode)
                if ($r.ExitCode -ne 0) {
                    return (& $out $false ('Removing the empty folders left in {0} failed (rclone exit code {1}). Nothing else was changed; see {2}.' -f $plainBase, $r.ExitCode, $LogFile))
                }
            }
        }

        # 9. (R3) State marks first, with the progress kept; then the config; then the progress goes.
        foreach ($k in $marks) {
            $ps = $state.Pairs[$k]
            if ($null -eq $ps) { $ps = @{}; $state.Pairs[$k] = $ps }
            $ps['ResyncPending'] = $true
            if ($identity.ContainsKey($k)) { $ps['Identity'] = $identity[$k] }
        }
        & $saveState
        $raw = Get-RawMirrorConfig -Path $ConfigPath
        if ($raw.ContainsKey('Pairs')) {
            $raw['Pairs'] = @(foreach ($p in @($raw['Pairs'])) {
                    if ($null -eq $p) { continue }
                    $c = @{} + $p
                    foreach ($rw in @($plan.Rewrites)) { if ([string]$p['Name'] -ceq [string]$rw.Name) { $c['Remote'] = [string]$rw.New } }
                    $c
                })
        }
        $raw['Layout'] = 'tree'
        $errs = @(Save-MirrorConfig -Path $ConfigPath -Config $raw)
        if ($errs.Count -gt 0) {
            $msg = 'PikPak was reorganised, but the new settings could not be saved, so nothing syncs yet: {0}' -f (@($errs | ForEach-Object { [string]$_ }) -join ' ')
            & $note $msg
            return (& $out $false $msg)
        }
        $state.Migration = $null
        Save-MirrorState -StateDir $cfg.StateDir -State $state
        & $note 'finished: the config is on the tree layout'
        return (& $out $true 'PikPak has been reorganised for the new folder tree.')
    }
    catch {
        & $note ('stopped: ' + $_.Exception.Message)
        return (& $out $false (ConvertTo-MigrationMessage -Message $_.Exception.Message -LogFile $LogFile))
    }
    finally { Exit-MirrorLock $lock }
}
