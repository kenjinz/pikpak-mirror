BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')

    function script:Test-HasPair {
        param([string[]]$Args_, [string]$Flag, [string]$Value)
        for ($i = 0; $i -lt $Args_.Count - 1; $i++) {
            if ($Args_[$i] -ceq $Flag -and $Args_[$i + 1] -ceq $Value) { return $true }
        }
        return $false
    }

    $script:cfg = @{
        Remote           = 'pikpak'
        PrivateRemote    = 'private'
        MirrorRoot       = 'PC-Mirror'
        HoldingRoot      = 'PC-Holding'
        LocalHolding     = 'D:\.pikpak-holding'
        StateDir         = 'C:\State\PikPakMirror'
        MaxDeletePercent = 10
    }
    $script:pair = @{ Name = 'Music'; Local = 'D:\Music'; Remote = 'D/Music'; Priority = 2 }
    $script:cfg.Pairs = @($script:pair)
    $script:cfg.PrivatePaths = @(@{ Path = 'D:\Photos'; Name = 'Photos' })
    $script:folder = @(Get-SyncFolders -Config $script:cfg | Where-Object { $_.Kind -eq 'pair' })[0]
    $script:date = [datetime]'2026-10-24'
    $script:log = 'C:\logs\run.log'

    function script:Get-ArgValue {
        param([string[]]$A, [string]$Name)
        $i = [array]::IndexOf($A, $Name)
        if ($i -ge 0) { $A[$i + 1] }
    }
}

Describe 'New-BisyncArgs' {
    BeforeEach {
        $script:a = @(New-BisyncArgs -Config $script:cfg -Folder $script:folder -FiltersFile 'C:\State\filters\Music.txt' -Date $script:date -BudgetBytes 8589934592 -LogFile $script:log)
    }

    It 'starts with bisync and the two roots' {
        $script:a[0..2] | Should -Be @('bisync', 'D:\Music', 'pikpak:PC-Mirror/D/Music')
    }

    It 'contains the core flag/value pairs' {
        $pairs = @(
            @('--compare', 'size,modtime'), @('--conflict-resolve', 'path1'), @('--conflict-loser', 'num'),
            @('--max-delete', '10'),
            @('--backup-dir1', 'D:\.pikpak-holding\2026-10-24\Music'),
            @('--backup-dir2', 'pikpak:PC-Holding/2026-10-24/Music'),
            @('--max-transfer', '8589934592B'), @('--cutoff-mode', 'cautious'),
            @('--filters-file', 'C:\State\filters\Music.txt'),
            @('--workdir', 'C:\State\PikPakMirror\bisync'),
            @('--max-lock', '2h'),
            @('--stats-log-level', 'NOTICE'), @('--stats', '2s'),
            @('--log-file', 'C:\logs\run.log')
        )
        foreach ($p in $pairs) {
            (Test-HasPair -Args_ $script:a -Flag $p[0] -Value $p[1]) | Should -BeTrue -Because "$($p[0]) $($p[1])"
        }
    }

    It 'contains the safety switches' {
        foreach ($f in '--check-access', '--resilient', '--recover', '--use-json-log') { $script:a | Should -Contain $f }
    }

    It 'omits checksum, resync and force by default' {
        foreach ($f in '--checksum', '--resync', '--force') { $script:a | Should -Not -Contain $f }
    }

    It 'adds --resync and --force on request' {
        $r = @(New-BisyncArgs -Config $script:cfg -Folder $script:folder -FiltersFile 'f' -Date $script:date -BudgetBytes 1 -LogFile $script:log -Resync)
        $r | Should -Contain '--resync'
        $r | Should -Not -Contain '--force'
        $f = @(New-BisyncArgs -Config $script:cfg -Folder $script:folder -FiltersFile 'f' -Date $script:date -BudgetBytes 1 -LogFile $script:log -Force)
        $f | Should -Contain '--force'
        $f | Should -Not -Contain '--resync'
    }

    It 'adds exclude-if-present .pikpak-encrypted.json for synced folders, .pikpak-sync.json for encrypted ones' {
        # A moved-in encrypted folder (it carries .pikpak-encrypted.json) never reaches the plain remote.
        (Test-HasPair -Args_ $script:a -Flag '--exclude-if-present' -Value '.pikpak-encrypted.json') | Should -BeTrue
        @($script:a | Where-Object { $_ -ceq '--exclude-if-present' }).Count | Should -Be 1
        $f = @(Get-SyncFolders -Config $script:cfg | Where-Object { $_.Kind -eq 'private' })[0]
        $e = @(New-BisyncArgs -Config $script:cfg -Folder $f -FiltersFile 'f.txt' -Date $script:date -BudgetBytes 1 -LogFile 'l.log' -Resync)
        # A set-up synced folder moved into an encrypted one (it carries .pikpak-sync.json) is never uploaded encrypted.
        (Test-HasPair -Args_ $e -Flag '--exclude-if-present' -Value '.pikpak-sync.json') | Should -BeTrue
        @($e | Where-Object { $_ -ceq '--exclude-if-present' }).Count | Should -Be 1
    }

    It 'also excludes by the encrypted marker name (EncryptedMarker) for a synced folder, never for an encrypted one' {
        # PikPak stores an encrypted folder's .pikpak-encrypted.json under its encrypted name: a stale encrypted copy
        # in a synced folder's place is only left out by that name.
        $g = @{} + $script:folder; $g.EncryptedMarker = 'encmarker123'
        $a = @(New-BisyncArgs -Config $script:cfg -Folder $g -FiltersFile 'f.txt' -Date $script:date -BudgetBytes 1 -LogFile 'l.log')
        (Test-HasPair -Args_ $a -Flag '--exclude-if-present' -Value '.pikpak-encrypted.json') | Should -BeTrue
        (Test-HasPair -Args_ $a -Flag '--exclude-if-present' -Value 'encmarker123') | Should -BeTrue
        @($a | Where-Object { $_ -ceq '--exclude-if-present' }).Count | Should -Be 2
        $f = @{} + @(Get-SyncFolders -Config $script:cfg | Where-Object { $_.Kind -eq 'private' })[0]
        $f.EncryptedMarker = 'encmarker123'
        $e = @(New-BisyncArgs -Config $script:cfg -Folder $f -FiltersFile 'f.txt' -Date $script:date -BudgetBytes 1 -LogFile 'l.log')
        $e | Should -Not -Contain 'encmarker123'
    }

    It 'Get-RegionFilterArgs returns the check file rules and the --exclude-if-present pairs, and New-BisyncArgs adds them' {
        $top = @('--filter', '+ /RCLONE_TEST', '--filter', '- RCLONE_TEST')
        $g = @{} + $script:folder; $g.EncryptedMarker = 'encmarker123'
        $f = @(Get-SyncFolders -Config $script:cfg | Where-Object { $_.Kind -eq 'private' })[0]
        $cases = @(
            @{ Folder = $script:folder; Expected = $top + @('--exclude-if-present', '.pikpak-encrypted.json') }
            @{ Folder = $g; Expected = $top + @('--exclude-if-present', '.pikpak-encrypted.json', '--exclude-if-present', 'encmarker123') }
            @{ Folder = $f; Expected = $top + @('--exclude-if-present', '.pikpak-sync.json') }
        )
        foreach ($c in $cases) {
            $got = @(Get-RegionFilterArgs -Folder $c.Folder)
            $got.Count | Should -Be $c.Expected.Count
            for ($i = 0; $i -lt $got.Count; $i++) { $got[$i] | Should -BeExactly $c.Expected[$i] -Because "argument $i" }
            $a = @(New-BisyncArgs -Config $script:cfg -Folder $c.Folder -FiltersFile 'f.txt' -Date $script:date -BudgetBytes 1 -LogFile 'l.log')
            # one contiguous run, in this order (the first matching rule wins in rclone)
            ($a -join [char]10).Contains($c.Expected -join [char]10) | Should -BeTrue -Because ($a -join ' ')
            @($a | Where-Object { $_ -ceq '--filter' }).Count | Should -Be 2
        }
    }

    It 'never passes --bwlimit, whatever an old BwLimit says (<Kind>)' -TestCases @(
        @{ Kind = 'pair' }
        @{ Kind = 'private' }
    ) {
        $folder = @(Get-SyncFolders -Config $script:cfg | Where-Object { $_.Kind -eq $Kind })[0]
        $build = {
            param($Config)
            @(New-BisyncArgs -Config $Config -Folder $folder -FiltersFile 'f.txt' -Date $script:date -BudgetBytes 1 -LogFile 'l.log')
        }
        $absent = @(& $build (@{} + $script:cfg))
        $absent | Should -Not -Contain '--bwlimit'
        foreach ($value in '', 'off', '18:00,2M:off 23:00,off', '1M') {
            $config = @{} + $script:cfg
            $config.BwLimit = $value
            $a = @(& $build $config)
            $a | Should -Not -Contain '--bwlimit' -Because "BwLimit '$value'"
            ($a -join [char]10) | Should -BeExactly ($absent -join [char]10) -Because "BwLimit '$value'"
        }
    }
}

Describe 'New-BisyncArgs for an encrypted folder' {
    It 'builds bisync arguments for an encrypted folder' {
        $f = @(Get-SyncFolders -Config $script:cfg | Where-Object { $_.Kind -eq 'private' })[0]   # entry Name 'Photos', Path D:\Photos
        $a = @(New-BisyncArgs -Config $script:cfg -Folder $f -FiltersFile 'f.txt' -Date ([datetime]'2026-11-15') -BudgetBytes 1 -LogFile 'l.log')
        $a[0..2] | Should -Be @('bisync', 'D:\Photos', "private,remote='pikpak:PC-Mirror/D':Photos")
        (Get-ArgValue $a '--backup-dir1') | Should -Be (Join-Path $script:cfg.LocalHolding '2026-11-15\_private\Photos')
        # an encrypted folder has no PikPak holding: no --backup-dir2
        $a | Should -Not -Contain '--backup-dir2'
        # nothing of an encrypted folder may point at the plain remote directly (only through the crypt remote)
        foreach ($x in $a) { $x | Should -Not -BeLike 'pikpak:*' }
    }

    It 'uses the same flags as a synced folder, only the paths differ' {
        # (apart from the --exclude-if-present marker: .pikpak-encrypted.json for the synced folder, .pikpak-sync.json for
        # the encrypted one)
        $f = @(Get-SyncFolders -Config $script:cfg | Where-Object { $_.Kind -eq 'private' })[0]
        $a = @(New-BisyncArgs -Config $script:cfg -Folder $f -FiltersFile 'f.txt' -Date $script:date -BudgetBytes 1 -LogFile 'l.log' -Resync)
        $b = @(New-BisyncArgs -Config $script:cfg -Folder $script:folder -FiltersFile 'f.txt' -Date $script:date -BudgetBytes 1 -LogFile 'l.log' -Resync)
        $a = @($a | Where-Object { $_ -cne '--exclude-if-present' -and $_ -cne '.pikpak-sync.json' })
        $b = @($b | Where-Object { $_ -cne '--exclude-if-present' -and $_ -cne '.pikpak-encrypted.json' })
        # (and the synced folder's --backup-dir2: an encrypted folder has no PikPak holding)
        $i = [array]::IndexOf($b, '--backup-dir2'); $b = @($b[0..($i - 1)] + $b[($i + 2)..($b.Count - 1)])
        $a.Count | Should -Be $b.Count
        @($a | Where-Object { $_.StartsWith('--') }) | Should -Be @($b | Where-Object { $_.StartsWith('--') })
    }
}

Describe 'New-BisyncArgs holding by region kind' {
    It 'gives a pair region its PikPak holding and a private region none, both keep the local holding' {
        $day = '2026-11-15'
        $pa = @(New-BisyncArgs -Config $script:cfg -Folder $script:folder -FiltersFile 'f.txt' -Date ([datetime]$day) -BudgetBytes 1 -LogFile 'l.log')
        (Get-ArgValue $pa '--backup-dir2') | Should -BeExactly "pikpak:PC-Holding/$day/Music"
        (Get-ArgValue $pa '--backup-dir1') | Should -Not -BeNullOrEmpty
        (Test-HasPair -Args_ $pa -Flag '--exclude-if-present' -Value '.pikpak-encrypted.json') | Should -BeTrue
        $f = @(Get-SyncFolders -Config $script:cfg | Where-Object { $_.Kind -eq 'private' })[0]
        $ea = @(New-BisyncArgs -Config $script:cfg -Folder $f -FiltersFile 'f.txt' -Date ([datetime]$day) -BudgetBytes 1 -LogFile 'l.log')
        $ea | Should -Not -Contain '--backup-dir2'
        (Get-ArgValue $ea '--backup-dir1') | Should -Not -BeNullOrEmpty
        $ea[2] | Should -BeExactly ([string]$f.RemotePath)
        # even a folder that names a holding root loses --backup-dir2 once its HoldRemote is $null
        $g = @{} + $script:folder; $g.HoldRemote = $null
        @(New-BisyncArgs -Config $script:cfg -Folder $g -FiltersFile 'f.txt' -Date ([datetime]$day) -BudgetBytes 1 -LogFile 'l.log') | Should -Not -Contain '--backup-dir2'
    }
}

Describe 'New-BisyncArgs keeps a pair unchanged' {
    It 'keeps a pair''s arguments exactly as before' {
        # The literal list of a pair's arguments. A changed filters FILE would force a resync of the live pairs; these
        # flags (--filter included) are not part of that file, so rclone takes them on a normal run.
        $a = @(New-BisyncArgs -Config $script:cfg -Folder $script:folder -FiltersFile 'C:\State\filters\Music.txt' -Date $script:date -BudgetBytes 8589934592 -LogFile $script:log -Resync)
        $expected = @(
            'bisync', 'D:\Music', 'pikpak:PC-Mirror/D/Music',
            '--compare', 'size,modtime', '--conflict-resolve', 'path1', '--conflict-loser', 'num', '--max-delete', '10',
            '--backup-dir1', 'D:\.pikpak-holding\2026-10-24\Music', '--backup-dir2', 'pikpak:PC-Holding/2026-10-24/Music',
            '--max-transfer', '8589934592B', '--cutoff-mode', 'cautious',
            '--filters-file', 'C:\State\filters\Music.txt', '--ignore-case', '--workdir', 'C:\State\PikPakMirror\bisync',
            '--max-lock', '2h', '--check-access', '--resilient', '--recover', '--use-json-log', '--stats', '2s',
            '--stats-log-level', 'NOTICE', '--log-level', 'INFO', '--log-file', 'C:\logs\run.log',
            # Only the check file at the top of the folder counts; ones left in subfolders are ignored.
            '--filter', '+ /RCLONE_TEST', '--filter', '- RCLONE_TEST',
            # Added on purpose for every synced folder (a pair's identity now hashes its RemotePath, see Get-FolderIdentity).
            '--exclude-if-present', '.pikpak-encrypted.json', '--resync')
        $a.Count | Should -Be $expected.Count
        for ($i = 0; $i -lt $expected.Count; $i++) { $a[$i] | Should -BeExactly $expected[$i] -Because "argument $i" }
    }
}

Describe 'the listings of a region use the same filter flags as its sync' {
    BeforeEach {
        $script:calls = New-Object System.Collections.Generic.List[object]
        Mock Invoke-RcloneOutput {
            $script:calls.Add([string[]]$Arguments)
            $out = @()
            if ($Arguments[0] -eq 'lsjson') { $out = @('[]') }
            [pscustomobject]@{ ExitCode = 0; Output = [string[]]$out; TimedOut = $false }
        }
    }

    It 'the guarded resync listing and the inventory pass Get-RegionFilterArgs (<Kind>)' -TestCases @(
        @{ Kind = 'pair'; Marker = '.pikpak-encrypted.json' }
        @{ Kind = 'private'; Marker = '.pikpak-sync.json' }
    ) {
        $folder = @(Get-SyncFolders -Config $script:cfg | Where-Object { $_.Kind -eq $Kind })[0]
        $wanted = @('--filter', '+ /RCLONE_TEST', '--filter', '- RCLONE_TEST', '--exclude-if-present', $Marker) -join [char]10
        $null = Get-GuardedResyncListing -Path $folder.Local -Folder $folder -FilterFile 'f.txt'
        $null = Get-RegionInventory -Config $script:cfg -Region $folder -FilterPath 'f.txt' -TimeoutSeconds 10
        $script:calls.Count | Should -Be 2
        @($script:calls | ForEach-Object { $_[0] }) | Should -Be @('lsjson', 'lsf')
        foreach ($c in $script:calls) {
            ($c -join [char]10).Contains($wanted) | Should -BeTrue -Because ($c -join ' ')
        }
    }
}

Describe 'Get-BisyncMaxDelete' {
    BeforeAll {
        function script:New-ListingCase {
            # A config with its own StateDir and a folder of it; -Names writes that folder's bisync listing of path1
            # as rclone writes it (a '#' header line, then one '-' line per file).
            param([string]$Kind = 'pair', [int]$Percent = 10, [AllowNull()][string[]]$Names, [string]$Suffix = '.path1.lst')
            $config = @{} + $script:cfg
            $config.StateDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $config.MaxDeletePercent = $Percent
            $folder = @(Get-SyncFolders -Config $config | Where-Object { $_.Kind -eq $Kind })[0]
            $work = Join-Path $config.StateDir 'bisync'
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            if ($Names) {
                $lines = @('# bisync listing v1 from 2026-01-01T03:00:00.000000000+0000')
                $lines += @($Names | ForEach-Object { '-        4 - - 2026-01-01T03:00:00.000000000+0000 "' + $_ + '"' })
                $file = Join-Path $work ((Get-FolderSessionName -Config $config -Folder $folder) + $Suffix)
                [IO.File]::WriteAllText($file, (($lines -join "`n") + "`n"))
            }
            @{ Config = $config; Folder = $folder }
        }

        function script:New-Names {
            # RCLONE_TEST at the top, -Nested check files in subfolders, ordinary files up to -Total.
            param([int]$Nested, [int]$Total)
            'RCLONE_TEST'
            for ($i = 1; $i -le $Nested; $i++) { "Sub$i/RCLONE_TEST" }
            for ($i = 1; $i -le ($Total - $Nested - 1); $i++) { "file$i.txt" }
        }
    }

    It 'is the setting, as text, when the folder has no listing' {
        $c = New-ListingCase
        $got = Get-BisyncMaxDelete -Config $c.Config -Folder $c.Folder
        $got | Should -BeOfType [string]
        $got | Should -BeExactly '10'
    }

    It 'is the setting when the listing has no check file in a subfolder' {
        $c = New-ListingCase -Names @(New-Names -Nested 0 -Total 10)
        Get-BisyncMaxDelete -Config $c.Config -Folder $c.Folder | Should -BeExactly '10'
    }

    It 'adds the share of nested check files, rounded down (<Nested> of <Total> at <Percent>% gives <Expected>)' -TestCases @(
        @{ Nested = 3; Total = 10; Percent = 10; Expected = '40' }
        @{ Nested = 3; Total = 17; Percent = 10; Expected = '27' }
        @{ Nested = 3; Total = 10; Percent = 95; Expected = '100' }
    ) {
        $c = New-ListingCase -Percent $Percent -Names @(New-Names -Nested $Nested -Total $Total)
        Get-BisyncMaxDelete -Config $c.Config -Folder $c.Folder | Should -BeExactly $Expected
    }

    It 'reads the .path1.lst-old listing when the current one is missing' {
        $c = New-ListingCase -Names @(New-Names -Nested 3 -Total 10) -Suffix '.path1.lst-old'
        Get-BisyncMaxDelete -Config $c.Config -Folder $c.Folder | Should -BeExactly '40'
    }

    It 'finds the listing of an encrypted folder' {
        $c = New-ListingCase -Kind 'private' -Names @(New-Names -Nested 3 -Total 10)
        Get-BisyncMaxDelete -Config $c.Config -Folder $c.Folder | Should -BeExactly '40'
    }

    It 'counts only files named RCLONE_TEST below the top, in any casing' {
        $other = @('RCLONE_TEST', 'a/MY_RCLONE_TEST', 'a/RCLONE_TEST/inner', 'RCLONE_TEST.bak', 'a/RCLONE_TEST.txt')
        $c = New-ListingCase -Names ($other + @('f1', 'f2', 'f3', 'f4', 'f5'))
        Get-BisyncMaxDelete -Config $c.Config -Folder $c.Folder | Should -BeExactly '10'
        # one of ten is a nested check file
        $c = New-ListingCase -Names ($other + @('C/rclone_test', 'f1', 'f2', 'f3', 'f4'))
        Get-BisyncMaxDelete -Config $c.Config -Folder $c.Folder | Should -BeExactly '20'
    }

    It 'is what New-BisyncArgs passes as --max-delete' {
        $c = New-ListingCase -Names @(New-Names -Nested 3 -Total 10)
        $a = @(New-BisyncArgs -Config $c.Config -Folder $c.Folder -FiltersFile 'f.txt' -Date $script:date -BudgetBytes 1 -LogFile 'l.log')
        (Get-ArgValue $a '--max-delete') | Should -BeExactly '40'
    }
}

Describe 'one-way private sync is gone' {
    It 'New-PrivateSyncArgs no longer exists' {
        Get-Command New-PrivateSyncArgs -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
}

Describe 'New-PruneArgs' {
    It 'builds a delete that keeps the last Days holding-date folders (by folder name, not file age)' {
        $a = @(New-PruneArgs -Target 'pikpak:PC-Holding' -Now ([datetime]'2026-10-24T13:45:10') -Days 30 -LogFile $script:log)
        $a[0..1] | Should -Be @('delete', 'pikpak:PC-Holding')
        $a | Should -Not -Contain '--min-age'
        $a | Should -Contain '--rmdirs'
        (Test-HasPair -Args_ $a -Flag '--log-file' -Value 'C:\logs\run.log') | Should -BeTrue
        $i = [array]::IndexOf($a, '--exclude')
        $i | Should -BeGreaterThan 1
        $ex = $a[$i + 1]
        $ex | Should -BeLike '/{2026-10-24,2026-10-23,*}/**'
        $dates = $ex.Substring(2, $ex.Length - 2 - 4).Split(',')
        $dates.Count | Should -Be 30
        $dates[0] | Should -Be '2026-10-24'
        $dates[29] | Should -Be '2026-09-25'
        @([array]::FindAll($a, [Predicate[string]] { param($x) $x -eq '--exclude' })).Count | Should -Be 1
    }

    It 'keeps exactly one date folder when Days is 1' {
        $a = @(New-PruneArgs -Target 'D:\.pikpak-holding' -Now ([datetime]'2026-01-01T00:10:00') -Days 1 -LogFile $script:log)
        $a[[array]::IndexOf($a, '--exclude') + 1] | Should -Be '/{2026-01-01}/**'
    }

    It 'refuses a bare remote root, a drive root, an empty target or Days below 1' {
        $n = [datetime]'2026-10-24'
        foreach ($t in @('pikpak:', 'private:', 'D:', 'D:\', 'd:\', '', '   ')) {
            { New-PruneArgs -Target $t -Now $n -Days 30 -LogFile $script:log } | Should -Throw '*prune*' -Because "target '$t'"
        }
        { New-PruneArgs -Target 'pikpak:PC-Holding' -Now $n -Days 0 -LogFile $script:log } | Should -Throw '*at least 1*'
        { New-PruneArgs -Target 'pikpak:PC-Holding' -Now $n -Days -5 -LogFile $script:log } | Should -Throw '*at least 1*'
    }
}

Describe 'New-PurgeArgs' {
    It 'builds a purge of exactly the target with a log file' {
        $a = @(New-PurgeArgs -Target 'pikpak:PC-Mirror/D/Docs' -LogFile $script:log)
        $a | Should -Be @('purge', 'pikpak:PC-Mirror/D/Docs', '--log-level', 'INFO', '--log-file', 'C:\logs\run.log')
    }

    It 'refuses an empty target, a remote root, a local path or an unusual segment' {
        $bad = @('', '   ', 'pikpak:', 'private:', 'pikpak:/', 'pikpak://', 'pikpak: / ', 'D:\', 'D:\Docs', 'C:', 'Docs', ':Docs',
            'pikpak:/PC-Mirror/D', 'pikpak:PC-Mirror//D', 'pikpak:PC-Mirror/D/', 'pikpak:PC-Mirror/../D', 'pikpak:PC-Mirror/./D',
            'pikpak:PC-Mirror/ /D', 'pikpak:PC-Mirror/D/ Docs', 'pikpak:PC-Mirror\D')
        foreach ($t in $bad) {
            { New-PurgeArgs -Target $t -LogFile $script:log } | Should -Throw '*refusing to purge*' -Because "target '$t'"
        }
    }

    It 'purge and prune refuse an override remote and keep refusing roots' {
        $over = "private,remote='pikpak:PC-Mirror/D':X"
        { New-PurgeArgs -Target $over -LogFile $script:log } | Should -Throw ('refusing to purge through a remote override: ' + $over)
        { New-PruneArgs -Target $over -Now $script:date -Days 30 -LogFile $script:log } | Should -Throw ('refusing to prune through a remote override: ' + $over)
        # a quote or a comma in the remote part is an override too
        { New-PurgeArgs -Target "pik'pak:PC-Mirror/D" -LogFile $script:log } | Should -Throw '*through a remote override*'
        { New-PurgeArgs -Target 'pikpak,x=1:PC-Mirror/D' -LogFile $script:log } | Should -Throw '*through a remote override*'
        { New-PruneArgs -Target 'pikpak,x=1:PC-Holding' -Now $script:date -Days 30 -LogFile $script:log } | Should -Throw '*through a remote override*'
        # an override whose path is empty is a root as well
        { New-PurgeArgs -Target "private,remote='pikpak:PC-Mirror/D':" -LogFile $script:log } | Should -Throw '*refusing to purge*'
        foreach ($t in @('pikpak:', 'private:', 'D:', 'D:\Docs', 'Docs', ':Docs', 'pikpak:/')) {
            { New-PurgeArgs -Target $t -LogFile $script:log } | Should -Throw '*refusing to purge*' -Because "target '$t'"
        }
        foreach ($t in @('pikpak:', 'private:', 'D:', 'D:')) {
            { New-PruneArgs -Target $t -Now $script:date -Days 30 -LogFile $script:log } | Should -Throw '*prune*' -Because "target '$t'"
        }
        # still fine: the plain remote, a local holding folder
        @(New-PurgeArgs -Target 'pikpak:PC-Mirror/D/Docs' -LogFile $script:log)[1] | Should -BeExactly 'pikpak:PC-Mirror/D/Docs'
        @(New-PruneArgs -Target 'D:\.pikpak-holding' -Now $script:date -Days 30 -LogFile $script:log)[1] | Should -BeExactly 'D:\.pikpak-holding'
    }

    It 'accepts a folder with spaces and dots in its name and a remote name with a space' {
        @(New-PurgeArgs -Target 'Pikpak remote:PC-Mirror/H/New folder/a.b' -LogFile $script:log)[1] | Should -BeExactly 'Pikpak remote:PC-Mirror/H/New folder/a.b'
        @(New-PurgeArgs -Target 'private:Docs (2)' -LogFile $script:log)[1] | Should -BeExactly 'private:Docs (2)'
    }
}

Describe 'I7: --log-level INFO on every logged builder' {
    It '<Name> logs at INFO' -TestCases @(
        @{ Name = 'bisync'; Build = { New-BisyncArgs -Config $script:cfg -Folder $script:folder -FiltersFile 'f' -Date $script:date -BudgetBytes 1 -LogFile $script:log } }
        @{ Name = 'prune'; Build = { New-PruneArgs -Target 'pikpak:PC-Holding' -Now $script:date -Days 30 -LogFile $script:log } }
        @{ Name = 'purge'; Build = { New-PurgeArgs -Target 'pikpak:PC-Mirror/D/Docs' -LogFile $script:log } }
    ) {
        param($Name, $Build)
        $a = @(& $Build)
        (Test-HasPair -Args_ $a -Flag '--log-level' -Value 'INFO') | Should -BeTrue
        (Test-HasPair -Args_ $a -Flag '--log-file' -Value $script:log) | Should -BeTrue
    }
}

Describe 'Split-RemoteSpec' {
    It 'splits a plain remote path' {
        $r = Split-RemoteSpec -Path 'pikpak:PC-Mirror/D/x'
        $r.Remote | Should -Be 'pikpak'; $r.Path | Should -Be 'PC-Mirror/D/x'
    }
    It 'ignores colons inside a quoted override' {
        $r = Split-RemoteSpec -Path "private,remote='pikpak:PC-Mirror/D':Private"
        $r.Remote | Should -Be "private,remote='pikpak:PC-Mirror/D'"; $r.Path | Should -Be 'Private'
    }
    It 'handles a doubled quote inside the override' {
        $r = Split-RemoteSpec -Path "private,remote='pikpak:PC-Mirror/D/Bob''s':A"
        $r.Path | Should -Be 'A'
    }
    It 'throws on a local path' { { Split-RemoteSpec -Path 'D' } | Should -Throw '*not a remote path*' }
    It 'throws when the remote is empty' { { Split-RemoteSpec -Path ':x' } | Should -Throw '*not a remote path*' }
    It 'quotes and doubles single quotes' { ConvertTo-RcloneQuoted -Value "D/Bob's" | Should -Be "'D/Bob''s'" }
}

Describe 'Join-RemoteChild' {
    It 'appends under an override' {
        Join-RemoteChild -Base "private,remote='pikpak:PC-Mirror/D':Private" -Parts @('RCLONE_TEST') |
            Should -Be "private,remote='pikpak:PC-Mirror/D':Private/RCLONE_TEST"
    }
    It 'appends under a plain remote' {
        Join-RemoteChild -Base 'pikpak:PC-Holding' -Parts @('2026-10-24', 'Music') |
            Should -Be 'pikpak:PC-Holding/2026-10-24/Music'
    }
}
