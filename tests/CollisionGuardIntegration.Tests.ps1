BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

Describe 'CollisionGuardIntegration: guarded full resync with local rclone remotes' -Skip:$script:NoRclone {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        $script:SavedCollisionEnv = @{}
        foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_CONFIG*' -or $_.Name -eq 'RCLONE_MODIFY_WINDOW' })) {
            $script:SavedCollisionEnv[$v.Name] = $v.Value
            Remove-Item -LiteralPath ('Env:' + $v.Name)
        }
        $script:CollisionConf = Join-Path $TestDrive 'collision-rclone.conf'
        $env:RCLONE_CONFIG = $script:CollisionConf
        # Local aliases can expose small timestamp differences at bisync's listing validation.
        $env:RCLONE_MODIFY_WINDOW = '1s'
        $script:CollisionRoot = (New-Object -ComObject Scripting.FileSystemObject).GetFolder([string]$TestDrive).ShortPath
        $script:CollisionCapture = (Get-Command Invoke-RcloneOutput).ScriptBlock

        function Invoke-CollisionRclone {
            param([string[]]$Arguments)
            $ErrorActionPreference = 'Continue'
            $lines = & rclone --config $script:CollisionConf @Arguments 2>$null
            $LASTEXITCODE | Should -Be 0 -Because ($Arguments -join ' ')
            $lines
        }

        function New-CollisionConfig {
            param([string]$Folder, [string]$Kind)
            $root = Join-Path $script:CollisionRoot $Folder
            $pc = Join-Path $root 'Target'
            $cloud = Join-Path $root 'cloud'
            New-Item -ItemType Directory -Path $pc, $cloud -Force | Out-Null
            Invoke-CollisionRclone @('config', 'create', 'pikpak', 'alias', ('remote=' + $cloud), '--non-interactive') | Out-Null
            Invoke-CollisionRclone @('config', 'create', 'private', 'crypt', 'remote=pikpak:PC-Private', 'filename_encryption=standard',
                'directory_name_encryption=true', 'password=testpw', 'password2=testsalt', '--obscure', '--non-interactive') | Out-Null
            @(Invoke-CollisionRclone @('listremotes') | Sort-Object) | Should -Be @('pikpak:', 'private:')
            $global = Join-Path $root 'filters.txt'
            [IO.File]::WriteAllText($global, '- *.tmp')
            $cfg = @{
                Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
                LocalHolding = (Join-Path $root 'holding'); StateDir = (Join-Path $root 'state'); GlobalFiltersFile = $global
                HoldingDays = 30; MaxDeletePercent = 50; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
                StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'; Layout = 'tree'
                Pairs = @(); PrivatePaths = @()
            }
            if ($Kind -eq 'pair') {
                $cfg.Pairs = @(@{ Name = 'Target'; Local = $pc; Remote = (Get-PlainPlace -Path $pc); Priority = 1 })
            }
            else { $cfg.PrivatePaths = @(@{ Name = 'Target'; Path = $pc }) }
            @{ Config = $cfg; Pc = $pc; Cloud = $cloud }
        }
    }

    BeforeEach {
        Mock Send-MirrorToast { }
        Mock Show-MirrorToastNative { }
        $script:TreeCryptCache = $null
    }

    AfterAll {
        $script:TreeCryptCache = $null
        Remove-Item Env:RCLONE_CONFIG, Env:RCLONE_MODIFY_WINDOW -ErrorAction SilentlyContinue
        foreach ($k in $script:SavedCollisionEnv.Keys) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedCollisionEnv[$k] }
    }

    It 'keeps both versions on both sides of a guarded <Kind> region during full fallback' -ForEach @(
        @{ Kind = 'pair'; Key = 'Target'; Folder = 'p'; PcVersion = 'PC replacement of a different size'; Companions = 0 }
        @{ Kind = 'private'; Key = 'private:Target'; Folder = 'e'; PcVersion = 'local original'; Companions = 11 }
    ) {
        if ([string]::IsNullOrEmpty($script:CollisionRoot) -or $script:CollisionRoot.Length -gt ([string]$TestDrive).Length - 20) {
            Set-ItResult -Skipped -Because 'Bisync needs a short TestDrive spelling for the local alias fixture.'
            return
        }
        $fixture = New-CollisionConfig -Folder $Folder -Kind $Kind
        $pc = $fixture.Pc
        $cfg = $fixture.Config

        $now = Get-Date -Year 2026 -Month 12 -Day 2 -Hour 13 -Minute 45 -Second 0
        $baseName = 'clash (PikPak 2026-12-02 1345).txt'
        $clash = Join-Path $pc 'clash.txt'
        $reserved = Join-Path $pc $baseName
        for ($i = 1; $i -le $Companions; $i++) { [IO.File]::WriteAllText((Join-Path $pc "same-$i.txt"), 'matched') }
        [IO.File]::WriteAllText($clash, 'cloud original')
        [IO.File]::WriteAllText($reserved, 'reserved name')
        Save-PrivateConfirmation -Config $cfg | Should -BeTrue
        $baseline = Invoke-MirrorRun -Config $cfg -Now $now.AddHours(-1)
        @($baseline.Ran) -join ',' | Should -Be $Key
        $baseline.Errors | Should -BeNullOrEmpty

        $seedModTime = [IO.File]::GetLastWriteTimeUtc($clash)
        [IO.File]::WriteAllText($clash, $PcVersion)
        [IO.File]::SetLastWriteTimeUtc($clash, $seedModTime.AddSeconds(10))
        $state = Get-MirrorState -StateDir $cfg.StateDir
        $state.Pairs[$Key]['ResyncPending'] = $true
        $state.Pairs[$Key]['GuardedResync'] = $true
        Save-MirrorState -StateDir $cfg.StateDir -State $state
        $r = Invoke-MirrorRun -Config $cfg -Now $now
        $r.Errors | Should -BeNullOrEmpty
        @($r.Ran) -join ',' | Should -Be $Key

        $remote = (Get-SyncRegions -Config $cfg).RemotePath
        $remoteFolder = $remote.TrimEnd('/') + '/'
        $kept = @(Get-ChildItem -LiteralPath $pc -Filter 'clash (PikPak 2026-12-02 1345)*.txt' | Where-Object Name -ne $baseName)
        $kept.Count | Should -Be 1
        [IO.File]::ReadAllText($kept[0].FullName) | Should -BeExactly 'cloud original'
        [IO.File]::ReadAllText($clash) | Should -BeExactly $PcVersion
        [IO.File]::ReadAllText($reserved) | Should -BeExactly 'reserved name'
        (Invoke-CollisionRclone @('cat', ($remoteFolder + $kept[0].Name))) | Should -BeExactly 'cloud original'
        (Invoke-CollisionRclone @('cat', ($remoteFolder + 'clash.txt'))) | Should -BeExactly $PcVersion
        (Invoke-CollisionRclone @('cat', ($remoteFolder + $baseName))) | Should -BeExactly 'reserved name'
    }

    It 'same-path Locate in first mode merges encrypted additions, restores a local deletion and preserves conflicts' {
        if ([string]::IsNullOrEmpty($script:CollisionRoot) -or $script:CollisionRoot.Length -gt ([string]$TestDrive).Length - 20) {
            Set-ItResult -Skipped -Because 'Bisync needs a short TestDrive spelling for the local alias fixture.'
            return
        }
        $fixture = New-CollisionConfig -Folder 'loc' -Kind 'private'
        $pc = $fixture.Pc
        $cfg = $fixture.Config
        $cfg.PrivatePaths[0].Id = New-FolderId
        $configPath = Join-Path (Split-Path $pc -Parent) 'mirror.config.psd1'
        [IO.File]::WriteAllText($configPath, (ConvertTo-MirrorConfigText -Config $cfg))
        $cfg = Get-MirrorConfig -Path $configPath
        $now = Get-Date -Year 2026 -Month 12 -Day 2 -Hour 13 -Minute 45 -Second 0
        $folder = Get-SyncRegions -Config $cfg
        $remote = $folder.RemotePath.TrimEnd('/') + '/'
        $null = Write-FolderMarker -Folder $folder -Now $now
        [IO.File]::WriteAllText((Join-Path $pc 'restore.txt'), 'restore from encrypted copy')
        [IO.File]::WriteAllText((Join-Path $pc 'clash.txt'), 'original PikPak version')
        Save-PrivateConfirmation -Config $cfg | Should -BeTrue
        (Invoke-MirrorRun -Config $cfg -Now $now.AddHours(-2)).Errors | Should -BeNullOrEmpty
        Move-Item -LiteralPath $pc -Destination (Join-Path (Split-Path $pc -Parent) 'old')
        $null = Invoke-MirrorRun -Config $cfg -Now $now.AddHours(-1)
        (Get-MirrorState -StateDir $cfg.StateDir).LastRunInfo.Issues.Kind | Should -Contain 'folder-missing'
        $null = New-Item -ItemType Directory -Path $pc
        [IO.File]::WriteAllText((Join-Path $pc 'clash.txt'), 'different PC version')
        [IO.File]::WriteAllText((Join-Path $pc 'pc-added.txt'), 'added on PC')
        $upload = Join-Path (Split-Path $pc -Parent) 'upload.txt'
        [IO.File]::WriteAllText($upload, 'added in PikPak')
        Invoke-CollisionRclone @('copyto', $upload, ($remote + 'remote-added.txt')) | Out-Null

        $request = [pscustomobject]@{
            action = 'folders.locate'
            args = [pscustomobject]@{ name = 'Target'; private = $true; path = $pc; force = $true }
        }
        $r = Invoke-GuiRequest -Request $request -ConfigPath $configPath -RepoRoot (Join-Path $TestDrive 'repo') -Now $now
        $r.ok | Should -BeTrue -Because ([string]$r.error.message)
        $r.data.syncTargets -join ',' | Should -BeExactly 'private:Target'
        $run = Invoke-MirrorRun -Config (Get-MirrorConfig -Path $configPath) -Now $now `
            -Mode first -OnlyFolders $r.data.syncTargets -FirstConfigPath $configPath
        $run.Errors | Should -BeNullOrEmpty
        $run.Ran -join ',' | Should -BeExactly 'private:Target'
        $files = @{
            'restore.txt' = 'restore from encrypted copy'
            'pc-added.txt' = 'added on PC'
            'remote-added.txt' = 'added in PikPak'
            'clash.txt' = 'different PC version'
            'clash (PikPak 2026-12-02 1345).txt' = 'original PikPak version'
        }
        foreach ($name in $files.Keys) {
            [IO.File]::ReadAllText((Join-Path $pc $name)) | Should -BeExactly $files[$name]
            (Invoke-CollisionRclone @('cat', ($remote + $name))) | Should -BeExactly $files[$name]
        }
    }

    It 'GuardedMissingRoot recreates a deleted <Kind> remote in first mode' -ForEach @(
        @{ Kind = 'pair'; Key = 'Target'; Folder = 'mp' }
        @{ Kind = 'private'; Key = 'private:Target'; Folder = 'me' }
    ) {
        if ([string]::IsNullOrEmpty($script:CollisionRoot) -or $script:CollisionRoot.Length -gt ([string]$TestDrive).Length - 20) {
            Set-ItResult -Skipped -Because 'Bisync needs a short TestDrive spelling for the local alias fixture.'
            return
        }
        $fixture = New-CollisionConfig -Folder $Folder -Kind $Kind
        $cfg = $fixture.Config
        $pcFile = Join-Path $fixture.Pc 'local-only.txt'
        [IO.File]::WriteAllText($pcFile, 'keep this local file')
        $outside = Join-Path $fixture.Cloud 'outside.txt'
        [IO.File]::WriteAllText($outside, 'untouched')
        $remote = (Get-SyncRegions -Config $cfg).RemotePath
        $cloudFile = Join-RemoteChild -Base $remote -Parts @('local-only.txt')
        Invoke-CollisionRclone @('copyto', $pcFile, $cloudFile) | Out-Null
        Invoke-CollisionRclone @('purge', $remote) | Out-Null
        Save-PrivateConfirmation -Config $cfg | Should -BeTrue
        $state = Get-MirrorState -StateDir $cfg.StateDir
        $state.Pairs[$Key] = @{ Seeded = $false; ResyncPending = $true; GuardedResync = $true }
        Save-MirrorState -StateDir $cfg.StateDir -State $state
        $script:CollisionListCalls = New-Object System.Collections.Generic.List[object]
        Mock Invoke-RcloneOutput {
            if ($Arguments[0] -in @('lsjson', 'lsf', 'lsd', 'ls')) {
                $script:CollisionListCalls.Add([string[]]$Arguments)
            }
            & $script:CollisionCapture -Arguments $Arguments
        }
        Mock Find-RemoteDirectoryIds { throw 'First mode must not search the remote tree.' }

        $r = Invoke-MirrorRun -Config $cfg -Now (Get-Date) -Mode first -OnlyFolders $Key
        $r.Errors | Should -BeNullOrEmpty
        @($r.Ran) -join ',' | Should -BeExactly $Key
        (Invoke-CollisionRclone @('cat', $cloudFile)) | Should -BeExactly 'keep this local file'
        [IO.File]::ReadAllText($pcFile) | Should -BeExactly 'keep this local file'
        [IO.File]::ReadAllText($outside) | Should -BeExactly 'untouched'
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
        foreach ($call in $script:CollisionListCalls) {
            ($call -ccontains $fixture.Pc -or $call -ccontains $remote) | Should -BeTrue
        }
        $saved = Get-MirrorState -StateDir $cfg.StateDir
        $saved.Pairs[$Key].ContainsKey('ResyncPending') | Should -BeFalse
        $saved.Pairs[$Key].ContainsKey('GuardedResync') | Should -BeFalse
    }
}
