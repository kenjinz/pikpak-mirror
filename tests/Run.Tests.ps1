BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
    # No test of this file may read the user's rclone config (it holds a live account): an rclone call that is not
    # mocked (cryptdecode for encrypted names, say) reads an empty throwaway config in $TestDrive instead. Every
    # RCLONE_CONFIG* variable is saved here and put back in AfterAll.
    $script:SavedRcloneEnv = @{}
    foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_CONFIG*' })) {
        $script:SavedRcloneEnv[$v.Name] = $v.Value
        Remove-Item -LiteralPath ('Env:' + $v.Name)
    }
    $script:ThrowawayRcloneConf = Join-Path $TestDrive 'isolated-rclone.conf'
    [IO.File]::WriteAllText($script:ThrowawayRcloneConf, '')
    $env:RCLONE_CONFIG = $script:ThrowawayRcloneConf

    $script:Now = [datetime]'2026-10-24T13:45:10'
    $script:GB = [long]1073741824

    function New-TestRoot {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $root
    }

    function New-TestConfig {
        # Builds a config whose every local path lives under $Root. Pairs: @{Name;Priority;Create}.
        param([string]$Root, [object[]]$Pairs = @(@{ Name = 'Alpha'; Priority = 1 }), [object[]]$PrivatePaths = @())
        $watch = Join-Path $Root 'watch'
        New-Item -ItemType Directory -Path $watch -Force | Out-Null
        $global = Join-Path $Root 'filters.txt'
        [IO.File]::WriteAllLines($global, [string[]]@('# global', '- Thumbs.db'), (New-Object Text.UTF8Encoding $false))
        $pairList = @()
        foreach ($p in $Pairs) {
            $dir = $p.Name
            if ($p.ContainsKey('Dir')) { $dir = $p.Dir }
            $local = Join-Path $watch $dir
            if ($p.ContainsKey('Create') -and -not $p.Create) { } else { New-Item -ItemType Directory -Path $local -Force | Out-Null }
            $entry = @{ Name = $p.Name; Local = $local; Remote = (Get-PlainPlace -Path $local); Priority = $p.Priority }
            if ($p.ContainsKey('Id')) { $entry.Id = $p.Id }
            if ($p.ContainsKey('Paused')) { $entry.Paused = $p.Paused }
            $pairList += $entry
        }
        @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            LocalHolding = (Join-Path $Root 'holding'); StateDir = (Join-Path $Root 'state')
            GlobalFiltersFile = $global
            HoldingDays = 30; MaxDeletePercent = 10; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
            StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'
            PrivatePaths = @($PrivatePaths); Pairs = $pairList; Layout = 'tree'
        }
    }

    function Get-TestPlace {
        # The PikPak place (RemotePath) of the configured folder whose StateKey is -Key.
        param($Config, [string]$Key)
        @(Get-SyncFolders -Config $Config | Where-Object { [string]$_.StateKey -ceq $Key })[0].RemotePath
    }

    function Set-Confirmed {
        param($Config, [scriptblock]$Mutate)
        $s = Get-MirrorState -StateDir $Config.StateDir
        $s.PrivateConfirmedHash = Get-PrivatePathsHash -Config $Config
        if ($Mutate) { & $Mutate $s }
        Save-MirrorState -StateDir $Config.StateDir -State $s
    }

    function Get-ArgValue {
        param([string[]]$A, [string]$Name)
        $i = [array]::IndexOf($A, $Name)
        if ($i -ge 0) { $A[$i + 1] }
    }

    function Clear-StopPause {
        # Lifts the "stopped by the budget today/this month" pause, so a test can look at a later same-day run.
        param($Config)
        $s = Get-MirrorState -StateDir $Config.StateDir
        $s.DayStopped = $null; $s.MonthStopped = $null
        Save-MirrorState -StateDir $Config.StateDir -State $s
    }

    function Get-NonSentinel { @($script:calls | Where-Object { $_[0] -ne 'copyto' }) }

    function Test-DirListing {
        # True for the region directory listing (Get-RegionDirectories): `rclone lsf -R --dirs-only ...`.
        param([string[]]$A)
        $A[0] -eq 'lsf' -and @($A) -contains '--dirs-only'
    }

    function Get-FakeDirListing {
        # What `rclone lsf -R --dirs-only --filter-from <f> [--exclude-if-present <n>] <dir>` lists, for the tests:
        # every directory under <dir> as 'a/b/', leaving out the filter file's '- /<rel>/**' excludes and folders
        # holding the --exclude-if-present file (with everything under them). Exit 3 when <dir> is missing.
        param([string[]]$A)
        $dir = $A[$A.Count - 1]
        if (-not [IO.Directory]::Exists($dir)) { return @{ ExitCode = 3; Output = [string[]]@() } }
        $filter = Get-ArgValue $A '--filter-from'
        $ex = New-Object System.Collections.Generic.List[string]
        if ($filter -and [IO.File]::Exists($filter)) {
            foreach ($l in [IO.File]::ReadAllLines($filter)) { if ($l -match '^- /(.+)/\*\*$') { $ex.Add($Matches[1].Replace('/', '\')) } }
        }
        $present = Get-ArgValue $A '--exclude-if-present'
        $out = New-Object System.Collections.Generic.List[string]
        $walk = $null
        $walk = {
            param($abs, $rel)
            foreach ($d in @([IO.Directory]::GetDirectories($abs) | Sort-Object)) {
                $name = [IO.Path]::GetFileName($d)
                $r = $name
                if ($rel) { $r = $rel + '\' + $name }
                if (@($ex | Where-Object { $_ -ieq $r }).Count -gt 0) { continue }
                if ($present -and [IO.File]::Exists([IO.Path]::Combine($d, $present))) { continue }
                $out.Add($r.Replace('\', '/') + '/')
                & $walk $d $r
            }
        }
        & $walk $dir ''
        @{ ExitCode = 0; Output = $out.ToArray() }
    }
}

AfterAll {
    Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
    if ($script:SavedRcloneEnv) {
        foreach ($k in @($script:SavedRcloneEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedRcloneEnv[$k] }
    }
}

Describe 'Invoke-MirrorRun' {
    # names cached from the mock's 'enc-<name>' answers must not reach the next Describe
    AfterEach { $script:TreeCryptCache = $null }
    BeforeEach {
        $script:calls = New-Object System.Collections.Generic.List[object]
        $script:toasts = New-Object System.Collections.Generic.List[string]
        $script:responder = $null
        $script:seq = New-Object System.Collections.Generic.List[string]
        Mock Invoke-Rclone {
            $script:calls.Add([string[]]$Arguments)
            $script:seq.Add([string]$Arguments[0])
            $r = $null
            if ($script:responder) { $r = & $script:responder ([string[]]$Arguments) }
            if ($null -eq $r) { $r = @{} }
            $exit = 0; $bytes = [long]0; $nr = $false; $el = $null; $bh = $false; $su = [string[]]@()
            if ($r.ContainsKey('ExitCode')) { $exit = $r.ExitCode }
            if ($r.ContainsKey('Bytes')) { $bytes = [long]$r.Bytes }
            if ($r.ContainsKey('NeedsResync')) { $nr = $r.NeedsResync }
            if ($r.ContainsKey('EmptyListing')) { $el = $r.EmptyListing }
            if ($r.ContainsKey('BudgetHit')) { $bh = $r.BudgetHit }
            if ($r.ContainsKey('StuckUploads')) { $su = [string[]]$r.StuckUploads }
            $tmd = $false
            if ($r.ContainsKey('TooManyDeletes')) { $tmd = $r.TooManyDeletes }
            [pscustomobject]@{ ExitCode = $exit; Bytes = $bytes; LogFile = (Get-ArgValue $Arguments '--log-file'); NeedsResync = $nr; EmptyListing = $el; BudgetHit = $bh; StuckUploads = $su; TooManyDeletes = $tmd }
        }
        Mock Send-MirrorToast { $script:toasts.Add($Message) }
        # rclone cat of a PikPak marker (catCalls): not found (exit 3) unless $script:catResponder says otherwise.
        # cryptdecode --reverse (encrypted names, cryptCalls) answers 'enc-<name>' for every name unless
        # $script:cryptResponder answers it. The process-wide name cache starts empty in every test.
        $script:TreeCryptCache = $null
        $script:catCalls = New-Object System.Collections.Generic.List[object]
        $script:cryptCalls = New-Object System.Collections.Generic.List[object]
        $script:catResponder = $null
        $script:cryptResponder = $null
        $script:dirCalls = New-Object System.Collections.Generic.List[object]
        $script:dirResponder = $null
        Mock Invoke-RcloneOutput {
            $r = $null
            if ($Arguments[0] -eq 'cryptdecode') {
                $script:cryptCalls.Add([string[]]$Arguments)
                if ($script:cryptResponder) { $r = & $script:cryptResponder ([string[]]$Arguments) }
                if ($null -eq $r) {
                    $i = [array]::IndexOf([string[]]$Arguments, '--')
                    $r = @{ ExitCode = 0; Output = [string[]]@($Arguments | Select-Object -Skip ($i + 1) | ForEach-Object { "$_`tenc-$_" }) }
                }
                return $r
            }
            if (Test-DirListing ([string[]]$Arguments)) {
                # the region directory listing of the PC folder (dirCalls): a fake of rclone's, unless
                # $script:dirResponder answers it
                $script:dirCalls.Add([string[]]$Arguments)
                if ($script:dirResponder) { $r = & $script:dirResponder ([string[]]$Arguments) }
                if ($null -eq $r) { $r = Get-FakeDirListing ([string[]]$Arguments) }
                return $r
            }
            $script:catCalls.Add([string[]]$Arguments)
            $script:seq.Add('out:' + [string]$Arguments[0])
            if ($script:catResponder) { $r = & $script:catResponder ([string[]]$Arguments) }
            if ($null -eq $r) { $r = @{ ExitCode = 3; Output = [string[]]@() } }
            $r
        }
    }

    It 'stops when private paths not confirmed (FullCoverage)' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $script:calls.Count | Should -Be 0
        ($script:toasts -join "`n") | Should -Match 'Confirm-PrivatePaths'
        @($r.Errors).Count | Should -BeGreaterThan 0
        ($r.CompletedRegionPass -is [bool]) | Should -BeTrue
        $r.CompletedRegionPass | Should -BeFalse
        $run = Get-RunStatus -StateDir $cfg.StateDir
        $run.Result | Should -Be 'failed'
        $run.Order.Count | Should -Be 0
    }

    It 'stops when Test-MirrorConfig reports errors' {
        $root = New-TestRoot
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 1 })
        $cfg.Pairs[1].Name = 'alpha'
        Set-Confirmed $cfg
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $script:calls.Count | Should -Be 0
        ($script:toasts -join "`n") | Should -Match 'Duplicate pair name'
        @($r.Errors).Count | Should -BeGreaterThan 0
    }

    It 'locked run returns Skipped locked' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $h = Enter-MirrorLock -StateDir $cfg.StateDir
        $snapshotFile = Join-Path $cfg.StateDir 'run-status.json'
        [IO.File]::WriteAllText($snapshotFile, 'owned by the first run')
        try {
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            [IO.File]::ReadAllText($snapshotFile) | Should -Be 'owned by the first run'
        } finally { Exit-MirrorLock -Handle $h }
        @($r.Skipped) | Should -Contain 'locked'
        $script:calls.Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $cfg.StateDir 'state.json') | Should -BeFalse
    }

    It 'publishes seeded-first live order, one current folder and completed outcomes through a cutoff' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(
            @{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 }, @{ Name = 'Gamma'; Priority = 3 })
        Set-Confirmed $cfg { param($s) $s.Pairs.Beta = @{ Seeded = $true; LastExit = 0; LastRun = '2026-10-23T17:00:00' } }
        $script:StatusDir = $cfg.StateDir
        $script:SeenRuns = New-Object System.Collections.Generic.List[object]
        $script:responder = {
            param($a)
            if ($a[0] -eq 'bisync') {
                $script:SeenRuns.Add((Get-RunStatus -StateDir $script:StatusDir))
                if ($script:SeenRuns.Count -eq 2) { return @{ ExitCode = 8; Bytes = 1024 } }
            }
        }
        $before = [datetime]::Now
        $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $script:SeenRuns.Count | Should -Be 2
        $first = $script:SeenRuns[0]; $second = $script:SeenRuns[1]
        $first.Phase | Should -Be 'syncing'
        $first.Order.Count | Should -Be 3
        $first.Current | Should -Be $first.Order[0]
        $first.Done.Count | Should -Be 0
        $second.Current | Should -Be $first.Order[1]
        $second.Done[$first.Order[0]] | Should -Be 'synced'
        $file = Join-Path $cfg.StateDir 'run-status.json'
        [IO.File]::ReadAllText($file) | Should -Not -Match 'Alpha|Beta|Gamma|watch'
        $finished = Get-RunStatus -StateDir $cfg.StateDir
        $finished.Result | Should -Be 'budget-stopped'
        $finished.Budget | Should -Be 'daily'
        $finished.Done[$first.Order[1]] | Should -Be 'budget-cut'
        $finished.Done.ContainsKey($first.Order[2]) | Should -BeFalse
        $s = Get-MirrorState -StateDir $cfg.StateDir
        $s.Pairs.Beta.LastOutcome | Should -Be 'synced'
        [datetime]$s.Pairs.Beta.LastSuccess | Should -BeGreaterOrEqual $before
        $s.Pairs.Alpha.LastOutcome | Should -Be 'budget-cut'
    }

    It 'retains the last known good legacy time when a repair fails or a later run hits its limit' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
        Set-Confirmed $cfg {
            param($s)
            $s.Pairs.Alpha = @{ Seeded = $true; LastExit = 0; LastRun = '2026-10-23T17:00:00' }
            $s.Pairs.Beta = @{ Seeded = $true; LastSuccess = '2026-10-23T18:00:00' }
        }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { return @{ ExitCode = 1 } } }
        $null = Invoke-MirrorRun -Config $cfg -Now $script:Now -OnlyFolders Alpha -Scope repair
        $failed = Get-RunStatus -StateDir $cfg.StateDir
        $failed.Scope | Should -Be 'repair'
        $failed.Result | Should -Be 'failed'
        $failed.Order.Count | Should -Be 1
        $s = Get-MirrorState -StateDir $cfg.StateDir
        $s.Pairs.Alpha.LastOutcome | Should -Be 'failed'
        [datetime]$s.Pairs.Alpha.LastSuccess | Should -Be ([datetime]'2026-10-23T17:00:00')
        [datetime]$s.Pairs.Beta.LastSuccess | Should -Be ([datetime]'2026-10-23T18:00:00')
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { return @{ ExitCode = 8 } } }
        $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $s = Get-MirrorState -StateDir $cfg.StateDir
        $s.Pairs.Alpha.LastOutcome | Should -Be 'budget-cut'
        [datetime]$s.Pairs.Alpha.LastSuccess | Should -Be ([datetime]'2026-10-23T17:00:00')
    }

    It 'records a later budget pause without reporting previous folder work again' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s) $s.DayStopped = Get-DayKey -Now $script:Now }
        $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $run = Get-RunStatus -StateDir $cfg.StateDir
        $run.Result | Should -Be 'day-paused'
        $run.Order.Count | Should -Be 0
        $run.Done.Count | Should -Be 0
    }

    It 'publishes a failure and releases the lock when the run throws during reconciliation' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        Mock Invoke-RunReconcile { throw 'fixture reconcile failure' }
        { Invoke-MirrorRun -Config $cfg -Now $script:Now } | Should -Throw '*fixture reconcile failure*'
        $run = Get-RunStatus -StateDir $cfg.StateDir
        $run.Phase | Should -Be 'done'
        $run.Result | Should -Be 'failed'
        $run.Done.Count | Should -Be 0
        $lock = Enter-MirrorLock -StateDir $cfg.StateDir
        try { $lock | Should -Not -BeNullOrEmpty }
        finally { Exit-MirrorLock -Handle $lock }
    }

    It 'syncs and saves per-folder success even when the snapshot cannot be written' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        $null = New-Item -ItemType Directory -Path (Join-Path $cfg.StateDir 'run-status.json')
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $r.Ran | Should -Contain 'Alpha'
        $r.Errors.Count | Should -Be 0
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs.Alpha.LastSuccess | Should -Not -BeNullOrEmpty
        Get-RunStatus -StateDir $cfg.StateDir | Should -BeNullOrEmpty
    }

    It 'clears stale bisync locks right after taking the lock' {
        Mock Clear-StaleBisyncLocks { @() }
        $cfg = New-TestConfig -Root (New-TestRoot)
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        Should -Invoke Clear-StaleBisyncLocks -Times 1 -Exactly
    }

    It 'does not clear bisync locks when another instance holds the lock' {
        Mock Clear-StaleBisyncLocks { @() }
        $cfg = New-TestConfig -Root (New-TestRoot)
        $h = Enter-MirrorLock -StateDir $cfg.StateDir
        try { Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null } finally { Exit-MirrorLock -Handle $h }
        Should -Invoke Clear-StaleBisyncLocks -Times 0 -Exactly
    }

    It 'runs private first then pairs by priority' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Zeta'; Priority = 2 }, @{ Name = 'Omega'; Priority = 1 }) `
            -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $seq = Get-NonSentinel
        $seq[0][0] | Should -Be 'bisync'
        $seq[0][1] | Should -Be $secret
        $seq[0][2] | Should -Be (Get-TestPlace $cfg 'private:Secret')
        $seq[1][0] | Should -Be 'bisync'
        $seq[1][1] | Should -Be $cfg.Pairs[1].Local
        $seq[2][0] | Should -Be 'bisync'
        $seq[2][1] | Should -Be $cfg.Pairs[0].Local
    }

    It 'first run uses resync and uploads the sentinel with copyto --ignore-existing' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $sentIdx = -1; $bisyncIdx = -1
        for ($i = 0; $i -lt $script:calls.Count; $i++) {
            if ($script:calls[$i][0] -eq 'copyto' -and $sentIdx -lt 0) { $sentIdx = $i }
            if ($script:calls[$i][0] -eq 'bisync' -and $bisyncIdx -lt 0) { $bisyncIdx = $i }
        }
        $sentIdx | Should -BeGreaterOrEqual 0
        $sentIdx | Should -BeLessThan $bisyncIdx
        $sent = [string[]]$script:calls[$sentIdx]
        $sent[1] | Should -Be (Join-Path $cfg.Pairs[0].Local 'RCLONE_TEST')
        $sent[2] | Should -Be ((Get-TestPlace $cfg 'Alpha') + '/RCLONE_TEST')
        $sent | Should -Contain '--ignore-existing'
        Get-ArgValue $sent '--log-file' | Should -Not -BeNullOrEmpty
        @($script:calls | Where-Object { $_[0] -eq 'touch' }).Count | Should -Be 0
        $script:calls[$bisyncIdx] | Should -Contain '--resync'
        Test-Path -LiteralPath (Join-Path $cfg.Pairs[0].Local 'RCLONE_TEST') | Should -BeTrue
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].Seeded | Should -BeTrue

        $script:calls.Clear()
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0] | Should -Not -Contain '--resync'
        @($script:calls | Where-Object { $_[0] -eq 'copyto' -or $_[0] -eq 'touch' }).Count | Should -Be 0
    }

    It 'a second unseeded run (remote sentinel already there) still reaches bisync' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        # first seed attempt is cut off by the transfer budget, so the pair stays unseeded
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 8 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].Seeded | Should -BeFalse

        $script:calls.Clear()
        $script:responder = $null   # sentinel copy succeeds (rclone skips the existing file, exit 0)
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(1) | Out-Null   # the budget stop paused the rest of the day
        $cmds = @($script:calls | ForEach-Object { $_[0] })
        $cmds | Should -Not -Contain 'touch'
        $s = @($script:calls | Where-Object { $_[0] -eq 'copyto' })
        $s.Count | Should -Be 1
        $s[0] | Should -Contain '--ignore-existing'
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0] | Should -Contain '--resync'
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].Seeded | Should -BeTrue
    }

    It 'exit 8 keeps pair unseeded and stops remaining pairs' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'First'; Priority = 1 }, @{ Name = 'Second'; Priority = 2 })
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 8; Bytes = 5000 } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0][1] | Should -Be $cfg.Pairs[0].Local
        $s = Get-MirrorState -StateDir $cfg.StateDir
        $s.Pairs['First'].Seeded | Should -BeFalse
        $s.Pairs['First'].LastExit | Should -Be 8
        $s.TransferredBytes | Should -Be 5000
        # Prunes still run after a budget stop (two areas: this config has no private folders).
        @($script:calls | Where-Object { $_[0] -eq 'delete' }).Count | Should -Be 2
        @($r.Errors).Count | Should -Be 0
    }

    It 'stops further transfers once the run budget is used up' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync' -and $a[2] -like 'private,*') { @{ ExitCode = 0; Bytes = 8 * 1073741824 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0][2] | Should -Be (Get-TestPlace $cfg 'private:Secret')
        @($script:calls | Where-Object { $_[0] -eq 'delete' }).Count | Should -Be 2
    }

    It 'passes the remaining run budget to later commands' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync' -and $a[2] -like 'private,*') { @{ ExitCode = 0; Bytes = 1000 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $sync = @($script:calls | Where-Object { $_[0] -eq 'bisync' -and $_[2] -like 'private,*' })[0]
        $bis = @($script:calls | Where-Object { $_[0] -eq 'bisync' -and $_[2] -notlike 'private,*' })[0]
        Get-ArgValue $sync '--max-transfer' | Should -Be ([string](8 * $script:GB) + 'B')
        Get-ArgValue $bis '--max-transfer' | Should -Be ([string](8 * $script:GB - 1000) + 'B')
    }

    It 'limits of 0 sync everything with no --max-transfer, also after a stop earlier today' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
        $cfg.DailyBudgetGB = 0; $cfg.MonthlyBudgetGB = 0
        Set-Confirmed $cfg { param($s) $s.DayStopped = Get-DayKey -Now $script:Now; $s.MonthStopped = Get-MonthKey -Now $script:Now }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 0; Bytes = 500 * 1073741824 } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Skipped) | Should -Not -Contain 'budget'
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -BeGreaterThan 1
        foreach ($c in $b) { $c | Should -Not -Contain '--max-transfer' }
    }

    It 'filter change forces resync and warns' {
        $root = New-TestRoot
        $cfg = New-TestConfig -Root $root
        $priv = Join-Path $cfg.Pairs[0].Local 'Hidden'
        New-Item -ItemType Directory -Path $priv -Force | Out-Null
        $cfg.PrivatePaths = @(@{ Path = $priv; Name = 'Hidden' })
        $script:cryptResponder = { param($a) @{ ExitCode = 0; Output = [string[]]@("Hidden `t enchid", ".pikpak-encrypted.json `t encmarker") } }
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = 'old'; LastExit = 0; LastRun = $null } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        # the pair's bisync (Hidden itself now also runs through bisync, as an encrypted folder, before it)
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' -and $_[2] -eq (Get-TestPlace $cfg 'Alpha') })
        $b.Count | Should -Be 1
        $b[0] | Should -Contain '--resync'
        ($script:toasts -join "`n") | Should -Match 'delete any plain copy'
        ($script:toasts -join "`n") | Should -Match ([regex]::Escape((Get-TestPlace $cfg 'Alpha')))
        $filterFile = Get-ArgValue $b[0] '--filters-file'
        ([IO.File]::ReadAllLines($filterFile)) | Should -Contain '- /Hidden/**'
    }

    It 'I6: a changed folder mapping forces a resync, toasts, and records the new identity' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        $old = Get-FolderIdentity -Folder @{ Kind = 'pair'; Local = $cfg.Pairs[0].Local; RemotePath = 'pikpak:PC-Mirror/D/OldPlace' }
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; Identity = $old; LastExit = 0; LastRun = $null } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0] | Should -Contain '--resync'
        @($script:toasts) | Should -Contain 'Alpha folder mapping changed: resyncing'
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].Identity | Should -Be (Get-FolderIdentity -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0]))

        # next run: identity matches, no resync, no toast
        $script:calls.Clear(); $script:toasts.Clear()
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' })[0] | Should -Not -Contain '--resync'
        @($script:toasts | Where-Object { $_ -match 'mapping changed' }).Count | Should -Be 0
    }

    It 'I3: the mapping-changed toast of an encrypted folder names it, its log copy only by Id' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $lock = Join-Path (Split-Path $cfg.Pairs[0].Local -Parent) 'Lock'
        New-Item -ItemType Directory -Path $lock -Force | Out-Null
        $lid = New-FolderId
        $cfg.PrivatePaths = @(@{ Path = $lock; Name = 'Lock'; Id = $lid })
        Set-Confirmed $cfg { param($s) $s.Pairs['private:Lock'] = @{ Seeded = $true; FilterHash = 'h'; Identity = 'old'; LastExit = 0; LastRun = $null } }
        $script:pairs = New-Object System.Collections.Generic.List[object]
        Mock Send-MirrorToast { $script:pairs.Add(@{ Message = $Message; LogMessage = $LogMessage }) }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $t = @($script:pairs | Where-Object { $_.Message -match 'mapping changed' })
        $t.Count | Should -Be 1
        $t[0].Message | Should -BeExactly 'Lock folder mapping changed: resyncing'
        $t[0].LogMessage | Should -BeExactly ('encrypted folder (Id {0}) folder mapping changed: resyncing' -f $lid)
    }

    It 'I6: a seeded pair without a stored identity migrates silently' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' })[0] | Should -Not -Contain '--resync'
        @($script:toasts | Where-Object { $_ -match 'mapping changed' }).Count | Should -Be 0
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].Identity | Should -Be (Get-FolderIdentity -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0]))
    }

    It 'K1: the mapping-changed toast is shown once while a budget-stopped resync continues over several runs' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; Identity = 'old'; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; BudgetHit = $true } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(1) | Out-Null
        @($script:toasts | Where-Object { $_ -match 'mapping changed' }).Count | Should -Be 1
        @($script:calls | Where-Object { $_[0] -eq 'bisync' })[1] | Should -Contain '--resync'
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].Identity | Should -Be 'old'
    }

    It 'K1: the filter-change toast is shown once while the resync keeps failing' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = 'old'; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 2 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(1) | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' })[1] | Should -Contain '--resync'
        @($script:toasts | Where-Object { $_ -match 'delete any plain copy' }).Count | Should -Be 1
    }

    It 'filter change that REMOVES an encrypted folder exclusion resyncs but sends no "delete the plain copy" toast' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = 'old'; FilterExcludes = '- /Hidden/**'; LastExit = 0; LastRun = $null } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' })[0] | Should -Contain '--resync'
        @($script:toasts | Where-Object { $_ -match 'delete any plain copy' }).Count | Should -Be 0
        $ps = (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha']
        $ps.FilterExcludes | Should -Be ''
    }

    It 'filter change that ADDS an encrypted folder exclusion toasts once, and the run remembers the exclusion' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $priv = Join-Path $cfg.Pairs[0].Local 'Hidden'
        New-Item -ItemType Directory -Path $priv -Force | Out-Null
        $cfg.PrivatePaths = @(@{ Path = $priv; Name = 'Hidden' })
        $script:cryptResponder = { param($a) @{ ExitCode = 0; Output = [string[]]@("Hidden `t enchid", ".pikpak-encrypted.json `t encmarker") } }
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = 'old'; FilterExcludes = ''; LastExit = 0; LastRun = $null } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:toasts | Where-Object { $_ -match 'delete any plain copy' }).Count | Should -Be 1
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].FilterExcludes | Should -Be "- /Hidden/**`n- /enchid/**"
    }

    It 'I2: after a change of kind recorded the new excludes (Set-ConversionFilterExcludes), the next run sends no "delete any plain copy" toast' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $priv = Join-Path $cfg.Pairs[0].Local 'Hidden'
        New-Item -ItemType Directory -Path $priv -Force | Out-Null
        $cfg.PrivatePaths = @(@{ Path = $priv; Name = 'Hidden' })
        $script:cryptResponder = { param($a) @{ ExitCode = 0; Output = [string[]]@("Hidden `t enchid", ".pikpak-encrypted.json `t encmarker") } }
        Set-Confirmed $cfg {
            param($s)
            $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = 'old'; FilterExcludes = ''; LastExit = 0; LastRun = $null; ResyncPending = $true }
            Set-ConversionFilterExcludes -Config $cfg -State $s -Keys @('alpha', 'private:Hidden')
        }
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].FilterExcludes | Should -Be "- /Hidden/**`n- /enchid/**"
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' -and $_[2] -eq (Get-TestPlace $cfg 'Alpha') })[0] | Should -Contain '--resync'
        @($script:toasts | Where-Object { $_ -match 'delete any plain copy' }).Count | Should -Be 0
    }

    It 'GuardedMissingRoot full fallback defers on <Case> and keeps both pending flags' -ForEach @(
        @{ Case = 'a general remote listing error'; Side = 'remote'; Code = 1; Lines = [string[]]@('[') }
        @{ Case = 'a missing local directory'; Side = 'local'; Code = 3; Lines = [string[]]@('[') }
        @{ Case = 'a partial remote listing with file data'; Side = 'remote'; Code = 3; Lines = [string[]]@('[', '{"Path":"existing.txt","IsDir":false}') }
        @{ Case = 'a truncated remote listing at an existing root'; Side = 'remote'; Code = 3; Lines = [string[]]@('[') }
        @{ Case = 'empty error output at an existing remote root'; Side = 'remote'; Code = 3; Lines = [string[]]@() }
    ) {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $local = $cfg.Pairs[0].Local
        $remote = Get-TestPlace $cfg 'Alpha'
        $failedPath = if ($Side -eq 'local') { $local } else { $remote }
        Set-Confirmed $cfg {
            param($s)
            $s.Pairs['Alpha'] = @{ Seeded = $true; ResyncPending = $true; GuardedResync = $true }
        }
        $script:catResponder = {
            param($args1)
            if ($args1[0] -eq 'lsjson' -and $args1 -contains '--filter-from') {
                if ($args1[1] -ceq $failedPath) { return @{ ExitCode = $Code; Output = $Lines } }
                return @{ ExitCode = 0; Output = [string[]]@('[]') }
            }
            if ($args1[1] -ceq $remote) {
                if ($args1[0] -eq 'lsjson' -and $args1 -contains '--stat') {
                    return @{ ExitCode = 0; Output = [string[]]@('{"Path":"","Name":"","IsDir":true}') }
                }
                if ($args1[0] -eq 'lsjson') { return @{ ExitCode = 0; Output = [string[]]@('[]') } }
                if ($args1[0] -eq 'lsf') { return @{ ExitCode = 0; Output = [string[]]@('existing.txt') } }
            }
        }.GetNewClosure()
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:calls | Where-Object { $_[0] -in @('bisync', 'copyto') }).Count | Should -Be 0
        @($script:catCalls | Where-Object { $_[0] -eq 'moveto' }).Count | Should -Be 0
        $saved = Get-MirrorState -StateDir $cfg.StateDir
        $saved.Pairs['Alpha'].ResyncPending | Should -BeTrue
        $saved.Pairs['Alpha'].GuardedResync | Should -BeTrue
        @($saved.LastRunInfo.Issues | Where-Object Pair -eq 'Alpha').Kind | Should -Contain 'first-sync-collisions'
    }

    It 'CollisionGuard successful guarded resync clears both pending flags' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg {
            param($s)
            $s.Pairs['Alpha'] = @{ Seeded = $true; ResyncPending = $true; GuardedResync = $true }
        }
        $script:catResponder = {
            param($args1)
            if ($args1[0] -eq 'lsjson') { @{ ExitCode = 0; Output = [string[]]@('[]') } }
        }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $calls = @($script:catCalls | Where-Object { $_[0] -eq 'lsjson' -and $_ -contains '--filter-from' })
        @($calls | Where-Object { $_ -contains $cfg.Pairs[0].Local }).Count | Should -BeGreaterThan 0
        $remote = Get-TestPlace $cfg 'Alpha'
        @($calls | Where-Object { $_ -contains $remote }).Count | Should -BeGreaterThan 0
        @($script:calls | Where-Object { $_[0] -eq 'bisync' })[0] | Should -Contain '--resync'
        $saved = Get-MirrorState -StateDir $cfg.StateDir
        $saved.Pairs['Alpha'].ContainsKey('ResyncPending') | Should -BeFalse
        $saved.Pairs['Alpha'].ContainsKey('GuardedResync') | Should -BeFalse
    }

    It 'CollisionGuard defers full fallback on <Conflict>' -ForEach @(
        @{ Conflict = 'a percentage-cap breach'; Different = 2; Common = 10; Directory = $false; Attempts = 0 }
        @{ Conflict = 'an absolute-cap breach'; Different = 51; Common = 510; Directory = $false; Attempts = 0 }
        @{ Conflict = 'a file versus directory clash'; Different = 1; Common = 10; Directory = $true; Attempts = 0 }
        @{ Conflict = 'a rename error'; Different = 1; Common = 10; Directory = $false; Attempts = 1 }
    ) {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg {
            param($s)
            $s.Pairs['Alpha'] = @{ Seeded = $true; ResyncPending = $true; GuardedResync = $true }
        }
        $pc = $cfg.Pairs[0].Local
        $script:catResponder = {
            param($args1)
            if ($args1[0] -eq 'moveto') { return @{ ExitCode = 1; Output = [string[]]@() } }
            if ($args1[0] -eq 'backend' -and $args1[1] -eq 'features') {
                return @{ ExitCode = 0; Output = [string[]]@('{"Precision":100}') }
            }
            if ($args1[0] -ne 'lsjson') { return $null }
            $local = $args1 -contains $pc
            $items = @(
                foreach ($i in 1..$Common) {
                    @{ Path = "same-$i.txt"; Name = "same-$i.txt"; Size = 20; ModTime = '2026-10-24T12:00:00Z'; IsDir = $false }
                }
                foreach ($i in 1..$Different) {
                    $isDir = $Directory -and -not $local
                    $size = if ($local) { 21 } elseif ($isDir) { -1 } else { 20 }
                    @{ Path = "diff-$i.txt"; Name = "diff-$i.txt"; Size = $size; ModTime = '2026-10-24T12:00:00Z'; IsDir = $isDir }
                }
            )
            if ($args1 -contains '--files-only') { $items = @($items | Where-Object { -not $_.IsDir }) }
            if ($args1 -contains '--dirs-only') { $items = @($items | Where-Object { $_.IsDir }) }
            @{ ExitCode = 0; Output = [string[]]@((ConvertTo-Json -InputObject $items -Compress)) }
        }.GetNewClosure()
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be 0
        @($script:catCalls | Where-Object { $_[0] -eq 'moveto' }).Count | Should -Be $Attempts
        $saved = Get-MirrorState -StateDir $cfg.StateDir
        $saved.Pairs['Alpha'].GuardedResync | Should -BeTrue
        @($saved.LastRunInfo.Issues | Where-Object Pair -eq 'Alpha').Kind | Should -Contain 'first-sync-collisions'
    }

    It 'CollisionGuard follows backend precision for a same-size <Case>' -ForEach @(
        @{ Case = 'file inside the effective window'; Precision = 1000000000; Time = '2026-10-24T12:00:00.500000001Z'; Rename = $false; Bisync = $true }
        @{ Case = 'file at the effective window boundary'; Precision = 1000000000; Time = '2026-10-24T12:00:01.000000001Z'; Rename = $true; Bisync = $false }
        @{ Case = 'file one nanosecond from its peer'; Precision = 1; Time = '2026-10-24T12:00:00.000000002Z'; Rename = $true; Bisync = $false }
        @{ Case = 'file inside a larger configured window'; Precision = 100; Time = '2026-10-24T12:00:01.500000001Z'; Window = '1s500ms1ns'; Rename = $false; Bisync = $true }
        @{ Case = 'file on a backend without modtimes'; Precision = [long]3153600000000000000; Time = ''; Rename = $false; Bisync = $true }
        @{ Case = 'file missing modtime on a supported backend'; Precision = 100; Time = ''; Rename = $false; Bisync = $false }
        @{ Case = 'file on a backend with unknown precision'; Precision = $null; Time = '2026-10-24T12:00:00.500000001Z'; Rename = $false; Bisync = $false }
    ) {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg {
            param($s)
            $s.Pairs['Alpha'] = @{ Seeded = $true; ResyncPending = $true; GuardedResync = $true }
        }
        $pc = $cfg.Pairs[0].Local
        $script:catResponder = {
            param($args1)
            $local = $args1 -contains $pc
            if ($args1[0] -eq 'backend' -and $args1[1] -eq 'features') {
                $value = if ($local) { 1 } else { $Precision }
                return @{ ExitCode = 0; Output = [string[]]@((ConvertTo-Json -InputObject @{ Precision = $value } -Compress)) }
            }
            if ($args1[0] -eq 'lsjson') {
                $stamp = if ($local) { '2026-10-24T12:00:00.000000001Z' } else { $Time }
                $items = @(@{ Path = '.env'; Name = '.env'; Size = 20; ModTime = $stamp; IsDir = $false })
                return @{ ExitCode = 0; Output = [string[]]@((ConvertTo-Json -InputObject $items -Compress)) }
            }
            if ($args1[0] -eq 'moveto') { return @{ ExitCode = 1; Output = [string[]]@() } }
        }.GetNewClosure()
        $savedWindow = $env:RCLONE_MODIFY_WINDOW
        try {
            $env:RCLONE_MODIFY_WINDOW = if ($Window) { $Window } else { '1ns' }
            Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        }
        finally { $env:RCLONE_MODIFY_WINDOW = $savedWindow }
        $moves = @($script:catCalls | Where-Object { $_[0] -eq 'moveto' })
        $moves.Count | Should -Be ([int]$Rename)
        if ($Rename) { $moves[0][2] | Should -BeLike '*/.env (PikPak *)' }
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be ([int]$Bisync)
    }

    It 'CollisionGuard leaves existing unguarded resync behavior unchanged' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg {
            param($s)
            $s.Pairs['Alpha'] = @{ Seeded = $true; ResyncPending = $true }
        }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:catCalls | Where-Object { $_[0] -in @('lsjson', 'moveto') }).Count | Should -Be 0
        @($script:calls | Where-Object { $_[0] -eq 'bisync' })[0] | Should -Contain '--resync'
    }

    It 'M5: the run returns what step 5b did with the old copies (OldCopies), $null when there were none' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $null -eq $r.OldCopies | Should -BeTrue
        $gone = [guid]::NewGuid().ToString()
        Set-Confirmed $cfg { param($s) Add-PendingOldCopy -State $s -Raw 'D/watch/Gone' -Id $gone -Name 'Gone' -Kind 'pair' -Now $script:Now }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
        @($r.OldCopies.Dropped) | Should -Be @($gone.ToLowerInvariant())
        @($r.OldCopies.Deleted).Count | Should -Be 0
    }

    It 'filter change from a PAUSED nested synced folder resyncs but sends no "delete the plain copy" toast' {
        # nothing became encrypted: the advice would invite deleting the paused folder's data
        $cfg = New-TestConfig -Root (New-TestRoot)
        $n = Join-Path $cfg.Pairs[0].Local 'N'
        New-Item -ItemType Directory -Path $n -Force | Out-Null
        $cfg.Pairs = @($cfg.Pairs) + @(@{ Name = 'N'; Local = $n; Remote = (Get-PlainPlace -Path $n); Priority = 2; Paused = $true })
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = 'old'; FilterExcludes = ''; LastExit = 0; LastRun = $null } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0] | Should -Contain '--resync'
        ([IO.File]::ReadAllLines((Get-ArgValue $b[0] '--filters-file'))) | Should -Contain '- /N/**'
        @($script:toasts | Where-Object { $_ -match 'delete any plain copy' }).Count | Should -Be 0
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].FilterExcludes | Should -Be '- /N/**'
    }

    It 'filter change that adds an encrypted folder next to a paused nested folder still toasts' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $n = Join-Path $cfg.Pairs[0].Local 'N'
        $priv = Join-Path $cfg.Pairs[0].Local 'Hidden'
        New-Item -ItemType Directory -Path $n, $priv -Force | Out-Null
        $cfg.Pairs = @($cfg.Pairs) + @(@{ Name = 'N'; Local = $n; Remote = (Get-PlainPlace -Path $n); Priority = 2; Paused = $true })
        $cfg.PrivatePaths = @(@{ Path = $priv; Name = 'Hidden' })
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = 'old'; FilterExcludes = '- /N/**'; LastExit = 0; LastRun = $null } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:toasts | Where-Object { $_ -match 'delete any plain copy' }).Count | Should -Be 1
    }

    It 'K1: a second, different mapping change toasts again' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; Identity = 'old'; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; BudgetHit = $true } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $moved = Join-Path (Split-Path -Path $cfg.Pairs[0].Local -Parent) 'Moved'
        New-Item -ItemType Directory -Path $moved -Force | Out-Null
        $cfg.Pairs[0].Local = $moved
        $cfg.Pairs[0].Remote = Get-PlainPlace -Path $moved   # Layout 'tree': the Remote follows the path
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(1) | Out-Null
        @($script:toasts | Where-Object { $_ -match 'mapping changed' }).Count | Should -Be 2
    }

    It 'I6: identity is not updated when the resync fails' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; Identity = 'stale'; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 2 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].Identity | Should -Be 'stale'
    }

    It 'skips pair whose local folder is missing (FullCoverage)' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Gone'; Priority = 1; Create = $false }, @{ Name = 'Here'; Priority = 2 })
        Set-Confirmed $cfg
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0][1] | Should -Be $cfg.Pairs[1].Local
        ($script:toasts -join "`n") | Should -Match 'Gone'
        @($r.Skipped) | Should -Contain 'Gone'
        @($r.Errors).Count | Should -Be 0
        ($r.CompletedRegionPass -is [bool]) | Should -BeTrue
        $r.CompletedRegionPass | Should -BeTrue
    }

    It 'FullCoverage finishes the pass when a failed region is followed by a successful region' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Beta'; Priority = 1 }, @{ Name = 'Alpha'; Priority = 2 })
        Set-Confirmed $cfg
        $bad = $cfg.Pairs[0].Local
        $script:responder = {
            param($args1)
            if ($args1[0] -eq 'bisync' -and $args1[1] -eq $bad) { @{ ExitCode = 1 } }
        }.GetNewClosure()
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Errors).Count | Should -Be 1
        ($r.Ran -join ',') | Should -BeExactly 'Alpha'
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be 2
        ($r.CompletedRegionPass -is [bool]) | Should -BeTrue
        $r.CompletedRegionPass | Should -BeTrue
    }

    It 'needs-resync is reported, not auto-fixed' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; NeedsResync = $true } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        ($script:toasts -join "`n") | Should -Match ([regex]::Escape('Alpha needs a repair run: see README "A folder keeps failing".'))
        @($script:calls | Where-Object { $_ -contains '--resync' }).Count | Should -Be 0
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be 1
        @($r.Errors).Count | Should -Be 1
        $r.Errors[0] | Should -Match ([regex]::Escape('Alpha needs a repair run: see README "A folder keeps failing".'))
        $r.Errors[0] | Should -Match 'bisync-Alpha'
        (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].LastExit | Should -Be 7
    }

    It 'empty Path2 listing gets its own message (checked before NeedsResync)' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; NeedsResync = $true; EmptyListing = 'Path2' } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $expected = 'Alpha: the PikPak folder is empty, so nothing was synced or deleted. If that is a mistake, see README "A folder keeps failing".'
        $script:toasts | Should -Contain $expected
        ($script:toasts -join "`n") | Should -Not -Match 'repair run'
        @($r.Errors).Count | Should -Be 1
        $r.Errors[0] | Should -Match ([regex]::Escape($expected))
        $r.Errors[0] | Should -Match 'bisync-Alpha'
    }

    It 'empty Path1 listing says the PC folder is empty' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; EmptyListing = 'Path1' } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $script:toasts | Should -Contain 'Alpha: the PC folder is empty, so nothing was synced or deleted. If that is a mistake, see README "A folder keeps failing".'
        @($r.Errors).Count | Should -Be 1
    }

    It 'J1: bisync exit 7 with BudgetHit is a budget stop: no error, no toast, Seeded false, later pairs skipped (FullCoverage)' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
        $fa = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        $fb = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[1])
        $ida = Get-FolderIdentity -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s)
            $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $fa.Hash; Identity = $ida; LastExit = 0; LastRun = $null }
            $s.Pairs['Beta'] = @{ Seeded = $true; FilterHash = $fb.Hash; LastExit = 0; LastRun = $null }
        }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; NeedsResync = $true; BudgetHit = $true; Bytes = 100 } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Errors).Count | Should -Be 0
        $script:toasts.Count | Should -Be 0
        @($r.Skipped) | Should -Contain 'budget'
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be 1
        ($r.CompletedRegionPass -is [bool]) | Should -BeTrue
        $r.CompletedRegionPass | Should -BeFalse
        $ps = (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha']
        $ps.Seeded | Should -BeFalse
        $ps.LastExit | Should -Be 7
        $ps.FilterHash | Should -Be $fa.Hash
        $ps.Identity | Should -Be $ida
        $logFile = Join-Path $cfg.StateDir ('logs\' + (Get-Date).ToString('yyyy-MM-dd') + '.log')
        (Get-Content -LiteralPath $logFile -Raw) | Should -Match ([regex]::Escape('Alpha: run budget reached, continues at the next sync'))
    }

    It 'J1: the run after a budget stop does --resync' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; BudgetHit = $true } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $script:calls.Clear()
        $script:responder = $null
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(1) | Out-Null   # the budget stop paused the rest of the day
        @($script:calls | Where-Object { $_[0] -eq 'bisync' -and ($_ -contains '--resync') }).Count | Should -Be 1
    }

    It 'J1: bisync exit 8 is still a budget stop (and sets Seeded false)' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 8 } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Errors).Count | Should -Be 0
        $script:toasts.Count | Should -Be 0
        @($r.Skipped) | Should -Contain 'budget'
        $ps = (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha']
        $ps.Seeded | Should -BeFalse
        $ps.LastExit | Should -Be 8
    }

    It 'J1: budget stop is checked before empty listing, stuck uploads and needs-resync' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; BudgetHit = $true; EmptyListing = 'Path1'; NeedsResync = $true; StuckUploads = @('x.bin') } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Errors).Count | Should -Be 0
        $script:toasts.Count | Should -Be 0
    }

    It 'J1: an encrypted folder''s exit 8 or BudgetHit is a budget stop without error or toast' {
        foreach ($res in @(@{ ExitCode = 8 }, @{ ExitCode = 7; BudgetHit = $true })) {
            $script:calls.Clear(); $script:toasts.Clear()
            $script:res = $res
            $root = New-TestRoot
            $secret = Join-Path $root 'secret'
            New-Item -ItemType Directory -Path $secret -Force | Out-Null
            $cfg = New-TestConfig -Root $root -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
            Set-Confirmed $cfg
            $script:responder = { param($a) if ($a[0] -eq 'bisync' -and $a[2] -like 'private,*') { $script:res } }
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($r.Errors).Count | Should -Be 0
            $script:toasts.Count | Should -Be 0
            @($r.Skipped) | Should -Contain 'budget'
            # the pair after it is not reached
            @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be 1
            $ps = (Get-MirrorState -StateDir $cfg.StateDir).Pairs['private:Secret']
            $ps.Seeded | Should -BeFalse
            (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Result | Should -BeExactly 'budget-stopped'
        }
    }

    It 'J2: stuck uploads give a toast and error naming the file, and Seeded false' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; NeedsResync = $true; StuckUploads = @('part1.bin') } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $expected = 'Alpha: PikPak is still holding an unfinished upload of part1.bin from an interrupted sync. See README "Stuck uploads".'
        $script:toasts | Should -Contain $expected
        ($script:toasts -join "`n") | Should -Not -Match 'repair run'
        @($r.Errors).Count | Should -Be 1
        $r.Errors[0] | Should -Match ([regex]::Escape($expected))
        $ps = (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha']
        $ps.Seeded | Should -BeFalse
        $ps.LastExit | Should -Be 7
    }

    It 'J2: at most 3 stuck names are listed, then an ellipsis' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; StuckUploads = @('a.bin', 'b.bin', 'c.bin', 'd.bin', 'e.bin') } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $dots = [string][char]0x2026
        $script:toasts | Should -Contain ('Alpha: PikPak is still holding an unfinished upload of a.bin, b.bin, c.bin, ' + $dots + ' from an interrupted sync. See README "Stuck uploads".')
    }

    It 'ForceResync passes --resync for the named pair only, case-insensitively' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
        $fa = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        $fb = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[1])
        Set-Confirmed $cfg { param($s)
            $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $fa.Hash; LastExit = 0; LastRun = $null }
            $s.Pairs['Beta'] = @{ Seeded = $true; FilterHash = $fb.Hash; LastExit = 0; LastRun = $null }
        }
        Invoke-MirrorRun -Config $cfg -Now $script:Now -ForceResync @('bETA') | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 2
        $alpha = @($b | Where-Object { $_[1] -eq $cfg.Pairs[0].Local })[0]
        $beta = @($b | Where-Object { $_[1] -eq $cfg.Pairs[1].Local })[0]
        $alpha | Should -Not -Contain '--resync'
        $beta | Should -Contain '--resync'
        # the sentinel copyto runs for the forced pair only
        $s = @($script:calls | Where-Object { $_[0] -eq 'copyto' })
        $s.Count | Should -Be 1
        $s[0][2] | Should -BeLike '*Beta*RCLONE_TEST'
    }

    It 'without ForceResync a seeded pair does not resync' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:calls | Where-Object { $_ -contains '--resync' }).Count | Should -Be 0
    }

    It 'does not look for or toast about folders that are not synced' {
        $root = New-TestRoot
        $cfg = New-TestConfig -Root $root
        New-Item -ItemType Directory -Path (Join-Path $root 'watch/NewStuff') -Force | Out-Null
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:toasts | Where-Object { $_ -match 'NewStuff|not synced' }).Count | Should -Be 0
        (Get-MirrorState -StateDir $cfg.StateDir).PSObject.Properties.Name | Should -Not -Contain 'NotifiedUnmapped'
    }

    It 'budget zero skips everything' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s) $s.Month = '2026-10'; $s.TransferredBytes = [long](250 * 1073741824) }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $script:calls.Count | Should -Be 0
        $script:toasts.Count | Should -Be 1
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.BudgetPauseNotified | Should -BeTrue
        $st.QuotaWarned | Should -BeFalse
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        $script:calls.Count | Should -Be 0
        $script:toasts.Count | Should -Be 1
    }

    It 'skips the run quietly when today''s budget is used up' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s)
            $s.Month = '2026-10'; $s.TransferredBytes = [long](8 * 1073741824)
            $s.Day = '2026-10-24'; $s.DayBytes = [long](8 * 1073741824)
            $s.LastSuccess = '2026-10-20T00:00:00.0000000'
        }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $script:calls.Count | Should -Be 0
        $script:toasts.Count | Should -Be 0
        @($r.Skipped) | Should -Contain 'budget'
        @($r.Errors).Count | Should -Be 0
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.LastRunInfo.Result | Should -BeExactly 'day-paused'
        @($st.LastRunInfo.Issues).Count | Should -Be 0
        $st.LastSuccess | Should -Be '2026-10-20T00:00:00.0000000'
        $st.BudgetPauseNotified | Should -BeFalse
    }

    It 'runs again the next day after a day-paused run' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s)
            $s.Month = '2026-10'; $s.TransferredBytes = [long](8 * 1073741824)
            $s.Day = '2026-10-24'; $s.DayBytes = [long](8 * 1073741824)
        }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $script:calls.Count | Should -Be 0
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(1) | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be 1
        (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Result | Should -BeExactly 'ok'
    }

    It 'F1: a run cut by the daily budget pauses the rest of the day quietly, the next day syncs again' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'First'; Priority = 1 }, @{ Name = 'Second'; Priority = 2 })
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 8; Bytes = 5000 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null   # plenty "left" numerically
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.DayStopped | Should -Be '2026-10-24'
        $st.MonthStopped | Should -BeNullOrEmpty
        (Get-BudgetLeft -State $st -Config $cfg -Now $script:Now).Day | Should -BeGreaterThan 0
        $script:calls.Clear(); $script:toasts.Clear()
        foreach ($h in 1, 2) {
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours($h)
            $script:calls.Count | Should -Be 0
            $script:toasts.Count | Should -Be 0
            @($r.Errors).Count | Should -Be 0
            (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Result | Should -BeExactly 'day-paused'
        }
        # 00:30 the next day
        $script:responder = $null
        Invoke-MirrorRun -Config $cfg -Now ([datetime]'2026-10-25T00:30:00') | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -BeGreaterThan 0
        (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Result | Should -BeExactly 'ok'
    }

    It 'F1: a run cut by the monthly budget pauses the rest of the month quietly, the next month syncs again' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $cfg.MonthlyBudgetGB = 2
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 8; Bytes = 5000 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.MonthStopped | Should -Be '2026-10'
        $st.DayStopped | Should -BeNullOrEmpty
        $script:calls.Clear(); $script:toasts.Clear()
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(3) | Out-Null
        $script:calls.Count | Should -Be 0
        $script:toasts.Count | Should -Be 0
        (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Result | Should -BeExactly 'month-paused'
        $script:responder = $null
        Invoke-MirrorRun -Config $cfg -Now ([datetime]'2026-11-01T01:00:00') | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -BeGreaterThan 0
    }

    It 'F2: a paused run keeps the issues of the last real run' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'First'; Priority = 1 }, @{ Name = 'Second'; Priority = 2 }, @{ Name = 'Third'; Priority = 3 })
        Set-Confirmed $cfg
        $script:responder = { param($a)
            if ($a[0] -eq 'bisync' -and $a[1] -like '*First') { @{ ExitCode = 2 } }
            elseif ($a[0] -eq 'bisync' -and $a[1] -like '*Second') { @{ ExitCode = 8; Bytes = 5000 } }
        }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i1 = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i1.Result | Should -BeExactly 'failed'
        @($i1.Issues).Count | Should -Be 1
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        $i2 = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i2.Result | Should -BeExactly 'day-paused'
        @($i2.Issues).Count | Should -Be 1
        $i2.Issues[0].Pair | Should -BeExactly 'First'
        $i2.Issues[0].Kind | Should -BeExactly 'other'
    }

    It 'passes what is left today as --max-transfer' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s)
            $s.Month = '2026-10'; $s.TransferredBytes = [long](3 * 1073741824)
            $s.Day = '2026-10-24'; $s.DayBytes = [long](3 * 1073741824)
        }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $bis = @($script:calls | Where-Object { $_[0] -eq 'bisync' })[0]
        Get-ArgValue $bis '--max-transfer' | Should -Be ([string](5 * $script:GB) + 'B')
    }

    It 'a config with only RunBudgetGB is still a daily budget' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $cfg.Remove('DailyBudgetGB'); $cfg.RunBudgetGB = 8
        Set-Confirmed $cfg { param($s) $s.Month = '2026-10'; $s.Day = '2026-10-24'; $s.DayBytes = [long](8 * 1073741824) }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $script:calls.Count | Should -Be 0
        (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Result | Should -BeExactly 'day-paused'
    }

    It 'records the bytes of a run for the day' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 0; Bytes = 1000 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.Day | Should -Be '2026-10-24'; $st.DayBytes | Should -Be 1000
    }

    It 'M2: the budget-used-up toast still fires after the 90% warning was shown' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s) $s.Month = '2026-10'; $s.TransferredBytes = [long](250 * 1073741824); $s.QuotaWarned = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:toasts | Where-Object { $_ -match 'budget used up' }).Count | Should -Be 1
    }

    It 'M3: the stale-sync toast uses StaleRunDays' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $cfg.StaleRunDays = 5
        Set-Confirmed $cfg { param($s) $s.LastSuccess = '2026-10-01T00:00:00.0000000' }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 2 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:toasts) | Should -Contain 'No successful sync for 5+ days'
    }

    It 'runs already-seeded pairs before unseeded ones, each group by Priority then Name' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(
            @{ Name = 'NewHigh'; Priority = 1 }, @{ Name = 'OldLow'; Priority = 3 }, @{ Name = 'NewLow'; Priority = 2 },
            @{ Name = 'OldHigh'; Priority = 2 }, @{ Name = 'OldAlso'; Priority = 2 })
        $seed = @{}
        foreach ($p in $cfg.Pairs) {
            if ($p.Name -like 'Old*') {
                $seed[$p.Name] = @{ Seeded = $true; FilterHash = (Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $p)).Hash
                    Identity = (Get-FolderIdentity -Folder (New-SyncFolder -Config $cfg -Pair $p)); LastExit = 0; LastRun = $null }
            }
        }
        Set-Confirmed $cfg { param($s) foreach ($k in $seed.Keys) { $s.Pairs[$k] = $seed[$k] } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $order = @($script:calls | Where-Object { $_[0] -eq 'bisync' } | ForEach-Object { Split-Path $_[1] -Leaf })
        $order | Should -Be @('OldAlso', 'OldHigh', 'OldLow', 'NewHigh', 'NewLow')
    }

    It 'F4: runs seeded encrypted, seeded pairs, unseeded encrypted, unseeded pairs' {
        $root = New-TestRoot
        $dirs = @{}
        foreach ($n in 'EncOld', 'EncNew') { $dirs[$n] = Join-Path $root $n; New-Item -ItemType Directory -Path $dirs[$n] -Force | Out-Null }
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'PairNew'; Priority = 1 }, @{ Name = 'PairOld'; Priority = 5 }) `
            -PrivatePaths @(@{ Path = $dirs['EncNew']; Name = 'EncNew' }, @{ Path = $dirs['EncOld']; Name = 'EncOld' })
        $seed = @{}
        foreach ($f in @(Get-SyncFolders -Config $cfg)) {
            if ($f.Name -like '*Old') {
                $seed[$f.StateKey] = @{ Seeded = $true; FilterHash = (Update-FolderFilterFile -Config $cfg -Folder $f).Hash
                    Identity = (Get-FolderIdentity -Folder $f); LastExit = 0; LastRun = $null }
            }
        }
        Set-Confirmed $cfg { param($s) foreach ($k in $seed.Keys) { $s.Pairs[$k] = $seed[$k] } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $order = @($script:calls | Where-Object { $_[0] -eq 'bisync' } | ForEach-Object { $_[2] })
        $order | Should -Be @(@('private:EncOld', 'PairOld', 'private:EncNew', 'PairNew') | ForEach-Object { Get-TestPlace $cfg $_ })
    }

    It 'prunes both holding areas (PikPak and local; encrypted folders have no PikPak holding)' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $d = @($script:calls | Where-Object { $_[0] -eq 'delete' })
        $d.Count | Should -Be 2
        foreach ($c in $d) {
            $c | Should -Not -Contain '--min-age'
            $ex = Get-ArgValue $c '--exclude'
            $ex | Should -BeLike '/{2026-10-24,2026-10-23,*,2026-09-25}/**'
            $ex.Split(',').Count | Should -Be 30
        }
        $targets = @($d | ForEach-Object { $_[1] })
        $targets | Should -Contain 'pikpak:PC-Holding'
        $targets | Should -Contain $cfg.LocalHolding
        $targets | Should -Not -Contain 'private:_holding'
    }

    It 'F5: prunes once a day: not at the second run of the same day, again the next day' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'delete' }).Count | Should -Be 2
        (Get-MirrorState -StateDir $cfg.StateDir).LastPruneDay | Should -Be '2026-10-24'
        $script:calls.Clear()
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be 1
        @($script:calls | Where-Object { $_[0] -eq 'delete' }).Count | Should -Be 0
        $script:calls.Clear()
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(1) | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'delete' }).Count | Should -Be 2
    }

    It 'F5: a failed prune is retried at the next run' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'delete' -and $a[1] -eq 'pikpak:PC-Holding') { @{ ExitCode = 1 } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Errors).Count | Should -Be 1
        (Get-MirrorState -StateDir $cfg.StateDir).LastPruneDay | Should -BeNullOrEmpty
        $script:calls.Clear(); $script:responder = $null
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
        @($script:calls | Where-Object { $_[0] -eq 'delete' }).Count | Should -Be 2
        @($r.Errors).Count | Should -Be 0
        (Get-MirrorState -StateDir $cfg.StateDir).LastPruneDay | Should -Be '2026-10-24'
    }

    It 'skips the private holding prune when the config has no private folders' {
        # A fresh setup without a private folder has no private remote: pruning it would fail every night.
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $targets = @($script:calls | Where-Object { $_[0] -eq 'delete' } | ForEach-Object { $_[1] })
        $targets.Count | Should -Be 2
        $targets | Should -Contain 'pikpak:PC-Holding'
        $targets | Should -Contain $cfg.LocalHolding
        $targets | Should -Not -Contain 'private:_holding'
        @($r.Errors).Count | Should -Be 0
        (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Result | Should -BeExactly 'ok'
    }

    It 'per-invocation log paths are unique' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        # a tab is an invalid file-name character that Test-MirrorConfig still allows in a pair name
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = "A`tB"; Dir = 'AB'; Priority = 1 }, @{ Name = 'C'; Priority = 1 }) `
            -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $logs = @($script:calls | ForEach-Object { Get-ArgValue $_ '--log-file' })
        $logs.Count | Should -Be $script:calls.Count
        $logs.Count | Should -BeGreaterThan 5
        @($logs | Sort-Object -Unique).Count | Should -Be $logs.Count
        $dayDir = [IO.Path]::Combine($cfg.StateDir, 'logs', '2026-10-24') + '\'
        foreach ($l in $logs) {
            $l.StartsWith($dayDir) | Should -BeTrue
            [IO.Path]::GetFileName($l) | Should -Match '^134510-'
            [IO.Path]::GetFileName($l).IndexOfAny([IO.Path]::GetInvalidFileNameChars()) | Should -Be -1
        }
    }

    It 'sets LastSuccess when there are no errors' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Errors).Count | Should -Be 0
        (Get-MirrorState -StateDir $cfg.StateDir).LastSuccess | Should -Not -BeNullOrEmpty
    }

    It 'reports a failing bisync and warns about stale success' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s) $s.LastSuccess = '2026-10-01T00:00:00.0000000' }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 2 } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Errors).Count | Should -BeGreaterThan 0
        ($script:toasts -join "`n") | Should -Match 'No successful sync for 3\+ days'
        (Get-MirrorState -StateDir $cfg.StateDir).LastSuccess | Should -Be '2026-10-01T00:00:00.0000000'
    }

    It 'warns once when monthly usage passes the quota threshold' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s) $s.Month = '2026-10'; $s.TransferredBytes = [long](230 * 1073741824) }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:toasts | Where-Object { $_ -match 'quota|budget' }).Count | Should -Be 1
        (Get-MirrorState -StateDir $cfg.StateDir).QuotaWarned | Should -BeTrue
    }

    It 'records Result ok and no issues after a clean run' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'ok'
        @($i.Issues).Count | Should -Be 0
        $i.Started | Should -Be $script:Now.ToString('o')
        [datetime]::Parse($i.Finished) | Should -BeOfType [datetime]
    }

    It 'records private-unconfirmed and Result failed when private paths are not confirmed' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'failed'
        @($i.Issues).Count | Should -Be 1
        $i.Issues[0].Kind | Should -BeExactly 'private-unconfirmed'
        $null -eq $i.Issues[0].Pair | Should -BeTrue
        $i.Issues[0].Message | Should -Match 'Confirm-PrivatePaths'
    }

    It 'records config-invalid for each config error' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 1 })
        $cfg.Pairs[1].Name = 'alpha'
        Set-Confirmed $cfg
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'failed'
        @($i.Issues).Count | Should -Be @($r.Errors).Count
        foreach ($x in @($i.Issues)) { $x.Kind | Should -BeExactly 'config-invalid' }
        $i.Issues[0].Message | Should -Match 'Duplicate pair name'
    }

    It 'records month-paused, not ok, when the month budget is used up' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg { param($s) $s.Month = '2026-10'; $s.TransferredBytes = [long](250 * 1073741824); $s.LastSuccess = '2026-10-20T00:00:00.0000000' }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.LastRunInfo.Result | Should -BeExactly 'month-paused'
        $st.LastSuccess | Should -Be '2026-10-20T00:00:00.0000000'
    }

    It 'records budget-stopped when a pair hits the run budget and nothing failed' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 8 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'budget-stopped'
        @($i.Issues).Count | Should -Be 0
    }

    It 'records failed, not budget-stopped, when a failure happened before the budget stop' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
        $fa = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        $fb = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[1])
        Set-Confirmed $cfg { param($s)
            $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $fa.Hash; LastExit = 0; LastRun = $null }
            $s.Pairs['Beta'] = @{ Seeded = $true; FilterHash = $fb.Hash; LastExit = 0; LastRun = $null }
        }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { if ($a[1] -like '*Alpha') { @{ ExitCode = 2 } } else { @{ ExitCode = 8 } } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'failed'
        $i.Issues[0].Kind | Should -BeExactly 'other'
        $i.Issues[0].Pair | Should -BeExactly 'Alpha'
    }

    It 'records folder-empty with the pair name and log path' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; NeedsResync = $true; EmptyListing = 'Path1' } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'failed'
        $i.Issues[0].Kind | Should -BeExactly 'folder-empty'
        $i.Issues[0].Pair | Should -BeExactly 'Alpha'
        $i.Issues[0].Log | Should -Match 'bisync-Alpha'
        $i.Issues[0].Message | Should -Match 'folder is empty'
    }

    It 'records stuck-upload with the pair name and log path' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 1; StuckUploads = @('a.bin') } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Issues[0].Kind | Should -BeExactly 'stuck-upload'
        $i.Issues[0].Pair | Should -BeExactly 'Alpha'
        $i.Issues[0].Log | Should -Match 'bisync-Alpha'
    }

    It 'records needs-repair with the pair name and log path' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; NeedsResync = $true } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Issues[0].Kind | Should -BeExactly 'needs-repair'
        $i.Issues[0].Pair | Should -BeExactly 'Alpha'
        $i.Issues[0].Log | Should -Match 'bisync-Alpha'
    }

    It 'records delete-safety (checked after EmptyListing, before NeedsResync) with the pair name and log path' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; LastExit = 0; LastRun = $null } }
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; NeedsResync = $true; TooManyDeletes = $true } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'failed'
        @($i.Issues).Count | Should -Be 1
        $i.Issues[0].Kind | Should -BeExactly 'delete-safety'
        $i.Issues[0].Pair | Should -BeExactly 'Alpha'
        $i.Issues[0].Log | Should -Match 'bisync-Alpha'
        $i.Issues[0].Message | Should -BeExactly ("Alpha: more than 10% of the folder would be deleted, so nothing was synced. To get the files back, use Repair. If you deleted them on purpose, raise 'Stop and ask me if a sync would delete more than' in Settings, Advanced, for one sync, then set it back.")
        $script:toasts | Should -Contain $i.Issues[0].Message
        @($r.Errors).Count | Should -Be 1
        # EmptyListing wins over TooManyDeletes
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; EmptyListing = 'Path1'; TooManyDeletes = $true } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Issues[0].Kind | Should -BeExactly 'folder-empty'
    }

    It 'records sentinel-failed when the remote RCLONE_TEST cannot be created' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'copyto') { @{ ExitCode = 1 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'failed'
        $i.Issues[0].Kind | Should -BeExactly 'sentinel-failed'
        $i.Issues[0].Pair | Should -BeExactly 'Alpha'
        $i.Issues[0].Log | Should -Match 'sentinel-Alpha'
    }

    It 'records a failing encrypted folder like a pair (kind other), marked Private' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync' -and $a[2] -like 'private,*') { @{ ExitCode = 1 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $i = $st.LastRunInfo
        $i.Result | Should -BeExactly 'failed'
        @($i.Issues).Count | Should -Be 1
        $i.Issues[0].Kind | Should -BeExactly 'other'
        $i.Issues[0].Pair | Should -BeExactly 'Secret'
        $i.Issues[0].Private | Should -BeTrue
        $i.Issues[0].Log | Should -Match 'bisync-private-Secret'
        $st.Notified.ContainsKey('private:Secret|other-exit1') | Should -BeTrue
        @($st.Notified.Keys | Where-Object { $_ -like '*private-failed*' }).Count | Should -Be 0
    }

    It 'syncs an encrypted folder with bisync, resync on its first run' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -Pairs @() -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
        Set-Confirmed $cfg
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Errors).Count | Should -Be 0
        @($script:calls | Where-Object { $_[0] -eq 'sync' }).Count | Should -Be 0
        $sent = @($script:calls | Where-Object { $_[0] -eq 'copyto' })
        $sent.Count | Should -Be 1
        $sent[0][1] | Should -Be (Join-Path $secret 'RCLONE_TEST')
        $sent[0][2] | Should -BeExactly ((Get-TestPlace $cfg 'private:Secret') + '/RCLONE_TEST')
        $sent[0] | Should -Contain '--ignore-existing'
        Get-ArgValue $sent[0] '--log-file' | Should -Match 'sentinel-private-Secret'
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0][1] | Should -Be $secret
        $b[0][2] | Should -BeExactly (Get-TestPlace $cfg 'private:Secret')
        $b[0] | Should -Contain '--resync'
        Get-ArgValue $b[0] '--backup-dir1' | Should -Be ([IO.Path]::Combine($cfg.LocalHolding, '2026-10-24', '_private', 'Secret'))
        $b[0] | Should -Not -Contain '--backup-dir2'
        Get-ArgValue $b[0] '--filters-file' | Should -Be ([IO.Path]::Combine($cfg.StateDir, 'filters', 'private', 'Secret.txt'))
        # no call of an encrypted folder touches the plain remote
        foreach ($c in @($script:calls | Where-Object { $_[0] -ne 'delete' })) { foreach ($x in $c) { [string]$x | Should -Not -BeLike 'pikpak:*' } }
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.Pairs['private:Secret'].Seeded | Should -BeTrue
        $st.Pairs['private:Secret'].LastExit | Should -Be 0
        $st.Pairs['private:Secret'].Identity | Should -Be (Get-FolderIdentity -Folder (New-SyncFolder -Config $cfg -Private $cfg.PrivatePaths[0]))
        $st.Pairs.ContainsKey('Secret') | Should -BeFalse
        @($r.Ran) | Should -Contain 'private:Secret'

        # the next run is incremental
        $script:calls.Clear()
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0] | Should -Not -Contain '--resync'
        @($script:calls | Where-Object { $_[0] -eq 'copyto' }).Count | Should -Be 0
    }

    It 'keeps a synced folder and an encrypted folder of the same name apart' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secretdocs'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Docs'; Priority = 1 }) -PrivatePaths @(@{ Path = $secret; Name = 'Docs' })
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync' -and $a[2] -like 'private,*') { @{ ExitCode = 1 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.Pairs['Docs'].LastExit | Should -Be 0
        $st.Pairs['Docs'].Seeded | Should -BeTrue
        $st.Pairs['private:Docs'].LastExit | Should -Be 1
        $st.Pairs['private:Docs'].Seeded | Should -BeFalse
        @($st.LastRunInfo.Issues).Count | Should -Be 1
        $st.LastRunInfo.Issues[0].Private | Should -BeTrue
        $st.LastRunInfo.Issues[0].Pair | Should -BeExactly 'Docs'
        @($st.Notified.Keys) | Should -Be @('private:Docs|other-exit1')
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 2
        $enc = @($b | Where-Object { $_[2] -like 'private,*' })[0]
        $pair = @($b | Where-Object { $_[2] -like 'pikpak:*' })[0]
        (Get-ArgValue $enc '--filters-file') | Should -Not -Be (Get-ArgValue $pair '--filters-file')
        (Get-ArgValue $enc '--backup-dir1') | Should -Not -Be (Get-ArgValue $pair '--backup-dir1')
        $enc | Should -Not -Contain '--backup-dir2'   # an encrypted folder has no PikPak holding
        (Get-ArgValue $enc '--log-file') | Should -Not -Be (Get-ArgValue $pair '--log-file')

        # the next run: the pair's problem memory is untouched by the encrypted folder and vice versa
        $script:responder = $null
        $script:calls.Clear()
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.Notified.Count | Should -Be 0
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        @($b | Where-Object { $_[2] -like 'private,*' })[0] | Should -Contain '--resync'
        @($b | Where-Object { $_[2] -like 'pikpak:*' })[0] | Should -Not -Contain '--resync'
    }

    It 'applies the delete safety stop to an encrypted folder' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -Pairs @() -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; NeedsResync = $true; TooManyDeletes = $true } } }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'failed'
        @($i.Issues).Count | Should -Be 1
        $i.Issues[0].Kind | Should -BeExactly 'delete-safety'
        $i.Issues[0].Private | Should -BeTrue
        $i.Issues[0].Pair | Should -BeExactly 'Secret'
        $i.Issues[0].Message | Should -Match '^Secret: more than 10% of the folder would be deleted'
        $script:toasts | Should -Contain $i.Issues[0].Message
        @($r.Errors).Count | Should -Be 1
    }

    It 'resyncs only the encrypted folder named private:Docs' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secretdocs'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Docs'; Priority = 1 }) -PrivatePaths @(@{ Path = $secret; Name = 'Docs' })
        $fp = New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0]
        $fe = New-SyncFolder -Config $cfg -Private $cfg.PrivatePaths[0]
        $hp = (Update-FolderFilterFile -Config $cfg -Folder $fp).Hash
        $he = (Update-FolderFilterFile -Config $cfg -Folder $fe).Hash
        Set-Confirmed $cfg { param($s)
            $s.Pairs['Docs'] = @{ Seeded = $true; FilterHash = $hp; Identity = (Get-FolderIdentity -Folder $fp); LastExit = 0; LastRun = $null }
            $s.Pairs['private:Docs'] = @{ Seeded = $true; FilterHash = $he; Identity = (Get-FolderIdentity -Folder $fe); LastExit = 0; LastRun = $null }
        }
        Invoke-MirrorRun -Config $cfg -Now $script:Now -ForceResync @('PRIVATE:docs') | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 2
        @($b | Where-Object { $_[2] -like 'private,*' })[0] | Should -Contain '--resync'
        @($b | Where-Object { $_[2] -like 'pikpak:*' })[0] | Should -Not -Contain '--resync'

        $script:calls.Clear()
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) -ForceResync @('Docs') | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        @($b | Where-Object { $_[2] -like 'private,*' })[0] | Should -Not -Contain '--resync'
        @($b | Where-Object { $_[2] -like 'pikpak:*' })[0] | Should -Contain '--resync'
    }

    It 'does not toast about plain copies when the global filters change for an encrypted folder' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -Pairs @() -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
        $fe = New-SyncFolder -Config $cfg -Private $cfg.PrivatePaths[0]
        Set-Confirmed $cfg { param($s) $s.Pairs['private:Secret'] = @{ Seeded = $true; FilterHash = 'old'; Identity = (Get-FolderIdentity -Folder $fe); LastExit = 0; LastRun = $null } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' })[0] | Should -Contain '--resync'
        @($script:toasts | Where-Object { $_ -match 'plain copy' }).Count | Should -Be 0
    }

    It 'leaves an existing seeded pair exactly as it was (no resync, same state key, filter file and identity)' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        $id = Get-FolderIdentity -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; Identity = $id; LastExit = 0; LastRun = $null } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0] | Should -Not -Contain '--resync'
        Get-ArgValue $b[0] '--filters-file' | Should -Be ([IO.Path]::Combine($cfg.StateDir, 'filters', 'Alpha.txt'))
        Get-ArgValue $b[0] '--backup-dir1' | Should -Be ([IO.Path]::Combine($cfg.LocalHolding, '2026-10-24', 'Alpha'))
        Get-ArgValue $b[0] '--backup-dir2' | Should -BeExactly 'pikpak:PC-Holding/2026-10-24/Alpha'
        $b[0][2] | Should -BeExactly (Get-TestPlace $cfg 'Alpha')
        Get-ArgValue $b[0] '--log-file' | Should -Match 'bisync-Alpha-'
        $st = Get-MirrorState -StateDir $cfg.StateDir
        @($st.Pairs.Keys) | Should -Be @('Alpha')
        $st.Pairs['Alpha'].Identity | Should -Be $id
        $st.Pairs['Alpha'].FilterHash | Should -Be $f.Hash
    }

    It 'records folder-missing for a missing pair folder without failing the run' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1; Create = $false })
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'ok'
        $i.Issues[0].Kind | Should -BeExactly 'folder-missing'
        $i.Issues[0].Pair | Should -BeExactly 'Alpha'
    }

    It 'skips a folder whose encrypted names cannot be had, with a crypt-names-failed issue, and syncs the others' {
        $root = New-TestRoot
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Inner'; Priority = 2 })
        Set-Confirmed $cfg
        $items = @(Get-SyncRegions -Config $cfg)
        $inner = @($items | Where-Object { $_.Name -eq 'Inner' })[0]
        $inner.RemotePath = $null
        $inner.CryptError = 'crypt-names-failed: rclone cryptdecode exited with code 1'
        $script:fakeFolders = $items
        Mock Get-SyncRegions { $script:fakeFolders }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        @($b | Where-Object { [string]::IsNullOrEmpty($_[2]) }).Count | Should -Be 0
        @($b | ForEach-Object { $_[1] }) | Should -Not -Contain $cfg.Pairs[1].Local
        @($b | ForEach-Object { $_[1] }) | Should -Contain $cfg.Pairs[0].Local
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $issue = @($i.Issues | Where-Object { $_.Kind -eq 'crypt-names-failed' })
        $issue.Count | Should -Be 1
        $issue[0].Pair | Should -BeExactly 'Inner'
        $issue[0].Message | Should -BeExactly 'crypt-names-failed: rclone cryptdecode exited with code 1'
    }

    It 'skips a folder that has no PikPak place (PlaceError) with a place-invalid issue, and syncs the others' {
        $root = New-TestRoot
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Inner'; Priority = 2 })
        Set-Confirmed $cfg
        $items = @(Get-SyncRegions -Config $cfg)
        $inner = @($items | Where-Object { $_.Name -eq 'Inner' })[0]
        $inner.RemotePath = $null
        $inner.PlaceError = "place-invalid: encrypted folder 'D:\' is a drive root and has no parent folder to place it in."
        $script:fakeFolders = $items
        Mock Get-SyncRegions { $script:fakeFolders }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        @($b | Where-Object { [string]::IsNullOrEmpty($_[2]) }).Count | Should -Be 0
        @($b | ForEach-Object { $_[1] }) | Should -Not -Contain $cfg.Pairs[1].Local
        @($b | ForEach-Object { $_[1] }) | Should -Contain $cfg.Pairs[0].Local
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $issue = @($i.Issues | Where-Object { $_.Kind -eq 'place-invalid' })
        $issue.Count | Should -Be 1
        $issue[0].Pair | Should -BeExactly 'Inner'
        $issue[0].Message | Should -BeLike 'place-invalid:*drive root*'
    }

    It 'skips a pair whose nested encrypted folder has no encrypted name: no filter file, no bisync, state untouched, others sync' {
        $root = New-TestRoot
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Docs'; Priority = 1 }, @{ Name = 'Other'; Priority = 2 })
        $secret = Join-Path $cfg.Pairs[0].Local 'ZzNoNameSecret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg.PrivatePaths = @(@{ Path = $secret; Name = 'ZzNoNameSecret' })
        # the encrypted marker name is cached from an earlier run, so Other still has it (Set-RegionEncryptedMarker)
        Set-Confirmed $cfg { param($s) $s.Pairs['Docs'] = @{ Seeded = $true; FilterHash = 'old-hash'; FilterExcludes = ''; Identity = $null; LastExit = 0; LastRun = $null }; $s.EncryptedMarkerName = 'cached-marker' }
        $script:cryptResponder = { param($a) @{ ExitCode = 1; Output = [string[]]@() } }
        $docsFilter = [IO.Path]::Combine($cfg.StateDir, 'filters', 'Docs.txt')
        New-Item -ItemType Directory -Path (Split-Path $docsFilter -Parent) -Force | Out-Null
        [IO.File]::WriteAllLines($docsFilter, [string[]]@('- keep-me'), (New-Object Text.UTF8Encoding $false))
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        # the pair Docs is not synced (the encrypted folder inside it has its own region and place, which needs no name)
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        @($b | Where-Object { $_[1] -eq $cfg.Pairs[0].Local }).Count | Should -Be 0
        @($b | Where-Object { $_[1] -eq $cfg.Pairs[1].Local }).Count | Should -Be 1
        @([IO.File]::ReadAllLines($docsFilter)) | Should -Be @('- keep-me')
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.Pairs['Docs'].FilterHash | Should -Be 'old-hash'
        $st.Pairs['Docs'].Seeded | Should -BeTrue
        $st.Pairs['Docs'].LastExit | Should -Be 0
        $issue = @($st.LastRunInfo.Issues | Where-Object { $_.Kind -eq 'crypt-names-failed' -and $_.Pair -eq 'Docs' })
        $issue.Count | Should -Be 1
        $issue[0].Message | Should -BeLike 'crypt-names-failed*'
    }

    It 'records folder-missing for a missing private folder without failing the run' {
        $root = New-TestRoot
        $cfg = New-TestConfig -Root $root -PrivatePaths @(@{ Path = (Join-Path $root 'nope'); Name = 'Secret' })
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'ok'
        $i.Issues[0].Kind | Should -BeExactly 'folder-missing'
        $i.Issues[0].Pair | Should -BeExactly 'Secret'
        $i.Issues[0].Private | Should -BeTrue
        $i.Issues[0].Message | Should -BeExactly ('Encrypted folder missing, skipped: ' + (Join-Path $root 'nope'))
        @($script:calls | Where-Object { ($_[0] -eq 'bisync' -or $_[0] -eq 'copyto') -and ($_ -join ' ') -match 'private,remote=' }).Count | Should -Be 0
        (Get-MirrorState -StateDir $cfg.StateDir).Notified.ContainsKey('private:Secret|folder-missing') | Should -BeTrue
    }

    It 'records prune-failed with Pair $null' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'delete') { @{ ExitCode = 1 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $i.Result | Should -BeExactly 'failed'
        $i.Issues[0].Kind | Should -BeExactly 'prune-failed'
        $null -eq $i.Issues[0].Pair | Should -BeTrue
        $i.Issues[0].Log | Should -Match 'prune-1'
    }

    It 'syncs only the listed folders' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'A'; Priority = 1 }, @{ Name = 'C'; Priority = 2 }) `
            -PrivatePaths @(@{ Path = $secret; Name = 'B' })
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $before = Get-MirrorState -StateDir $cfg.StateDir
        $before.Notified['A|other'] = '2026-10-23'
        Save-MirrorState -StateDir $cfg.StateDir -State $before
        $script:calls.Clear()
        $later = $script:Now.AddDays(1)
        $r = Invoke-MirrorRun -Config $cfg -Now $later -OnlyFolders @('PRIVATE:b')
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $b.Count | Should -Be 1
        $b[0][2] | Should -BeExactly (Get-TestPlace $cfg 'private:B')
        @($script:calls | Where-Object { $_[0] -eq 'delete' }).Count | Should -Be 0
        @($r.Ran) | Should -Be @('private:B')
        $after = Get-MirrorState -StateDir $cfg.StateDir
        foreach ($k in 'A', 'C') {
            $after.Pairs[$k]['LastRun'] | Should -Be $before.Pairs[$k]['LastRun']
            $after.Pairs[$k]['Seeded'] | Should -BeTrue
        }
        $after.Pairs['private:B']['LastRun'] | Should -Be $later.ToString('o')
        $after.Notified['A|other'] | Should -Be '2026-10-23'
        $after.LastPruneDay | Should -Be '2026-10-24'
        $after.LastSuccess | Should -Be $before.LastSuccess
    }

    It 'a partial run deletes a verified pending old copy; a failure in that step never fails the run' {
        $root = New-TestRoot
        $idA = [guid]::NewGuid().ToString()
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'A'; Priority = 1; Id = $idA }, @{ Name = 'C'; Priority = 2 })
        # A was an encrypted folder: its old copy sits beside it with a scrambled name
        $old = (Get-PlainPlace -Path (Join-Path $root 'watch')) + '/enc-A'
        Set-Confirmed $cfg { param($s) Add-PendingOldCopy -State $s -Raw $old -Id $idA -Name 'A' -Kind 'private' -Now $script:Now }
        # both sides of A measure the same; the old place lists nothing below it
        $script:catResponder = {
            param($a)
            if ($a[0] -eq 'size') { return @{ ExitCode = 0; Output = [string[]]@('{"count":3,"bytes":42}') } }
            if ($a[0] -eq 'lsf') { return @{ ExitCode = 0; Output = [string[]]@() } }
        }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now -OnlyFolders @('A')
        @($r.Ran) | Should -Be @('A')
        $p = @($script:calls | Where-Object { $_[0] -eq 'purge' })
        $p.Count | Should -Be 1
        $p[0][1] | Should -BeExactly ('pikpak:PC-Mirror/' + $old)
        # measured with A's filter file
        $sz = @($script:catCalls | Where-Object { $_[0] -eq 'size' })
        $sz.Count | Should -Be 2
        (Get-ArgValue $sz[0] '--filter-from') | Should -Not -BeNullOrEmpty
        $after = Get-MirrorState -StateDir $cfg.StateDir
        $after.PendingOldCopies.Count | Should -Be 0
        ($script:toasts -join "`n") | Should -Match 'The old copy of A was deleted from PikPak'
        $after.LastRunInfo.Result | Should -Be 'ok'

        # a failure in the step: logged by its type, the run is not failed, the record stays
        Set-Confirmed $cfg { param($s) Add-PendingOldCopy -State $s -Raw $old -Id $idA -Name 'A' -Kind 'private' -Now $script:Now }
        Mock Invoke-PendingOldCopyDeletes { throw 'boom' }
        $script:mlogs = New-Object System.Collections.Generic.List[string]
        Mock Write-MirrorLog { $script:mlogs.Add($Message) }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) -OnlyFolders @('A')
        @($r.Ran) | Should -Be @('A')
        @($r.Errors).Count | Should -Be 0
        $after = Get-MirrorState -StateDir $cfg.StateDir
        $after.LastRunInfo.Result | Should -Be 'ok'
        $after.PendingOldCopies.Count | Should -Be 1
        @($script:mlogs) | Should -Contain 'deleting old copies failed (RuntimeException); tried again at the next sync'
        # no pending record: the step is not run at all
        Set-Confirmed $cfg { param($s) $s.PendingOldCopies.Clear() }
        $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2) -OnlyFolders @('A')
        Should -Invoke Invoke-PendingOldCopyDeletes -Times 1 -Exactly
    }

    It 'a pending old copy is measured with the filter file its region was synced with, also one not from the reconcile pass' {
        $root = New-TestRoot
        $idA = [guid]::NewGuid().ToString()
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'A'; Priority = 1; Id = $idA })
        $old = (Get-PlainPlace -Path (Join-Path $root 'watch')) + '/enc-A'
        Set-Confirmed $cfg { param($s) Add-PendingOldCopy -State $s -Raw $old -Id $idA -Name 'A' -Kind 'private' -Now $script:Now }
        # the reconcile pass hands back no filter file for A: the loop writes its own (Update-FolderFilterFile)
        Mock Invoke-RunReconcile { @{ Skips = @{}; Forced = @(); Dirs = @{}; Filters = @{}; Moved = 0 } }
        $script:catResponder = {
            param($a)
            if ($a[0] -eq 'size') { return @{ ExitCode = 0; Output = [string[]]@('{"count":3,"bytes":42}') } }
            if ($a[0] -eq 'lsf') { return @{ ExitCode = 0; Output = [string[]]@() } }
        }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now -OnlyFolders @('A')
        @($r.Ran) | Should -Be @('A')
        $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $used = Get-ArgValue $b[0] '--filters-file'
        $used | Should -Not -BeNullOrEmpty
        $sz = @($script:catCalls | Where-Object { $_[0] -eq 'size' })
        $sz.Count | Should -Be 2
        foreach ($x in $sz) { (Get-ArgValue $x '--filter-from') | Should -BeExactly $used }
        @($script:calls | Where-Object { $_[0] -eq 'purge' }).Count | Should -Be 1
        (Get-MirrorState -StateDir $cfg.StateDir).PendingOldCopies.Count | Should -Be 0
    }

    It 'an -OnlyFolders run keeps the other folders'' problems on Home' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        # an encrypted folder with the same Name as the pair A: its issue must not be taken for A's
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'A'; Priority = 1 }, @{ Name = 'B'; Priority = 2 }) `
            -PrivatePaths @(@{ Path = $secret; Name = 'A' })
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync' -and ($a[2] -like '*/B' -or $a[2] -like 'private,*')) { @{ ExitCode = 1 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $script:responder = $null
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) -OnlyFolders @('a')
        @($r.Ran) | Should -Be @('A')
        $info = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        $info.Result | Should -Be 'failed'
        $keys = @($info.Issues | ForEach-Object { if ($_.Private) { 'private:' + $_.Pair } else { $_.Pair } } | Sort-Object)
        $keys | Should -Be @('B', 'private:A')
    }

    It 'an -OnlyFolders run replaces the problem of its own folder' {
        $root = New-TestRoot
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'A'; Priority = 1 }, @{ Name = 'B'; Priority = 2 })
        Set-Confirmed $cfg
        $script:responder = { param($a) if ($a[0] -eq 'bisync' -and $a[2] -like '*/A') { @{ ExitCode = 1 } } }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Result | Should -Be 'failed'
        $script:responder = $null
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) -OnlyFolders @('A') | Out-Null
        $info = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
        @($info.Issues | Where-Object { $_ }).Count | Should -Be 0
        $info.Result | Should -Be 'ok'
    }

    It 'an -OnlyFolders run without earlier problems reports ok' {
        $root = New-TestRoot
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'A'; Priority = 1 }, @{ Name = 'B'; Priority = 2 })
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now -OnlyFolders @('B') | Out-Null
        (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Result | Should -Be 'ok'
    }

    It 'with an empty -OnlyFolders syncs every folder and prunes, as before' {
        $root = New-TestRoot
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'A'; Priority = 1 }, @{ Name = 'C'; Priority = 2 })
        Set-Confirmed $cfg
        Invoke-MirrorRun -Config $cfg -Now $script:Now -OnlyFolders @() | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be 2
        @($script:calls | Where-Object { $_[0] -eq 'delete' }).Count | Should -Be 2
    }

    It 'a locked run writes no LastRunInfo' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Set-Confirmed $cfg
        $h = Enter-MirrorLock -StateDir $cfg.StateDir
        try { Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null } finally { Exit-MirrorLock -Handle $h }
        $null -eq (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo | Should -BeTrue
    }

    Context 'folder identity' {
        BeforeAll {
            $script:id1 = '11111111-1111-4111-8111-111111111111'
            $script:id2 = '22222222-2222-4222-8222-222222222222'
            $script:id3 = '33333333-3333-4333-8333-333333333333'
            $script:id9 = '99999999-9999-4999-8999-999999999999'
            function Set-OtherMarker {
                # A marker of another folder (name Other, id9 unless given) in $Path.
                param([string]$Path, [string]$Id = $script:id9, [string]$Name = 'Other')
                $null = Write-FolderMarker -Folder @{ Kind = 'pair'; Name = $Name; Local = $Path; RemotePath = 'pikpak:PC-Mirror/X'; Id = $Id } -Now $script:Now
            }
            function Get-FolderCalls {
                # Every rclone call (bisync, sentinel copyto) that names this local folder.
                param([string]$Local)
                $sent = Join-Path $Local 'RCLONE_TEST'
                @($script:calls | Where-Object { $c = [string[]]$_; ($c -contains $Local) -or ($c -contains $sent) })
            }
            function Get-MarkerJson {
                param([string]$Id, [string]$Name)
                [string[]]@(('{{"app": "pikpak-mirror", "version": 1, "id": "{0}", "kind": "synced", "name": "{1}"}}' -f $Id, $Name))
            }
        }

        It 'skips a paused folder without issue or rclone call' {
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root -Pairs @(
                @{ Name = 'Alpha'; Priority = 1; Id = $script:id1; Paused = $true },
                @{ Name = 'Beta'; Priority = 1; Id = $script:id2 },
                @{ Name = 'Gone'; Priority = 1; Id = $script:id3; Paused = $true; Create = $false }) `
                -PrivatePaths @(@{ Path = (Join-Path $root 'nosecret'); Name = 'Secret'; Paused = $true })
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @(Get-FolderCalls $cfg.Pairs[0].Local).Count | Should -Be 0
            @(Get-FolderCalls (Join-Path $root 'nosecret')).Count | Should -Be 0
            @($r.Ran) | Should -Not -Contain 'Alpha'
            @($r.Ran) | Should -Contain 'Beta'
            @($r.Skipped) | Should -Not -Contain 'Gone'
            @($r.Errors).Count | Should -Be 0
            $script:toasts.Count | Should -Be 0
            Read-FolderMarker -Path $cfg.Pairs[0].Local | Should -BeNullOrEmpty
            $info = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
            @($info.Issues).Count | Should -Be 0
            $info.Result | Should -Be 'ok'
            (Get-MirrorState -StateDir $cfg.StateDir).Pairs.ContainsKey('Alpha') | Should -BeFalse
        }

        It 'writes the marker on the first run and records MarkerWritten' {
            $root = New-TestRoot
            $secret = Join-Path $root 'secret'
            New-Item -ItemType Directory -Path $secret -Force | Out-Null
            $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1; Id = $script:id1 }) `
                -PrivatePaths @(@{ Path = $secret; Name = 'Secret'; Id = $script:id2 })
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($r.Errors).Count | Should -Be 0
            @($r.Ran) | Should -Contain 'Alpha'
            @($r.Ran) | Should -Contain 'private:Secret'
            $m = Read-FolderMarker -Path $cfg.Pairs[0].Local
            $m.Id | Should -Be $script:id1
            $m.FileKind | Should -Be 'pair'
            $m.Kind | Should -Be 'synced'
            $m.Name | Should -Be 'Alpha'
            $m.PikPak | Should -BeExactly (Get-TestPlace $cfg 'Alpha')
            $m.LastPath | Should -Be $cfg.Pairs[0].Local
            ([IO.File]::GetAttributes($m.File) -band [IO.FileAttributes]::Hidden) | Should -Be ([IO.FileAttributes]::Hidden)
            $e = Read-FolderMarker -Path $secret
            $e.Id | Should -Be $script:id2
            $e.FileKind | Should -Be 'private'
            $e.PikPak | Should -BeExactly (Get-TestPlace $cfg 'private:Secret')
            $st = Get-MirrorState -StateDir $cfg.StateDir
            $st.Pairs['Alpha'].MarkerWritten | Should -BeTrue
            $st.Pairs['private:Secret'].MarkerWritten | Should -BeTrue

            # the next run finds its own marker and syncs normally
            $script:calls.Clear()
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @($r.Errors).Count | Should -Be 0
            @($r.Ran) | Should -Contain 'Alpha'
        }

        It 'skips a folder whose marker has another id' {
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1; Id = $script:id1 }, @{ Name = 'Beta'; Priority = 2; Id = $script:id2 })
            Set-OtherMarker $cfg.Pairs[0].Local
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $msg = "Alpha: the folder at {0} is a different folder (it belongs to 'Other'). Nothing was synced. Open PikPak Sync to sort it out." -f $cfg.Pairs[0].Local
            @(Get-FolderCalls $cfg.Pairs[0].Local).Count | Should -Be 0
            @($r.Ran) | Should -Be @('Beta')
            @($r.Errors) | Should -Be @($msg)
            @($r.Skipped) | Should -Not -Contain 'Alpha'
            $script:toasts | Should -Contain $msg
            $info = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
            $info.Result | Should -Be 'failed'
            @($info.Issues).Count | Should -Be 1
            $info.Issues[0].Kind | Should -Be 'folder-identity-mismatch'
            $info.Issues[0].Pair | Should -Be 'Alpha'
            $info.Issues[0].Message | Should -BeExactly $msg
            $info.Issues[0].Private | Should -BeFalse
            (Read-FolderMarker -Path $cfg.Pairs[0].Local).Id | Should -Be $script:id9
            @($script:catCalls | Where-Object { ($_ -join ' ') -match 'Alpha' }).Count | Should -Be 0
        }

        It 'skips a folder whose marker is invalid' {
            $root = New-TestRoot
            $secret = Join-Path $root 'secret'
            New-Item -ItemType Directory -Path $secret -Force | Out-Null
            $cfg = New-TestConfig -Root $root -Pairs @() -PrivatePaths @(@{ Path = $secret; Name = 'Secret'; Id = $script:id1 })
            $bad = Join-Path $secret '.pikpak-encrypted.json'
            [IO.File]::WriteAllText($bad, '{ not json', (New-Object Text.UTF8Encoding $false))
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $msg = "Secret: the folder at {0} is a different folder (it belongs to 'unknown'). Nothing was synced. Open PikPak Sync to sort it out." -f $secret
            @(Get-FolderCalls $secret).Count | Should -Be 0
            @($r.Errors) | Should -Be @($msg)
            $issue = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Issues[0]
            $issue.Kind | Should -Be 'folder-identity-mismatch'
            $issue.Pair | Should -Be 'Secret'
            $issue.Private | Should -BeTrue
            [IO.File]::ReadAllText($bad) | Should -BeExactly '{ not json'
        }

        It 'skips a folder whose marker disappeared after it was written' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1; Id = $script:id1 })
            Set-Confirmed $cfg
            Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
            $file = (Read-FolderMarker -Path $cfg.Pairs[0].Local).File
            [IO.File]::SetAttributes($file, [IO.FileAttributes]::Normal)
            [IO.File]::Delete($file)
            $script:calls.Clear()
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            $msg = 'Alpha: the folder at {0} has lost its ID file, so it may be a different folder. Nothing was synced. Open PikPak Sync to sort it out.' -f $cfg.Pairs[0].Local
            $script:calls.Count | Should -Be 0
            @($r.Errors) | Should -Be @($msg)
            @($r.Ran).Count | Should -Be 0
            $issue = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Issues[0]
            $issue.Kind | Should -Be 'folder-marker-missing'
            $issue.Message | Should -BeExactly $msg
            Read-FolderMarker -Path $cfg.Pairs[0].Local | Should -BeNullOrEmpty
            (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].MarkerWritten | Should -BeTrue
        }

        It 'skips both entries with the same Id, also when one is paused' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(
                @{ Name = 'Alpha'; Priority = 1; Id = $script:id1 }, @{ Name = 'Beta'; Priority = 1; Id = $script:id1.ToUpperInvariant() })
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be 0
            @($r.Errors) | Should -Be @(
                'Alpha: another folder (Beta) has the same ID, so nothing was synced. Open PikPak Sync to choose.',
                'Beta: another folder (Alpha) has the same ID, so nothing was synced. Open PikPak Sync to choose.')
            $issues = @((Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Issues)
            @($issues | ForEach-Object { $_.Kind }) | Should -Be @('folder-duplicate-id', 'folder-duplicate-id')
            @($issues | ForEach-Object { $_.Pair }) | Should -Be @('Alpha', 'Beta')
            Read-FolderMarker -Path $cfg.Pairs[0].Local | Should -BeNullOrEmpty
            Read-FolderMarker -Path $cfg.Pairs[1].Local | Should -BeNullOrEmpty

            # one of the two paused: the other is still skipped, the paused one raises nothing; others sync
            $script:calls.Clear()
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(
                @{ Name = 'Alpha'; Priority = 1; Id = $script:id1 }, @{ Name = 'Gamma'; Priority = 1; Id = $script:id1; Paused = $true },
                @{ Name = 'Delta'; Priority = 1; Id = $script:id2 })
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($r.Errors) | Should -Be @('Alpha: another folder (Gamma) has the same ID, so nothing was synced. Open PikPak Sync to choose.')
            @($r.Ran) | Should -Be @('Delta')
            @(Get-FolderCalls $cfg.Pairs[0].Local).Count | Should -Be 0
            @(Get-FolderCalls $cfg.Pairs[1].Local).Count | Should -Be 0
            $issues = @((Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Issues)
            $issues.Count | Should -Be 1
            $issues[0].Kind | Should -Be 'folder-duplicate-id'
        }

        It 'checks the PikPak marker only when resyncing' {
            $root = New-TestRoot
            $secret = Join-Path $root 'secret'
            New-Item -ItemType Directory -Path $secret -Force | Out-Null
            $id4 = '44444444-4444-4444-8444-444444444444'
            $id5 = '55555555-5555-4555-8555-555555555555'
            $cfg = New-TestConfig -Root $root -Pairs @(
                @{ Name = 'Alpha'; Priority = 1; Id = $script:id1 }, @{ Name = 'Beta'; Priority = 2; Id = $script:id2 },
                @{ Name = 'Gamma'; Priority = 3; Id = $script:id3 }, @{ Name = 'Delta'; Priority = 4; Id = $id4 }) `
                -PrivatePaths @(@{ Path = $secret; Name = 'Secret'; Id = $id5 })
            # Alpha is seeded with its marker in place: no resync, so no cat
            $alpha = New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0]
            $f = Update-FolderFilterFile -Config $cfg -Folder $alpha
            $ident = Get-FolderIdentity -Folder $alpha
            $null = Write-FolderMarker -Folder $alpha -Now $script:Now
            Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ Seeded = $true; FilterHash = $f.Hash; Identity = $ident; LastExit = 0; LastRun = $null; MarkerWritten = $true } }
            $script:logDirOk = $true
            $script:catResponder = {
                param($a)
                $ld = [IO.Path]::GetDirectoryName((Get-ArgValue $a '--log-file'))
                if (-not (Test-Path -LiteralPath $ld)) { $script:logDirOk = $false }
                if ($a[1] -like '*/Beta/*') { return @{ ExitCode = 4; Output = [string[]]@() } }
                if ($a[1] -like '*/Gamma/*') { return @{ ExitCode = 0; Output = (Get-MarkerJson $script:id9 'Elsewhere') } }
                if ($a[1] -like '*/Delta/*') { return @{ ExitCode = 1; Output = [string[]]@() } }
                @{ ExitCode = 0; Output = (Get-MarkerJson '55555555-5555-4555-8555-555555555555' 'Secret') }
            }
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $targets = @($script:catCalls | ForEach-Object { $_[1] })
            $targets | Should -Be @(((Get-TestPlace $cfg 'private:Secret') + '/.pikpak-encrypted.json'), ((Get-TestPlace $cfg 'Beta') + '/.pikpak-sync.json'),
                ((Get-TestPlace $cfg 'Gamma') + '/.pikpak-sync.json'), ((Get-TestPlace $cfg 'Delta') + '/.pikpak-sync.json'))
            foreach ($c in $script:catCalls) { $c[0] | Should -Be 'cat'; Get-ArgValue $c '--log-file' | Should -Not -BeNullOrEmpty }
            $script:logDirOk | Should -BeTrue
            @($r.Ran) | Should -Be @('Alpha', 'private:Secret', 'Beta')
            @(Get-FolderCalls $cfg.Pairs[2].Local).Count | Should -Be 0
            @(Get-FolderCalls $cfg.Pairs[3].Local).Count | Should -Be 0
            $gmsg = "Gamma: the PikPak copy at $(Get-TestPlace $cfg 'Gamma') belongs to another folder ('Elsewhere'). Nothing was synced. Open PikPak Sync to sort it out."
            $dmsg = "Delta: couldn't read the ID file in PikPak, so nothing was synced. It is tried again at the next sync."
            $issues = @((Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Issues)
            $issues.Count | Should -Be 2
            $issues[0].Pair | Should -Be 'Gamma'
            $issues[0].Kind | Should -Be 'folder-identity-mismatch'
            $issues[0].Message | Should -BeExactly $gmsg
            $issues[1].Pair | Should -Be 'Delta'
            $issues[1].Kind | Should -Be 'other'
            $issues[1].Message | Should -BeExactly $dmsg
            $issues[1].Log | Should -Not -BeNullOrEmpty
            @($r.Errors).Count | Should -Be 2
            $script:toasts | Should -Contain $gmsg
            $script:toasts | Should -Contain $dmsg
            # the PC marker is written before the PikPak check
            (Read-FolderMarker -Path $cfg.Pairs[2].Local).Id | Should -Be $script:id3
            $beta = @(Get-FolderCalls $cfg.Pairs[1].Local)
            $beta[0][0] | Should -Be 'copyto'
            $beta[1] | Should -Contain '--resync'

            # once seeded, no more cat for those folders
            $script:catCalls.Clear()
            $script:calls.Clear()
            $script:catResponder = $null
            Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
            @($script:catCalls | Where-Object { $_[1] -like '*/Beta/*' -or $_[1] -like 'private:*' -or $_[1] -like '*/Alpha/*' }).Count | Should -Be 0
        }

        It 'I1b: AcceptRemoteId skips the PikPak ID check once, the resync runs, and the flag is cleared' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1; Id = $script:id1 })
            Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ AcceptRemoteId = $true } }
            $script:catResponder = { param($a) @{ ExitCode = 0; Output = (Get-MarkerJson $script:id9 'Elsewhere') } }
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($r.Errors).Count | Should -Be 0
            @($r.Ran) | Should -Be @('Alpha')
            $script:catCalls.Count | Should -Be 0
            $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
            $b.Count | Should -Be 1
            $b[0] | Should -Contain '--resync'
            (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].ContainsKey('AcceptRemoteId') | Should -BeFalse

            # the next resync checks PikPak again
            $script:calls.Clear()
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) -ForceResync @('Alpha')
            $script:catCalls.Count | Should -Be 1
            @($r.Ran).Count | Should -Be 0
        }

        It 'I1b: a budget stop keeps AcceptRemoteId for the resync that carries on' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1; Id = $script:id1 })
            Set-Confirmed $cfg { param($s) $s.Pairs['Alpha'] = @{ AcceptRemoteId = $true } }
            $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 8; BudgetHit = $true } } }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $script:catCalls.Count | Should -Be 0
            (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha']['AcceptRemoteId'] | Should -BeTrue
        }

        It 'the "Use this folder anyway" and budget log lines name an encrypted folder by its Id' {
            $root = New-TestRoot
            $lock = Join-Path $root 'Lock'
            New-Item -ItemType Directory -Path $lock -Force | Out-Null
            $cfg = New-TestConfig -Root $root -Pairs @() -PrivatePaths @(@{ Path = $lock; Name = 'Lock'; Id = $script:id2 })
            Set-Confirmed $cfg { param($s) $s.Pairs['private:Lock'] = @{ AcceptRemoteId = $true } }
            $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 8; BudgetHit = $true } } }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $logFile = Join-Path $cfg.StateDir ('logs\' + (Get-Date).ToString('yyyy-MM-dd') + '.log')
            $text = Get-Content -LiteralPath $logFile -Raw
            $text | Should -Match ([regex]::Escape('encrypted folder (Id ' + $script:id2 + '): PikPak ID check skipped once (Use this folder anyway)'))
            $text | Should -Match ([regex]::Escape('encrypted folder (Id ' + $script:id2 + '): run budget reached, continues at the next sync'))
            $text | Should -Not -Match 'Lock'
        }

        It 'Get-FolderLogName: the Name of a pair, the Id of an encrypted folder, no Id no name' {
            Get-FolderLogName -Folder @{ Kind = 'pair'; Name = 'Docs'; Id = $script:id1 } | Should -BeExactly 'Docs'
            Get-FolderLogName -Folder @{ Kind = 'private'; Name = 'Lock'; Id = $script:id2 } | Should -BeExactly ('encrypted folder (Id ' + $script:id2 + ')')
            Get-FolderLogName -Folder @{ Kind = 'private'; Name = 'Lock'; Id = $null } | Should -BeExactly 'encrypted folder'
            Get-FolderLogName -Folder @{ Kind = 'pair'; Name = 'Sub'; Id = $script:id1; InEncrypted = $true } | Should -BeExactly ('encrypted folder (Id ' + $script:id1 + ')')
        }

        It 'keeps excluding a paused encrypted folder inside a synced folder' {
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1; Id = $script:id1 })
            $secret = Join-Path $cfg.Pairs[0].Local 'Secret'
            New-Item -ItemType Directory -Path $secret -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $secret; Name = 'Secret'; Id = $script:id2; Paused = $true })
            # the Describe's Invoke-RcloneOutput mock answers the cryptdecode of Secret (and of the marker name)
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($r.Ran) | Should -Be @('Alpha')
            @(Get-FolderCalls $secret).Count | Should -Be 0
            $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
            $b.Count | Should -Be 1
            $rules = [IO.File]::ReadAllLines((Get-ArgValue $b[0] '--filters-file'))
            $rules | Should -Contain '- /Secret/**'
            Get-ArgValue $b[0] '--exclude-if-present' | Should -BeExactly '.pikpak-encrypted.json'
        }

        It 'writes the ID file of a synced folder inside an encrypted folder without lastPath' {
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1; Id = $script:id1 })
            $q = Join-Path $root 'Q'
            $inner = Join-Path $q 'R'
            New-Item -ItemType Directory -Path $inner -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $q; Name = 'Q' })
            $cfg.Pairs = @($cfg.Pairs) + @(@{ Name = 'R'; Local = $inner; Remote = (Get-PlainPlace -Path $inner); Priority = 2; Id = $script:id2 })
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($r.Ran) | Should -Contain 'R'
            $text = [IO.File]::ReadAllText((Join-Path $inner '.pikpak-sync.json'))
            ($text | ConvertFrom-Json).PSObject.Properties.Name | Should -Not -Contain 'lastPath'
            # a top-level synced folder keeps it
            (Read-FolderMarker -Path $cfg.Pairs[0].Local).LastPath | Should -Be $cfg.Pairs[0].Local
        }

        It 'leaves a folder without Id as before' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($r.Ran) | Should -Be @('Alpha')
            @($r.Errors).Count | Should -Be 0
            Read-FolderMarker -Path $cfg.Pairs[0].Local | Should -BeNullOrEmpty
            $script:catCalls.Count | Should -Be 0
            (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Alpha'].ContainsKey('MarkerWritten') | Should -BeFalse
        }
    }

    Context 'regions and the layout gate' {
        BeforeEach {
            $script:TreeCryptCache = $null
            # cryptdecode --reverse: every name after '--' gets 'enc-<name>' unless $script:cryptFail is set.
            $script:cryptFail = $false
            $script:cryptResponder = {
                param($a)
                if ($script:cryptFail) { return @{ ExitCode = 1; Output = [string[]]@() } }
                $i = [array]::IndexOf($a, '--')
                $out = @($a | Select-Object -Skip ($i + 1) | ForEach-Object { "$_`tenc-$_" })
                @{ ExitCode = 0; Output = [string[]]$out }
            }
        }
        AfterEach { $script:TreeCryptCache = $null }

        It 'does not bisync at all without Layout tree, and reports layout-migration-needed without failing' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            $cfg.Remove('Layout')
            # with an encrypted folder too, so no encrypted names are asked for either
            $e = Join-Path $cfg.Pairs[0].Local 'E'
            New-Item -ItemType Directory -Path $e -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $e; Name = 'E' })
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            # no rclone call of any kind (no bisync, sentinel, prune, cat or cryptdecode)
            $script:calls.Count | Should -Be 0
            $script:catCalls.Count | Should -Be 0
            $script:cryptCalls.Count | Should -Be 0
            Should -Invoke Invoke-Rclone -Times 0 -Exactly
            Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
            $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
            $issue = @($i.Issues | Where-Object { $_.Kind -eq 'layout-migration-needed' })
            $issue.Count | Should -Be 1
            $issue[0].Message | Should -BeExactly 'PikPak needs to be reorganised for the new folder tree. Open PikPak Sync to start it.'
            $i.Result | Should -Be 'migration-needed'
            @($r.Errors).Count | Should -Be 0
            @($script:toasts | Where-Object { $_ -eq 'PikPak needs to be reorganised for the new folder tree. Open PikPak Sync to start it.' }).Count | Should -Be 1
            # notified once: a second run the same day does not toast again
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @($script:toasts | Where-Object { $_ -like 'PikPak needs to be reorganised*' }).Count | Should -Be 1
        }

        It 'Amendment B: a gated run is not a success: LastSuccess is unchanged and Result is not ok' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            $cfg.Remove('Layout')
            Set-Confirmed $cfg { param($s) $s.LastSuccess = '2026-10-23T10:00:00.0000000' }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $st = Get-MirrorState -StateDir $cfg.StateDir
            $st.LastSuccess | Should -Be '2026-10-23T10:00:00.0000000'
            $st.LastRunInfo.Result | Should -Be 'migration-needed'
            $st.LastRunInfo.Result | Should -Not -Be 'ok'
            # and a gated run on a PC that never synced leaves LastSuccess empty
            $cfg2 = New-TestConfig -Root (New-TestRoot)
            $cfg2.Remove('Layout')
            Set-Confirmed $cfg2
            $null = Invoke-MirrorRun -Config $cfg2 -Now $script:Now
            (Get-MirrorState -StateDir $cfg2.StateDir).LastSuccess | Should -BeNullOrEmpty
        }

        It 'Amendment B: a gated install still gets the stale-success warning' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            $cfg.Remove('Layout')
            Set-Confirmed $cfg { param($s) $s.LastSuccess = '2026-10-01T00:00:00.0000000' }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($script:toasts) | Should -Contain 'No successful sync for 3+ days'
            (Get-MirrorState -StateDir $cfg.StateDir).LastSuccess | Should -Be '2026-10-01T00:00:00.0000000'
        }

        It 'Amendment B: a gated install with a recent success gets no stale warning' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            $cfg.Remove('Layout')
            Set-Confirmed $cfg { param($s) $s.LastSuccess = '2026-10-24T10:00:00.0000000' }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($script:toasts | Where-Object { $_ -like 'No successful sync*' }).Count | Should -Be 0
        }

        It 'syncs a plain folder and the encrypted folder inside it as two regions, excluded on both sides' {
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root
            $e = Join-Path $cfg.Pairs[0].Local 'E'
            New-Item -ItemType Directory -Path $e -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $e; Name = 'E' })
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
            $b.Count | Should -Be 2
            $alpha = @($b | Where-Object { $_[1] -eq $cfg.Pairs[0].Local })
            $alpha.Count | Should -Be 1
            $rules = [IO.File]::ReadAllLines((Get-ArgValue $alpha[0] '--filters-file'))
            $rules | Should -Contain '- /E/**'
            $rules | Should -Contain '- /enc-E/**'
            @($b | Where-Object { $_[1] -eq $e }).Count | Should -Be 1
            @($r.Ran | Sort-Object) | Should -Be @('Alpha', 'private:E')
        }

        It 'skips a region whose encrypted names fail (crypt-names-failed) and still syncs an unrelated pair' {
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $e = Join-Path $cfg.Pairs[0].Local 'E'
            New-Item -ItemType Directory -Path $e -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $e; Name = 'E' })
            # the encrypted marker name is cached from an earlier run, so the unrelated pair still has it
            Set-Confirmed $cfg { param($s) $s.EncryptedMarkerName = 'cached-marker' }
            $script:cryptFail = $true
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
            @($b | ForEach-Object { $_[1] }) | Should -Not -Contain $cfg.Pairs[0].Local
            @($b | ForEach-Object { $_[1] }) | Should -Contain $cfg.Pairs[1].Local
            $beta = @($b | Where-Object { $_[1] -eq $cfg.Pairs[1].Local })[0]
            @(for ($k = 0; $k -lt $beta.Count - 1; $k++) { if ($beta[$k] -eq '--exclude-if-present') { $beta[$k + 1] } }) |
                Should -Be @('.pikpak-encrypted.json', 'cached-marker')
            $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
            $issue = @($i.Issues | Where-Object { $_.Kind -eq 'crypt-names-failed' -and $_.Pair -eq 'Alpha' })
            $issue.Count | Should -Be 1
            $issue[0].Message | Should -BeLike 'crypt-names-failed:*'
        }

        It 'excludes by the encrypted marker name on PikPak and caches that name in state' {
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $e = Join-Path $cfg.Pairs[0].Local 'E'
            New-Item -ItemType Directory -Path $e -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $e; Name = 'E' })
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
            foreach ($pl in @($cfg.Pairs[0].Local, $cfg.Pairs[1].Local)) {
                $x = @($b | Where-Object { $_[1] -eq $pl })[0]
                @(for ($k = 0; $k -lt $x.Count - 1; $k++) { if ($x[$k] -eq '--exclude-if-present') { $x[$k + 1] } }) |
                    Should -Be @('.pikpak-encrypted.json', 'enc-.pikpak-encrypted.json')
            }
            $x = @($b | Where-Object { $_[1] -eq $e })[0]
            @(for ($k = 0; $k -lt $x.Count - 1; $k++) { if ($x[$k] -eq '--exclude-if-present') { $x[$k + 1] } }) | Should -Be @('.pikpak-sync.json')
            (Get-MirrorState -StateDir $cfg.StateDir).EncryptedMarkerName | Should -BeExactly 'enc-.pikpak-encrypted.json'
        }

        It 'skips every plain region (crypt-names-failed) when the encrypted marker name cannot be had and none is cached' {
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $s = Join-Path $root 'secret'
            New-Item -ItemType Directory -Path $s -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $s; Name = 'Secret' })
            Set-Confirmed $cfg
            $script:cryptFail = $true
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $b = @($script:calls | Where-Object { $_[0] -eq 'bisync' } | ForEach-Object { $_[1] })
            $b | Should -Be @($s)
            @($r.Ran) | Should -Be @('private:Secret')
            $i = (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo
            @($i.Issues | Where-Object { $_.Kind -eq 'crypt-names-failed' } | ForEach-Object { $_.Pair } | Sort-Object) | Should -Be @('Alpha', 'Beta')
            (Get-MirrorState -StateDir $cfg.StateDir).EncryptedMarkerName | Should -BeNullOrEmpty
        }

        It 'prunes no private: target, even with encrypted folders' {
            $root = New-TestRoot
            $secret = Join-Path $root 'secret'
            New-Item -ItemType Directory -Path $secret -Force | Out-Null
            $cfg = New-TestConfig -Root $root -PrivatePaths @(@{ Path = $secret; Name = 'Secret' })
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $targets = @($script:calls | Where-Object { $_[0] -eq 'delete' } | ForEach-Object { [string]$_[1] })
            $targets.Count | Should -Be 2
            @($targets | Where-Object { $_.StartsWith('private:') }).Count | Should -Be 0
        }

        It 'iterates Get-SyncRegions, not every entry: a stopped folder is not synced' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $cfg.Pairs[1].Stopped = $true
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($script:calls | Where-Object { $_[0] -eq 'bisync' } | ForEach-Object { $_[1] }) | Should -Be @($cfg.Pairs[0].Local)
            @($r.Ran) | Should -Be @('Alpha')
        }
    }

    Context 'reconcile before syncing' {
        BeforeAll {
            function Get-DirId { param([string]$Path) [string](Read-DirectoryId -Path $Path).Id }
            function Get-Issue {
                param($Config, [string]$Pair)
                @((Get-MirrorState -StateDir $Config.StateDir).LastRunInfo.Issues | Where-Object { $_.Pair -eq $Pair })
            }
            function Get-BisyncLocals { @($script:calls | Where-Object { $_[0] -eq 'bisync' } | ForEach-Object { [string]$_[1] }) }
            function Get-Bisync {
                # the arguments of the first bisync of -Local
                param([string]$Local)
                foreach ($c in $script:calls) { if ($c[0] -eq 'bisync' -and $c[1] -eq $Local) { return $c } }
            }
            function Get-RemoteCalls { param([string]$Verb) @($script:catCalls | Where-Object { $_[0] -eq $Verb }) }
            function New-MoveResponder {
                # PikPak as the moves see it: the source of a move (a place ending in one of -Sources) is there, every
                # other place is free; moveto exits 0, or -MovetoExit for a source matching -FailFrom.
                param([string[]]$Sources, [string]$FailFrom, [int]$MovetoExit = 1)
                $src = $Sources; $ff = $FailFrom; $mx = $MovetoExit
                {
                    param($a)
                    if ($a[0] -eq 'lsf' -and @($a) -contains '--max-depth') {
                        foreach ($s in $src) { if ($a[1] -like ('*/' + $s)) { return @{ ExitCode = 0; Output = [string[]]@() } } }
                        return @{ ExitCode = 3; Output = [string[]]@() }
                    }
                    if ($a[0] -eq 'moveto') {
                        if ($ff -and $a[1] -like ('*/' + $ff)) { return @{ ExitCode = $mx; Output = [string[]]@() } }
                        return @{ ExitCode = 0; Output = [string[]]@() }
                    }
                    $null
                }.GetNewClosure()
            }
        }

        It 'an unchanged tree makes no PikPak request (no lsf, no moveto) and indexes every directory after the sync' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            $sub = Join-Path $cfg.Pairs[0].Local 'Sub\Deep'
            New-Item -ItemType Directory -Path $sub -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $script:catCalls.Clear(); $script:calls.Clear()
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-RemoteCalls 'lsf').Count | Should -Be 0
            @(Get-RemoteCalls 'moveto').Count | Should -Be 0
            @(Get-BisyncLocals) | Should -Be @($cfg.Pairs[0].Local)
            Get-Bisync $cfg.Pairs[0].Local | Should -Not -Contain '--resync'
            $r.Moved | Should -Be 0
            $index = Get-IdIndex -Config $cfg
            foreach ($p in @($cfg.Pairs[0].Local, (Join-Path $cfg.Pairs[0].Local 'Sub'), $sub)) {
                $id = Get-DirId $p
                $id | Should -Not -BeNullOrEmpty
                $index[$id].Path | Should -BeExactly $p
                $index[$id].Kind | Should -Be 'pair'
            }
        }

        It 'moves a moved subdirectory in PikPak before any bisync, saves the index first, and resyncs both regions' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
            New-Item -ItemType Directory -Path (Join-Path $a 'Sub\Deep') -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $subId = Get-DirId (Join-Path $a 'Sub')
            $deepId = Get-DirId (Join-Path $a 'Sub\Deep')
            Move-Item -LiteralPath (Join-Path $a 'Sub') -Destination (Join-Path $b 'Sub')
            $script:catCalls.Clear(); $script:calls.Clear(); $script:seq.Clear(); $script:toasts.Clear()
            $script:catResponder = New-MoveResponder -Sources @('watch/Alpha/Sub')
            $script:atBisync = $null
            $script:rcfg = $cfg
            $script:responder = { param($x) if ($x[0] -eq 'bisync' -and $null -eq $script:atBisync) { $script:atBisync = Get-IdIndex -Config $script:rcfg }; $null }
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            $mv = @(Get-RemoteCalls 'moveto')
            $mv.Count | Should -Be 1
            $mv[0][1] | Should -BeLike '*/watch/Alpha/Sub'
            $mv[0][2] | Should -BeLike '*/watch/Beta/Sub'
            $script:seq.IndexOf('out:moveto') | Should -BeLessThan $script:seq.IndexOf('bisync')
            $script:seq.IndexOf('out:moveto') | Should -BeGreaterOrEqual 0
            # the index was saved after the move phase, before the first bisync
            $script:atBisync[$subId].Path | Should -BeExactly (Join-Path $b 'Sub')
            $script:atBisync[$deepId].Path | Should -BeExactly (Join-Path $b 'Sub\Deep')
            Get-Bisync $a | Should -Contain '--resync'
            Get-Bisync $b | Should -Contain '--resync'
            $r.Moved | Should -Be 1
            @($r.Ran | Sort-Object) | Should -Be @('Alpha', 'Beta')
            $script:toasts | Should -Contain 'Moved 1 folder(s) in PikPak to match your PC.'
            (Get-IdIndex -Config $cfg)[$subId].Path | Should -BeExactly (Join-Path $b 'Sub')
        }

        It 'a failed move skips the regions it touches with its issue; the others still sync, their state unchanged' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 }, @{ Name = 'Gamma'; Priority = 3 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local; $g = $cfg.Pairs[2].Local
            New-Item -ItemType Directory -Path (Join-Path $a 'Sub') -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $before = (Get-MirrorState -StateDir $cfg.StateDir).Pairs
            Move-Item -LiteralPath (Join-Path $a 'Sub') -Destination (Join-Path $b 'Sub')
            $script:calls.Clear()
            $script:catResponder = New-MoveResponder -Sources @('watch/Alpha/Sub') -FailFrom 'watch/Alpha/Sub'
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-BisyncLocals) | Should -Be @($g)
            foreach ($n in @('Alpha', 'Beta')) {
                $i = @(Get-Issue $cfg $n)
                $i.Count | Should -Be 1
                $i[0].Kind | Should -Be 'move-failed'
                $i[0].Message | Should -BeLike 'PikPak could not move *'
                $i[0].Log | Should -Not -BeNullOrEmpty
                $s = (Get-MirrorState -StateDir $cfg.StateDir).Pairs[$n]
                $s.LastRun | Should -Be $before[$n].LastRun
            }
            @($r.Skipped) | Should -Contain 'Alpha'
            @($r.Errors).Count | Should -Be 2
            @($r.Ran) | Should -Be @('Gamma')
            $r.Moved | Should -Be 0
        }

        It 'I3: a failed move inside an encrypted folder keeps its paths and name out of the log; the toast text is unchanged' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            $lock = Join-Path (Split-Path $cfg.Pairs[0].Local -Parent) 'Lock'
            New-Item -ItemType Directory -Path (Join-Path $lock 'A\Sub'), (Join-Path $lock 'B') -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $lock; Name = 'Lock'; Id = (New-FolderId) })
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            Move-Item -LiteralPath (Join-Path $lock 'A\Sub') -Destination (Join-Path $lock 'B\Sub')
            $script:calls.Clear(); $script:catCalls.Clear()
            # PikPak: every source is there, every moveto fails
            $script:catResponder = {
                param($a)
                if ($a[0] -eq 'lsf' -and @($a) -contains '--max-depth') {
                    if ($a[1] -like '*/enc-A/enc-Sub' -or $a[1] -like '*/A/Sub') { return @{ ExitCode = 0; Output = [string[]]@() } }
                    return @{ ExitCode = 3; Output = [string[]]@() }
                }
                if ($a[0] -eq 'moveto') { return @{ ExitCode = 1; Output = [string[]]@() } }
                $null
            }
            $script:shown = New-Object System.Collections.Generic.List[string]
            $script:logged = New-Object System.Collections.Generic.List[string]
            Mock Send-MirrorToast -MockWith {
                param([string]$Title, [string]$Message, $Config, [string]$LogMessage)
                $script:shown.Add($Message)
                $t = $Message; if (-not [string]::IsNullOrEmpty($LogMessage)) { $t = $LogMessage }
                $script:logged.Add('Notify: ' + $t)
            }
            Mock Write-MirrorLog { $script:logged.Add([string]$Message) }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            $i = @(Get-Issue $cfg 'Lock')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'move-failed'
            # the toast still names the folders
            @($script:shown | Where-Object { $_ -like 'PikPak could not move *' -and $_ -match 'Sub' }).Count | Should -Be 1
            # the same problem again today: only logged, by Id and kind too
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2)
            @($script:logged | Where-Object { $_ -like 'Notify (already shown today): *' }).Count | Should -BeGreaterThan 0
            $notes = @($script:logged | Where-Object { $_ -like 'Notify*' })
            $notes.Count | Should -BeGreaterThan 1
            foreach ($l in $script:logged) {
                $l | Should -Not -Match 'Lock'
                $l | Should -Not -Match 'Sub'
                $l | Should -Not -Match ([regex]::Escape($lock))
            }
            @($notes | Where-Object { $_ -match ('encrypted folder \(Id {0}\): move-failed' -f [regex]::Escape([string]$cfg.PrivatePaths[0].Id)) }).Count | Should -Be 2
        }

        It 'I3: a move failure that touches an encrypted folder logs a synced region by its Name and kind only' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            $a = $cfg.Pairs[0].Local
            $lock = Join-Path $a 'Lock'
            New-Item -ItemType Directory -Path $lock, (Join-Path $a 'Into') -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $lock; Name = 'Lock'; Id = (New-FolderId) })
            Set-Confirmed $cfg
            $script:lockPath = $lock; $script:alphaPath = $a
            $script:shown = New-Object System.Collections.Generic.List[string]
            $script:logged = New-Object System.Collections.Generic.List[string]
            Mock Send-MirrorToast -MockWith {
                param([string]$Title, [string]$Message, $Config, [string]$LogMessage)
                $script:shown.Add($Message)
                $t = $Message; if (-not [string]::IsNullOrEmpty($LogMessage)) { $t = $LogMessage }
                $script:logged.Add('Notify: ' + $t)
            }
            Mock Write-MirrorLog { $script:logged.Add([string]$Message) }
            # a failed move of the encrypted folder Lock (into Alpha\Into): reported on the synced region Alpha
            Mock Invoke-RunReconcile {
                @{ Moved = 0; Forced = @(); Filters = @{}; Dirs = @{}
                    Skips = @{ 'Alpha' = @{ Kind = 'move-failed'; Message = ('PikPak could not move {0} to {1}. See the log: x' -f $script:lockPath, (Join-Path $script:alphaPath 'Into\Lock')); Log = 'x'; Encrypted = $true } } }
            }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($script:shown | Where-Object { $_ -like 'PikPak could not move *Lock*' }).Count | Should -Be 1
            foreach ($l in $script:logged) { $l | Should -Not -Match 'Lock' }
            @($script:logged | Where-Object { $_ -ceq 'Notify: Alpha: move-failed' }).Count | Should -Be 1
        }

        It 'I3: a duplicate ID where one folder is inside an encrypted folder leaves no Lock or path in the log; the toast still names both' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            $a = $cfg.Pairs[0].Local
            $lock = Join-Path (Split-Path $a -Parent) 'Lock'
            New-Item -ItemType Directory -Path (Join-Path $a 'X'), $lock -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $lock; Name = 'Lock'; Id = (New-FolderId) })
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            # Alpha\X renamed to Alpha\Z, and its ID file copied into a new Lock\Y: two holders, the index at a third path
            Rename-Item -LiteralPath (Join-Path $a 'X') -NewName 'Z'
            New-Item -ItemType Directory -Path (Join-Path $lock 'Y') -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $a 'Z\.pikpak-id') -Destination (Join-Path $lock 'Y\.pikpak-id') -Force
            $script:shown = New-Object System.Collections.Generic.List[string]
            $script:logged = New-Object System.Collections.Generic.List[string]
            Mock Send-MirrorToast -MockWith {
                param([string]$Title, [string]$Message, $Config, [string]$LogMessage)
                $script:shown.Add($Message)
                $t = $Message; if (-not [string]::IsNullOrEmpty($LogMessage)) { $t = $LogMessage }
                $script:logged.Add('Notify: ' + $t)
            }
            Mock Write-MirrorLog { $script:logged.Add([string]$Message) }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-Issue $cfg 'Alpha')[0].Kind | Should -Be 'folder-duplicate-id'
            @($script:shown | Where-Object { $_ -like 'Two folders carry the same ID:*' -and $_ -match 'Lock' }).Count | Should -BeGreaterThan 0
            @($script:logged | Where-Object { $_ -ceq 'Notify: Alpha: folder-duplicate-id' }).Count | Should -Be 1
            foreach ($l in $script:logged) {
                $l | Should -Not -Match 'Lock'
                $l | Should -Not -Match ([regex]::Escape($lock))
            }
        }

        It 'moves after a failed one are deferred: the regions they touch are skipped with move-deferred' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 1 },
                @{ Name = 'Delta'; Priority = 1 }, @{ Name = 'Gamma'; Priority = 1 }, @{ Name = 'Omega'; Priority = 1 })
            $loc = @{}; foreach ($p in $cfg.Pairs) { $loc[$p.Name] = $p.Local }
            New-Item -ItemType Directory -Path (Join-Path $loc.Alpha 'S1') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $loc.Gamma 'S2') -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            Move-Item -LiteralPath (Join-Path $loc.Alpha 'S1') -Destination (Join-Path $loc.Beta 'S1')
            Move-Item -LiteralPath (Join-Path $loc.Gamma 'S2') -Destination (Join-Path $loc.Delta 'S2')
            $script:calls.Clear(); $script:catCalls.Clear()
            $script:catResponder = New-MoveResponder -Sources @('watch/Alpha/S1', 'watch/Gamma/S2') -FailFrom 'watch/Alpha/S1'
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-RemoteCalls 'moveto').Count | Should -Be 1
            @(Get-BisyncLocals) | Should -Be @($loc.Omega)
            foreach ($n in @('Delta', 'Gamma')) {
                $i = @(Get-Issue $cfg $n)
                $i.Count | Should -Be 1
                $i[0].Kind | Should -Be 'move-deferred'
                $i[0].Message | Should -BeExactly ('Some folders could not be moved in PikPak yet; {0} will sync after they are.' -f $n)
            }
            $i = @(Get-Issue $cfg 'Alpha')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'move-failed'
        }

        It 'a duplicate-ID problem skips its region with folder-duplicate-id' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            Set-Confirmed $cfg
            $msg = 'Two folders carry the same ID: X and Y. Open PikPak Sync to choose.'
            Mock Update-DirectoryIds { @{ Dirs = @(); Problems = @(@{ StateKey = 'Beta'; Path = 'X'; Id = [guid]::NewGuid().ToString(); Message = 'Two folders carry the same ID: X and Y. Open PikPak Sync to choose.' }) } }
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @(Get-BisyncLocals) | Should -Be @($cfg.Pairs[0].Local)
            $i = @(Get-Issue $cfg 'Beta')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'folder-duplicate-id'
            $i[0].Message | Should -BeExactly $msg
            (Get-MirrorState -StateDir $cfg.StateDir).Pairs.ContainsKey('Beta') | Should -BeFalse
        }

        It 'indexes a region''s directories after its successful bisync, not after a failed one' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
            New-Item -ItemType Directory -Path (Join-Path $a 'Sub') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $b 'Sub') -Force | Out-Null
            Set-Confirmed $cfg
            $script:responder = { param($x) if ($x[0] -eq 'bisync' -and $x[1] -eq $b) { @{ ExitCode = 1 } } }.GetNewClosure()
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $index = Get-IdIndex -Config $cfg
            $index[(Get-DirId $a)].Path | Should -BeExactly $a
            $index[(Get-DirId (Join-Path $a 'Sub'))].Path | Should -BeExactly (Join-Path $a 'Sub')
            $index.ContainsKey((Get-DirId $b)) | Should -BeFalse
            $index.ContainsKey((Get-DirId (Join-Path $b 'Sub'))) | Should -BeFalse
            $index.Count | Should -Be 2
        }

        It 'a failed PikPak ID search skips the regions holding unknown IDs; the others sync' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            # a folder whose ID file came from elsewhere (the index has never seen it)
            New-Item -ItemType Directory -Path (Join-Path $b 'Sub') -Force | Out-Null
            $null = Write-DirectoryId -Path (Join-Path $b 'Sub') -Id (New-FolderId) -Kind 'pair' -Set $false
            $script:calls.Clear(); $script:catCalls.Clear()
            $script:catResponder = { param($x) if ($x[0] -eq 'lsf') { @{ ExitCode = 1; Output = [string[]]@() } } }
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-RemoteCalls 'lsf').Count | Should -Be 1
            $script:catCalls[0] | Should -Contain '-R'
            @(Get-BisyncLocals) | Should -Be @($a)
            $i = @(Get-Issue $cfg 'Beta')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'id-search-failed'
            @($r.Ran) | Should -Be @('Alpha')
        }

        It 'a found unknown ID is merged into the index and planned again: its folder is moved' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            $a = $cfg.Pairs[0].Local
            $sub = Join-Path $a 'Sub'
            New-Item -ItemType Directory -Path $sub -Force | Out-Null
            $id = New-FolderId
            $null = Write-DirectoryId -Path $sub -Id $id -Kind 'pair' -Set $false
            Set-Confirmed $cfg
            # PikPak has that ID file at <Alpha>\Old (the index has never seen it: a new PC)
            $oldRaw = (ConvertTo-RawPlace -Config $cfg -Path (Join-Path $a 'Old') -Flags ('0' * @((Join-Path $a 'Old').Split('\') | Select-Object -Skip 1).Count)).Substring('pikpak:PC-Mirror/'.Length)
            $script:catResponder = {
                param($x)
                if ($x[0] -eq 'lsf' -and @($x) -contains '-R') { return @{ ExitCode = 0; Output = [string[]]@($oldRaw + '/.pikpak-id') } }
                if ($x[0] -eq 'cat') { return @{ ExitCode = 0; Output = [string[]]@(('{{"id":"{0}","kind":"pair","set":false}}' -f $id)) } }
                if ($x[0] -eq 'lsf' -and $x[1] -like '*/watch/Alpha/Old') { return @{ ExitCode = 0; Output = [string[]]@() } }
                if ($x[0] -eq 'lsf') { return @{ ExitCode = 3; Output = [string[]]@() } }
                if ($x[0] -eq 'moveto') { return @{ ExitCode = 0; Output = [string[]]@() } }
            }.GetNewClosure()
            # decoding a PikPak path: every segment is plain ('Failed to decrypt')
            $script:cryptResponder = {
                param($x)
                if (@($x) -contains '--reverse') { return $null }
                $i = [array]::IndexOf($x, '--')
                @{ ExitCode = 0; Output = [string[]]@($x | Select-Object -Skip ($i + 1) | ForEach-Object { "$_`tFailed to decrypt" }) }
            }
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $mv = @(Get-RemoteCalls 'moveto')
            $mv.Count | Should -Be 1
            $mv[0][1] | Should -BeLike '*/watch/Alpha/Old'
            $mv[0][2] | Should -BeLike '*/watch/Alpha/Sub'
            $r.Moved | Should -Be 1
            (Get-IdIndex -Config $cfg)[$id].Path | Should -BeExactly $sub
        }

        It 'a region whose directories cannot be listed is skipped with dir-list-failed' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $b = $cfg.Pairs[1].Local
            Set-Confirmed $cfg
            $script:dirResponder = { param($x) if ($x[$x.Count - 1] -eq $b) { @{ ExitCode = 1; Output = [string[]]@() } } }.GetNewClosure()
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @(Get-BisyncLocals) | Should -Be @($cfg.Pairs[0].Local)
            $i = @(Get-Issue $cfg 'Beta')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'dir-list-failed'
            (Get-MirrorState -StateDir $cfg.StateDir).Pairs.ContainsKey('Beta') | Should -BeFalse
        }

        It 'separates reconcile cost from comparisons and bytes in Metrics' {
            $pairs = @(foreach ($name in 'Alpha', 'Beta', 'Gamma', 'Delta') { @{ Name = $name; Priority = 1 } })
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs $pairs
            Set-Confirmed $cfg
            $seed = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $seed.Ran.Count | Should -Be 4
            $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ Bytes = 10 } } }
            Mock Write-MirrorLog { }
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) -OnlyFolders @('Beta')
            $r.Errors | Should -BeNullOrEmpty
            $r.Metrics.ReconcileListed | Should -Be 4
            $r.Metrics.Compared | Should -Be 1
            ($r.Metrics.ComparedKeys -join ',') | Should -BeExactly 'Beta'
            $r.Metrics.Resynced | Should -Be 0
            $r.Metrics.Bytes | Should -Be 10
            $r.Metrics.Scope | Should -BeExactly 'some'
            Should -Invoke Write-MirrorLog -Times 1 -Exactly -ParameterFilter { $Message -match '^metrics:' }
            Should -Invoke Write-MirrorLog -Times 1 -Exactly -ParameterFilter {
                $Message -match '^metrics: scope=some regions=4 listed=4 ' -and $Message -notmatch 'Alpha|Beta|Gamma|Delta'
            }
        }

        It 'M0M1 review exposes reconcile listing and ID search milliseconds separately from total time' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            Set-Confirmed $cfg
            Mock Invoke-RunReconcile {
                $folder = $Regions[0]
                @{
                    Skips = @{}; Forced = @(); Dirs = @{}; Moved = 0
                    Filters = @{ Alpha = (Update-FolderFilterFile -Config $Config -Folder $folder) }
                    Metrics = @{ Listed = 1; Dirs = 1; ListMs = 23; IdSearchIds = 1; IdSearchMs = 47 }
                }
            }
            Mock Write-MirrorLog { }
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now -OnlyFolders @('Alpha')
            $r.Metrics.ReconcileListMs | Should -Be 23
            $r.Metrics.ReconcileIdSearchMs | Should -Be 47
            $r.Metrics.ReconcileMs | Should -BeGreaterOrEqual 0
            Should -Invoke Write-MirrorLog -Times 1 -Exactly -ParameterFilter {
                $Message -match '^metrics:' -and $Message -match '\blistMs=23\b|\breconcileListMs=23\b' -and
                $Message -match '\bidSearchMs=47\b|\breconcileIdSearchMs=47\b' -and $Message -notmatch 'Alpha'
            }
        }

        It 'ExpandMoves compares both ends and retains ResyncPending when bisync fails' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
            $sub = Join-Path $a 'Sub'
            $null = New-Item -ItemType Directory -Path $sub
            Set-Confirmed $cfg
            $seed = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $seed.Ran.Count | Should -Be 2
            Move-Item -LiteralPath $sub -Destination (Join-Path $b 'Sub')
            $script:calls.Clear(); $script:catCalls.Clear()
            $script:catResponder = New-MoveResponder -Sources @('watch/Alpha/Sub')
            $script:responder = { param($args1) if ($args1[0] -eq 'bisync') { @{ ExitCode = 1 } } }
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) -OnlyFolders @('Beta') -ExpandMoves
            $r.Moved | Should -Be 1
            $r.Metrics.Selected | Should -Be 2
            $r.Metrics.Compared | Should -Be 2
            (($r.Metrics.ComparedKeys | Sort-Object) -join ',') | Should -BeExactly 'Alpha,Beta'
            $r.Metrics.Resynced | Should -Be 2
            @(Get-BisyncLocals).Count | Should -Be 2
            $state = Get-MirrorState -StateDir $cfg.StateDir
            foreach ($pair in $cfg.Pairs) {
                Get-Bisync $pair.Local | Should -Contain '--resync'
                $state.Pairs[$pair.Name].ResyncPending | Should -BeTrue
            }
        }

        It 'ExpandMoves compares a seeded region normally when there is no move or other resync reason' {
            $cfg = New-TestConfig -Root (New-TestRoot)
            Set-Confirmed $cfg
            $seed = Invoke-MirrorRun -Config $cfg -Now $script:Now
            ($seed.Ran -join ',') | Should -BeExactly 'Alpha'
            $script:calls.Clear()
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) -OnlyFolders @('Alpha') -ExpandMoves
            ($r.Ran -join ',') | Should -BeExactly 'Alpha'
            @(Get-BisyncLocals).Count | Should -Be 1
            Get-Bisync $cfg.Pairs[0].Local | Should -Not -Contain '--resync'
            $r.Metrics.Resynced | Should -Be 0
        }

        It 'ExpandMoves never compares an enclosing region when the selected key is stale' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(
                @{ Name = 'Alpha'; Priority = 1 },
                @{ Name = 'Stale'; Priority = 2; Dir = 'Alpha\Stale' }
            )
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now -OnlyFolders @('Stale') -ExpandMoves
            $r.Ran | Should -BeNullOrEmpty
            @(Get-BisyncLocals).Count | Should -Be 0
        }

        It 'Watch changes with <Selection> never falls back to a full run' -TestCases @(
            @{ Selection = 'an empty selection'; Keys = @() }
            @{ Selection = 'only blank keys'; Keys = @('',' ') }
            @{ Selection = 'an unknown key'; Keys = @('Gone') }
        ) {
            param($Keys)
            $cfg = New-TestConfig -Root (New-TestRoot)
            Set-Confirmed $cfg
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now -OnlyFolders $Keys -ExpandMoves -Scope changes
            $r.Ran | Should -BeNullOrEmpty
            @(Get-BisyncLocals).Count | Should -Be 0
            @($script:calls | Where-Object { $_[0] -eq 'delete' }).Count | Should -Be 0
        }

        It '-OnlyFolders lists and ID-settles every region, but syncs only the listed ones' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now -OnlyFolders @('beta')
            @($script:dirCalls | ForEach-Object { $_[$_.Count - 1] } | Sort-Object) | Should -Be @(@($cfg.Pairs[0].Local, $cfg.Pairs[1].Local) | Sort-Object)
            Read-DirectoryId -Path $cfg.Pairs[0].Local | Should -Not -BeNullOrEmpty
            Read-DirectoryId -Path $cfg.Pairs[1].Local | Should -Not -BeNullOrEmpty
            @(Get-BisyncLocals) | Should -Be @($cfg.Pairs[1].Local)
        }

        It '-OnlyFolders: a move touching an unselected region is not made, and the selected region waits' {
            foreach ($dir in @('out', 'in')) {
                $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
                $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
                $src = $b; $dst = $a
                if ($dir -eq 'in') { $src = $a; $dst = $b }
                New-Item -ItemType Directory -Path (Join-Path $src 'Sub') -Force | Out-Null
                Set-Confirmed $cfg
                $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
                Move-Item -LiteralPath (Join-Path $src 'Sub') -Destination (Join-Path $dst 'Sub')
                $script:calls.Clear(); $script:catCalls.Clear()
                $script:catResponder = New-MoveResponder -Sources @('watch/Alpha/Sub', 'watch/Beta/Sub')
                $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) -OnlyFolders @('Beta')
                @(Get-RemoteCalls 'moveto').Count | Should -Be 0
                @(Get-BisyncLocals).Count | Should -Be 0
                $i = @(Get-Issue $cfg 'Beta')
                $i.Count | Should -Be 1
                $i[0].Kind | Should -Be 'move-deferred'
                $r.Moved | Should -Be 0
                $script:catResponder = $null
            }
        }

        It 'IDs created by the run are never searched for in PikPak, after a failed or a budget-stopped sync' {
            foreach ($how in @('failed', 'budget')) {
                $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
                $b = $cfg.Pairs[1].Local
                New-Item -ItemType Directory -Path (Join-Path $b 'Sub') -Force | Out-Null
                Set-Confirmed $cfg
                $exit = 1; if ($how -eq 'budget') { $exit = 8 }
                $script:responder = { param($x) if ($x[0] -eq 'bisync' -and $x[1] -eq $b) { @{ ExitCode = $exit } } }.GetNewClosure()
                $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
                $searched = Get-IdSearched -Config $cfg
                foreach ($p in @($b, (Join-Path $b 'Sub'))) { $searched.Contains((Get-DirId $p)) | Should -BeTrue }
                $script:catCalls.Clear()
                Clear-StopPause $cfg
                $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(1)
                @(Get-RemoteCalls 'lsf').Count | Should -Be 0
                @(Get-RemoteCalls 'cat').Count | Should -Be 0
                $script:responder = $null
            }
        }

        It 'an ID searched for in PikPak and not found is not searched again; it leaves the searched set once indexed' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $b = $cfg.Pairs[1].Local
            # an ID file from elsewhere (not created by the run), so the index has never seen it
            New-Item -ItemType Directory -Path (Join-Path $b 'Sub') -Force | Out-Null
            $null = Write-DirectoryId -Path (Join-Path $b 'Sub') -Id (New-FolderId) -Kind 'pair' -Set $false
            Set-Confirmed $cfg
            # Beta's sync keeps failing, so its directories stay unindexed
            $script:responder = { param($x) if ($x[0] -eq 'bisync' -and $x[1] -eq $b) { @{ ExitCode = 1 } } }.GetNewClosure()
            # PikPak has no ID file at all
            $script:catResponder = { param($x) if ($x[0] -eq 'lsf') { @{ ExitCode = 0; Output = [string[]]@() } } }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $ids = @((Get-DirId $b), (Get-DirId (Join-Path $b 'Sub')))
            @(Get-RemoteCalls 'lsf').Count | Should -Be 1
            $searched = Get-IdSearched -Config $cfg
            foreach ($id in $ids) { $searched.Contains($id) | Should -BeTrue }
            # the next run searches nothing (no lsf, no cat), and Beta is still attempted
            $script:catCalls.Clear(); $script:calls.Clear()
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2)
            $script:catCalls.Count | Should -Be 0
            @(Get-BisyncLocals) | Should -Contain $b
            # once Beta syncs, its IDs are indexed and leave the searched set
            $script:responder = $null
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(3)
            $script:catCalls.Count | Should -Be 0
            $index = Get-IdIndex -Config $cfg
            foreach ($id in $ids) { $index.ContainsKey($id) | Should -BeTrue }
            (Get-IdSearched -Config $cfg).Count | Should -Be 0
        }

        It 'a region a move touched keeps ResyncPending while it is skipped, and resyncs at its next sync' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 }, @{ Name = 'Gamma'; Priority = 3 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local; $g = $cfg.Pairs[2].Local
            New-Item -ItemType Directory -Path (Join-Path $a 'S1') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $g 'S2') -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            Move-Item -LiteralPath (Join-Path $a 'S1') -Destination (Join-Path $b 'S1')
            Move-Item -LiteralPath (Join-Path $g 'S2') -Destination (Join-Path $b 'S2')
            $script:calls.Clear()
            # S1 moves into Beta; S2 cannot, so Beta (and Gamma) are skipped this run
            $script:catResponder = New-MoveResponder -Sources @('watch/Alpha/S1', 'watch/Gamma/S2') -FailFrom 'watch/Gamma/S2'
            $r = $null; $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            $r.Moved | Should -Be 1
            @(Get-BisyncLocals) | Should -Be @($a)
            $s = Get-MirrorState -StateDir $cfg.StateDir
            $s.Pairs['Beta'].ResyncPending | Should -BeTrue
            $s.Pairs['Alpha'].ContainsKey('ResyncPending') | Should -BeFalse
            # S2 goes back where PikPak still has it: no move touches Beta now, the pending resync still runs
            Move-Item -LiteralPath (Join-Path $b 'S2') -Destination (Join-Path $g 'S2')
            $script:calls.Clear(); $script:catCalls.Clear()
            $script:catResponder = $null
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2)
            @(Get-RemoteCalls 'moveto').Count | Should -Be 0
            Get-Bisync $b | Should -Contain '--resync'
            Get-Bisync $a | Should -Not -Contain '--resync'
            (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Beta'].ContainsKey('ResyncPending') | Should -BeFalse
        }

        It 'a region a move touched keeps ResyncPending through a budget stop, and resyncs at its next sync' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
            New-Item -ItemType Directory -Path (Join-Path $a 'Sub') -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            Move-Item -LiteralPath (Join-Path $a 'Sub') -Destination (Join-Path $b 'Sub')
            $script:calls.Clear()
            $script:catResponder = New-MoveResponder -Sources @('watch/Alpha/Sub')
            # Alpha's sync hits the budget: Beta is not reached this run
            $script:responder = { param($x) if ($x[0] -eq 'bisync' -and $x[1] -eq $a) { @{ ExitCode = 8 } } }.GetNewClosure()
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            $r.Moved | Should -Be 1
            @(Get-BisyncLocals) | Should -Be @($a)
            (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Beta'].ResyncPending | Should -BeTrue
            $script:calls.Clear()
            $script:responder = $null; $script:catResponder = $null
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(1)
            Get-Bisync $b | Should -Contain '--resync'
            (Get-MirrorState -StateDir $cfg.StateDir).Pairs['Beta'].ContainsKey('ResyncPending') | Should -BeFalse
        }

        It 'plans over the directories of every listed region, also one skipped for an ID problem' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            Set-Confirmed $cfg
            $script:dirsA = $cfg.Pairs[0].Local; $script:dirsB = $cfg.Pairs[1].Local
            Mock Update-DirectoryIds {
                @{
                    Dirs     = @(
                        @{ StateKey = 'Alpha'; Rel = ''; Path = $script:dirsA; Id = [guid]::NewGuid().ToString(); Kind = 'pair'; Set = $true; Flags = ''; New = $false },
                        @{ StateKey = 'Beta'; Rel = ''; Path = $script:dirsB; Id = [guid]::NewGuid().ToString(); Kind = 'pair'; Set = $true; Flags = ''; New = $false }
                    )
                    Problems = @(@{ StateKey = 'Beta'; Path = $script:dirsB; Id = [guid]::NewGuid().ToString(); Message = 'Two folders carry the same ID: X and Y. Open PikPak Sync to choose.' })
                }
            }
            $script:planned = $null
            Mock Get-ReconcilePlan { $script:planned = @($Dirs); @{ Moves = @(); Unknown = @() } }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($script:planned | ForEach-Object { $_.StateKey }) | Should -Be @('Alpha', 'Beta')
            @(Get-BisyncLocals) | Should -Be @($cfg.Pairs[0].Local)
        }

        It 'a folder moved into a region that is skipped is not moved; its source region waits (no delete, no re-upload)' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 }, @{ Name = 'Gamma'; Priority = 3 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local; $g = $cfg.Pairs[2].Local
            New-Item -ItemType Directory -Path (Join-Path $a 'Sub') -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            Move-Item -LiteralPath (Join-Path $a 'Sub') -Destination (Join-Path $b 'Sub')
            # Beta is skipped this run: it holds a folder set up as an encrypted folder elsewhere
            New-Item -ItemType Directory -Path (Join-Path $b 'K') -Force | Out-Null
            $null = Write-DirectoryId -Path (Join-Path $b 'K') -Id (New-FolderId) -Kind 'private' -Set $true
            $script:calls.Clear(); $script:catCalls.Clear()
            $script:catResponder = New-MoveResponder -Sources @('watch/Alpha/Sub')
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-RemoteCalls 'moveto').Count | Should -Be 0
            @(Get-BisyncLocals) | Should -Be @($g)
            $i = @(Get-Issue $cfg 'Alpha')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'move-deferred'
            $i[0].Message | Should -BeExactly 'Some folders could not be moved in PikPak yet; Alpha will sync after they are.'
            $i = @(Get-Issue $cfg 'Beta')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'folder-identity-mismatch'
            $i[0].Message | Should -BeLike 'The folder * was set up as an encrypted folder elsewhere*'
            $r.Moved | Should -Be 0
        }

        It 'a folder moved into a paused region is not moved; its source region waits' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 }, @{ Name = 'Gamma'; Priority = 3 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local; $g = $cfg.Pairs[2].Local
            New-Item -ItemType Directory -Path (Join-Path $a 'Sub') -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            Move-Item -LiteralPath (Join-Path $a 'Sub') -Destination (Join-Path $b 'Sub')
            $cfg.Pairs[1].Paused = $true
            $script:calls.Clear(); $script:catCalls.Clear()
            $script:catResponder = New-MoveResponder -Sources @('watch/Alpha/Sub')
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-RemoteCalls 'moveto').Count | Should -Be 0
            @(Get-BisyncLocals) | Should -Be @($g)
            $i = @(Get-Issue $cfg 'Alpha')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'move-deferred'
            @(Get-Issue $cfg 'Beta').Count | Should -Be 0
            # unpaused: the move is made and both resync
            $cfg.Pairs[1].Remove('Paused')
            $script:calls.Clear(); $script:catCalls.Clear()
            $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2)
            @(Get-RemoteCalls 'moveto').Count | Should -Be 1
            $r.Moved | Should -Be 1
        }

        It 'a blocked ID holds back every region holding it, the spread and the region of its index path' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'P'; Priority = 1 }, @{ Name = 'Q'; Priority = 1 }, @{ Name = 'Z'; Priority = 1 }, @{ Name = 'W'; Priority = 1 })
            $p = $cfg.Pairs[0].Local; $q = $cfg.Pairs[1].Local; $z = $cfg.Pairs[2].Local; $w = $cfg.Pairs[3].Local
            New-Item -ItemType Directory -Path (Join-Path $q 'old\x') -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $aId = Get-DirId (Join-Path $q 'old'); $xId = Get-DirId (Join-Path $q 'old\x')
            # Q\old renamed to Q\a, and a copy of it in Z\b: neither is where the index has the ID (a third path)
            Rename-Item -LiteralPath (Join-Path $q 'old') -NewName 'a'
            New-Item -ItemType Directory -Path (Join-Path $z 'b') -Force | Out-Null
            $null = Write-DirectoryId -Path (Join-Path $z 'b') -Id $aId -Kind 'pair' -Set $false
            # P\o carries the ID of Q\a\x (spread)
            New-Item -ItemType Directory -Path (Join-Path $p 'o') -Force | Out-Null
            $null = Write-DirectoryId -Path (Join-Path $p 'o') -Id $xId -Kind 'pair' -Set $false
            $script:calls.Clear()
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-BisyncLocals) | Should -Be @($w)
            foreach ($n in @('P', 'Q', 'Z')) {
                $i = @(Get-Issue $cfg $n)
                $i.Count | Should -Be 1
                $i[0].Kind | Should -Be 'folder-duplicate-id'
                $i[0].Message | Should -BeLike 'Two folders carry the same ID: *'
            }
        }

        It 'a folder left at a temporary .pikpak-move- place by an earlier run holds back its region' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $idx = Get-IdIndex -Config $cfg
            $tmp = Join-Path $a 'Gone.pikpak-move-1a2b3c4d'
            $idx[(New-FolderId)] = @{ Path = $tmp; Flags = (Get-PlaceFlags -Config $cfg -Path $tmp); Kind = 'pair' }
            Save-IdIndex -Config $cfg -Index $idx
            Mock Write-MirrorLog { }
            $script:calls.Clear()
            # still in PikPak at its parked place
            $script:catResponder = { param($x) if ($x[0] -eq 'lsf') { @{ ExitCode = 0; Output = [string[]]@() } } }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-BisyncLocals) | Should -Be @($b)
            $i = @(Get-Issue $cfg 'Alpha')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'move-deferred'
            Should -Invoke Write-MirrorLog -ParameterFilter { $Message -like '*pikpak-move-1a2b3c4d*' }
        }

        It 'a parked place still in PikPak keeps the region waiting, with the RECOVERY hint' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $idx = Get-IdIndex -Config $cfg
            $tmp = Join-Path $a 'Gone.pikpak-move-1a2b3c4d'
            $pid1 = New-FolderId
            $idx[$pid1] = @{ Path = $tmp; Flags = (Get-PlaceFlags -Config $cfg -Path $tmp); Kind = 'pair' }
            Save-IdIndex -Config $cfg -Index $idx
            $script:calls.Clear(); $script:catCalls.Clear()
            $script:catResponder = { param($x) if ($x[0] -eq 'lsf') { @{ ExitCode = 0; Output = [string[]]@('x') } } }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            $l = @(Get-RemoteCalls 'lsf' | Where-Object { $_ -contains '--max-depth' -and $_[1] -like '*Gone.pikpak-move-1a2b3c4d' })
            $l.Count | Should -Be 1
            $l[0] | Should -Contain '1'
            Get-ArgValue $l[0] '--log-file' | Should -Not -BeNullOrEmpty
            @(Get-BisyncLocals) | Should -Be @($b)
            $i = @(Get-Issue $cfg 'Alpha')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'move-deferred'
            $i[0].Message | Should -BeExactly 'Some folders could not be moved in PikPak yet; Alpha will sync after they are. See RECOVERY.md "A folder waits for a move".'
            (Get-IdIndex -Config $cfg).ContainsKey($pid1) | Should -BeTrue
        }

        It 'a lsf of the parked place that fails (not exit 3) keeps the region waiting and the entry' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $idx = Get-IdIndex -Config $cfg
            $tmp = Join-Path $a 'Gone.pikpak-move-1a2b3c4d'
            $pid1 = New-FolderId
            $idx[$pid1] = @{ Path = $tmp; Flags = (Get-PlaceFlags -Config $cfg -Path $tmp); Kind = 'pair' }
            Save-IdIndex -Config $cfg -Index $idx
            $script:calls.Clear()
            $script:catResponder = { param($x) if ($x[0] -eq 'lsf') { @{ ExitCode = 1; Output = [string[]]@() } } }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-BisyncLocals) | Should -Be @($b)
            @(Get-Issue $cfg 'Alpha')[0].Kind | Should -Be 'move-deferred'
            (Get-IdIndex -Config $cfg).ContainsKey($pid1) | Should -BeTrue
        }

        It 'a parked place that is gone from PikPak is dropped from the index and its region syncs' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $idx = Get-IdIndex -Config $cfg
            $tmp = Join-Path $a 'Gone.pikpak-move-1a2b3c4d'
            $pid1 = New-FolderId
            $idx[$pid1] = @{ Path = $tmp; Flags = (Get-PlaceFlags -Config $cfg -Path $tmp); Kind = 'pair' }
            Save-IdIndex -Config $cfg -Index $idx
            $script:calls.Clear(); $script:catCalls.Clear()
            $script:catResponder = { param($x) if ($x[0] -eq 'lsf') { @{ ExitCode = 3; Output = [string[]]@() } } }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-BisyncLocals) | Should -Contain $a
            @(Get-BisyncLocals) | Should -Contain $b
            @(Get-Issue $cfg 'Alpha').Count | Should -Be 0
            (Get-IdIndex -Config $cfg).ContainsKey($pid1) | Should -BeFalse
            $logFile = Join-Path $cfg.StateDir ('logs\' + (Get-Date).ToString('yyyy-MM-dd') + '.log')
            (Get-Content -LiteralPath $logFile -Raw) | Should -Match ([regex]::Escape('a parked folder (Id ' + $pid1 + ') is gone from PikPak; its entry was dropped'))
        }

        It 'a parked folder whose ID a PC folder carries is moved back as before (no lsf)' {
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 }, @{ Name = 'Gamma'; Priority = 3 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local; $g = $cfg.Pairs[2].Local
            New-Item -ItemType Directory -Path (Join-Path $b 'Sub') -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            # the folder now at Beta\Sub is parked at Alpha\Sub.pikpak-move-... in the index
            $subId = Get-DirId (Join-Path $b 'Sub')
            $idx = Get-IdIndex -Config $cfg
            $tmp = Join-Path $a 'Sub.pikpak-move-1a2b3c4d'
            $idx[$subId] = @{ Path = $tmp; Flags = (Get-PlaceFlags -Config $cfg -Path $tmp); Kind = 'pair' }
            Save-IdIndex -Config $cfg -Index $idx
            # Beta is paused, so the move back waits; Alpha waits with it
            $cfg.Pairs[1].Paused = $true
            $script:calls.Clear(); $script:catCalls.Clear()
            $script:catResponder = { param($x) if ($x[0] -eq 'lsf') { @{ ExitCode = 3; Output = [string[]]@() } } }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-RemoteCalls 'lsf').Count | Should -Be 0
            @(Get-BisyncLocals) | Should -Be @($g)
            @(Get-Issue $cfg 'Alpha')[0].Kind | Should -Be 'move-deferred'
            (Get-IdIndex -Config $cfg).ContainsKey($subId) | Should -BeTrue
        }

        It 'a waiting move of a folder inside an encrypted folder is logged by its Id, with no name or path' {
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1 }) -PrivatePaths @()
            $lock = Join-Path $cfg.Pairs[0].Local 'Lock'
            $vault = Join-Path $cfg.Pairs[0].Local 'Vault'
            New-Item -ItemType Directory -Path (Join-Path $lock 'Sub') -Force | Out-Null
            New-Item -ItemType Directory -Path $vault -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $lock; Name = 'Lock' }, @{ Path = $vault; Name = 'Vault' })
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $subId = Get-DirId (Join-Path $lock 'Sub')
            # Sub moves from the encrypted folder Lock to the encrypted folder Vault, which is paused: the move waits
            Move-Item -LiteralPath (Join-Path $lock 'Sub') -Destination (Join-Path $vault 'Sub')
            $cfg.PrivatePaths[1].Paused = $true
            $script:logged = New-Object System.Collections.Generic.List[string]
            Mock Write-MirrorLog { $script:logged.Add([string]$Message) }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @($script:logged | Where-Object { $_ -match ('moving folder Id ' + $subId + ' waits: ') }).Count | Should -Be 1
            ($script:logged -join "`n") | Should -Not -Match 'Lock|Sub'
            ($script:logged -join "`n") | Should -Not -Match ([regex]::Escape($root))
        }

        It 'a listing failure of an encrypted folder logs its Id and the error type only; a plain one keeps its path' {
            $script:lockId = '22222222-2222-4222-8222-222222222222'
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1 }) -PrivatePaths @()
            $lock = Join-Path $root 'Lock'
            New-Item -ItemType Directory -Path $lock -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $lock; Name = 'Lock'; Id = $script:lockId })
            Set-Confirmed $cfg
            $script:dirResponder = { param($x) if ($x[$x.Count - 1] -eq $script:failDir) { @{ ExitCode = 1; Output = [string[]]@() } } }
            $script:logged = New-Object System.Collections.Generic.List[string]
            Mock Write-MirrorLog { $script:logged.Add([string]$Message) }
            $script:failDir = $lock
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @($script:logged | Where-Object { $_ -match '^reconcile: listing encrypted folder \(Id ' + $script:lockId + '\) failed \(\w+\)$' }).Count | Should -Be 1
            ($script:logged -join "`n") | Should -Not -Match 'Lock'
            ($script:logged -join "`n") | Should -Not -Match ([regex]::Escape($lock))
            # a plain region: path and message as before
            $script:logged.Clear()
            $script:failDir = $cfg.Pairs[0].Local
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @($script:logged | Where-Object { $_ -like ('reconcile: listing ' + $cfg.Pairs[0].Local + ' failed: *') }).Count | Should -Be 1
        }

        It 'a "still parked" line for an encrypted parked entry names its Id only' {
            $script:lockId = '22222222-2222-4222-8222-222222222222'
            $root = New-TestRoot
            $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1 }) -PrivatePaths @()
            $lock = Join-Path $root 'Lock'
            New-Item -ItemType Directory -Path $lock -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $lock; Name = 'Lock'; Id = $script:lockId })
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            $idx = Get-IdIndex -Config $cfg
            $tmp = Join-Path $lock 'Sub.pikpak-move-1a2b3c4d'
            $pid1 = New-FolderId
            $flags = Get-PlaceFlags -Config $cfg -Path $tmp
            $flags | Should -Match '1'
            $idx[$pid1] = @{ Path = $tmp; Flags = $flags; Kind = 'pair' }
            Save-IdIndex -Config $cfg -Index $idx
            $script:logged = New-Object System.Collections.Generic.List[string]
            Mock Write-MirrorLog { $script:logged.Add([string]$Message) }
            $script:catResponder = { param($x) if ($x[0] -eq 'lsf') { @{ ExitCode = 0; Output = [string[]]@('x') } } }
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @($script:logged | Where-Object { $_ -eq ('reconcile: ' + $pid1 + ' is still parked in PikPak; encrypted folder (Id ' + $script:lockId + ') waits until it is moved back') }).Count | Should -Be 1
            ($script:logged -join "`n") | Should -Not -Match 'Lock|Sub'
            ($script:logged -join "`n") | Should -Not -Match ([regex]::Escape($root))
        }

        It 'a folder that fails the ID check gets no ID files and no move into it (checked before the reconcile pass)' {
            $id1 = '11111111-1111-4111-8111-111111111111'; $id2 = '22222222-2222-4222-8222-222222222222'
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1; Id = $id1 }, @{ Name = 'Beta'; Priority = 2; Id = $id2 })
            $a = $cfg.Pairs[0].Local; $b = $cfg.Pairs[1].Local
            New-Item -ItemType Directory -Path (Join-Path $a 'Sub') -Force | Out-Null
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            Move-Item -LiteralPath (Join-Path $a 'Sub') -Destination (Join-Path $b 'Sub')
            # Beta's folder now holds another folder's marker
            $null = Write-FolderMarker -Folder @{ Kind = 'pair'; Name = 'Other'; Local = $b; RemotePath = 'pikpak:PC-Mirror/X'; Id = '99999999-9999-4999-8999-999999999999' } -Now $script:Now -Force
            New-Item -ItemType Directory -Path (Join-Path $b 'New') -Force | Out-Null
            $before = @{}
            foreach ($f in @(Get-ChildItem -LiteralPath $b -Recurse -Force -Filter '.pikpak-id')) { $before[$f.FullName] = [Convert]::ToBase64String([IO.File]::ReadAllBytes($f.FullName)) }
            $script:calls.Clear(); $script:catCalls.Clear()
            $script:catResponder = New-MoveResponder -Sources @('watch/Alpha/Sub')
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
            @(Get-RemoteCalls 'moveto').Count | Should -Be 0
            $after = @(Get-ChildItem -LiteralPath $b -Recurse -Force -Filter '.pikpak-id')
            $after.Count | Should -Be $before.Count
            foreach ($f in $after) { [Convert]::ToBase64String([IO.File]::ReadAllBytes($f.FullName)) | Should -Be $before[$f.FullName] }
            Read-DirectoryId -Path (Join-Path $b 'New') | Should -BeNullOrEmpty
            $i = @(Get-Issue $cfg 'Beta')
            $i.Count | Should -Be 1
            $i[0].Kind | Should -Be 'folder-identity-mismatch'
            @(Get-BisyncLocals) | Should -Not -Contain $b
        }

        It 'two entries sharing a config Id: neither folder gets an ID file' {
            $id1 = '11111111-1111-4111-8111-111111111111'
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1; Id = $id1 }, @{ Name = 'Beta'; Priority = 2; Id = $id1.ToUpperInvariant() })
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            Read-DirectoryId -Path $cfg.Pairs[0].Local | Should -BeNullOrEmpty
            Read-DirectoryId -Path $cfg.Pairs[1].Local | Should -BeNullOrEmpty
            foreach ($n in @('Alpha', 'Beta')) { @(Get-Issue $cfg $n)[0].Kind | Should -Be 'folder-duplicate-id' }
        }

        It 'a stopped entry sharing a config Id does not hold back the active one; two active ones still do' {
            $id1 = '11111111-1111-4111-8111-111111111111'
            $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1; Id = $id1 }, @{ Name = 'Beta'; Priority = 2; Id = $id1 })
            $cfg.Pairs[1].Stopped = $true
            Set-Confirmed $cfg
            $null = Invoke-MirrorRun -Config $cfg -Now $script:Now
            @(Get-Issue $cfg 'Alpha').Count | Should -Be 0
            @(Get-BisyncLocals) | Should -Be @($cfg.Pairs[0].Local)
        }
    }
}

Describe 'Get-FolderIdentity' {
    BeforeAll {
        $script:icfg = @{ Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror' }
        function script:Get-PairId { param($Local, $Remote) Get-FolderIdentity -Folder (New-SyncFolder -Config $script:icfg -Pair @{ Name = 'M'; Local = $Local; Remote = $Remote; Priority = 1 }) }
    }

    It 'ignores spelling differences in the local path and remote folder' {
        $a = Get-PairId 'D:\Music' 'D/Music'
        $a | Should -Match '^[0-9a-f]{64}$'
        Get-PairId 'd:/music/' ' d/music/ ' | Should -Be $a
    }

    It 'changes when either side of the mapping changes' {
        $a = Get-PairId 'D:\Music' 'D/Music'
        Get-FolderIdentity -Folder @{ Kind = 'pair'; Local = 'D:\Music'; RemotePath = 'pikpak:PC-Mirror/D/Musik' } | Should -Not -Be $a
        Get-PairId 'E:\Music' 'D/Music' | Should -Not -Be $a
    }

    It 'hashes a pair from its local path and its place, the same way as an encrypted folder' {
        $a = Get-PairId 'D:\Music' 'D/Music'
        $a | Should -BeExactly (Get-TextHash -Lines @('d:\music|pikpak:pc-mirror/d/music'))
        Get-FolderIdentity -Folder @{ Kind = 'pair'; Local = 'D:\Music'; RemotePath = 'pikpak:PC-Mirror/D/Music' } | Should -BeExactly $a
        Get-FolderIdentity -Folder @{ Kind = 'private'; Local = 'D:\Music'; RemotePath = 'pikpak:PC-Mirror/D/Music' } | Should -BeExactly $a
    }

    It 'gives two pairs whose place differs only by an encrypted segment different identities' {
        $x = Get-FolderIdentity -Folder @{ Kind = 'pair'; Local = 'D:\Music\Sub'; RemotePath = 'pikpak:PC-Mirror/D/Music/aaaa1111' }
        $y = Get-FolderIdentity -Folder @{ Kind = 'pair'; Local = 'D:\Music\Sub'; RemotePath = 'pikpak:PC-Mirror/D/Music/bbbb2222' }
        $x | Should -Not -Be $y
        $x | Should -BeExactly (Get-TextHash -Lines @('d:\music\sub|pikpak:pc-mirror/d/music/aaaa1111'))
    }

    It 'gives an encrypted folder its own identity, from its local path and its place' {
        $p = Get-FolderIdentity -Folder (New-SyncFolder -Config $script:icfg -Private @{ Path = 'D:\Music'; Name = 'Music' })
        $p | Should -Match '^[0-9a-f]{64}$'
        $p | Should -Not -Be (Get-PairId 'D:\Music' 'D/Music')
        $p | Should -BeExactly (Get-TextHash -Lines @("d:\music|private,remote='pikpak:pc-mirror/d':music"))
        Get-FolderIdentity -Folder (New-SyncFolder -Config $script:icfg -Private @{ Path = 'd:/music/'; Name = 'MUSIC' }) | Should -Be $p
        Get-FolderIdentity -Folder (New-SyncFolder -Config $script:icfg -Private @{ Path = 'D:\Other'; Name = 'Music' }) | Should -Not -Be $p
    }
}

Describe 'Update-FolderFilterFile' {
    AfterEach { $script:TreeCryptCache = $null }
    It 'Update-FolderFilterFile -Path writes the same rules and hash elsewhere and leaves the run file alone' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $folder = @{ Kind = 'pair'; Name = 'Alpha'; StateKey = 'Alpha'; Excludes = @(
                @{ PcRel = 'Paused'; EncLeaf = $null; Encrypted = $false },
                @{ PcRel = 'Secret'; EncLeaf = 'encrypted-leaf'; Encrypted = $true }) }
        $runFilter = Update-FolderFilterFile -Config $cfg -Folder $folder
        $original = [IO.File]::ReadAllText($runFilter.Path)
        [IO.File]::WriteAllText($runFilter.Path, 'fixture run file retained verbatim')
        $detectorPath = Join-Path $cfg.StateDir 'changes\filters\inventory.txt'
        $detectorFilter = Update-FolderFilterFile -Config $cfg -Folder $folder -Path $detectorPath
        $detectorFilter.Path | Should -BeExactly $detectorPath
        $detectorFilter.Hash | Should -BeExactly $runFilter.Hash
        ($detectorFilter.EncryptedExcludes -join ',') | Should -BeExactly ($runFilter.EncryptedExcludes -join ',')
        [IO.File]::ReadAllText($detectorPath) | Should -BeExactly $original
        [IO.File]::ReadAllText($runFilter.Path) | Should -BeExactly 'fixture run file retained verbatim'
    }
    It 'writes the rules without BOM and returns their hash' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        $f.Path | Should -Be ([IO.Path]::Combine($cfg.StateDir, 'filters', 'Alpha.txt'))
        $bytes = [IO.File]::ReadAllBytes($f.Path)
        $bytes[0] | Should -Not -Be 0xEF
        $rules = @('- Thumbs.db')
        $f.Hash | Should -Be (Get-TextHash -Lines $rules)
        @($f.Excludes).Count | Should -Be 0
        @([IO.File]::ReadAllLines($f.Path)) | Should -Be $rules
    }

    It 'keeps a pair''s filter file path and content (private excludes first, then the global rules)' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $priv = Join-Path $cfg.Pairs[0].Local 'Hidden'
        $cfg.PrivatePaths = @(@{ Path = $priv; Name = 'Hidden' })
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("Hidden `t enchid") } }
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        $f.Path | Should -Be ([IO.Path]::Combine($cfg.StateDir, 'filters', 'Alpha.txt'))
        # the encrypted child is excluded on both sides: its PC name and its PikPak (encrypted) name
        $expected = @('- /Hidden/**', '- /enchid/**', '- Thumbs.db')
        @([IO.File]::ReadAllLines($f.Path)) | Should -Be $expected
        $f.Hash | Should -Be (Get-TextHash -Lines $expected)
        @($f.Excludes) | Should -Be @('- /Hidden/**', '- /enchid/**')
        @($f.EncryptedExcludes) | Should -Be @('- /Hidden/**', '- /enchid/**')
    }

    It 'tells the exclude lines of encrypted folders (EncryptedExcludes) from the others' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $folder = @{ Kind = 'pair'; Name = 'Alpha'; StateKey = 'Alpha'; Excludes = @(
                @{ PcRel = 'Paused'; EncLeaf = $null; Encrypted = $false },
                @{ PcRel = 'x\Sec'; EncLeaf = 'encsec'; Encrypted = $true }) }
        $f = Update-FolderFilterFile -Config $cfg -Folder $folder
        @($f.Excludes) | Should -Be @('- /Paused/**', '- /x/Sec/**', '- /x/encsec/**')
        @($f.EncryptedExcludes) | Should -Be @('- /x/Sec/**', '- /x/encsec/**')
        $p = Update-FolderFilterFile -Config $cfg -Folder @{ Kind = 'pair'; Name = 'Alpha'; StateKey = 'Alpha'; Excludes = @(@{ PcRel = 'Paused'; EncLeaf = $null; Encrypted = $false }) }
        @($p.EncryptedExcludes).Count | Should -Be 0
    }

    It 'takes the excludes of a folder that is already a region (Excludes key), without looking them up' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        Mock Get-SyncRegions { throw 'must not be called' }
        $folder = @{ Kind = 'pair'; Name = 'Alpha'; StateKey = 'Alpha'; Excludes = @(@{ PcRel = 'x\y'; EncLeaf = 'e1' }) }
        $f = Update-FolderFilterFile -Config $cfg -Folder $folder
        @([IO.File]::ReadAllLines($f.Path)) | Should -Be @('- /x/y/**', '- /x/e1/**', '- Thumbs.db')
        @($f.Excludes) | Should -Be @('- /x/y/**', '- /x/e1/**')
    }

    It 'gives an encrypted region its nested plain folder as a PC-path exclude' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $folder = @{ Kind = 'private'; Name = 'Vault'; StateKey = 'private:Vault'; Excludes = @(@{ PcRel = 'B'; EncLeaf = $null }) }
        $f = Update-FolderFilterFile -Config $cfg -Folder $folder
        $f.Path | Should -Be ([IO.Path]::Combine($cfg.StateDir, 'filters', 'private', 'Vault.txt'))
        @([IO.File]::ReadAllLines($f.Path)) | Should -Be @('- /B/**', '- Thumbs.db')
        @($f.Excludes) | Should -Be @('- /B/**')
    }

    It 'looks the region up by StateKey for a folder without Excludes (a plain nested folder of an encrypted region)' {
        $cfg = New-TestConfig -Root (New-TestRoot)
        $parent = Join-Path $cfg.Pairs[0].Local 'Sub'
        $cfg.PrivatePaths = @(@{ Path = $parent; Name = 'Vault' })
        $inner = Join-Path $parent 'Plain'
        $cfg.Pairs = @($cfg.Pairs) + @(@{ Name = 'Inner'; Local = $inner; Remote = (Get-PlainPlace -Path $inner); Priority = 1 })
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("Sub `t encsub", "Vault `t encv") } }
        $v = @(Get-SyncFolders -Config $cfg | Where-Object { $_.StateKey -eq 'private:Vault' })[0]
        $f = Update-FolderFilterFile -Config $cfg -Folder $v
        @([IO.File]::ReadAllLines($f.Path)) | Should -Be @('- /Plain/**', '- Thumbs.db')
    }

    It 'writes an encrypted folder''s rules (global rules only) to filters\private\<Name>.txt' {
        # encrypted names from a fake cryptdecode (never real rclone): '<name>' -> 'enc-<name>'
        Mock Invoke-RcloneOutput {
            $i = [array]::IndexOf([string[]]$Arguments, '--')
            [pscustomobject]@{ ExitCode = 0; Output = [string[]]@($Arguments | Select-Object -Skip ($i + 1) | ForEach-Object { "$_`tenc-$_" }) }
        } -ParameterFilter { $Arguments[0] -eq 'cryptdecode' }
        $script:TreeCryptCache = $null
        $cfg = New-TestConfig -Root (New-TestRoot)
        $priv = Join-Path $cfg.Pairs[0].Local 'Alpha'
        $cfg.PrivatePaths = @(@{ Path = $priv; Name = 'Alpha' })
        $pf = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Private $cfg.PrivatePaths[0])
        $pf.Path | Should -Be ([IO.Path]::Combine($cfg.StateDir, 'filters', 'private', 'Alpha.txt'))
        @([IO.File]::ReadAllLines($pf.Path)) | Should -Be @('- Thumbs.db')
        $pf.Hash | Should -Be (Get-TextHash -Lines @('- Thumbs.db'))
        [IO.File]::ReadAllBytes($pf.Path)[0] | Should -Not -Be 0xEF
        # the pair of the same name keeps its own file
        $f = Update-FolderFilterFile -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[0])
        $f.Path | Should -Not -Be $pf.Path
    }
}

Describe 'Get-SyncFolders' {
    It 'lists top-level encrypted folders first (by name), then pairs by priority and name' {
        $cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            PrivatePaths = @(@{ Path = 'D:\Zed'; Name = 'Zed' }, @{ Path = 'D:\Abc'; Name = 'Abc' })
            Pairs = @(
                @{ Name = 'Zeta'; Local = 'D:\Zeta'; Remote = 'D/Zeta'; Priority = 2 }
                @{ Name = 'Alpha'; Local = 'D:\Alpha'; Remote = 'D/Alpha'; Priority = 2 }
                @{ Name = 'Beta'; Local = 'D:\Beta'; Remote = 'D/Beta'; Priority = 1 })
        }
        $f = @(Get-SyncFolders -Config $cfg)
        @($f | ForEach-Object { $_.StateKey }) | Should -Be @('private:Abc', 'private:Zed', 'Beta', 'Alpha', 'Zeta')
        $f[1].Kind | Should -BeExactly 'private'
        $f[1].Name | Should -BeExactly 'Zed'
        $f[1].Local | Should -BeExactly 'D:\Zed'
        $f[1].RemotePath | Should -BeExactly "private,remote='pikpak:PC-Mirror/D':Zed"
        $f[1].HoldLocal | Should -BeExactly '_private\Zed'
        $f[1].HoldRemote | Should -BeNullOrEmpty
        $f[1].Priority | Should -Be 0
        $f[2].Kind | Should -BeExactly 'pair'
        $f[2].Name | Should -BeExactly 'Beta'
        $f[2].Local | Should -BeExactly 'D:\Beta'
        $f[2].RemotePath | Should -BeExactly 'pikpak:PC-Mirror/D/Beta'
        $f[2].HoldLocal | Should -BeExactly 'Beta'
        $f[2].HoldRemote | Should -BeExactly 'pikpak:PC-Holding'
        $f[2].Priority | Should -Be 1
    }

    It 'returns nothing for an empty config' {
        @(Get-SyncFolders -Config @{ Pairs = @(); PrivatePaths = @() }).Count | Should -Be 0
        @(Get-SyncFolders -Config @{}).Count | Should -Be 0
    }
}

Describe 'Invoke-MirrorRun notifies once per problem' {
    AfterEach { $script:TreeCryptCache = $null }
    BeforeEach {
        # encrypted names from a fake cryptdecode (never real rclone): '<name>' -> 'enc-<name>'
        Mock Invoke-RcloneOutput {
            $i = [array]::IndexOf([string[]]$Arguments, '--')
            [pscustomobject]@{ ExitCode = 0; Output = [string[]]@($Arguments | Select-Object -Skip ($i + 1) | ForEach-Object { "$_`tenc-$_" }) }
        } -ParameterFilter { $Arguments[0] -eq 'cryptdecode' }
        $script:TreeCryptCache = $null
        $script:calls = New-Object System.Collections.Generic.List[object]
        $script:toasts = New-Object System.Collections.Generic.List[string]
        $script:responder = $null
        $script:bisyncFail = @{}; $script:bisyncExit = @{}; $script:bisyncThrow = @{}; $script:bisyncBudget = @{}
        Mock Invoke-Rclone {
            $script:calls.Add([string[]]$Arguments)
            $exit = 0; $tmd = $false; $bytes = [long]0
            if ($Arguments[0] -eq 'bisync') {
                $local = $Arguments[1]
                foreach ($k in $script:bisyncFail.Keys) {
                    if ($local -like ('*\' + $k)) { $exit = 2; $tmd = $true }
                }
                foreach ($k in $script:bisyncExit.Keys) {
                    if ($local -like ('*\' + $k)) { $exit = $script:bisyncExit[$k] }
                }
                foreach ($k in $script:bisyncBudget.Keys) {
                    if ($local -like ('*\' + $k)) { $exit = 8 }
                }
                foreach ($k in $script:bisyncThrow.Keys) {
                    if ($local -like ('*\' + $k)) { throw 'boom' }
                }
                if ($script:bytesFor -and $script:bytesFor.ContainsKey($local)) { $bytes = [long]$script:bytesFor[$local] }
            }
            [pscustomobject]@{ ExitCode = $exit; Bytes = $bytes; LogFile = (Get-ArgValue $Arguments '--log-file'); NeedsResync = $false; EmptyListing = $null; BudgetHit = $false; StuckUploads = [string[]]@(); TooManyDeletes = $tmd }
        }
        Mock Send-MirrorToast { $script:toasts.Add($Message) }
        # never a real rclone call to PikPak: the region listing is faked, anything else but cryptdecode is "not found"
        Mock Invoke-RcloneOutput { Get-FakeDirListing ([string[]]$Arguments) } -ParameterFilter { Test-DirListing ([string[]]$Arguments) }
        Mock Invoke-RcloneOutput { @{ ExitCode = 3; Output = [string[]]@() } } -ParameterFilter { $Arguments[0] -ne 'cryptdecode' -and -not (Test-DirListing ([string[]]$Arguments)) }
        $script:bytesFor = $null
    }

    It 'toasts a lasting problem once, not at every run of the same day' {
        $cfg = New-TestConfig -Root (New-TestRoot); Set-Confirmed $cfg
        $script:bisyncFail = @{ Alpha = $true }
        $r1 = Invoke-MirrorRun -Config $cfg -Now $script:Now
        $r2 = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
        $script:toasts.Count | Should -Be 1
        @($r1.Errors).Count | Should -Be 1
        @($r2.Errors).Count | Should -Be 1
        (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Issues.Count | Should -Be 1
        (Get-MirrorState -StateDir $cfg.StateDir).Notified['Alpha|delete-safety'] | Should -Be '2026-10-24'
    }
    It 'leaves a Notify log line for a suppressed toast' {
        $cfg = New-TestConfig -Root (New-TestRoot); Set-Confirmed $cfg
        $script:bisyncFail = @{ Alpha = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        $logs = @(Get-ChildItem -LiteralPath (Join-Path $cfg.StateDir 'logs') -Filter '*.log' -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw })
        ($logs -join "`n") | Should -Match 'Notify \(already shown today\): Alpha'
    }
    It 'toasts a lasting problem again the next day' {
        $cfg = New-TestConfig -Root (New-TestRoot); Set-Confirmed $cfg
        $script:bisyncFail = @{ Alpha = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(1) | Out-Null
        $script:toasts.Count | Should -Be 2
    }
    It 'toasts again the same day when the problem was solved in between' {
        $cfg = New-TestConfig -Root (New-TestRoot); Set-Confirmed $cfg
        $script:bisyncFail = @{ Alpha = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $script:bisyncFail = @{}
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        (Get-MirrorState -StateDir $cfg.StateDir).Notified.ContainsKey('Alpha|delete-safety') | Should -BeFalse
        $script:bisyncFail = @{ Alpha = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2) | Out-Null
        $script:toasts.Count | Should -Be 2
    }
    It 'keeps the memory of a folder that was not reached because the budget stopped the run' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
        Set-Confirmed $cfg
        $script:bisyncFail = @{ Beta = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $script:toasts.Count | Should -Be 1
        # run 2: Alpha is cut off by the run budget (exit 8), so Beta is not tried
        $script:bisyncFail = @{}
        $script:bisyncBudget = @{ Alpha = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        @($script:calls | Where-Object { $_[0] -eq 'bisync' }).Count | Should -BeGreaterThan 0
        (Get-MirrorState -StateDir $cfg.StateDir).Notified.ContainsKey('Beta|delete-safety') | Should -BeTrue
        # run 3, same day (few bytes were used, not day-paused): Beta fails again -> still one toast in total
        Clear-StopPause $cfg
        $script:bisyncBudget = @{}
        $script:bisyncFail = @{ Beta = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2) | Out-Null
        $script:toasts.Count | Should -Be 1
    }
    It 'an encrypted folder cut off by the budget keeps its memory (it runs behind the seeded pair)' {
        $root = New-TestRoot
        $secret = Join-Path $root 'secret'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $cfg = New-TestConfig -Root $root -Pairs @(@{ Name = 'Alpha'; Priority = 1 }) -PrivatePaths @(@{ Path = $secret; Name = 'Alpha' })
        Set-Confirmed $cfg
        $script:bisyncFail = @{ secret = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $script:toasts.Count | Should -Be 1
        (Get-MirrorState -StateDir $cfg.StateDir).Notified.ContainsKey('private:Alpha|delete-safety') | Should -BeTrue
        (Get-MirrorState -StateDir $cfg.StateDir).Notified.ContainsKey('Alpha|delete-safety') | Should -BeFalse
        # run 2 (F4 order): the seeded pair runs first, then the unseeded encrypted folder is cut off by the budget
        $script:calls.Clear()
        $script:bisyncFail = @{}
        $script:bisyncBudget = @{ secret = $true }
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1)
        @($script:calls | Where-Object { $_[0] -eq 'bisync' } | ForEach-Object { $_[2] }) | Should -Be @((Get-TestPlace $cfg 'Alpha'), (Get-TestPlace $cfg 'private:Alpha'))
        @($r.Skipped) | Should -Contain 'budget'
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.Notified.ContainsKey('private:Alpha|delete-safety') | Should -BeTrue
        $st.Pairs['private:Alpha'].Seeded | Should -BeFalse
        $st.LastRunInfo.Result | Should -BeExactly 'budget-stopped'
        # run 3: fails again the same day -> still one toast
        Clear-StopPause $cfg
        $script:bisyncBudget = @{}
        $script:bisyncFail = @{ secret = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2) | Out-Null
        $script:toasts.Count | Should -Be 1
    }
    It 'a folder cut off by the budget keeps its earlier problem memory' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 2 })
        Set-Confirmed $cfg
        $script:bisyncFail = @{ Beta = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $script:bisyncFail = @{}
        $script:bisyncBudget = @{ Beta = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        (Get-MirrorState -StateDir $cfg.StateDir).Notified.ContainsKey('Beta|delete-safety') | Should -BeTrue
        Clear-StopPause $cfg
        $script:bisyncBudget = @{}
        $script:bisyncFail = @{ Beta = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2) | Out-Null
        $script:toasts.Count | Should -Be 1
    }
    It 'toasts an exit failure and then an exception of the same folder on the same day' {
        $cfg = New-TestConfig -Root (New-TestRoot); Set-Confirmed $cfg
        $script:bisyncExit = @{ Alpha = 5 }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        $script:bisyncExit = @{}
        $script:bisyncThrow = @{ Alpha = $true }
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        $script:toasts.Count | Should -Be 2
        $kinds = @((Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Issues | ForEach-Object { $_.Kind })
        $kinds | Should -Be @('other')
    }
    It 'toasts the same exit failure once per day' {
        $cfg = New-TestConfig -Root (New-TestRoot); Set-Confirmed $cfg
        $script:bisyncExit = @{ Alpha = 5 }
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        $script:toasts.Count | Should -Be 1
        $script:bisyncExit = @{ Alpha = 6 }
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2) | Out-Null
        $script:toasts.Count | Should -Be 2
    }
    It 'toasts a different config error on the same day, the same one once' {
        $cfg = New-TestConfig -Root (New-TestRoot); Set-Confirmed $cfg
        $cfg.SyncAtLogon = 'maybe'
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        $script:toasts.Count | Should -Be 1
        $cfg.Remove('SyncAtLogon'); $cfg.SyncTime = '99:99'
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2) | Out-Null
        $script:toasts.Count | Should -Be 2
        $cfg.Remove('SyncTime')
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(3) | Out-Null
        @((Get-MirrorState -StateDir $cfg.StateDir).Notified.Keys | Where-Object { $_ -like 'global|config-invalid*' }).Count | Should -Be 0
    }
    It 'forgets global|config-invalid once the config validates' {
        $cfg = New-TestConfig -Root (New-TestRoot) -Pairs @(@{ Name = 'Alpha'; Priority = 1 }, @{ Name = 'Beta'; Priority = 1 })
        Set-Confirmed $cfg
        $cfg.Pairs[1].Name = 'alpha'
        Invoke-MirrorRun -Config $cfg -Now $script:Now | Out-Null
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(1) | Out-Null
        $script:toasts.Count | Should -Be 1
        @((Get-MirrorState -StateDir $cfg.StateDir).Notified.Keys | Where-Object { $_ -like 'global|config-invalid|*' }).Count | Should -Be 1
        $cfg.Pairs[1].Name = 'Beta'
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddHours(2) | Out-Null
        @((Get-MirrorState -StateDir $cfg.StateDir).Notified.Keys | Where-Object { $_ -like 'global|config-invalid*' }).Count | Should -Be 0
    }
}

Describe 'Get-UnknownPairNames' {
    BeforeAll { $script:cfgN = @{ Pairs = @(@{ Name = 'Holiday Photos'; Local = 'D:\Holiday Photos'; Priority = 1 }, @{ Name = 'Music'; Local = 'D:\Music'; Priority = 1 }) } }
    It 'returns nothing when every name matches (case-insensitive)' {
        @(Get-UnknownPairNames -Config $script:cfgN -Names @('holiday photos', 'MUSIC')).Count | Should -Be 0
    }
    It 'returns the names that do not match' {
        @(Get-UnknownPairNames -Config $script:cfgN -Names @('Music', 'Nope', 'Zip')) | Should -Be @('Nope', 'Zip')
    }
    It 'handles an empty list' {
        @(Get-UnknownPairNames -Config $script:cfgN -Names @()).Count | Should -Be 0
    }
    It 'accepts private:<Name> and rejects unknown names' {
        $cfg = @{ Pairs = @(@{ Name = 'Docs'; Local = 'D:\Docs'; Remote = 'D/Docs'; Priority = 1 }); PrivatePaths = @(@{ Path = 'D:\Secret'; Name = 'Docs' }) }
        @(Get-UnknownPairNames -Config $cfg -Names 'private:Docs', 'Docs', 'private:Nope') | Should -Be @('private:Nope')
        @(Get-UnknownPairNames -Config $cfg -Names 'PRIVATE:docs').Count | Should -Be 0
        # a bare encrypted-folder name is not its key
        $cfg2 = @{ Pairs = @(); PrivatePaths = @(@{ Path = 'D:\Secret'; Name = 'Secret' }) }
        @(Get-UnknownPairNames -Config $cfg2 -Names 'Secret') | Should -Be @('Secret')
    }
}

Describe 'Invoke-Sync.ps1' {
    It 'parses without errors' {
        $errs = $null
        [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..\scripts\Invoke-Sync.ps1'), [ref]$null, [ref]$errs) | Out-Null
        @($errs).Count | Should -Be 0
    }

    Context 'Targets entry point' {
        BeforeEach {
            # Keep the entry script and its exit behavior real. Replace the adjacent loader so every
            # potential full run terminates at the recording boundary before any work or backup.
            $root = New-TestRoot
            $fixtureConfig = New-TestConfig -Root $root -Pairs @(
                @{ Name = 'Alpha'; Priority = 1 },
                @{ Name = 'Stale'; Priority = 2; Dir = 'Alpha\Stale' }
            )
            $entry = Join-Path $root 'Invoke-Sync.ps1'
            $record = Join-Path $root 'engine-call.json'
            $entryLog = Join-Path $root 'entry.log'
            $fixtureRecordQueue = $false
            $fixtureDuringRun = $null
            $fixtureRunResult = @{ Ran = @(); Skipped = @(); Errors = @(); Moved = 0; Metrics = @{} }
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\Invoke-Sync.ps1') -Destination $entry
            $lib = New-Item -ItemType Directory -Path (Join-Path $root 'lib')
            [IO.File]::WriteAllText((Join-Path $lib.FullName '_load.ps1'), @'
function Get-MirrorConfig { param($Path) $fixtureConfig }
function Invoke-MirrorRun {
    param($Config, $Now, [string[]]$ForceResync, [string[]]$OnlyFolders, [switch]$ExpandMoves, $Scope, $Mode, $FirstConfigPath)
    $call = @{
        ForceResync = @($ForceResync | Where-Object { $_ }); OnlyFolders = @($OnlyFolders)
        ExpandMoves = [bool]$ExpandMoves; ScopeBound = $PSBoundParameters.ContainsKey('Scope')
        Mode = $Mode; FirstConfigPath = $FirstConfigPath
    }
    if ($fixtureRecordQueue) {
        $call.Queue = Get-TargetQueue -StateDir $Config.StateDir
        if ($fixtureDuringRun) { & $fixtureDuringRun $Config $Now }
    }
    [IO.File]::WriteAllText($record, ($call | ConvertTo-Json -Depth 10 -Compress))
    $fixtureRunResult
}
function Write-MirrorLog { param($Config, $Message) [IO.File]::AppendAllLines($entryLog, [string[]]@($Message)) }
function Send-CrashToastOnce { param($Config, $Message) }
function Publish-ConfigBackup { param($ConfigPath, $Config, $Now) }
'@)
        }

        It 'Targets passes OnlyFolders and ExpandMoves without a Scope or forced resync' {
            & $entry -ConfigPath $entry -Targets @('Alpha') | Out-Null
            $LASTEXITCODE | Should -Be 0
            $call = Get-Content -LiteralPath $record -Raw | ConvertFrom-Json
            ($call.OnlyFolders -join ',') | Should -BeExactly 'Alpha'
            $call.ExpandMoves | Should -BeTrue
            $call.ScopeBound | Should -BeFalse
            $call.ForceResync | Should -BeNullOrEmpty
        }

        It 'Targets together with Resync exits 1 before invoking the engine' {
            & $entry -ConfigPath $entry -Targets @('Alpha') -Resync @('Alpha') 2>$null | Out-Null
            $LASTEXITCODE | Should -Be 1
            Test-Path -LiteralPath $record | Should -BeFalse
        }

        It 'FirstSyncKeys with <Case> refuses before invoking the engine or touching the queue' -ForEach @(
            @{ Case = 'Targets'; WithTarget = $true; WithPath = $false }
            @{ Case = 'TargetPath'; WithTarget = $false; WithPath = $true }
            @{ Case = 'Targets and TargetPath'; WithTarget = $true; WithPath = $true }
        ) {
            $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('["Alpha"]'))
            $params = @{ ConfigPath = $entry; FirstSyncKeys = $payload }
            if ($WithTarget) { $params.Targets = @('Alpha') }
            if ($WithPath) { $params.TargetPath = $fixtureConfig.Pairs[0].Local }
            # Keep detached path validation isolated even if the mixed-mode guard regresses.
            Mock Get-GuiTaskInfo { @{ Enabled = $true } }
            $output = & $entry @params 2>&1
            $LASTEXITCODE | Should -Be 1
            ($output -join ' ') | Should -Match 'Invalid first-sync folder keys'
            Test-Path -LiteralPath $record | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $fixtureConfig.StateDir 'changes') | Should -BeFalse
        }

        It 'FirstSyncKeys stays scoped and leaves pending manual work and its inventory baseline alone' {
            . (Join-Path $PSScriptRoot 'fixtures\targeted-fixtures.ps1')
            $stateDir = $fixtureConfig.StateDir
            $queuedAt = (Get-Date).AddHours(-1)
            $baseline = New-InventoryGeneration Alpha $queuedAt
            Save-InventoryBaseline -StateDir $stateDir -Baseline $baseline
            $queue = New-TargetQueue
            Add-TargetWork -Queue $queue -StateKey Alpha -Source manual -Now $queuedAt -Manual
            $queue.FullPendingSince = $queuedAt.ToString('o')
            $queue.FullGeneration = [guid]::NewGuid().ToString('N')
            Save-TargetQueue -StateDir $stateDir -Queue $queue
            $fixtureRunResult.Ran = @('Alpha')
            $fixtureRunResult.CompletedRegionPass = $true
            $fixtureRunResult.InventorySignatures = @{}

            $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('["Alpha"]'))
            & $entry -ConfigPath $entry -FirstSyncKeys $payload | Out-Null
            $LASTEXITCODE | Should -Be 0
            $call = Get-Content -LiteralPath $record -Raw | ConvertFrom-Json
            $call.Mode | Should -BeExactly 'first'
            ($call.OnlyFolders -join ',') | Should -BeExactly 'Alpha'
            $call.FirstConfigPath | Should -BeExactly $entry
            $call.ExpandMoves | Should -BeFalse
            $call.ScopeBound | Should -BeFalse
            $call.ForceResync | Should -BeNullOrEmpty

            Test-Path -LiteralPath (Join-Path $stateDir 'changes\queue.lock') | Should -BeFalse
            $pending = Get-TargetQueue -StateDir $stateDir
            $pending.Items.Alpha.Sources | Should -Contain 'manual'
            $pending.Items.Alpha.Generation | Should -BeExactly $queue.Items.Alpha.Generation
            $pending.FullGeneration | Should -BeExactly $queue.FullGeneration
            $current = Get-InventoryBaseline -StateDir $stateDir -StateKey Alpha
            $current.Generation | Should -BeExactly $baseline.Generation
            $current.Trusted | Should -BeFalse
        }

        It 'Targets rejects <Case> before invoking the engine' -TestCases @(
            @{ Case = 'an unknown key'; Keys = @('Missing') }
            @{ Case = 'a mix of known and unknown keys'; Keys = @('Alpha', 'Missing') }
            @{ Case = 'an explicitly empty list'; Keys = @() }
            @{ Case = 'a blank key'; Keys = @('') }
        ) {
            param($Keys)
            & $entry -ConfigPath $entry -Targets $Keys 2>$null | Out-Null
            $LASTEXITCODE | Should -Be 1
            Test-Path -LiteralPath $record | Should -BeFalse
        }

        It 'Targets never widens a stale key that is now nested under another region into a full run' {
            & $entry -ConfigPath $entry -Targets @('Stale') 2>$null | Out-Null
            if (Test-Path -LiteralPath $record) {
                $call = Get-Content -LiteralPath $record -Raw | ConvertFrom-Json
                ($call.OnlyFolders -join ',') | Should -BeExactly 'Stale'
                $call.ExpandMoves | Should -BeTrue
            } else {
                $LASTEXITCODE | Should -Be 1
            }
        }

        It 'M0M1 review TargetPath mismatch refuses execution and logs a fixed reason without the folder name' {
            $sensitive = 'Fixture confidential area'
            $path = Join-Path $root $sensitive
            $null = New-Item -ItemType Directory -Path $path
            $fixtureConfig.Pairs += @{ Name = $sensitive; Local = $path; Remote = (Get-PlainPlace -Path $path); Priority = 3 }
            $output = & $entry -ConfigPath $entry -Targets @('Alpha') -TargetPath $path 2>&1
            $LASTEXITCODE | Should -Be 1
            Test-Path -LiteralPath $record | Should -BeFalse
            $text = ($output | ForEach-Object { if ($_ -is [Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ } }) -join ' '
            $text | Should -Match 'no longer belongs|stale'
            $text | Should -Not -Match 'Fixture confidential area|Alpha'
            $messages = @(Get-Content -LiteralPath $entryLog)
            @($messages | Where-Object { $_ -match 'stale[- ]target|no longer belongs' }).Count | Should -Be 1
            ($messages -join ' ') | Should -Not -Match 'Fixture confidential area|Alpha'
        }

        It 'TargetQueue entry persists manual work before sync and completes a successful request' {
            $fixtureRecordQueue = $true
            $fixtureRunResult.Ran = @('Alpha')
            & $entry -ConfigPath $entry -Targets @('Alpha') | Out-Null
            $LASTEXITCODE | Should -Be 0
            $call = Get-Content -LiteralPath $record -Raw | ConvertFrom-Json
            $call.Queue.Items.Alpha.Sources | Should -Contain 'manual'
            ($call.OnlyFolders -join ',') | Should -BeExactly 'Alpha'
            (Get-TargetQueue -StateDir $fixtureConfig.StateDir).Items.Count | Should -Be 0
        }

        It 'TargetQueue entry persists a pending full check when the scheduled run gets locked' {
            $fixtureRunResult.Skipped = @('locked')
            & $entry -ConfigPath $entry | Out-Null
            $LASTEXITCODE | Should -Be 0
            (Get-TargetQueue -StateDir $fixtureConfig.StateDir).FullPendingSince | Should -Not -BeNullOrEmpty
        }

        It 'TargetQueue entry confirms the baseline snapshot of the successfully synced region only' {
            . (Join-Path $PSScriptRoot 'fixtures\targeted-fixtures.ps1')
            $fixtureRecordQueue = $true
            $fixtureRunResult.Ran = @('Alpha')
            $region = Get-SyncRegions -Config $fixtureConfig | Where-Object StateKey -eq Alpha
            $filter = Update-FolderFilterFile -Config $fixtureConfig -Folder $region
            $sig = Get-InventorySignature -Region $region -FilterHash $filter.Hash
            $old = New-InventoryGeneration Alpha (Get-Date).AddHours(-1) -Signature $sig
            $stale = New-InventoryGeneration Stale (Get-Date).AddHours(-1)
            Save-InventoryBaseline -StateDir $fixtureConfig.StateDir -Baseline $old
            Save-InventoryBaseline -StateDir $fixtureConfig.StateDir -Baseline $stale
            & $entry -ConfigPath $entry -Targets @('Alpha') | Out-Null
            $LASTEXITCODE | Should -Be 0
            (Get-InventoryBaseline -StateDir $fixtureConfig.StateDir -StateKey Alpha).Trusted | Should -BeTrue
            (Get-InventoryBaseline -StateDir $fixtureConfig.StateDir -StateKey Stale).Trusted | Should -BeFalse
        }

        It 'TargetQueue entry leaves a new baseline and new work recorded during the run unconfirmed' {
            . (Join-Path $PSScriptRoot 'fixtures\targeted-fixtures.ps1')
            $fixtureRecordQueue = $true
            $fixtureRunResult.Ran = @('Alpha')
            $region = Get-SyncRegions -Config $fixtureConfig | Where-Object StateKey -eq Alpha
            $filter = Update-FolderFilterFile -Config $fixtureConfig -Folder $region
            $sig = Get-InventorySignature -Region $region -FilterHash $filter.Hash
            $old = New-InventoryGeneration Alpha (Get-Date).AddHours(-1) -Signature $sig
            Save-InventoryBaseline -StateDir $fixtureConfig.StateDir -Baseline $old
            $fixtureDuringRun = {
                param($Config, $Started)
                $new = New-InventoryGeneration Alpha $Started.AddSeconds(1) -Signature $sig -Digest 'new fixture digest'
                Save-InventoryBaseline -StateDir $Config.StateDir -Baseline $new
                $q = Get-TargetQueue -StateDir $Config.StateDir
                $null = Add-TargetWork -Queue $q -StateKey Alpha -Source pc-change -Now $Started.AddSeconds(1)
                Save-TargetQueue -StateDir $Config.StateDir -Queue $q
            }
            & $entry -ConfigPath $entry -Targets @('Alpha') | Out-Null
            $LASTEXITCODE | Should -Be 0
            $current = Get-InventoryBaseline -StateDir $fixtureConfig.StateDir -StateKey Alpha
            $current.Dirs[''] | Should -BeExactly (Get-FixtureDigest 'new fixture digest')
            $current.Trusted | Should -BeFalse
            (Get-TargetQueue -StateDir $fixtureConfig.StateDir).Items.Alpha.Sources | Should -Contain 'pc-change'
        }
    }
}
