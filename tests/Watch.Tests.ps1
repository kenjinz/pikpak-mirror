BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
    . (Join-Path $PSScriptRoot 'fixtures\targeted-fixtures.ps1')
    $script:WatchFixtureEnv = @{}
    foreach ($v in @(Get-ChildItem Env: | Where-Object Name -like 'RCLONE_CONFIG*')) {
        $script:WatchFixtureEnv[$v.Name] = $v.Value
        Remove-Item -LiteralPath ('Env:' + $v.Name)
    }
    $env:RCLONE_CONFIG = Join-Path $TestDrive 'watch-rclone.conf'
    [IO.File]::WriteAllText($env:RCLONE_CONFIG, '')

    function New-WatchResult {
        param([string[]]$Ran = @(), [string[]]$Skipped = @(), [string[]]$Errors = @(), [switch]$CompletedRegionPass)
        @{ Ran = $Ran; Skipped = $Skipped; Errors = $Errors; Moved = 0; Metrics = @{}; CompletedRegionPass = [bool]$CompletedRegionPass }
    }

    function New-ScanResult {
        @{ Scanned = 0; Files = 0; Ms = 0; Changed = @(); Untrusted = @{}; Echo = 0 }
    }

    function Add-WatchFixtureWork {
        param($Config, [string]$Key, [datetime]$Time)
        $null = Invoke-QueueUpdate -StateDir $Config.StateDir -Action {
            param($queue)
            $null = Add-TargetWork -Queue $queue -StateKey $Key -Source manual -Now $Time -Manual
        }
    }
}

AfterAll {
    Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
    foreach ($name in $script:WatchFixtureEnv.Keys) {
        Set-Item -LiteralPath ('Env:' + $name) -Value $script:WatchFixtureEnv[$name]
    }
}

Describe 'Invoke-WatchTick' {
    BeforeEach {
        $cfg = New-ChangeFixture -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        $now = [datetime]'2026-12-03T10:00:00Z'
        Mock Get-ScheduledTask { [pscustomobject]@{ State = 'Ready'; Settings = @{ Enabled = $true } } }
        Mock Get-GuiTaskInfo { @{ Enabled = $true; Exists = $true; State = 'Ready' } }
        Mock Invoke-MirrorRun { throw 'The test must select the permitted sync call.' }
        Mock Invoke-InventoryScan { New-ScanResult }
    }

    It 'skips scanning and syncing when <Gate> blocks a tick' -TestCases @(
        @{ Gate = 'Sync disabled' }
        @{ Gate = 'legacy layout' }
        @{ Gate = 'daily budget' }
    ) {
        param($Gate)
        if ($Gate -eq 'Sync disabled') {
            Mock Get-ScheduledTask { [pscustomobject]@{ State = 'Disabled'; Settings = @{ Enabled = $false } } }
            Mock Get-GuiTaskInfo { @{ Enabled = $false; Exists = $true; State = 'Disabled' } }
        }
        if ($Gate -eq 'legacy layout') { $cfg.Remove('Layout') }
        if ($Gate -eq 'daily budget') {
            $state = New-MirrorState
            $state.DayStopped = Get-DayKey -Now $now
            Save-MirrorState -StateDir $cfg.StateDir -State $state
        }
        Add-WatchFixtureWork $cfg Alpha $now.AddMinutes(-1)
        $null = Invoke-WatchTick -Config $cfg -Now $now
        Should -Invoke Invoke-InventoryScan -Times 0 -Exactly
        Should -Invoke Invoke-MirrorRun -Times 0 -Exactly
        (Get-TargetQueue -StateDir $cfg.StateDir).Items.ContainsKey('Alpha') | Should -BeTrue
    }

    It 'scans and runs only due active items as changes without forcing resync' {
        Add-WatchFixtureWork $cfg Alpha $now.AddMinutes(-1)
        Add-WatchFixtureWork $cfg Beta $now.AddMinutes(30)
        Mock Invoke-MirrorRun { New-WatchResult -Ran @('Alpha') }
        $null = Invoke-WatchTick -Config $cfg -Now $now
        Should -Invoke Invoke-InventoryScan -Times 1 -Exactly
        Should -Invoke Invoke-MirrorRun -Times 1 -Exactly -ParameterFilter {
            ($OnlyFolders -join ',') -ceq 'Alpha' -and $ExpandMoves -and $Scope -ceq 'changes' -and -not ($ForceResync | Where-Object { $_ })
        }
        ((Get-TargetQueue -StateDir $cfg.StateDir).Items.Keys -join ',') | Should -BeExactly 'Beta'
    }

    It 'with only paused or stopped work never widens into a full run' {
        $cfg.Pairs[0].Paused = $true
        $cfg.Pairs[1].Stopped = $true
        Add-WatchFixtureWork $cfg Alpha $now.AddMinutes(-1)
        Add-WatchFixtureWork $cfg Beta $now.AddMinutes(-1)
        $null = Invoke-WatchTick -Config $cfg -Now $now
        Should -Invoke Invoke-MirrorRun -Times 0 -Exactly
        ((Get-TargetQueue -StateDir $cfg.StateDir).Items.Keys -join ',') | Should -BeExactly 'Alpha'
    }

    It 'keeps full work through lock and budget and prioritizes it over scanning and targeted work' {
        Add-WatchFixtureWork $cfg Alpha $now.AddMinutes(-4)
        $q = Get-TargetQueue -StateDir $cfg.StateDir
        $q.FullPendingSince = $now.AddMinutes(-2).ToString('o')
        Save-TargetQueue -StateDir $cfg.StateDir -Queue $q
        $lock = Enter-MirrorLock -StateDir $cfg.StateDir
        $lock | Should -Not -BeNullOrEmpty
        try {
            Mock Invoke-MirrorRun { New-WatchResult -Skipped @('locked') }
            $null = Invoke-WatchTick -Config $cfg -Now $now
            (Get-TargetQueue -StateDir $cfg.StateDir).FullPendingSince | Should -Be $q.FullPendingSince
            (Get-TargetQueue -StateDir $cfg.StateDir).Items.Alpha.Attempts | Should -Be 0
        }
        finally { Exit-MirrorLock -Handle $lock }
        $state = New-MirrorState
        $state.DayStopped = Get-DayKey -Now $now
        Save-MirrorState -StateDir $cfg.StateDir -State $state
        Mock Invoke-MirrorRun { throw 'A budget-paused tick must not run.' }
        $null = Invoke-WatchTick -Config $cfg -Now $now.AddMinutes(1)
        (Get-TargetQueue -StateDir $cfg.StateDir).FullPendingSince | Should -Be $q.FullPendingSince
        $state.DayStopped = $null
        Save-MirrorState -StateDir $cfg.StateDir -State $state
        Mock Invoke-MirrorRun { New-WatchResult -Ran @('Alpha', 'Beta') -CompletedRegionPass }
        $null = Invoke-WatchTick -Config $cfg -Now $now.AddMinutes(2)
        Should -Invoke Invoke-InventoryScan -Times 0 -Exactly
        Should -Invoke Invoke-MirrorRun -Times 1 -Exactly -ParameterFilter {
            $Now.Minute -eq 2 -and -not $OnlyFolders -and -not $ExpandMoves -and $Scope -ne 'changes'
        }
        $after = Get-TargetQueue -StateDir $cfg.StateDir
        $after.FullPendingSince | Should -BeNullOrEmpty
        $after.Items.Count | Should -Be 0
    }

    It 'FullCoverage preserves a newer full generation recorded at the same timestamp' {
        $q = Get-TargetQueue -StateDir $cfg.StateDir
        $q.FullPendingSince = $now.AddMinutes(-1).ToString('o')
        $q.FullGeneration = 'a' * 32
        Save-TargetQueue -StateDir $cfg.StateDir -Queue $q
        Mock Invoke-MirrorRun {
            $null = Invoke-QueueUpdate -StateDir $Config.StateDir -Action {
                param($queue)
                $queue.FullGeneration = 'b' * 32
            }
            New-WatchResult -Ran @('Alpha','Beta') -CompletedRegionPass
        }
        $null = Invoke-WatchTick -Config $cfg -Now $now
        Should -Invoke Invoke-InventoryScan -Times 0 -Exactly
        $after = Get-TargetQueue -StateDir $cfg.StateDir
        $after.FullPendingSince | Should -BeExactly $q.FullPendingSince
        $after.FullGeneration | Should -BeExactly ('b' * 32)
    }

    It 'FullCoverage resumes inventory after a completed pass with <Outcome> and keeps unfinished region work' -TestCases @(
        @{ Outcome = 'a skipped region'; Skips = @('Beta'); Problems = @() }
        @{ Outcome = 'a failed region'; Skips = @(); Problems = @('Beta bisync failed') }
    ) {
        param($Skips, $Problems)
        Add-WatchFixtureWork $cfg Alpha $now.AddMinutes(-4)
        Add-WatchFixtureWork $cfg Beta $now.AddMinutes(-4)
        $q = Get-TargetQueue -StateDir $cfg.StateDir
        $q.FullPendingSince = $now.AddMinutes(-2).ToString('o')
        $q.FullGeneration = 'a' * 32
        Save-TargetQueue -StateDir $cfg.StateDir -Queue $q
        $fullResult = New-WatchResult -Ran @('Alpha') -Skipped $Skips -Errors $Problems -CompletedRegionPass
        Mock Invoke-MirrorRun { $fullResult } -ParameterFilter { -not $OnlyFolders }
        Mock Invoke-MirrorRun { New-WatchResult -Ran @('Beta') -CompletedRegionPass } -ParameterFilter {
            ($OnlyFolders -join ',') -ceq 'Beta' -and $Scope -ceq 'changes' -and $ExpandMoves
        }

        $null = Invoke-WatchTick -Config $cfg -Now $now
        $afterFull = Get-TargetQueue -StateDir $cfg.StateDir
        $null = Invoke-WatchTick -Config $cfg -Now $now.AddMinutes(5)

        $afterFull.FullPendingSince | Should -BeNullOrEmpty
        $afterFull.FullGeneration | Should -BeNullOrEmpty
        ($afterFull.Items.psbase.Keys -join ',') | Should -BeExactly 'Beta'
        Should -Invoke Invoke-InventoryScan -Times 0 -Exactly -ParameterFilter { $Now.Minute -eq 0 }
        Should -Invoke Invoke-InventoryScan -Times 1 -Exactly -ParameterFilter { $Now.Minute -eq 5 }
        Should -Invoke Invoke-MirrorRun -Times 1 -Exactly -ParameterFilter { -not $OnlyFolders }
        Should -Invoke Invoke-MirrorRun -Times 1 -Exactly -ParameterFilter {
            ($OnlyFolders -join ',') -ceq 'Beta' -and $Scope -ceq 'changes'
        }
        (Get-TargetQueue -StateDir $cfg.StateDir).Items.psbase.Count | Should -Be 0
    }

    It 'FullCoverage keeps the pending generation after <Abort>' -TestCases @(
        @{ Abort = 'an in-run budget cutoff'; RanKeys = @('Alpha'); Skips = @('budget'); Problems = @() }
        @{ Abort = 'a global preflight refusal'; RanKeys = @(); Skips = @(); Problems = @('Configuration refused before the region loop') }
    ) {
        param($RanKeys, $Skips, $Problems)
        Add-WatchFixtureWork $cfg Alpha $now.AddMinutes(-4)
        Add-WatchFixtureWork $cfg Beta $now.AddMinutes(-4)
        $q = Get-TargetQueue -StateDir $cfg.StateDir
        $q.FullPendingSince = $now.AddMinutes(-2).ToString('o')
        $q.FullGeneration = 'a' * 32
        Save-TargetQueue -StateDir $cfg.StateDir -Queue $q
        $incomplete = New-WatchResult -Ran $RanKeys -Skipped $Skips -Errors $Problems
        Mock Invoke-MirrorRun { $incomplete }
        $null = Invoke-WatchTick -Config $cfg -Now $now
        Should -Invoke Invoke-InventoryScan -Times 0 -Exactly
        Should -Invoke Invoke-MirrorRun -Times 1 -Exactly -ParameterFilter { -not $OnlyFolders }
        $after = Get-TargetQueue -StateDir $cfg.StateDir
        $after.FullPendingSince | Should -Be $q.FullPendingSince
        $after.FullGeneration | Should -BeExactly $q.FullGeneration
        $after.Items.ContainsKey('Beta') | Should -BeTrue
        $after.Items.ContainsKey('Alpha') | Should -Be ('Alpha' -notin $RanKeys)
    }

    It 'leaves targeted work durable and does not back it off when another run holds the sync lock' {
        Add-WatchFixtureWork $cfg Alpha $now.AddMinutes(-1)
        $lock = Enter-MirrorLock -StateDir $cfg.StateDir
        $lock | Should -Not -BeNullOrEmpty
        try {
            Mock Invoke-MirrorRun { New-WatchResult -Skipped @('locked') }
            $null = Invoke-WatchTick -Config $cfg -Now $now
        }
        finally { Exit-MirrorLock -Handle $lock }
        $after = Get-TargetQueue -StateDir $cfg.StateDir
        $after.Items.Alpha.Attempts | Should -Be 0
        ([datetime]$after.Items.Alpha.NextTry) | Should -Be $now.AddMinutes(-1)
        $after.FullPendingSince | Should -BeNullOrEmpty
    }

    It 'backs off a failed attempt without forcing a resync' {
        Add-WatchFixtureWork $cfg Alpha $now.AddMinutes(-1)
        Mock Invoke-MirrorRun { New-WatchResult -Errors @('fixture failure') }
        $null = Invoke-WatchTick -Config $cfg -Now $now
        Should -Invoke Invoke-MirrorRun -Times 1 -Exactly -ParameterFilter {
            $Scope -ceq 'changes' -and -not ($ForceResync | Where-Object { $_ })
        }
        $after = Get-TargetQueue -StateDir $cfg.StateDir
        $after.Items.Alpha.Attempts | Should -Be 1
        ([datetime]$after.Items.Alpha.NextTry) | Should -Be $now.AddMinutes(5)
    }

    It 'merges concurrent edits during scanning and keeps a newer generation after sync' {
        Add-WatchFixtureWork $cfg Alpha $now.AddMinutes(-10)
        Mock Invoke-InventoryScan {
            # A second writer persists new work while this scan holds a stale queue snapshot.
            Add-WatchFixtureWork $Config Alpha $Now.AddSeconds(-1)
            Add-WatchFixtureWork $Config Beta $Now.AddMinutes(10)
            $null = Add-TargetWork -Queue $Queue -StateKey Alpha -Source pc-change -Now $Now.AddMinutes(-1)
            $r = New-ScanResult
            $r.Changed = @('Alpha')
            $r
        }
        Mock Invoke-MirrorRun {
            Add-WatchFixtureWork $Config Alpha $Now.AddSeconds(2)
            New-WatchResult -Ran @('Alpha')
        }
        $null = Invoke-WatchTick -Config $cfg -Now $now
        Should -Invoke Invoke-MirrorRun -Times 1 -Exactly -ParameterFilter { ($OnlyFolders -join ',') -ceq 'Alpha' }
        $after = Get-TargetQueue -StateDir $cfg.StateDir
        (($after.Items.Keys | Sort-Object) -join ',') | Should -BeExactly 'Alpha,Beta'
        ([datetime]$after.Items.Alpha.LastAdded) | Should -Be $now.AddSeconds(2)
        $after.Items.Alpha.Attempts | Should -Be 0
    }

    It 'logs unexpected failures by type and leaves work intact' {
        Add-WatchFixtureWork $cfg Alpha $now.AddMinutes(-1)
        Mock Invoke-InventoryScan { throw [IO.IOException]::new('private fixture name C:\secret fixture') }
        Mock Write-MirrorLog { }
        $null = Invoke-WatchTick -Config $cfg -Now $now
        Should -Invoke Write-MirrorLog -Times 1 -Exactly -ParameterFilter { $Message -match 'IOException' }
        Should -Invoke Write-MirrorLog -Times 0 -Exactly -ParameterFilter { $Message -match 'secret fixture|private fixture name' }
        Should -Invoke Invoke-MirrorRun -Times 0 -Exactly
        (Get-TargetQueue -StateDir $cfg.StateDir).Items.ContainsKey('Alpha') | Should -BeTrue
    }
}

Describe 'Watch inventory to engine' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $now = [datetime]'2026-12-03T10:00:00Z'
        Mock Get-ScheduledTask { [pscustomobject]@{ State = 'Ready'; Settings = @{ Enabled = $true } } }
        Mock Get-GuiTaskInfo { @{ Enabled = $true; Exists = $true; State = 'Ready' } }
        Mock Send-MirrorToast { }
        Mock Invoke-RcloneOutput { @{ ExitCode = 3; Output = @() } } -ParameterFilter { $Arguments[0] -ne 'lsf' }
        Mock Get-RegionDirectories { '' }
        Mock Invoke-Rclone { [pscustomobject]@{ ExitCode = 0; Bytes = 0; NeedsResync = $false; BudgetHit = $false } }
        Mock Write-MirrorLog { }
    }

    It 'compares exactly three out of one hundred regions in the <Mode> fixture' -TestCases @(
        @{ Mode = 'size' }
        @{ Mode = 'subsecond-mtime' }
        @{ Mode = 'local-rclone-size' }
    ) {
        param($Mode)
        $realListing = $Mode -eq 'local-rclone-size'
        # Checked here, not in BeforeDiscovery: Pester 5 does not pass BeforeDiscovery variables to a test body.
        if ($realListing -and -not (Get-Command rclone -ErrorAction SilentlyContinue)) {
            Set-ItResult -Skipped -Because 'rclone is needed for the local listing fixture.'
            return
        }
        $keys = @(1..100 | ForEach-Object { 'R{0:000}' -f $_ })
        $cfg = New-ChangeFixture -Root $root -Keys $keys
        $state = New-MirrorState
        $state.PrivateConfirmedHash = Get-PrivatePathsHash -Config $cfg
        $stamp = $now.ToUniversalTime()
        foreach ($region in @(Get-SyncRegions -Config $cfg)) {
            $file = Join-Path $region.Local 'payload.txt'
            [IO.File]::WriteAllText($file, 'base')
            [IO.File]::SetLastWriteTimeUtc($file, $stamp)
            $filter = Update-FolderFilterFile -Config $cfg -Folder $region
            $sig = Get-InventorySignature -Region $region -FilterHash $filter.Hash
            $state.Pairs[$region.StateKey] = @{
                Seeded = $true; FilterHash = $filter.Hash; Identity = (Get-FolderIdentity -Folder $region)
            }
            $baseline = New-InventoryGeneration $region.StateKey $now.AddHours(-1) -Trusted -Signature $sig -Digest ('4:' + $stamp.Ticks)
            if ($realListing) {
                $inv = Get-RegionInventory -Config $cfg -Region $region -FilterPath $filter.Path -TimeoutSeconds 10
                $inv.Complete | Should -BeTrue
                $baseline.Dirs = $inv.Dirs
                $baseline.Files = $inv.Files
            }
            Save-InventoryBaseline -StateDir $cfg.StateDir -Baseline $baseline
        }
        Save-MirrorState -StateDir $cfg.StateDir -State $state
        $expected = @('R004', 'R050', 'R099')
        foreach ($key in $expected) {
            $file = Join-Path (Join-Path $root $key) 'payload.txt'
            if ($Mode -ne 'subsecond-mtime') {
                [IO.File]::WriteAllText($file, 'longer')
                [IO.File]::SetLastWriteTimeUtc($file, $stamp)
            } else {
                [IO.File]::SetLastWriteTimeUtc($file, $stamp.AddMilliseconds(250))
            }
        }
        if (-not $realListing) {
            Mock Get-RegionInventory {
                $info = Get-Item -LiteralPath (Join-Path $Region.Local 'payload.txt')
                $digest = '{0}:{1}' -f $info.Length, $info.LastWriteTimeUtc.Ticks
                @{ Complete = $true; Dirs = @{ '' = (Get-FixtureDigest $digest) }; Files = 1; Ms = 0 }
            }
        }
        $null = Invoke-WatchTick -Config $cfg -Now $now
        Should -Invoke Invoke-Rclone -Times 3 -Exactly -ParameterFilter { $Arguments[0] -eq 'bisync' }
        foreach ($key in $expected) {
            $path = Join-Path $root $key
            Should -Invoke Invoke-Rclone -Times 1 -Exactly -ParameterFilter {
                $Arguments[0] -eq 'bisync' -and $Arguments[1] -ceq $path -and '--resync' -notin $Arguments
            }
        }
        Should -Invoke Write-MirrorLog -Times 1 -Exactly -ParameterFilter {
            $Message -match '^metrics: scope=changes regions=100 listed=100 ' -and
            $Message -match '\bcompared=3\b' -and $Message -match '\bresynced=0\b'
        }
        (Get-TargetQueue -StateDir $cfg.StateDir).Items.Count | Should -Be 0
    }

    It 'persists queued work before replacing a trusted digest and retries a failed baseline save' {
        $cfg = New-ChangeFixture -Root $root -Keys @('Alpha')
        $region = Get-SyncRegions -Config $cfg | Select-Object -First 1
        $filter = Update-FolderFilterFile -Config $cfg -Folder $region
        $signature = Get-InventorySignature -Region $region -FilterHash $filter.Hash
        $old = New-InventoryGeneration Alpha $now.AddHours(-1) -Trusted -Signature $signature
        Save-InventoryBaseline -StateDir $cfg.StateDir -Baseline $old
        Mock Get-RegionInventory { @{ Complete = $true; Dirs = @{ '' = (Get-FixtureDigest 'new digest') }; Files = 1; Ms = 0 } }
        $script:QueueAtInventoryWrite = $null
        Mock Save-InventoryBaseline {
            $script:QueueAtInventoryWrite = (Get-TargetQueue -StateDir $StateDir).Items.Alpha
            throw [IO.IOException]::new('fixture write failure')
        } -ParameterFilter { $Baseline.StateKey -eq 'Alpha' }
        Mock Invoke-MirrorRun { New-WatchResult -Skipped @('locked') }
        $null = Invoke-WatchTick -Config $cfg -Now $now
        $script:QueueAtInventoryWrite.Sources | Should -Contain 'pc-change'
        (Get-InventoryBaseline -StateDir $cfg.StateDir -StateKey Alpha).Generation | Should -BeExactly $old.Generation
        (Get-TargetQueue -StateDir $cfg.StateDir).Items.Alpha.Sources | Should -Contain 'pc-change'
    }

    It 'logs watch counts without encrypted names or paths and publishes a fallback reason' {
        $cfg = New-ChangeFixture -Root $root -Keys @('Alpha')
        $name = 'PrivateFixtureTitle'
        $secret = Join-Path $root 'PrivateFixtureLocal'
        $null = New-Item -ItemType Directory -Path $secret
        $cfg.PrivatePaths = @(@{ Name = $name; Path = $secret })
        Mock Invoke-RcloneOutput {
            $i = [array]::IndexOf($Arguments, '--')
            @{ ExitCode = 0; Output = @($Arguments | Select-Object -Skip ($i + 1) | ForEach-Object { "$_ `t enc-$_" }) }
        } -ParameterFilter { $Arguments[0] -eq 'cryptdecode' }
        Mock Get-RegionInventory {
            if ($Region.Kind -eq 'private') { return @{ Complete = $false; Reason = 'list-failed'; Dirs = @{}; Files = 0; Ms = 1 } }
            @{ Complete = $true; Dirs = @{ '' = (Get-FixtureDigest 'fixture') }; Files = 1; Ms = 1 }
        }
        Mock Invoke-MirrorRun { New-WatchResult -Skipped @('locked') }
        $null = Invoke-WatchTick -Config $cfg -Now $now
        $q = Get-TargetQueue -StateDir $cfg.StateDir
        $q.Detector.Untrusted['private:PrivateFixtureTitle'] | Should -BeExactly 'list-failed'
        Should -Invoke Write-MirrorLog -Times 1 -Exactly -ParameterFilter {
            $Message -match '^watch: scanned=' -and $Message -match '\buntrusted=1\b'
        }
        Should -Invoke Write-MirrorLog -Times 0 -Exactly -ParameterFilter {
            $Message -match 'PrivateFixtureTitle|PrivateFixtureLocal'
        }
    }
}
