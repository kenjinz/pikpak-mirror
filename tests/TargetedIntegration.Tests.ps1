# Real rclone against an isolated local alias and crypt. Each case seeds a fresh tree.
BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

Describe 'TargetedIntegration with local rclone' -Skip:$script:NoRclone {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        $script:SavedTargetRcloneEnv = @{}
        foreach ($v in @(Get-ChildItem Env: | Where-Object Name -like 'RCLONE_CONFIG*')) {
            $script:SavedTargetRcloneEnv[$v.Name] = $v.Value
            Remove-Item -LiteralPath ('Env:' + $v.Name)
        }

        function Assert-TargetRcloneConfig {
            if ($env:RCLONE_CONFIG -cne $script:TargetConf -or
                -not $script:TargetConf.StartsWith(([string]$TestDrive).TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
                throw 'Expected the isolated targeted-test rclone configuration.'
            }
        }

        function Invoke-TargetFixtureRclone {
            param([string[]]$Arguments)
            Assert-TargetRcloneConfig
            $ErrorActionPreference = 'Continue'
            $output = & rclone @Arguments 2>$null
            $LASTEXITCODE | Should -Be 0 -Because ($Arguments[0] + ' should succeed against the isolated fixture')
            $output
        }

        function Invoke-TargetFixtureRun {
            param([string]$Key)
            Assert-TargetRcloneConfig
            $selection = @{}
            if ($Key) { $selection = @{ OnlyFolders = @($Key); ExpandMoves = $true } }
            $r = Invoke-MirrorRun -Config $cfg -Now (Get-Date) @selection
            $r.Errors | Should -BeNullOrEmpty
            $r
        }

        # bisync puts both paths into a single listing filename. Use the same short spelling
        # as ReconcileIntegration to keep the local alias fixture within Windows filename limits.
        $script:TargetShortRoot = (New-Object -ComObject Scripting.FileSystemObject).GetFolder([string]$TestDrive).ShortPath
        $script:TargetSkipReason = $null
        if ([string]::IsNullOrEmpty($script:TargetShortRoot) -or
            $script:TargetShortRoot.Length -gt (([string]$TestDrive).Length - 20)) {
            $script:TargetSkipReason = 'The test volume has no short 8.3 path for the bisync listing filenames.'
        }
        $script:TargetFixtureNumber = 0
    }

    BeforeEach {
        if ($script:TargetSkipReason) { return }
        $script:TreeCryptCache = $null
        Mock Send-MirrorToast { }
        Mock Show-MirrorToastNative { }

        $script:TargetFixtureNumber++
        $fixture = 'f' + $script:TargetFixtureNumber
        $root = Join-Path $script:TargetShortRoot $fixture
        $longRoot = Join-Path $TestDrive $fixture
        $cloud = Join-Path $root 'cloud'
        $pc = Join-Path $root 'pc'
        $null = New-Item -ItemType Directory -Path $cloud, $pc -Force
        $script:TargetConf = Join-Path $longRoot 'rclone.conf'
        [IO.File]::WriteAllText($script:TargetConf, '')
        $env:RCLONE_CONFIG = $script:TargetConf
        $null = Invoke-TargetFixtureRclone @('config', 'create', 'pikpak', 'alias', ('remote=' + $cloud), '--non-interactive')
        $null = Invoke-TargetFixtureRclone @('config', 'create', 'private', 'crypt', 'remote=pikpak:PC-Private',
            'filename_encryption=standard', 'directory_name_encryption=true', 'password=testpw', 'password2=testsalt',
            '--obscure', '--non-interactive')
        ((Invoke-TargetFixtureRclone @('listremotes') | Sort-Object) -join ',') | Should -BeExactly 'pikpak:,private:'

        $cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            LocalHolding = (Join-Path $longRoot 'holding'); StateDir = (Join-Path $longRoot 'state')
            GlobalFiltersFile = (Join-Path $longRoot 'filters.txt')
            HoldingDays = 30; MaxDeletePercent = 50; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
            StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'; Layout = 'tree'; Pairs = @()
            PrivatePaths = @(@{ Name = 'Safe'; Path = (Join-Path $pc 'Safe') })
        }
        [IO.File]::WriteAllText($cfg.GlobalFiltersFile, '')
        $local = @{}
        $remote = @{}
        foreach ($name in 'Alpha', 'Beta', 'Kept', 'Safe', 'Lazy', 'Off') {
            $relative = $name
            if ($name -eq 'Kept') { $relative = 'Beta\Kept' }
            $local[$name] = Join-Path $pc $relative
            $null = New-Item -ItemType Directory -Path $local[$name] -Force
            [IO.File]::WriteAllText((Join-Path $local[$name] 'note.txt'), 'seed')
            if ($name -eq 'Safe') { continue }
            $place = Get-PlainPlace -Path $local[$name]
            $remote[$name] = Join-Path (Join-Path $cloud 'PC-Mirror') ($place.Replace('/', '\'))
            $entry = @{ Name = $name; Local = $local[$name]; Remote = $place; Priority = 1 }
            if ($name -eq 'Lazy') { $entry.Paused = $true }
            if ($name -eq 'Off') { $entry.Stopped = $true }
            $cfg.Pairs += $entry
        }
        $null = New-Item -ItemType Directory -Path (Join-Path $local.Kept 'sub'), (Join-Path $local.Alpha 'Movie') -Force
        [IO.File]::WriteAllText((Join-Path $local.Kept 'sub\note.txt'), 'nested seed')
        [IO.File]::WriteAllText((Join-Path $local.Alpha 'Movie\payload.txt'), 'existing movie payload')
        foreach ($name in 'Lazy', 'Off') {
            $null = New-Item -ItemType Directory -Path $remote[$name] -Force
            [IO.File]::WriteAllText((Join-Path $remote[$name] 'note.txt'), 'cloud seed')
        }
        @(Test-MirrorConfig -Config $cfg) | Should -BeNullOrEmpty
        Save-PrivateConfirmation -Config $cfg | Should -BeTrue
        $seed = Invoke-TargetFixtureRun
        (($seed.Ran | Sort-Object) -join ',') | Should -BeExactly 'Alpha,Beta,private:Safe'
        $seedLogs = @(Get-ChildItem -LiteralPath (Join-Path $cfg.StateDir 'logs') -Recurse -File -Filter '*-bisync-*.log' |
            ForEach-Object FullName)
    }

    AfterAll {
        $script:TreeCryptCache = $null
        Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
        foreach ($name in $script:SavedTargetRcloneEnv.Keys) {
            Set-Item -LiteralPath ('Env:' + $name) -Value $script:SavedTargetRcloneEnv[$name]
        }
    }

    It 'downloads a selected cloud edit by ordinary compare and leaves an unrelated edit for the next full run' {
        if ($script:TargetSkipReason) { Set-ItResult -Skipped -Because $script:TargetSkipReason; return }
        [IO.File]::WriteAllText((Join-Path $remote.Alpha 'note.txt'), 'selected cloud edit')
        [IO.File]::WriteAllText((Join-Path $remote.Beta 'note.txt'), 'unrelated cloud edit')

        $r = Invoke-TargetFixtureRun 'Alpha'
        $r.Metrics.Compared | Should -Be 1
        ($r.Metrics.ComparedKeys -join ',') | Should -BeExactly 'Alpha'
        $r.Metrics.Resynced | Should -Be 0
        [IO.File]::ReadAllText((Join-Path $local.Alpha 'note.txt')) | Should -BeExactly 'selected cloud edit'
        [IO.File]::ReadAllText((Join-Path $local.Beta 'note.txt')) | Should -BeExactly 'seed'
        $logs = @(Get-ChildItem -LiteralPath (Join-Path $cfg.StateDir 'logs') -Recurse -File -Filter '*-bisync-*.log' |
            Where-Object { $_.FullName -notin $seedLogs })
        $logs.Count | Should -Be 1
        (Get-Content -LiteralPath $logs[0].FullName -Raw) | Should -Not -Match '\bresync(?:ing)?\b'

        $null = Invoke-TargetFixtureRun
        [IO.File]::ReadAllText((Join-Path $local.Beta 'note.txt')) | Should -BeExactly 'unrelated cloud edit'
    }

    It 'syncs a nested child through its existing region and uploads the PC edit' {
        if ($script:TargetSkipReason) { Set-ItResult -Skipped -Because $script:TargetSkipReason; return }
        $target = Resolve-TargetRegion -Config $cfg -Path (Join-Path $local.Kept 'sub')
        $target.StateKey | Should -BeExactly 'Beta'
        [IO.File]::WriteAllText((Join-Path $local.Kept 'sub\note.txt'), 'nested local edit to upload')
        $r = Invoke-TargetFixtureRun $target.StateKey
        ($r.Metrics.ComparedKeys -join ',') | Should -BeExactly 'Beta'
        $r.Metrics.Resynced | Should -Be 0
        [IO.File]::ReadAllText((Join-Path $remote.Kept 'sub\note.txt')) | Should -BeExactly 'nested local edit to upload'
    }

    It 'moves both ends in the cloud before move-triggered resync without uploading the payload again' {
        if ($script:TargetSkipReason) { Set-ItResult -Skipped -Because $script:TargetSkipReason; return }
        $oldCloud = Join-Path $remote.Alpha 'Movie'
        $newCloud = Join-Path $remote.Beta 'Movie'
        [IO.File]::WriteAllText((Join-Path $oldCloud 'only-in-cloud.txt'), 'cloud file travels with the moved directory')
        Move-Item -LiteralPath (Join-Path $local.Alpha 'Movie') -Destination (Join-Path $local.Beta 'Movie')

        $r = Invoke-TargetFixtureRun 'Beta'
        $r.Moved | Should -Be 1
        (($r.Metrics.ComparedKeys | Sort-Object) -join ',') | Should -BeExactly 'Alpha,Beta'
        $r.Metrics.Resynced | Should -Be 2
        Test-Path -LiteralPath $oldCloud | Should -BeFalse
        [IO.File]::ReadAllText((Join-Path $newCloud 'payload.txt')) | Should -BeExactly 'existing movie payload'
        [IO.File]::ReadAllText((Join-Path $newCloud 'only-in-cloud.txt')) | Should -BeExactly 'cloud file travels with the moved directory'
        $logs = @(Get-ChildItem -LiteralPath (Join-Path $cfg.StateDir 'logs') -Recurse -File -Filter '*-bisync-*.log' |
            Where-Object { $_.FullName -notin $seedLogs })
        $logs.Count | Should -Be 2
        foreach ($log in $logs) {
            $copies = @(Get-Content -LiteralPath $log.FullName | ForEach-Object { $_ | ConvertFrom-Json } |
                Where-Object { $_.object -match 'payload\.txt$' -and $_.msg -like 'Copied (*' })
            $copies | Should -BeNullOrEmpty
        }
    }

    It 'downloads a cloud edit through the encrypted region remote' {
        if ($script:TargetSkipReason) { Set-ItResult -Skipped -Because $script:TargetSkipReason; return }
        $safe = Get-SyncRegions -Config $cfg | Where-Object StateKey -eq 'private:Safe'
        $safe.RemotePath | Should -Match '^private[,:]'
        $src = Join-Path $TestDrive 'decrypted-source.txt'
        [IO.File]::WriteAllText($src, 'new content delivered through crypt')
        $null = Invoke-TargetFixtureRclone @('copyto', $src, ($safe.RemotePath + '/note.txt'))
        $r = Invoke-TargetFixtureRun 'private:Safe'
        ($r.Metrics.ComparedKeys -join ',') | Should -BeExactly 'private:Safe'
        $r.Metrics.Resynced | Should -Be 0
        [IO.File]::ReadAllText((Join-Path $local.Safe 'note.txt')) | Should -BeExactly 'new content delivered through crypt'
    }

    It 'leaves paused and stopped files untouched on both sides across targeted requests' {
        if ($script:TargetSkipReason) { Set-ItResult -Skipped -Because $script:TargetSkipReason; return }
        foreach ($name in 'Lazy', 'Off') {
            [IO.File]::WriteAllText((Join-Path $local[$name] 'note.txt'), ('PC edit ' + $name))
            [IO.File]::WriteAllText((Join-Path $remote[$name] 'note.txt'), ('cloud edit ' + $name))
        }
        foreach ($key in 'Alpha', 'Beta', 'private:Safe', 'Lazy', 'Off') {
            $r = Invoke-TargetFixtureRun $key
            $expected = $key
            if ($key -in 'Lazy', 'Off') { $expected = '' }
            ($r.Metrics.ComparedKeys -join ',') | Should -BeExactly $expected
        }
        foreach ($name in 'Lazy', 'Off') {
            [IO.File]::ReadAllText((Join-Path $local[$name] 'note.txt')) | Should -BeExactly ('PC edit ' + $name)
            [IO.File]::ReadAllText((Join-Path $remote[$name] 'note.txt')) | Should -BeExactly ('cloud edit ' + $name)
        }
    }
}
