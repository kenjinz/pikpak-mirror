# Exercise marker recovery through the real sync engine using disposable alias and crypt remotes.
BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
    $script:RecoveryCases = @(
        @{ Kind = 'private'; File = '.pikpak-encrypted.json'; Side = 'PC';    Mode = 'full' }
        @{ Kind = 'private'; File = '.pikpak-encrypted.json'; Side = 'cloud'; Mode = 'full' }
        @{ Kind = 'pair';    File = '.pikpak-sync.json';      Side = 'PC';    Mode = 'full' }
        @{ Kind = 'pair';    File = '.pikpak-sync.json';      Side = 'cloud'; Mode = 'full' }
        @{ Kind = 'private'; File = 'sub/.pikpak-id';        Side = 'PC';    Mode = 'full' }
        @{ Kind = 'private'; File = '.pikpak-id';           Side = 'PC';    Mode = 'full' }
        @{ Kind = 'private'; File = '.pikpak-id';           Side = 'cloud'; Mode = 'full' }
        @{ Kind = 'pair';    File = 'sub/.pikpak-sync.json';  Side = 'PC';    Mode = 'full' }
        @{ Kind = 'pair';    File = 'sub/.pikpak-sync.json';  Side = 'cloud'; Mode = 'full' }
        @{ Kind = 'private'; File = '.pikpak-encrypted.json'; Side = 'PC';    Mode = 'first' }
        @{ Kind = 'private'; File = 'sub/.pikpak-id';        Side = 'PC';    Mode = 'first' }
    )
}

Describe 'MarkerRecoveryIntegration: recovery with real rclone' -Skip:$script:NoRclone {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')

        # A preset remote override or config password must not affect the disposable remotes.
        $script:SavedRcloneEnv = @{}
        foreach ($item in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_*' })) {
            $script:SavedRcloneEnv[$item.Name] = $item.Value
            Remove-Item -LiteralPath ('Env:' + $item.Name) -ErrorAction Stop
        }
        $script:Conf = Join-Path $TestDrive 'rclone.conf'
        $env:RCLONE_CONFIG = $script:Conf
        $env:RCLONE_CACHE_DIR = Join-Path $TestDrive 'cache'

        function Assert-MarkerTestConfig {
            $testRoot = [IO.Path]::GetFullPath([string]$TestDrive).TrimEnd('\') + '\'
            $script:Conf.StartsWith($testRoot, [StringComparison]::OrdinalIgnoreCase) | Should -BeTrue
            $env:RCLONE_CONFIG | Should -BeExactly $script:Conf
        }

        function Invoke-MarkerTestRclone {
            param([string[]]$Arguments, [int[]]$AllowedExitCodes = @(0))
            Assert-MarkerTestConfig
            $ErrorActionPreference = 'Continue'
            $output = @(& rclone @Arguments 2>&1)
            $code = $LASTEXITCODE
            $AllowedExitCodes | Should -Contain $code -Because ($output -join ' ')
            $output | Where-Object { $_ -is [string] }
        }

        function Invoke-MarkerTestRun {
            param([hashtable]$Fixture, [string]$Mode = 'full')
            Assert-MarkerTestConfig
            $params = @{ Config = $Fixture.Config; Now = (Get-Date); Mode = $Mode }
            if ($Mode -eq 'first') {
                # A previously seeded region may be eligible for First Sync while a resync is pending.
                $state = Get-MirrorState -StateDir $Fixture.Config.StateDir
                $state.Pairs[$Fixture.Owner]['ResyncPending'] = $true
                Save-MirrorState -StateDir $Fixture.Config.StateDir -State $state
                $params.OnlyFolders = @($Fixture.Owner)
            }
            Invoke-MirrorRun @params
        }

        function Assert-MarkerTestRunSucceeded {
            param([hashtable]$Fixture, [string]$Mode = 'full')
            $result = Invoke-MarkerTestRun $Fixture $Mode
            @($result.Errors) | Should -BeNullOrEmpty -Because ($result.Errors -join ' | ')
            @($result.Ran) | Should -Be @($Fixture.Owner)
        }

        function New-MarkerRecoveryFixture {
            param([string]$Kind, [switch]$Nested, [switch]$SecondRegion)
            $script:CaseNumber++
            $base = Join-Path $script:FixtureRoot ('t' + $script:CaseNumber)
            $local = Join-Path $base 'pc'
            $child = Join-Path $local 'sub'
            $null = New-Item -ItemType Directory -Path $child -Force
            [IO.File]::WriteAllText((Join-Path $local 'keep.txt'), 'keep this file')
            [IO.File]::WriteAllText((Join-Path $local 'remove.txt'), 'delete this file')
            [IO.File]::WriteAllText((Join-Path $child 'data.txt'), 'child contents')
            $filters = Join-Path $base 'filters.txt'
            [IO.File]::WriteAllText($filters, '# disposable fixture')

            $id = 'bf9de10b-157f-4178-a624-98baf644cc08'
            $config = @{
                Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
                LocalHolding = (Join-Path $base 'holding'); StateDir = (Join-Path $base 'state')
                GlobalFiltersFile = $filters
                HoldingDays = 30; MaxDeletePercent = 80; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
                StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'; Layout = 'tree'
                Pairs = @(); PrivatePaths = @()
            }
            if ($Kind -eq 'private') {
                $config.PrivatePaths = @(@{ Path = $local; Name = 'Root'; Id = $id })
            }
            else {
                $config.Pairs = @(@{ Local = $local; Name = 'Root'; Remote = (Get-PlainPlace -Path $local); Priority = 1; Id = $id })
            }
            if ($Nested) {
                $config.Pairs += @{ Local = $child; Name = 'Nested'; Remote = (Get-PlainPlace -Path $child); Priority = 1
                    Id = '14bb68fa-0d59-4abb-a040-fb59d30a10e7' }
            }
            if ($SecondRegion) {
                $otherLocal = Join-Path $base 'other'
                $null = New-Item -ItemType Directory -Path $otherLocal
                [IO.File]::WriteAllText((Join-Path $otherLocal 'keep.txt'), 'keep the other file')
                $config.Pairs += @{ Local = $otherLocal; Name = 'Other'; Remote = (Get-PlainPlace -Path $otherLocal); Priority = 1
                    Id = 'cd2ab25b-c25d-408d-a795-02c3ad613093' }
            }
            @(Test-MirrorConfig -Config $config) | Should -BeNullOrEmpty
            # Every run checks the private-paths hash, including when the private list is empty.
            Save-PrivateConfirmation -Config $config | Should -BeTrue

            Assert-MarkerTestConfig
            $folders = @(Get-SyncFolders -Config $config)
            $owner = $folders | Where-Object Name -eq 'Root'
            $owner.CryptError | Should -BeNullOrEmpty
            $owner.PlaceError | Should -BeNullOrEmpty
            if ($Nested) {
                # Setup writes the nested top marker. It then travels with the enclosing region's bisync.
                $nestedFolder = $folders | Where-Object Name -eq 'Nested'
                $null = Write-FolderMarker -Folder $nestedFolder -Now (Get-Date)
            }
            $fixture = @{ Config = $config; Local = $local; Remote = [string]$owner.RemotePath; Owner = [string]$owner.StateKey }
            if ($SecondRegion) {
                $other = $folders | Where-Object Name -eq 'Other'
                $fixture.Other = @{ Local = $otherLocal; Remote = [string]$other.RemotePath; Owner = [string]$other.StateKey }
                $seed = Invoke-MarkerTestRun $fixture
                @($seed.Errors) | Should -BeNullOrEmpty -Because ($seed.Errors -join ' | ')
                @($seed.Ran | Sort-Object) | Should -Be @(@($fixture.Owner, $fixture.Other.Owner) | Sort-Object)
            }
            else { Assert-MarkerTestRunSucceeded $fixture }
            $fixture
        }

        function Get-MarkerTestLocalPath {
            param([hashtable]$Fixture, [string]$File)
            Join-Path $Fixture.Local ($File.Replace('/', '\'))
        }

        function Get-MarkerTestRemotePath {
            param([hashtable]$Fixture, [string]$File)
            $Fixture.Remote.TrimEnd('/') + '/' + $File
        }

        function Get-MarkerTestLocalJson {
            param([hashtable]$Fixture, [string]$File)
            $path = Get-MarkerTestLocalPath $Fixture $File
            Test-Path -LiteralPath $path -PathType Leaf | Should -BeTrue -Because ("the PC should contain " + $File)
            [IO.File]::ReadAllText($path) | ConvertFrom-Json
        }

        function Get-MarkerTestRemoteJson {
            param([hashtable]$Fixture, [string]$File)
            $text = (Invoke-MarkerTestRclone @('cat', (Get-MarkerTestRemotePath $Fixture $File))) -join "`n"
            $text | ConvertFrom-Json
        }

        function Assert-MarkerTestCopies {
            param([hashtable]$Fixture, [string]$File, $Expected)
            $Expected.id | Should -Not -BeNullOrEmpty
            $local = Get-MarkerTestLocalJson $Fixture $File
            $remote = Get-MarkerTestRemoteJson $Fixture $File
            foreach ($copy in @($local, $remote)) {
                $copy.id | Should -BeExactly $Expected.id
                $copy.kind | Should -BeExactly $Expected.kind
                if ($File.EndsWith('.pikpak-id')) { $copy.set | Should -Be $Expected.set }
            }
        }

        function Remove-MarkerTestCopy {
            param([hashtable]$Fixture, [string]$File, [string]$Side)
            if ($Side -eq 'PC') {
                Remove-Item -LiteralPath (Get-MarkerTestLocalPath $Fixture $File) -Force -ErrorAction Stop
            }
            else {
                $null = Invoke-MarkerTestRclone @('deletefile', (Get-MarkerTestRemotePath $Fixture $File))
            }
        }

        Mock Send-MirrorToast { }
        Mock Show-MirrorToastNative { }
        $script:TreeCryptCache = $null
        $script:CaseNumber = 0
        $script:SkipReason = $null
        $script:FixtureRoot = $null
        $version = @(Invoke-MarkerTestRclone @('version'))[0]
        if ($version -ne 'rclone v1.75.2') {
            $script:SkipReason = "These integration tests use rclone v1.75.2 (found $version)."
            return
        }
        # Bisync includes both endpoint paths in its listing filename. Use a short directory name
        # under process temp so config paths and reconcile paths have the same canonical spelling.
        $script:FixtureTemp = ConvertTo-MirrorPath (Get-Item -LiteralPath ([IO.Path]::GetTempPath()) -ErrorAction Stop).FullName
        $script:FixtureOwner = [guid]::NewGuid().ToString('N')
        $rootPath = Join-Path $script:FixtureTemp ('mr' + $script:FixtureOwner.Substring(0, 10))
        $root = New-Item -ItemType Directory -Path $rootPath -ErrorAction Stop
        $script:FixtureRoot = ConvertTo-MirrorPath $root.FullName
        [IO.File]::WriteAllText((Join-Path $script:FixtureRoot 'owner'), $script:FixtureOwner)
        $cloud = Join-Path $script:FixtureRoot 'cloud'
        $null = New-Item -ItemType Directory -Path $cloud
        $null = Invoke-MarkerTestRclone @('config', 'create', 'pikpak', 'alias', ('remote=' + $cloud), '--non-interactive')
        $null = Invoke-MarkerTestRclone @('config', 'create', 'private', 'crypt', 'remote=pikpak:PC-Private',
            'filename_encryption=standard', 'directory_name_encryption=true', 'password=testpw', 'password2=testsalt',
            '--obscure', '--non-interactive')
        @(Invoke-MarkerTestRclone @('listremotes') | Sort-Object) | Should -Be @('pikpak:', 'private:')
    }

    AfterAll {
        $script:TreeCryptCache = $null
        if ($null -ne $script:SavedRcloneEnv) {
            foreach ($name in @('RCLONE_CONFIG', 'RCLONE_CACHE_DIR')) {
                Remove-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue
            }
            foreach ($name in $script:SavedRcloneEnv.Keys) {
                Set-Item -LiteralPath ('Env:' + $name) -Value $script:SavedRcloneEnv[$name]
            }
        }
        if ($script:FixtureRoot -and (Test-Path -LiteralPath $script:FixtureRoot)) {
            $root = Get-Item -LiteralPath $script:FixtureRoot -Force -ErrorAction Stop
            if (-not $root.PSIsContainer -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                (ConvertTo-MirrorPath $root.FullName) -ine $script:FixtureRoot -or
                (ConvertTo-MirrorPath $root.Parent.FullName) -ine $script:FixtureTemp) {
                throw 'The marker recovery fixture is no longer a directory directly under process temp.'
            }
            $ownerFile = Join-Path $root.FullName 'owner'
            if (-not [IO.File]::Exists($ownerFile) -or [IO.File]::ReadAllText($ownerFile) -cne $script:FixtureOwner) {
                throw 'The marker recovery fixture ownership token could not be verified.'
            }
            Remove-Item -LiteralPath $root.FullName -Recurse -Force -ErrorAction Stop
        }
    }

    It 'keeps the original <Kind> <File> on both sides after <Side> deletion in <Mode> mode' -ForEach $script:RecoveryCases {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $fixture = New-MarkerRecoveryFixture $Kind -Nested:($File -eq 'sub/.pikpak-sync.json')
        $original = Get-MarkerTestLocalJson $fixture $File
        Assert-MarkerTestCopies $fixture $File $original
        Remove-MarkerTestCopy $fixture $File $Side

        Assert-MarkerTestRunSucceeded $fixture $Mode
        Assert-MarkerTestCopies $fixture $File $original
    }

    It 'recovers both original encrypted root markers after a PC cleanup deletes them together' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $fixture = New-MarkerRecoveryFixture private
        $original = @{}
        foreach ($file in @('.pikpak-id', '.pikpak-encrypted.json')) {
            $original[$file] = Get-MarkerTestLocalJson $fixture $file
            Assert-MarkerTestCopies $fixture $file $original[$file]
            Remove-MarkerTestCopy $fixture $file PC
        }

        Assert-MarkerTestRunSucceeded $fixture
        foreach ($file in $original.Keys) { Assert-MarkerTestCopies $fixture $file $original[$file] }
        [IO.File]::ReadAllText((Join-Path $fixture.Local 'sub\data.txt')) | Should -BeExactly 'child contents'
        (Invoke-MarkerTestRclone @('cat', (Get-MarkerTestRemotePath $fixture 'sub/data.txt'))) | Should -BeExactly 'child contents'
    }

    Context 'when a marker upload is deferred' {
        BeforeEach {
            Mock Invoke-RcloneOutput { @{ ExitCode = 5; Output = @() } } -ParameterFilter {
                $Arguments[0] -eq 'copyto' -and $Arguments -contains '--ignore-existing' -and $Arguments[2] -like '*/sub/.pikpak-id'
            }
        }

        It 'contains a pending recovery exception to its region and syncs another eligible region' {
            if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
            $fixture = New-MarkerRecoveryFixture private -SecondRegion
            Remove-MarkerTestCopy $fixture 'sub/.pikpak-id' cloud
            $deferred = Invoke-MarkerTestRun $fixture
            @($deferred.Ran) | Should -Contain $fixture.Other.Owner
            Should -Invoke Invoke-RcloneOutput -Times 1 -ParameterFilter {
                $Arguments[0] -eq 'copyto' -and $Arguments -contains '--ignore-existing' -and $Arguments[2] -like '*/sub/.pikpak-id'
            }

            Mock Resume-HeldMarkerRecoveries { throw [IO.IOException]::new('Fixture holding read failed') } -ParameterFilter {
                $Region.Name -eq 'Root'
            }
            [IO.File]::WriteAllText((Join-Path $fixture.Other.Local 'new.txt'), 'another region still syncs')

            $result = Invoke-MarkerTestRun $fixture
            @($result.Ran) | Should -Be @($fixture.Other.Owner)
            (Invoke-MarkerTestRclone @('cat', (Get-MarkerTestRemotePath $fixture.Other 'new.txt'))) | Should -BeExactly 'another region still syncs'
            Should -Invoke Resume-HeldMarkerRecoveries -Times 1 -ParameterFilter { $Region.Name -eq 'Root' }
        }

        It 'reports a completed bisync and commits its directory ID when the recovery queue is busy' {
            if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
            $fixture = New-MarkerRecoveryFixture private
            $newFolder = Join-Path $fixture.Local 'new'
            $null = New-Item -ItemType Directory -Path $newFolder
            [IO.File]::WriteAllText((Join-Path $newFolder 'new.txt'), 'new user data')
            Remove-MarkerTestCopy $fixture 'sub/.pikpak-id' cloud
            Mock Invoke-QueueUpdate { throw 'Change queue is busy.' }

            $result = Invoke-MarkerTestRun $fixture
            @($result.Errors) | Should -BeNullOrEmpty -Because ($result.Errors -join ' | ')
            @($result.Ran) | Should -Be @($fixture.Owner)
            $result.Metrics.Resynced | Should -Be 0
            (Invoke-MarkerTestRclone @('cat', (Get-MarkerTestRemotePath $fixture 'new/new.txt'))) | Should -BeExactly 'new user data'
            $id = (Get-MarkerTestLocalJson $fixture 'new/.pikpak-id').id
            $id | Should -Not -BeNullOrEmpty
            $index = Get-IdIndex -Config $fixture.Config
            $index[$id].Path | Should -BeExactly $newFolder
            $state = Get-MirrorState -StateDir $fixture.Config.StateDir
            $state.Pairs[$fixture.Owner].LastOutcome | Should -Be 'synced'
            Should -Invoke Invoke-QueueUpdate -Times 1
        }
    }

    It 'continues normal bisync after same-run cloud marker recovery, including user changes and deletions' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $fixture = New-MarkerRecoveryFixture private
        $file = 'sub/.pikpak-id'
        $original = Get-MarkerTestLocalJson $fixture $file
        Assert-MarkerTestCopies $fixture $file $original
        Remove-MarkerTestCopy $fixture $file cloud
        Assert-MarkerTestRunSucceeded $fixture
        Assert-MarkerTestCopies $fixture $file $original

        [IO.File]::WriteAllText((Join-Path $fixture.Local 'sub\data.txt'), 'edited on the PC')
        $upload = Join-Path $TestDrive 'new-in-cloud.txt'
        [IO.File]::WriteAllText($upload, 'added in the cloud')
        $null = Invoke-MarkerTestRclone @('copyto', $upload, (Get-MarkerTestRemotePath $fixture 'cloud.txt'))
        Remove-MarkerTestCopy $fixture 'remove.txt' cloud
        $result = Invoke-MarkerTestRun $fixture
        @($result.Errors) | Should -BeNullOrEmpty -Because ($result.Errors -join ' | ')
        @($result.Ran) | Should -Be @($fixture.Owner)
        $result.Metrics.Resynced | Should -Be 0

        (Invoke-MarkerTestRclone @('cat', (Get-MarkerTestRemotePath $fixture 'sub/data.txt'))) | Should -BeExactly 'edited on the PC'
        [IO.File]::ReadAllText((Join-Path $fixture.Local 'cloud.txt')) | Should -BeExactly 'added in the cloud'
        Test-Path -LiteralPath (Join-Path $fixture.Local 'remove.txt') | Should -BeFalse
        Assert-MarkerTestCopies $fixture $file $original
    }

    It 'still blocks an existing root folder when both top markers are deleted' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $fixture = New-MarkerRecoveryFixture private
        $file = '.pikpak-encrypted.json'
        Remove-MarkerTestCopy $fixture $file PC
        Remove-MarkerTestCopy $fixture $file cloud

        $result = Invoke-MarkerTestRun $fixture
        $state = Get-MirrorState -StateDir $fixture.Config.StateDir
        @($state.LastRunInfo.Issues | ForEach-Object Kind) | Should -Contain 'folder-marker-missing'
        @($result.Ran) | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Get-MarkerTestLocalPath $fixture $file) | Should -BeFalse
        @(Invoke-MarkerTestRclone @('lsf', $fixture.Remote, '--files-only')) | Should -Not -Contain $file
    }

    It 'still mints a fresh ID when both inherited copies are deleted' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $fixture = New-MarkerRecoveryFixture pair
        $file = 'sub/.pikpak-id'
        $original = Get-MarkerTestLocalJson $fixture $file
        Assert-MarkerTestCopies $fixture $file $original
        Remove-MarkerTestCopy $fixture $file PC
        Remove-MarkerTestCopy $fixture $file cloud

        Assert-MarkerTestRunSucceeded $fixture
        $replacement = Get-MarkerTestLocalJson $fixture $file
        $replacement.id | Should -Not -Be $original.id
        $replacement.kind | Should -BeExactly 'pair'
        $replacement.set | Should -BeFalse
        Assert-MarkerTestCopies $fixture $file $replacement
    }

    It 'leaves a stopped nested folder outside marker recovery' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $fixture = New-MarkerRecoveryFixture pair -Nested
        $file = 'sub/.pikpak-sync.json'
        $original = Get-MarkerTestLocalJson $fixture $file
        Assert-MarkerTestCopies $fixture $file $original
        $fixture.Config.Pairs[1]['Stopped'] = $true
        Remove-MarkerTestCopy $fixture $file PC

        Assert-MarkerTestRunSucceeded $fixture
        Test-Path -LiteralPath (Get-MarkerTestLocalPath $fixture $file) | Should -BeFalse
        (Get-MarkerTestRemoteJson $fixture $file).id | Should -BeExactly $original.id
    }

    It 'does not recreate an entire data folder deleted in the cloud' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $fixture = New-MarkerRecoveryFixture private
        $file = 'sub/.pikpak-id'
        Assert-MarkerTestCopies $fixture $file (Get-MarkerTestLocalJson $fixture $file)
        $null = Invoke-MarkerTestRclone @('purge', (Get-MarkerTestRemotePath $fixture 'sub'))

        Assert-MarkerTestRunSucceeded $fixture
        Test-Path -LiteralPath (Join-Path $fixture.Local 'sub\data.txt') | Should -BeFalse
        Test-Path -LiteralPath (Get-MarkerTestLocalPath $fixture $file) | Should -BeFalse
        @(Invoke-MarkerTestRclone @('lsf', $fixture.Remote, '--dirs-only')) | Should -Not -Contain 'sub/'
    }
}
