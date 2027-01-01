BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

# RCLONE_TEST files left in subfolders (folders that were once synced on their own) do not block the parent folder;
# only the one at the top counts. Real Invoke-MirrorRun with real rclone on local folders and an isolated config.
Describe 'NestedCheckFileIntegration: check files in subfolders with local rclone remotes' -Skip:$script:NoRclone {
    BeforeAll {
        $script:SavedLocalAppData = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = Join-Path $TestDrive 'LocalAppData'
        $null = New-Item -ItemType Directory -Path $env:LOCALAPPDATA -Force
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        $script:SavedEnv = @{}
        foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_CONFIG*' -or $_.Name -eq 'RCLONE_MODIFY_WINDOW' })) {
            $script:SavedEnv[$v.Name] = $v.Value
            Remove-Item -LiteralPath ('Env:' + $v.Name)
        }
        $script:Conf = Join-Path $TestDrive 'nested-rclone.conf'
        $env:RCLONE_CONFIG = $script:Conf
        # Local aliases can expose small timestamp differences at bisync's listing validation.
        $env:RCLONE_MODIFY_WINDOW = '1s'
        $script:Root = (New-Object -ComObject Scripting.FileSystemObject).GetFolder([string]$TestDrive).ShortPath
        $script:Now = Get-Date -Year 2026 -Month 12 -Day 2 -Hour 13 -Minute 45 -Second 0

        function Invoke-TestRclone {
            param([string[]]$Arguments)
            $ErrorActionPreference = 'Continue'
            $lines = & rclone --config $script:Conf @Arguments 2>$null
            $LASTEXITCODE | Should -Be 0 -Because ($Arguments -join ' ')
            $lines
        }

        function Test-ShortRoot {
            if ([string]::IsNullOrEmpty($script:Root) -or $script:Root.Length -gt ([string]$TestDrive).Length - 20) {
                Set-ItResult -Skipped -Because 'Bisync needs a short TestDrive spelling for the local alias fixture.'
                return $false
            }
            $true
        }

        function New-NestedFixture {
            # One sync folder (a pair or an encrypted folder) over local remotes, its encrypted folders confirmed.
            param([string]$Folder, [string]$Kind, [string]$GlobalRules = '- *.tmp')
            $root = Join-Path $script:Root $Folder
            $pc = Join-Path $root 'Target'
            $cloud = Join-Path $root 'cloud'
            New-Item -ItemType Directory -Path $pc, $cloud -Force | Out-Null
            Invoke-TestRclone @('config', 'create', 'pikpak', 'alias', ('remote=' + $cloud), '--non-interactive') | Out-Null
            Invoke-TestRclone @('config', 'create', 'private', 'crypt', 'remote=pikpak:PC-Private', 'filename_encryption=standard',
                'directory_name_encryption=true', 'password=testpw', 'password2=testsalt', '--obscure', '--non-interactive') | Out-Null
            @(Invoke-TestRclone @('listremotes') | Sort-Object) | Should -Be @('pikpak:', 'private:')
            $global = Join-Path $root 'filters.txt'
            [IO.File]::WriteAllText($global, $GlobalRules)
            $cfg = @{
                Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
                LocalHolding = (Join-Path $root 'holding'); StateDir = (Join-Path $root 'state'); GlobalFiltersFile = $global
                HoldingDays = 30; MaxDeletePercent = 10; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
                StaleRunDays = 3; LogKeepDays = 60; Layout = 'tree'; Pairs = @(); PrivatePaths = @()
            }
            if ($Kind -eq 'pair') {
                $cfg.Pairs = @(@{ Name = 'Target'; Local = $pc; Remote = (Get-PlainPlace -Path $pc); Priority = 1 })
                $key = 'Target'
            }
            else {
                $cfg.PrivatePaths = @(@{ Name = 'Target'; Path = $pc })
                $key = 'private:Target'
            }
            Save-PrivateConfirmation -Config $cfg | Should -BeTrue
            $region = @(Get-SyncRegions -Config $cfg)[0]
            [string]$region.StateKey | Should -BeExactly $key
            @{ Config = $cfg; Pc = $pc; Root = $root; Key = $key; Region = $region; Remote = [string]$region.RemotePath }
        }

        function Add-PcFile {
            param($Fixture, [string]$Relative, [string]$Text = '')
            $path = Join-Path $Fixture.Pc $Relative.Replace('/', '\')
            $null = New-Item -ItemType Directory -Path (Split-Path -Path $path -Parent) -Force
            [IO.File]::WriteAllText($path, $Text)
        }

        function Add-CloudFile {
            # Puts a file at its place in PikPak (through crypt for an encrypted folder).
            param($Fixture, [string]$Relative, [string]$Text = '')
            $tmp = Join-Path $Fixture.Root ('upload-' + [guid]::NewGuid().ToString('N'))
            [IO.File]::WriteAllText($tmp, $Text)
            Invoke-TestRclone @('copyto', $tmp, (Join-RemoteChild -Base $Fixture.Remote -Parts @($Relative))) | Out-Null
            Remove-Item -LiteralPath $tmp
        }

        function Get-CloudFiles {
            # Plain names, '/'-joined, of every file of the folder in PikPak.
            param($Fixture)
            @(Invoke-TestRclone @('lsf', '-R', '--files-only', $Fixture.Remote) | Sort-Object)
        }

        function Get-PcCheckFiles {
            param($Fixture)
            $skip = $Fixture.Pc.Length + 1
            # .NET keeps the spelling of the given root (Get-ChildItem expands the 8.3 names)
            @([IO.Directory]::GetFiles($Fixture.Pc, '*', [IO.SearchOption]::AllDirectories) |
                Where-Object { [IO.Path]::GetFileName($_) -ieq 'RCLONE_TEST' } |
                ForEach-Object { $_.Substring($skip).Replace('\', '/') } | Sort-Object)
        }

        function Invoke-Sync {
            param($Fixture, [int]$Hour)
            Invoke-MirrorRun -Config $Fixture.Config -Now $script:Now.AddHours($Hour)
        }

        function Assert-Synced {
            param($Run, $Fixture)
            $Run.Errors | Should -BeNullOrEmpty
            @($Run.Ran) -join ',' | Should -BeExactly $Fixture.Key
        }

        $script:Leftovers = @('A/RCLONE_TEST', 'B/RCLONE_TEST', 'C/rclone_test')
    }

    BeforeEach {
        $script:Toasts = New-Object System.Collections.Generic.List[string]
        Mock Send-MirrorToast { $script:Toasts.Add([string]$Message) }
        Mock Show-MirrorToastNative { }
        $script:TreeCryptCache = $null
    }

    AfterAll {
        $script:TreeCryptCache = $null
        $env:LOCALAPPDATA = $script:SavedLocalAppData
        Remove-Item Env:RCLONE_CONFIG, Env:RCLONE_MODIFY_WINDOW -ErrorAction SilentlyContinue
        foreach ($k in $script:SavedEnv.Keys) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedEnv[$k] }
    }

    It 'syncs a <Kind> folder with leftover check files in subfolders on the PC only' -ForEach @(
        @{ Kind = 'pair'; Folder = 'lp1' }
        @{ Kind = 'private'; Folder = 'le1' }
    ) {
        if (-not (Test-ShortRoot)) { return }
        $f = New-NestedFixture -Folder $Folder -Kind $Kind
        foreach ($x in $script:Leftovers) { Add-PcFile $f $x }
        $ordinary = @('top.txt', 'A/a.txt', 'B/b.txt', 'C/c.txt', 'D/RCLONE_TEST/inner.txt')
        foreach ($x in $ordinary) { Add-PcFile $f $x ('content of ' + $x) }

        $first = Invoke-Sync $f -2
        Assert-Synced $first $f
        $first.Metrics.Resynced | Should -Be 1
        Add-PcFile $f 'A/later.txt' 'added after the first run'
        $second = Invoke-Sync $f -1
        Assert-Synced $second $f
        $second.Metrics.Resynced | Should -Be 0

        $cloud = Get-CloudFiles $f
        foreach ($x in $ordinary + 'A/later.txt') { $cloud | Should -Contain $x }
        @($cloud | Where-Object { $_ -match '(^|/)RCLONE_TEST$' }) | Should -Be @('RCLONE_TEST')
        Get-PcCheckFiles $f | Should -Be (@($script:Leftovers) + 'RCLONE_TEST' | Sort-Object)
        # the rule is not written to the folder's filter file (that would force a resync of every folder)
        $filter = Update-FolderFilterFile -Config $f.Config -Folder $f.Region
        [IO.File]::ReadAllText($filter.Path) | Should -Not -Match 'RCLONE_TEST'
    }

    It 'syncs a <Kind> folder with leftover check files in subfolders in PikPak only' -ForEach @(
        @{ Kind = 'pair'; Folder = 'lp2' }
        @{ Kind = 'private'; Folder = 'le2' }
    ) {
        if (-not (Test-ShortRoot)) { return }
        $f = New-NestedFixture -Folder $Folder -Kind $Kind
        foreach ($x in $script:Leftovers) { Add-CloudFile $f $x }
        $ordinary = @('A/a.txt', 'B/b.txt', 'C/c.txt')
        foreach ($x in $ordinary) { Add-CloudFile $f $x ('content of ' + $x) }
        Add-PcFile $f 'top.txt' 'from the PC'

        $first = Invoke-Sync $f -2
        Assert-Synced $first $f
        $first.Metrics.Resynced | Should -Be 1
        Add-CloudFile $f 'A/later.txt' 'added after the first run'
        $second = Invoke-Sync $f -1
        Assert-Synced $second $f
        $second.Metrics.Resynced | Should -Be 0

        foreach ($x in $ordinary + 'A/later.txt') { Test-Path -LiteralPath (Join-Path $f.Pc $x) -PathType Leaf | Should -BeTrue -Because $x }
        # no nested check file is downloaded, and the three in PikPak are still there
        Get-PcCheckFiles $f | Should -Be @('RCLONE_TEST')
        $cloud = Get-CloudFiles $f
        $cloud | Should -Contain 'top.txt'
        @($cloud | Where-Object { $_ -match '(^|/)RCLONE_TEST$' }) | Should -Be (@($script:Leftovers) + 'RCLONE_TEST' | Sort-Object)
    }

    It 'still stops a <Kind> folder whose top check file is gone <Side>, leftovers or not' -ForEach @(
        @{ Kind = 'pair'; Side = 'in PikPak'; Folder = 'tp1' }
        @{ Kind = 'private'; Side = 'in PikPak'; Folder = 'te1' }
        @{ Kind = 'pair'; Side = 'on the PC'; Folder = 'tp2' }
        @{ Kind = 'private'; Side = 'on the PC'; Folder = 'te2' }
    ) {
        if (-not (Test-ShortRoot)) { return }
        $f = New-NestedFixture -Folder $Folder -Kind $Kind
        # leftovers on both sides: they must not stand in for the missing top file
        foreach ($x in $script:Leftovers) { Add-PcFile $f $x; Add-CloudFile $f $x }
        Add-PcFile $f 'top.txt' 'first'
        # enough files that the missing one stays within MaxDeletePercent: only the access check can stop the run
        foreach ($i in 1..20) { Add-PcFile $f "doc$i.txt" "content $i" }
        Assert-Synced (Invoke-Sync $f -2) $f

        if ($Side -eq 'in PikPak') {
            Invoke-TestRclone @('deletefile', (Join-RemoteChild -Base $f.Remote -Parts @('RCLONE_TEST'))) | Out-Null
        }
        else { Remove-Item -LiteralPath (Join-Path $f.Pc 'RCLONE_TEST') }
        Add-PcFile $f 'new.txt' 'must not be uploaded'

        $run = Invoke-Sync $f -1
        $run.Errors | Should -Not -BeNullOrEmpty
        $run.Ran | Should -BeNullOrEmpty
        $cloud = Get-CloudFiles $f
        $cloud | Should -Contain 'top.txt'
        $cloud | Should -Not -Contain 'new.txt'
    }

    It 'takes a healthy folder synced with nested check files in its listings over without a resync' {
        if (-not (Test-ShortRoot)) { return }
        # An encrypted folder: with the alias remote of this fixture a pair's listing is named after the resolved path.
        $f = New-NestedFixture -Folder 'up' -Kind 'private'
        $nested = @('A/RCLONE_TEST', 'B/RCLONE_TEST', 'C/RCLONE_TEST')
        Add-PcFile $f 'RCLONE_TEST'
        foreach ($x in $nested) { Add-PcFile $f $x }
        $ordinary = @(1..8 | ForEach-Object { "doc$_.txt" })
        foreach ($x in $ordinary) { Add-PcFile $f $x ('content of ' + $x) }
        Invoke-TestRclone @('copy', $f.Pc, $f.Remote) | Out-Null

        # The first run as the app synced before: without the check file rules.
        $script:OldFlags = $true
        $script:RealFilterArgs = (Get-Command Get-RegionFilterArgs).ScriptBlock
        Mock Get-RegionFilterArgs {
            if ($script:OldFlags) { '--exclude-if-present'; '.pikpak-sync.json' }
            else { & $script:RealFilterArgs -Folder $Folder }
        }
        Assert-Synced (Invoke-Sync $f -2) $f

        $base = Join-Path (Join-Path $f.Config.StateDir 'bisync') (Get-FolderSessionName -Config $f.Config -Folder $f.Region)
        foreach ($suffix in '.path1.lst', '.path2.lst') {
            $listing = [IO.File]::ReadAllText($base + $suffix)
            foreach ($x in $nested) { $listing | Should -Match ([regex]::Escape('"' + $x + '"')) -Because "$suffix before the update" }
        }
        $before = (Get-MirrorState -StateDir $f.Config.StateDir).Pairs[$f.Key]
        $before.FilterHash | Should -Not -BeNullOrEmpty

        Remove-Item -LiteralPath (Join-Path $f.Pc 'doc1.txt')
        $script:OldFlags = $false
        $script:Toasts.Clear()
        [int](Get-BisyncMaxDelete -Config $f.Config -Folder $f.Region) | Should -BeGreaterThan 10

        $run = Invoke-Sync $f -1
        Assert-Synced $run $f
        $run.Metrics.Resynced | Should -Be 0
        $script:Toasts.Count | Should -Be 0 -Because ($script:Toasts -join '; ')
        $after = (Get-MirrorState -StateDir $f.Config.StateDir).Pairs[$f.Key]
        $after.FilterHash | Should -BeExactly $before.FilterHash
        $after.FilterExcludes | Should -BeExactly $before.FilterExcludes

        Get-PcCheckFiles $f | Should -Be (@($nested) + 'RCLONE_TEST' | Sort-Object)
        $cloud = Get-CloudFiles $f
        foreach ($x in $nested) { $cloud | Should -Contain $x }
        $cloud | Should -Not -Contain 'doc1.txt'
        Test-Path -LiteralPath (Join-Path $f.Pc 'doc1.txt') | Should -BeFalse
        foreach ($x in $ordinary[1..7]) { $cloud | Should -Contain $x }
        # the allowance was for that one run
        Get-BisyncMaxDelete -Config $f.Config -Folder $f.Region | Should -BeExactly '10'
    }

    It 'keeps the top check file and leaves nested ones out under the global rule <Rule> (<Kind>)' -ForEach @(
        @{ Rule = '- RCLONE*'; Kind = 'pair'; Folder = 'gp1'; AHidden = $false }
        @{ Rule = '- RCLONE*'; Kind = 'private'; Folder = 'ge1'; AHidden = $false }
        @{ Rule = '+ **'; Kind = 'pair'; Folder = 'gp2'; AHidden = $false }
        @{ Rule = '+ **'; Kind = 'private'; Folder = 'ge2'; AHidden = $false }
        @{ Rule = '- /A/**'; Kind = 'pair'; Folder = 'gp3'; AHidden = $true }
        @{ Rule = '- /A/**'; Kind = 'private'; Folder = 'ge3'; AHidden = $true }
    ) {
        if (-not (Test-ShortRoot)) { return }
        $f = New-NestedFixture -Folder $Folder -Kind $Kind -GlobalRules $Rule
        foreach ($x in $script:Leftovers) { Add-PcFile $f $x }
        Add-PcFile $f 'A/a.txt' 'in A'
        Add-PcFile $f 'B/b.txt' 'in B'

        Assert-Synced (Invoke-Sync $f -2) $f
        Add-PcFile $f 'later.txt' 'second run'
        Assert-Synced (Invoke-Sync $f -1) $f

        $cloud = Get-CloudFiles $f
        # --check-access passed, so the top file is listed on both sides under this rule
        @($cloud | Where-Object { $_ -match '(^|/)RCLONE_TEST$' }) | Should -Be @('RCLONE_TEST')
        $cloud | Should -Contain 'B/b.txt'
        $cloud | Should -Contain 'later.txt'
        if ($AHidden) { @($cloud | Where-Object { $_ -like 'A/*' }) | Should -BeNullOrEmpty }
        else { $cloud | Should -Contain 'A/a.txt' }
    }
}
