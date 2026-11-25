# One-time migration from the old layout (a pair's free-form Remote, encrypted folders under PC-Private) to the
# mirror tree layout. This file holds the planner only: it reads (rclone config show, lsf, lsjson, crypt name
# computation) and never writes to PikPak or to the config. Windows PowerShell 5.1 compatible.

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
    param([Parameter(Mandatory)][string]$PrivateRemote)
    $r = Invoke-RcloneOutput -Arguments @('config', 'show', $PrivateRemote)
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
    $base = Get-MigrationCryptBase -PrivateRemote $privRemote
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
        $ls = Invoke-RcloneOutput -Arguments @('lsf', '--dirs-only', ($privRemote + ':'))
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
        if ($want.Count -gt 0) { $enc = ConvertTo-EncryptedNames -Config $tree -Names $want.ToArray() }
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
        $lj = Invoke-RcloneOutput -Arguments @('lsjson', '-R', '--files-only', ($privRemote + ':_holding'))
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
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Place, [string]$LogFile)

    $args2 = @('size', $Place, '--json')
    if (-not [string]::IsNullOrWhiteSpace($LogFile)) { $args2 += @('--log-level', 'INFO', '--log-file', $LogFile) }
    $r = Invoke-RcloneOutput -Arguments $args2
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
