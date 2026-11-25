BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')

    function script:New-LiveLikeConfig {
        @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            Pairs = @(
                @{ Name = 'Documents'; Local = 'C:\Users\K\OneDrive\Documents'; Remote = 'C-Users/OneDrive/Documents'; Priority = 1 }
            )
            PrivatePaths = @(
                @{ Name = 'PrivateMock'; Path = 'D:\PrivateMock' },
                @{ Name = 'Normal'; Path = 'H:\NewFolder\New folder\Pictures\Normal' }
            )
        }
    }

    # Answers every rclone call by its argument shape; records them.
    function script:Set-FakeRclone {
        $script:Calls = New-Object System.Collections.Generic.List[object]
        $script:ShowExit = 0
        $script:ShowOut = @('[private]', 'type = crypt', 'remote = pikpak:PC-Private', 'password = *** ENCRYPTED ***')
        $script:ListExit = 0
        $script:Listing = @('PrivateMock/', 'Normal/')
        $script:CryptExit = 0
        $script:HoldExit = 0
        $script:HoldJson = '[]'
        Mock Invoke-RcloneOutput {
            $a = @($Arguments)
            $script:Calls.Add($a)
            if ($a[0] -eq 'config' -and $a[1] -eq 'show') { return [pscustomobject]@{ ExitCode = $script:ShowExit; Output = $script:ShowOut } }
            if ($a[0] -eq 'lsf') { return [pscustomobject]@{ ExitCode = $script:ListExit; Output = $script:Listing } }
            if ($a[0] -eq 'lsjson') { return [pscustomobject]@{ ExitCode = $script:HoldExit; Output = @($script:HoldJson) } }
            if ($a[0] -eq 'cryptdecode') {
                $i = [Array]::IndexOf($a, '--')
                $names = @($a | Select-Object -Skip ($i + 1))
                return [pscustomobject]@{ ExitCode = $script:CryptExit; Output = @($names | ForEach-Object { "$_ `t enc-$_" }) }
            }
            throw ('unexpected rclone call: ' + ($a -join ' '))
        }
    }
}

Describe 'Migration: Get-MigrationPlan' {
    BeforeEach {
        $script:TreeCryptCache = New-OrdinalTable
        Set-FakeRclone
    }

    It 'plans exactly the live-like moves, rewrites and unconnected folders' {
        $plan = Get-MigrationPlan -Config (New-LiveLikeConfig) -LogFile (Join-Path $TestDrive 'plan.log')
        $moves = @($plan.Moves)
        $moves.Count | Should -Be 3
        $doc = $moves | Where-Object Name -eq 'Documents'
        $doc.Kind | Should -BeExactly 'pair'
        $doc.StateKey | Should -BeExactly 'Documents'
        $doc.From | Should -BeExactly 'pikpak:PC-Mirror/C-Users/OneDrive/Documents'
        $doc.To | Should -BeExactly 'pikpak:PC-Mirror/C/Users/K/OneDrive/Documents'
        $doc.FromMeasure | Should -BeExactly $doc.From
        $doc.ToMeasure | Should -BeExactly $doc.To

        $pm = $moves | Where-Object Name -eq 'PrivateMock'
        $pm.Kind | Should -BeExactly 'private'
        $pm.StateKey | Should -BeExactly 'private:PrivateMock'
        $pm.From | Should -BeExactly 'pikpak:PC-Private/enc-PrivateMock'
        $pm.To | Should -BeExactly 'pikpak:PC-Mirror/D/enc-PrivateMock'
        $pm.FromMeasure | Should -BeExactly 'private:PrivateMock'
        $pm.ToMeasure | Should -BeExactly "private,remote='pikpak:PC-Mirror/D':PrivateMock"

        $n = $moves | Where-Object Name -eq 'Normal'
        $n.From | Should -BeExactly 'pikpak:PC-Private/enc-Normal'
        $n.To | Should -BeExactly 'pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'
        $n.FromMeasure | Should -BeExactly 'private:Normal'
        $n.ToMeasure | Should -BeExactly "private,remote='pikpak:PC-Mirror/H/NewFolder/New folder/Pictures':Normal"

        $plan.Rewrites.Count | Should -Be 1
        $plan.Rewrites[0].Name | Should -BeExactly 'Documents'
        $plan.Rewrites[0].Old | Should -BeExactly 'C-Users/OneDrive/Documents'
        $plan.Rewrites[0].New | Should -BeExactly 'C/Users/K/OneDrive/Documents'
        @($plan.Unconnected).Count | Should -Be 0
        $plan.Holding | Should -BeNullOrEmpty
    }

    It 'returns the exact shape: hashtables with the documented keys, arrays that may be empty' {
        $plan = Get-MigrationPlan -Config (New-LiveLikeConfig)
        $plan | Should -BeOfType [hashtable]
        ($plan.Keys | Sort-Object) -join ',' | Should -BeExactly 'Holding,Moves,Rewrites,Unconnected'
        foreach ($m in $plan.Moves) {
            $m | Should -BeOfType [hashtable]
            ($m.Keys | Sort-Object) -join ',' | Should -BeExactly 'From,FromMeasure,Kind,Name,StateKey,To,ToMeasure'
        }
        $plan.Rewrites[0] | Should -BeOfType [hashtable]
        ($plan.Rewrites[0].Keys | Sort-Object) -join ',' | Should -BeExactly 'Name,New,Old'
        $c = New-LiveLikeConfig; $c.Pairs = @(); $c.PrivatePaths = @(); $script:Listing = @()
        $empty = Get-MigrationPlan -Config $c
        ($empty.Moves -is [array]) | Should -BeTrue
        ($empty.Rewrites -is [array]) | Should -BeTrue
        ($empty.Unconnected -is [array]) | Should -BeTrue
        @($empty.Moves).Count | Should -Be 0
        $empty.Holding | Should -BeNullOrEmpty
    }

    It 'only reads: config show, lsf, lsjson and cryptdecode' {
        $script:Listing = @('PrivateMock/', 'Normal/', '_holding/')
        $script:HoldJson = '[{"Path":"a","ModTime":"2026-11-20T10:11:12Z"}]'
        $null = Get-MigrationPlan -Config (New-LiveLikeConfig)
        $subs = @($script:Calls | ForEach-Object { $_[0] } | Sort-Object -Unique)
        foreach ($s in $subs) { $s | Should -BeIn @('config', 'lsf', 'lsjson', 'cryptdecode') }
        foreach ($c in $script:Calls) { if ($c[0] -eq 'config') { $c[1] | Should -BeExactly 'show' } }
    }

    It 'names the leaf, not the config Name, in the new place' {
        $c = New-LiveLikeConfig
        $c.PrivatePaths = @(@{ Name = 'Album (2)'; Path = 'D:\Stuff\Album' })
        $script:Listing = @('Album (2)/')
        $plan = Get-MigrationPlan -Config $c
        $plan.Moves.Count | Should -Be 2
        $m = $plan.Moves | Where-Object Name -eq 'Album (2)'
        $m.From | Should -BeExactly 'pikpak:PC-Private/enc-Album (2)'
        $m.To | Should -BeExactly 'pikpak:PC-Mirror/D/Stuff/enc-Album'
        $m.FromMeasure | Should -BeExactly 'private:Album (2)'
        $m.ToMeasure | Should -BeExactly "private,remote='pikpak:PC-Mirror/D/Stuff':Album"
    }

    It 'lists as unconnected only the folders no configured entry owns, never _holding' {
        $script:Listing = @('PrivateMock/', 'Normal/', 'Old/', '_holding/')
        $plan = Get-MigrationPlan -Config (New-LiveLikeConfig)
        @($plan.Unconnected).Count | Should -Be 1
        $plan.Unconnected[0].Name | Should -BeExactly 'Old'
        $plan.Unconnected[0].RawName | Should -BeExactly 'enc-Old'
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'lsf' -and $Arguments -contains '--dirs-only' -and $Arguments -contains 'private:' }
    }

    It 'names are matched case-sensitively (crypt names are)' {
        $script:Listing = @('normal/', 'PrivateMock/', 'Normal/')
        $plan = Get-MigrationPlan -Config (New-LiveLikeConfig)
        @($plan.Unconnected | ForEach-Object Name) -join ',' | Should -BeExactly 'normal'
    }

    It 'plans no move and no rewrite for a pair already at its derived place' {
        $c = New-LiveLikeConfig
        $c.Pairs = @(@{ Name = 'Docs'; Local = 'C:\Users\K\Docs'; Remote = 'C/Users/K/Docs'; Priority = 1 })
        $c.PrivatePaths = @()
        $script:Listing = @()
        $plan = Get-MigrationPlan -Config $c
        @($plan.Moves).Count | Should -Be 0
        @($plan.Rewrites).Count | Should -Be 0
    }

    It 'a pair whose Remote differs only by case is rewritten and moved' {
        $c = New-LiveLikeConfig
        $c.Pairs = @(@{ Name = 'Docs'; Local = 'C:\Users\K\Docs'; Remote = 'c/users/k/docs'; Priority = 1 })
        $c.PrivatePaths = @()
        $script:Listing = @()
        $plan = Get-MigrationPlan -Config $c
        @($plan.Moves).Count | Should -Be 1
        $plan.Moves[0].From | Should -BeExactly 'pikpak:PC-Mirror/c/users/k/docs'
        $plan.Moves[0].To | Should -BeExactly 'pikpak:PC-Mirror/C/Users/K/Docs'
        @($plan.Rewrites).Count | Should -Be 1
    }

    It 'a pair with no stored Remote is rewritten but has no move (nothing to move from)' {
        $c = New-LiveLikeConfig
        $c.Pairs = @(@{ Name = 'Docs'; Local = 'C:\Users\K\Docs'; Remote = ''; Priority = 1 })
        $c.PrivatePaths = @()
        $script:Listing = @()
        $plan = Get-MigrationPlan -Config $c
        @($plan.Moves).Count | Should -Be 0
        @($plan.Rewrites).Count | Should -Be 1
    }

    It 'a pair inside an encrypted folder goes to the raw place, after its parent folder' {
        $c = New-LiveLikeConfig
        $c.Pairs = @(@{ Name = 'B'; Local = 'D:\Parent\E\B'; Remote = 'old/B'; Priority = 1 })
        $c.PrivatePaths = @(@{ Name = 'E'; Path = 'D:\Parent\E' })
        $script:Listing = @('E/')
        $plan = Get-MigrationPlan -Config $c
        @($plan.Moves | ForEach-Object Name) -join ',' | Should -BeExactly 'E,B'
        ($plan.Moves | Where-Object Name -eq 'B').To | Should -BeExactly 'pikpak:PC-Mirror/D/Parent/enc-E/B'
        ($plan.Moves | Where-Object Name -eq 'E').To | Should -BeExactly 'pikpak:PC-Mirror/D/Parent/enc-E'
    }

    It 'an encrypted folder inside an encrypted folder goes to the raw place of its parent' {
        $c = New-LiveLikeConfig
        $c.Pairs = @()
        $c.PrivatePaths = @(@{ Name = 'E'; Path = 'D:\Parent\E' }, @{ Name = 'F'; Path = 'D:\Parent\E\Sub\F' })
        $script:Listing = @('E/', 'F/')
        $plan = Get-MigrationPlan -Config $c
        ($plan.Moves | Where-Object Name -eq 'F').To | Should -BeExactly 'pikpak:PC-Mirror/D/Parent/enc-E/enc-Sub/enc-F'
    }

    It 'the base of the old crypt remote is read from rclone, not assumed' {
        $script:ShowOut = @('[private]', 'type = crypt', 'remote = pikpak:Other Base/Deep')
        $plan = Get-MigrationPlan -Config (New-LiveLikeConfig)
        ($plan.Moves | Where-Object Name -eq 'Normal').From | Should -BeExactly 'pikpak:Other Base/Deep/enc-Normal'
    }

    It 'refuses with migration-key-unreadable when the crypt remote cannot be read and there are encrypted folders' {
        $script:ShowExit = 1; $script:ShowOut = @()
        { Get-MigrationPlan -Config (New-LiveLikeConfig) } | Should -Throw 'migration-key-unreadable*'
        $script:ShowExit = 0; $script:ShowOut = @('[private]', 'type = crypt')
        { Get-MigrationPlan -Config (New-LiveLikeConfig) } | Should -Throw 'migration-key-unreadable*'
    }

    It 'refuses when the crypt remote sits on another remote than the plain one' {
        $script:ShowOut = @('[private]', 'type = crypt', 'remote = elsewhere:PC-Private')
        { Get-MigrationPlan -Config (New-LiveLikeConfig) } | Should -Throw 'migration-key-unreadable*'
    }

    It 'refuses when PC-Private cannot be listed (exit code other than not-found)' {
        $script:ListExit = 1; $script:Listing = @()
        { Get-MigrationPlan -Config (New-LiveLikeConfig) } | Should -Throw 'migration-key-unreadable*'
    }

    It 'a PC-Private that does not exist (lsf exit 3) lists as empty' {
        $script:ListExit = 3; $script:Listing = @()
        $plan = Get-MigrationPlan -Config (New-LiveLikeConfig)
        @($plan.Unconnected).Count | Should -Be 0
        $plan.Holding | Should -BeNullOrEmpty
        @($plan.Moves).Count | Should -Be 3
    }

    It 'without encrypted folders and without a crypt remote there is nothing encrypted to plan' {
        $c = New-LiveLikeConfig; $c.PrivatePaths = @()
        $script:ShowExit = 1; $script:ShowOut = @()
        $plan = Get-MigrationPlan -Config $c
        @($plan.Moves).Count | Should -Be 1
        @($plan.Unconnected).Count | Should -Be 0
        $plan.Holding | Should -BeNullOrEmpty
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'lsf' }
    }

    It 'throws migration-crypt-failed when encrypted names cannot be computed' {
        $script:CryptExit = 1
        { Get-MigrationPlan -Config (New-LiveLikeConfig) } | Should -Throw 'migration-crypt-failed*'
    }

    It 'reports an old encrypted holding with its raw name and the newest file time' {
        $script:Listing = @('PrivateMock/', 'Normal/', '_holding/')
        $script:HoldJson = '[{"Path":"a/x.txt","ModTime":"2026-11-02T10:11:12.123456789Z"},{"Path":"y.txt","ModTime":"2026-11-20T08:00:00.5+00:00"},{"Path":"z.txt","ModTime":"2026-10-30T23:59:59Z"}]'
        $plan = Get-MigrationPlan -Config (New-LiveLikeConfig)
        $plan.Holding | Should -BeOfType [hashtable]
        $plan.Holding.RawName | Should -BeExactly 'enc-_holding'
        $plan.Holding.Newest | Should -BeOfType [datetime]
        $plan.Holding.Newest | Should -Be ([DateTimeOffset]::Parse('2026-11-20T08:00:00.5+00:00').LocalDateTime)
        @($plan.Unconnected).Count | Should -Be 0
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter {
            $Arguments[0] -eq 'lsjson' -and $Arguments -contains '-R' -and $Arguments -contains '--files-only' -and $Arguments -contains 'private:_holding'
        }
    }

    It 'has no Holding when there is no _holding folder (and does not list it)' {
        $plan = Get-MigrationPlan -Config (New-LiveLikeConfig)
        $plan.Holding | Should -BeNullOrEmpty
        $plan.ContainsKey('Holding') | Should -BeTrue
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'lsjson' }
    }

    It 'has no Holding when _holding holds no files' {
        $script:Listing = @('PrivateMock/', 'Normal/', '_holding/')
        $script:HoldJson = '[]'
        (Get-MigrationPlan -Config (New-LiveLikeConfig)).Holding | Should -BeNullOrEmpty
        $script:HoldExit = 3
        (Get-MigrationPlan -Config (New-LiveLikeConfig)).Holding | Should -BeNullOrEmpty
    }

    It 'refuses when _holding cannot be listed' {
        $script:Listing = @('PrivateMock/', 'Normal/', '_holding/')
        $script:HoldExit = 1
        { Get-MigrationPlan -Config (New-LiveLikeConfig) } | Should -Throw 'migration-key-unreadable*'
    }

    It 'does not change the config it is given' {
        $c = New-LiveLikeConfig
        $null = Get-MigrationPlan -Config $c
        $c.ContainsKey('Layout') | Should -BeFalse
        $c.Pairs[0].Remote | Should -BeExactly 'C-Users/OneDrive/Documents'
    }

    It 'writes a line to the log file' {
        $log = Join-Path $TestDrive 'mig.log'
        $null = Get-MigrationPlan -Config (New-LiveLikeConfig) -LogFile $log
        [IO.File]::ReadAllText($log) | Should -BeLike '*migration-plan: 3 move(s)*'
    }
}

Describe 'Migration: Get-PlaceSize' {
    BeforeEach {
        $script:SizeCalls = New-Object System.Collections.Generic.List[object]
        $script:SizeExit = 0
        $script:SizeOut = @('{"count":3,"bytes":12345}')
        Mock Invoke-RcloneOutput {
            $script:SizeCalls.Add(@($Arguments))
            [pscustomobject]@{ ExitCode = $script:SizeExit; Output = $script:SizeOut }
        }
    }

    It 'returns the file count and total bytes as longs' {
        $s = Get-PlaceSize -Place 'pikpak:PC-Mirror/D/Docs' -LogFile (Join-Path $TestDrive 'size.log')
        $s.Count | Should -Be 3
        $s.Bytes | Should -Be 12345
        $s.Count | Should -BeOfType [long]
        $s.Bytes | Should -BeOfType [long]
    }

    It 'keeps byte totals above 2 GB intact' {
        $script:SizeOut = @('{"count":5000000000,"bytes":9007199254740991}')
        $s = Get-PlaceSize -Place 'pikpak:PC-Mirror/Big'
        $s.Count | Should -Be 5000000000
        $s.Bytes | Should -Be 9007199254740991
    }

    It 'passes the place to rclone as one untouched argument, with the log file' {
        $place = "private,remote='pikpak:PC-Mirror/D':Secret Folder"
        $log = Join-Path $TestDrive 'size.log'
        $null = Get-PlaceSize -Place $place -LogFile $log
        $script:SizeCalls.Count | Should -Be 1
        $a = @($script:SizeCalls[0])
        $a[0] | Should -BeExactly 'size'
        $a | Should -Contain '--json'
        ($a | Where-Object { $_ -ceq $place }).Count | Should -Be 1
        $a[$a.IndexOf('--log-file') + 1] | Should -BeExactly $log
    }

    It 'returns null when the place does not exist (exit code 3)' {
        $script:SizeExit = 3
        $script:SizeOut = @()
        Get-PlaceSize -Place 'pikpak:PC-Mirror/Nope' | Should -BeNullOrEmpty
    }

    It 'throws migration-measure-failed on any other failure, naming the place' {
        $script:SizeExit = 1
        $script:SizeOut = @()
        { Get-PlaceSize -Place 'pikpak:PC-Mirror/Bad' } | Should -Throw 'migration-measure-failed: pikpak:PC-Mirror/Bad*'
    }

    It 'throws migration-measure-failed when the output is not the expected json' {
        $script:SizeOut = @('not json')
        { Get-PlaceSize -Place 'pikpak:PC-Mirror/Odd' } | Should -Throw 'migration-measure-failed: pikpak:PC-Mirror/Odd*'
        $script:SizeOut = @('{"count":1}')
        { Get-PlaceSize -Place 'pikpak:PC-Mirror/Odd' } | Should -Throw 'migration-measure-failed*'
    }

    It 'writes a line to the log file' {
        $log = Join-Path $TestDrive 'size2.log'
        $null = Get-PlaceSize -Place 'pikpak:PC-Mirror/D/Docs' -LogFile $log
        [IO.File]::ReadAllText($log) | Should -BeLike '*migration-size: pikpak:PC-Mirror/D/Docs*3 file(s)*12345 byte(s)*'
    }
}

Describe 'Migration: planner logging' {
    BeforeEach {
        $script:TreeCryptCache = New-OrdinalTable
        Set-FakeRclone
    }

    It 'passes the log file (level INFO) to every rclone call it makes' {
        $script:Listing = @('PrivateMock/', 'Normal/', '_holding/')
        $script:HoldJson = '[{"Path":"a","ModTime":"2026-11-20T10:11:12Z"}]'
        $log = Join-Path $TestDrive 'planlog.log'
        $null = Get-MigrationPlan -Config (New-LiveLikeConfig) -LogFile $log
        @($script:Calls | ForEach-Object { $_[0] } | Sort-Object -Unique) -join ',' | Should -BeExactly 'config,cryptdecode,lsf,lsjson'
        foreach ($c in $script:Calls) {
            $a = @($c)
            $i = [Array]::IndexOf($a, '--log-file')
            $i | Should -BeGreaterThan 0 -Because ($a -join ' ')
            $a[$i + 1] | Should -BeExactly $log
            $a[[Array]::IndexOf($a, '--log-level') + 1] | Should -BeExactly 'INFO'
        }
        # cryptdecode: the log flags come before '--', so no flag is read as a name.
        $cd = @($script:Calls | Where-Object { $_[0] -eq 'cryptdecode' })[0]
        [Array]::IndexOf(@($cd), '--log-file') | Should -BeLessThan ([Array]::IndexOf(@($cd), '--'))
    }
}

Describe 'Migration: Invoke-MirrorMigration' {
    BeforeAll {
        # Drops the log flags (and their values) so the mock reads the call's shape.
        function script:Get-PlainArgs {
            param([object[]]$A)
            $out = New-Object System.Collections.Generic.List[string]
            for ($i = 0; $i -lt $A.Count; $i++) {
                if ($A[$i] -ceq '--log-file' -or $A[$i] -ceq '--log-level') { $i++; continue }
                $out.Add([string]$A[$i])
            }
            , $out.ToArray()
        }
        function script:Test-Under {
            param([string]$Key, [string]$Path)
            $cmp = [StringComparison]::Ordinal
            if ($script:CaseInsensitive) { $cmp = [StringComparison]::OrdinalIgnoreCase }
            $Key.Equals($Path, $cmp) -or $Key.StartsWith($Path + '/', $cmp)
        }
        function script:Get-CloudKeys {
            param([string]$Path)
            @($script:Cloud.Keys | Where-Object { Test-Under -Key $_ -Path $Path })
        }
        function script:Get-CloudFileCount {
            param([string]$Path)
            [long](@(Get-CloudKeys -Path $Path) | ForEach-Object { $script:Cloud[$_].Count } | Measure-Object -Sum).Sum
        }
        $script:BackupFile = 'enc-.pikpak-sync-encrypted.json'
        # A measured place as a path in the fake cloud: crypt names are 'enc-<name>'.
        function script:ConvertTo-CloudPath {
            param([string]$Place)
            if ($Place -match "^private,remote='(.*)':(.+)$") { return $Matches[1].Replace("''", "'") + '/enc-' + $Matches[2] }
            if ($Place.StartsWith('private:')) {
                $rest = $Place.Substring(8)
                if ($rest -eq '') { return 'pikpak:PC-Private' }
                return 'pikpak:PC-Private/' + ((@($rest.Split('/')) | ForEach-Object { 'enc-' + $_ }) -join '/')
            }
            $Place
        }
        # A folder emptied by a move or a purge stays as an empty folder (as in PikPak).
        function script:Set-ParentKept {
            param([string]$Path)
            $i = $Path.LastIndexOf('/')
            if ($i -lt 0) { return }
            $parent = $Path.Substring(0, $i)
            if (@(Get-CloudKeys -Path $parent).Count -eq 0) { $script:Cloud[$parent] = @{ Count = 0; Bytes = 0 } }
        }
        function script:Write-MigConfig {
            param([hashtable]$Override = @{})
            $c = @{
                Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
                LocalHolding = (Join-Path $script:Dir 'holding'); StateDir = $script:StateDir
                HoldingDays = 30; MaxDeletePercent = 50; DailyBudgetGB = 5; MonthlyBudgetGB = 100
                Pairs = @(@{ Name = 'Documents'; Local = 'C:\Users\K\OneDrive\Documents'; Remote = 'C-Users/OneDrive/Documents'; Priority = 1 })
                PrivatePaths = @(@{ Name = 'PrivateMock'; Path = 'D:\PrivateMock' }, @{ Name = 'Normal'; Path = 'H:\NewFolder\New folder\Pictures\Normal' })
            }
            foreach ($k in $Override.Keys) { $c[$k] = $Override[$k] }
            [IO.File]::WriteAllText($script:CfgPath, (ConvertTo-MirrorConfigText -Config $c), (New-Object Text.UTF8Encoding $true))
        }
        function script:Invoke-Mig {
            param([hashtable]$Decisions = @{}, [switch]$Preview)
            Invoke-MirrorMigration -ConfigPath $script:CfgPath -Decisions $Decisions -Now ([datetime]'2026-11-25T10:00:00') -LogFile $script:Log -Preview:$Preview
        }
        function script:Get-Calls {
            param([string]$Sub)
            @($script:Calls | Where-Object { (Get-PlainArgs $_)[0] -ceq $Sub } | ForEach-Object { , (Get-PlainArgs $_) })
        }
        $script:KeyMessage = 'Your recovery key does not open your encrypted folders in PikPak, so nothing was moved.'
    }

    BeforeEach {
        $script:TreeCryptCache = New-OrdinalTable
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
        $script:StateDir = Join-Path $script:Dir 'state'
        $script:CfgPath = Join-Path $script:Dir 'mirror.config.psd1'
        $script:Log = Join-Path $script:Dir 'migration.log'
        Write-MigConfig
        $script:OriginalConfigText = [IO.File]::ReadAllText($script:CfgPath)

        $script:Calls = New-Object System.Collections.Generic.List[object]
        $script:Cloud = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
        $script:Cloud['pikpak:PC-Mirror/C-Users/OneDrive/Documents'] = @{ Count = 3; Bytes = 300 }
        $script:Cloud['pikpak:PC-Mirror/C-Users/OneDrive/Documents/Sub'] = @{ Count = 1; Bytes = 50 }
        $script:Cloud['pikpak:PC-Private/enc-PrivateMock'] = @{ Count = 2; Bytes = 200 }
        $script:Cloud['pikpak:PC-Private/enc-Normal'] = @{ Count = 4; Bytes = 400 }
        $script:Cloud['pikpak:PC-Mirror/H/NewFolder/New folder/Pictures'] = @{ Count = 0; Bytes = 0 }
        $script:CaseInsensitive = $false
        $script:ShowExit = 0
        $script:ShowBase = 'pikpak:PC-Private'
        $script:Hidden = @()
        $script:LeaveEmpty = @()
        $script:LeaveFile = @()
        $script:PrivListExit = $null
        $script:LoseOn = $null
        $script:MoveExit = 0
        $script:Merged = $false
        $script:HoldJson = '[]'

        # rclone over a fake remote tree: $script:Cloud maps a folder to the files directly in it.
        Mock Invoke-RcloneOutput {
            $a = @($Arguments)
            $script:Calls.Add($a)
            $p = Get-PlainArgs $a
            $ok = { param($out) [pscustomobject]@{ ExitCode = 0; Output = @($out) } }
            $code = { param($n) [pscustomobject]@{ ExitCode = $n; Output = @() } }
            switch ($p[0]) {
                'config' {
                    if ($script:ShowExit -ne 0) { return (& $code $script:ShowExit) }
                    return (& $ok @('[private]', 'type = crypt', ('remote = ' + $script:ShowBase), 'password = *** ENCRYPTED ***'))
                }
                'cryptdecode' {
                    $i = [Array]::IndexOf($p, '--')
                    return (& $ok @(@($p | Select-Object -Skip ($i + 1)) | ForEach-Object { "$_ `t enc-$_" }))
                }
                'lsjson' { return (& $ok @($script:HoldJson)) }
                'lsf' {
                    $t = @($p | Select-Object -Skip 1 | Where-Object { $_.Contains(':') })[0]
                    if ($p -contains '--files-only') {
                        # Every file under a folder (-R), as paths relative to it: a folder's Files names, else Count anonymous ones.
                        if (-not ($p -contains '-R')) { throw 'the migration lists the files of PC-Private recursively (lsf -R)' }
                        $keys = @(Get-CloudKeys -Path $t)
                        if ($keys.Count -eq 0) { return (& $code 3) }
                        $names = @()
                        foreach ($k in ($keys | Sort-Object)) {
                            $rel = ''
                            if ($k.Length -gt $t.Length) { $rel = $k.Substring($t.Length + 1) + '/' }
                            $own = @()
                            if ($null -ne $script:Cloud[$k].Files) { $own = @($script:Cloud[$k].Files) }
                            else { $own = @(for ($i = 1; $i -le [int]$script:Cloud[$k].Count; $i++) { 'loose-' + $i }) }
                            foreach ($n in $own) { $names += ($rel + $n) }
                        }
                        return (& $ok $names)
                    }
                    if ($p -contains '--dirs-only') {
                        $decrypt = ($t -ceq 'private:')
                        $real = $t
                        if ($decrypt) { $real = 'pikpak:PC-Private' }
                        $keys = @(Get-CloudKeys -Path $real)
                        if ($keys.Count -eq 0) { return (& $code 3) }
                        if ($decrypt -and $null -ne $script:PrivListExit) { return (& $code $script:PrivListExit) }
                        $kids = @($keys | Where-Object { $_.Length -gt $real.Length } | ForEach-Object { $_.Substring($real.Length + 1).Split('/')[0] } | Sort-Object -Unique)
                        if ($decrypt) { $kids = @($kids | Where-Object { $script:Hidden -notcontains $_ } | ForEach-Object { $_ -replace '^enc-', '' }) }
                        return (& $ok @($kids | ForEach-Object { $_ + '/' }))
                    }
                    if (@(Get-CloudKeys -Path $t).Count -gt 0) { return (& $ok @()) }
                    return (& $code 3)
                }
                'size' {
                    $keys = @(Get-CloudKeys -Path (ConvertTo-CloudPath $p[1]))
                    if ($keys.Count -eq 0) { return (& $code 3) }
                    $n = [long]0; $b = [long]0
                    foreach ($k in $keys) { $n += $script:Cloud[$k].Count; $b += $script:Cloud[$k].Bytes }
                    return (& $ok @(('{{"count":{0},"bytes":{1}}}' -f $n, $b)))
                }
                'moveto' {
                    if ($script:MoveExit -ne 0) { return (& $code $script:MoveExit) }
                    $src = $p[1]; $dst = $p[2]
                    $keys = @(Get-CloudKeys -Path $src)
                    if ($keys.Count -eq 0) { return (& $code 3) }
                    if (@(Get-CloudKeys -Path $dst | Where-Object { $keys -cnotcontains $_ }).Count -gt 0) { $script:Merged = $true }
                    $first = $true
                    foreach ($k in $keys) {
                        $v = @{} + $script:Cloud[$k]
                        if ($first -and $dst -ceq $script:LoseOn) { $v.Count = $v.Count - 1; $v.Bytes = $v.Bytes - 10 }
                        $first = $false
                        $script:Cloud.Remove($k)
                        $script:Cloud[$dst + $k.Substring($src.Length)] = $v
                    }
                    Set-ParentKept -Path $src
                    if ($script:LeaveEmpty -contains $src) { $script:Cloud[$src] = @{ Count = 0; Bytes = 0 } }   # rclone kept the empty source folder
                    if ($script:LeaveFile -contains $src) { $script:Cloud[$src + '/sub'] = @{ Count = 1; Bytes = 7; Files = @('enc-left.txt') } }   # ... with a file in a subfolder
                    return (& $ok @())
                }
                'rmdirs' {
                    # Only empty folders (no file at any depth below), never the root (--leave-root) and never a file.
                    if ($p -notcontains '--leave-root') { throw 'rmdirs without --leave-root' }
                    $root = $p[1]
                    foreach ($k in @(Get-CloudKeys -Path $root | Where-Object { $_.Length -gt $root.Length })) {
                        if ((Get-CloudFileCount -Path $k) -eq 0) { $script:Cloud.Remove($k) }
                    }
                    return (& $ok @())
                }
                'purge' {
                    $keys = @(Get-CloudKeys -Path $p[1])
                    if ($keys.Count -eq 0) { return (& $code 3) }
                    foreach ($k in $keys) { $script:Cloud.Remove($k) }
                    Set-ParentKept -Path $p[1]
                    return (& $ok @())
                }
            }
            throw ('unexpected rclone call: ' + ($a -join ' '))
        }
    }

    It 'happy path: moves and verifies every folder, keeps PC-Private and its backup file, switches the config, marks the state' {
        $script:Cloud['pikpak:PC-Private'] = @{ Count = 1; Bytes = 40; Files = @($script:BackupFile) }   # the folder-list backup
        $st = New-MirrorState
        $st.Pairs['Documents'] = @{ Seeded = $true; FilterHash = 'f'; Identity = 'old-identity'; LastExit = 0; LastRun = $null }
        Save-MirrorState -StateDir $script:StateDir -State $st

        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        $r | Should -BeOfType [hashtable]
        ($r.Keys | Sort-Object) -join ',' | Should -BeExactly 'Done,Message,Ok,Plan'
        @($r.Done | Sort-Object) -join ',' | Should -BeExactly 'Documents,private:Normal,private:PrivateMock'
        @($r.Plan.Moves).Count | Should -Be 3

        @(Get-Calls 'moveto').Count | Should -Be 3
        $script:Merged | Should -BeFalse
        $script:Cloud['pikpak:PC-Mirror/C/Users/K/OneDrive/Documents'].Count | Should -Be 3
        $script:Cloud['pikpak:PC-Mirror/C/Users/K/OneDrive/Documents/Sub'].Count | Should -Be 1
        $script:Cloud['pikpak:PC-Mirror/D/enc-PrivateMock'].Bytes | Should -Be 200
        $script:Cloud['pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'].Bytes | Should -Be 400
        # PC-Private stays, holding only the backup file (never purged, never moved).
        @(Get-CloudKeys -Path 'pikpak:PC-Private') | Should -Be @('pikpak:PC-Private')
        $script:Cloud['pikpak:PC-Private'].Files | Should -Be @($script:BackupFile)
        (Get-CloudFileCount -Path 'pikpak:PC-Private') | Should -Be 1
        # The emptied old parent folders stay (empty); no file is left at the old place.
        @(Get-CloudKeys -Path 'pikpak:PC-Mirror/C-Users/OneDrive/Documents').Count | Should -Be 0
        (@(Get-CloudKeys -Path 'pikpak:PC-Mirror/C-Users') | ForEach-Object { $script:Cloud[$_].Count } | Measure-Object -Sum).Sum | Should -Be 0
        @(Get-Calls 'purge').Count | Should -Be 0
        @(Get-Calls 'moveto' | Where-Object { $_[1] -ceq 'pikpak:PC-Private' }).Count | Should -Be 0

        $raw = Get-RawMirrorConfig -Path $script:CfgPath
        $raw.Layout | Should -BeExactly 'tree'
        $raw.Pairs[0].Remote | Should -BeExactly 'C/Users/K/OneDrive/Documents'
        Test-Path -LiteralPath ($script:CfgPath + '.bak') | Should -BeTrue

        $state = Get-MirrorState -StateDir $script:StateDir
        $state.Migration | Should -BeNullOrEmpty
        $state.Pairs['Documents'].Seeded | Should -BeTrue
        $folders = @(Get-SyncFolders -Config (Get-MirrorConfig -Path $script:CfgPath))
        $folders.Count | Should -Be 3
        foreach ($f in $folders) {
            $ps = $state.Pairs[[string]$f.StateKey]
            $ps.ResyncPending | Should -BeTrue -Because $f.StateKey
            $ps.Identity | Should -BeExactly (Get-FolderIdentity -Folder $f) -Because $f.StateKey
        }
    }

    It 'logs every rclone call of the migration (log file, level INFO)' {
        $null = Invoke-Mig
        $script:Calls.Count | Should -BeGreaterThan 10
        foreach ($c in $script:Calls) {
            $a = @($c)
            $i = [Array]::IndexOf($a, '--log-file')
            $i | Should -BeGreaterThan 0 -Because ($a -join ' ')
            $a[$i + 1] | Should -BeExactly $script:Log
            $a[[Array]::IndexOf($a, '--log-level') + 1] | Should -BeExactly 'INFO'
        }
        [IO.File]::ReadAllText($script:Log) | Should -BeLike '*migration*'
    }

    It 'resumes: a folder already moved (source gone, target present) is counted as done, the others are moved' {
        $script:Cloud.Remove('pikpak:PC-Private/enc-Normal')
        $script:Cloud['pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'] = @{ Count = 4; Bytes = 400 }
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        @(Get-Calls 'moveto').Count | Should -Be 2
        @(Get-Calls 'moveto' | ForEach-Object { $_[1] }) | Should -Not -Contain 'pikpak:PC-Private/enc-Normal'
        @($r.Done).Count | Should -Be 3
        (Get-RawMirrorConfig -Path $script:CfgPath).Layout | Should -BeExactly 'tree'
    }

    It 'skips the moves recorded as done in State.Migration without reading them again' {
        $script:Cloud.Remove('pikpak:PC-Private/enc-Normal')
        $script:Cloud['pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'] = @{ Count = 4; Bytes = 400 }
        $st = New-MirrorState
        $st.Migration = @{ Done = [string[]]@('private:Normal'); Measured = @{} }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        @(Get-Calls 'lsf' | Where-Object { $_ -contains 'pikpak:PC-Private/enc-Normal' }).Count | Should -Be 0
        @(Get-Calls 'moveto').Count | Should -Be 2
    }

    It 'a target that already exists while the source is still there stops before any move' {
        $script:Cloud['pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'] = @{ Count = 1; Bytes = 1 }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Plan.Moves[0].Name | Should -BeExactly 'Normal'
        $r.Message | Should -BeExactly 'PikPak already has a folder at pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal; nothing was replaced. Remove or rename it in PikPak, then try again.'
        @(Get-Calls 'moveto').Count | Should -Be 0
        @(Get-Calls 'purge').Count | Should -Be 0
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
        @($r.Done).Count | Should -Be 0
    }

    It 'a synced folder (Seeded) whose source and target are both missing stops with the folder named' {
        $st = New-MirrorState
        $st.Pairs['private:Normal'] = @{ Seeded = $true }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $script:Cloud.Remove('pikpak:PC-Private/enc-Normal')
        $script:Cloud['pikpak:PC-Private/enc-Other'] = @{ Count = 0; Bytes = 0 }   # keeps the key check's counts equal
        $r = Invoke-Mig -Decisions @{ 'enc-Other' = 'keep' }
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'Normal is missing in PikPak (pikpak:PC-Private/enc-Normal).'
        @(Get-Calls 'moveto').Count | Should -Be 0
    }

    It 'a size mismatch after a move stops there: nothing further moved, PC-Private kept, config unchanged, and a re-run stops again' {
        $script:LoseOn = 'pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('Normal was moved but its size does not match (before: 4 files, 400 bytes; after: 3 files, 390 bytes). Nothing else was changed; see {0}.' -f $script:Log)
        @(Get-Calls 'moveto').Count | Should -Be 1
        @(Get-Calls 'purge').Count | Should -Be 0
        @(Get-CloudKeys -Path 'pikpak:PC-Private').Count | Should -BeGreaterThan 0
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
        @($r.Done).Count | Should -Be 0
        @((Get-MirrorState -StateDir $script:StateDir).Migration.Done).Count | Should -Be 0

        # Re-run: the source is gone and the target is there, but the size measured before the move still disagrees.
        $script:Calls.Clear()
        $r2 = Invoke-Mig
        $r2.Ok | Should -BeFalse
        $r2.Message | Should -BeLike 'Normal was moved but its size does not match (before: 4 files, 400 bytes; after: 3 files, 390 bytes)*'
        @(Get-Calls 'moveto').Count | Should -Be 0
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
    }

    It 'an interrupted move that did arrive whole is verified against the size measured before it, then counted as done' {
        $st = New-MirrorState
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'private:Normal' = @{ Count = [long]4; Bytes = [long]400 } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $script:Cloud.Remove('pikpak:PC-Private/enc-Normal')
        $script:Cloud['pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'] = @{ Count = 4; Bytes = 400 }
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        @(Get-Calls 'size' | Where-Object { $_[1] -ceq "private,remote='pikpak:PC-Mirror/H/NewFolder/New folder/Pictures':Normal" }).Count | Should -Be 1
    }

    It 'a failed moveto stops with the folder and the log named' {
        $script:MoveExit = 1
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('Moving Normal from pikpak:PC-Private/enc-Normal to pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal failed (rclone exit code 1). Nothing else was changed; see {0}.' -f $script:Log)
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
    }

    It 'the key check fails when the encrypted folders cannot be listed: nothing moved' {
        $script:PrivListExit = 1
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly $script:KeyMessage
        @(Get-Calls 'moveto').Count | Should -Be 0
        @(Get-Calls 'purge').Count | Should -Be 0
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
        Test-Path -LiteralPath (Join-Path $script:StateDir 'state.json') | Should -BeFalse
    }

    It 'R5: a wrong key (names it cannot decrypt are hidden, so the listing is shorter) fails the key check: nothing moved' {
        $script:Hidden = @('enc-Normal')
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly $script:KeyMessage
        @(Get-Calls 'moveto').Count | Should -Be 0
        @(Get-Calls 'cryptdecode').Count | Should -Be 0
    }

    It 'the key check fails when the encrypted remote is not set up' {
        $script:ShowExit = 1
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly $script:KeyMessage
        @(Get-Calls 'moveto').Count | Should -Be 0
    }

    It 'R2: without encrypted folders configured, a PC-Private that exists still needs the key (no crypt remote: refused)' {
        Write-MigConfig @{ PrivatePaths = @() }
        $script:ShowExit = 1
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly $script:KeyMessage
        @(Get-Calls 'moveto').Count | Should -Be 0
        @(Get-Calls 'purge').Count | Should -Be 0
    }

    It 'R2: without encrypted folders configured, the folders in PC-Private are unconnected and need a decision' {
        Write-MigConfig @{ PrivatePaths = @() }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'Choose what to do with the encrypted folders that are not connected to this PC.'
        @($r.Plan.Unconnected | ForEach-Object Name | Sort-Object) -join ',' | Should -BeExactly 'Normal,PrivateMock'
        @(Get-Calls 'moveto').Count | Should -Be 0
    }

    It 'without encrypted folders and without PC-Private there is no key check; the pair is moved' {
        Write-MigConfig @{ PrivatePaths = @() }
        $script:Cloud.Remove('pikpak:PC-Private/enc-Normal'); $script:Cloud.Remove('pikpak:PC-Private/enc-PrivateMock')
        $script:ShowExit = 1
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        @(Get-Calls 'moveto').Count | Should -Be 1
        @(Get-Calls 'purge').Count | Should -Be 0
        (Get-RawMirrorConfig -Path $script:CfgPath).Layout | Should -BeExactly 'tree'
    }

    It 'a held sync lock refuses the migration without any rclone call' {
        New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
        $h = Enter-MirrorLock -StateDir $script:StateDir
        try { $r = Invoke-Mig }
        finally { Exit-MirrorLock $h }
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'A sync is running. Try again when it has finished.'
        $script:Calls.Count | Should -Be 0
    }

    It 'releases the sync lock when it finishes, also after a stop' {
        $script:PrivListExit = 1
        $null = Invoke-Mig
        $h = Enter-MirrorLock -StateDir $script:StateDir
        $h | Should -Not -BeNullOrEmpty
        Exit-MirrorLock $h
    }

    It 'an unconnected folder without a decision: Ok = false with the plan, nothing moved' {
        $script:Cloud['pikpak:PC-Private/enc-Old'] = @{ Count = 1; Bytes = 5 }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'Choose what to do with the encrypted folders that are not connected to this PC.'
        $r.Plan.Unconnected[0].Name | Should -BeExactly 'Old'
        $r.Plan.Unconnected[0].RawName | Should -BeExactly 'enc-Old'
        @(Get-Calls 'moveto').Count | Should -Be 0
        $r2 = Invoke-Mig -Decisions @{ 'enc-Old' = 'maybe' }
        $r2.Ok | Should -BeFalse
        $r2.Message | Should -BeExactly 'Choose what to do with the encrypted folders that are not connected to this PC.'
    }

    It 'keep: an unconnected folder is moved (verified) to _unconnected' {
        $script:Cloud['pikpak:PC-Private/enc-Old'] = @{ Count = 1; Bytes = 5 }
        $r = Invoke-Mig -Decisions @{ 'enc-Old' = 'keep' }
        $r.Ok | Should -BeTrue -Because $r.Message
        $script:Cloud['pikpak:PC-Mirror/_unconnected/enc-Old'].Bytes | Should -Be 5
        @(Get-Calls 'moveto' | Where-Object { $_[1] -ceq 'pikpak:PC-Private/enc-Old' -and $_[2] -ceq 'pikpak:PC-Mirror/_unconnected/enc-Old' }).Count | Should -Be 1
        @(Get-Calls 'size' | Where-Object { $_[1] -ceq 'private:Old' }).Count | Should -Be 1
        @(Get-Calls 'size' | Where-Object { $_[1] -ceq "private,remote='pikpak:PC-Mirror/_unconnected':Old" }).Count | Should -Be 1
        (Get-CloudFileCount -Path 'pikpak:PC-Private') | Should -Be 0
    }

    It 'delete: only that unconnected folder is purged; PC-Private itself is not' {
        $script:Cloud['pikpak:PC-Private/enc-Old'] = @{ Count = 1; Bytes = 5 }
        $script:Cloud['pikpak:PC-Private/enc-Old2'] = @{ Count = 2; Bytes = 6 }
        $r = Invoke-Mig -Decisions @{ 'enc-Old' = 'delete'; 'enc-Old2' = 'keep' }
        $r.Ok | Should -BeTrue -Because $r.Message
        @(Get-Calls 'purge' | ForEach-Object { $_[1] }) -join ',' | Should -BeExactly 'pikpak:PC-Private/enc-Old'
        $script:Cloud['pikpak:PC-Mirror/_unconnected/enc-Old2'].Count | Should -Be 2
        @(Get-CloudKeys -Path 'pikpak:PC-Mirror/_unconnected/enc-Old').Count | Should -Be 0
    }

    It 'PC-Private holding a stray file after every step stops the run, and the config is not switched' {
        $script:Cloud['pikpak:PC-Private'] = @{ Count = 1; Bytes = 9; Files = @('enc-stray.txt') }   # a loose file at the top
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('PC-Private (pikpak:PC-Private) still holds 1 file(s), so it was kept. Nothing else was changed; see {0}.' -f $script:Log)
        @(Get-Calls 'purge').Count | Should -Be 0
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
        @($r.Done).Count | Should -Be 3
    }

    It 'the backup file next to a stray file: only the stray file is counted, and the backup is untouched' {
        $script:Cloud['pikpak:PC-Private'] = @{ Count = 2; Bytes = 49; Files = @($script:BackupFile, 'enc-stray.txt') }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('PC-Private (pikpak:PC-Private) still holds 1 file(s), so it was kept. Nothing else was changed; see {0}.' -f $script:Log)
        @(Get-Calls 'purge').Count | Should -Be 0
        $script:Cloud['pikpak:PC-Private'].Files | Should -Be @($script:BackupFile, 'enc-stray.txt')
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
    }

    It 'R15: an empty folder left in PC-Private is removed with rmdirs --leave-root; the run passes and the backup stays' {
        # a move that leaves its (empty) source folder behind
        $script:Cloud['pikpak:PC-Private'] = @{ Count = 1; Bytes = 40; Files = @($script:BackupFile) }
        $script:LeaveEmpty = @('pikpak:PC-Private/enc-Normal')
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        $rm = @(Get-Calls 'rmdirs')
        $rm.Count | Should -Be 1
        $rm[0][1] | Should -BeExactly 'pikpak:PC-Private'
        $rm[0] | Should -Contain '--leave-root'
        @(Get-Calls 'purge').Count | Should -Be 0
        @(Get-CloudKeys -Path 'pikpak:PC-Private') | Should -Be @('pikpak:PC-Private')
        $script:Cloud['pikpak:PC-Private'].Files | Should -Be @($script:BackupFile)
        ((Get-Content -LiteralPath $script:Log) -join "`n") | Should -Match 'migration: rmdirs pikpak:PC-Private --leave-root: exit code 0'
        (Get-RawMirrorConfig -Path $script:CfgPath).Layout | Should -BeExactly 'tree'
    }

    It 'R15: a folder left in PC-Private that holds a file (at any depth) stops the run: no rmdirs, no purge' {
        $script:Cloud['pikpak:PC-Private'] = @{ Count = 1; Bytes = 40; Files = @($script:BackupFile) }
        $script:LeaveFile = @('pikpak:PC-Private/enc-Normal')
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('PC-Private (pikpak:PC-Private) still holds 1 file(s), so it was kept. Nothing else was changed; see {0}.' -f $script:Log)
        @(Get-Calls 'rmdirs').Count | Should -Be 0
        @(Get-Calls 'purge').Count | Should -Be 0
        $script:Cloud['pikpak:PC-Private'].Files | Should -Be @($script:BackupFile)
        $script:Cloud['pikpak:PC-Private/enc-Normal/sub'].Files | Should -Be @('enc-left.txt')
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
    }

    It 'R15: a rmdirs failure stops the run with the exit code, the place and the log' {
        $script:LeaveEmpty = @('pikpak:PC-Private/enc-Normal')
        Mock Invoke-RcloneOutput -ParameterFilter { $Arguments[0] -ceq 'rmdirs' } -MockWith { [pscustomobject]@{ ExitCode = 7; Output = @() } }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('Removing the empty folders left in pikpak:PC-Private failed (rclone exit code 7). Nothing else was changed; see {0}.' -f $script:Log)
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
    }

    It 'an empty PC-Private after every step passes and is not purged' {
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        @(Get-Calls 'purge').Count | Should -Be 0
        @(Get-Calls 'rmdirs').Count | Should -Be 0
        @(Get-Calls 'size' | Where-Object { $_[1] -ceq 'pikpak:PC-Private' }).Count | Should -Be 0
        (Get-RawMirrorConfig -Path $script:CfgPath).Layout | Should -BeExactly 'tree'
    }

    It '-Preview returns the plan and makes no rclone writes' {
        $r = Invoke-Mig -Preview
        $r.Ok | Should -BeTrue
        @($r.Plan.Moves).Count | Should -Be 3
        foreach ($s in @($script:Calls | ForEach-Object { (Get-PlainArgs $_)[0] } | Sort-Object -Unique)) { $s | Should -BeIn @('config', 'lsf', 'lsjson', 'cryptdecode') }
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
        Test-Path -LiteralPath (Join-Path $script:StateDir 'state.json') | Should -BeFalse
    }

    It 'holding present without _holding = delete: Ok = false, nothing moved' {
        $script:Cloud['pikpak:PC-Private/enc-_holding/2026-11-20'] = @{ Count = 1; Bytes = 10 }
        $script:HoldJson = '[{"Path":"2026-11-20/x.txt","ModTime":"2026-11-20T12:00:00Z"}]'
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('Confirm that the deleted encrypted files kept until {0} may be removed.' -f $r.Plan.Holding.Newest.ToString('yyyy-MM-dd'))
        @(Get-Calls 'moveto').Count | Should -Be 0
        @(Get-Calls 'purge').Count | Should -Be 0
    }

    It 'holding with _holding = delete: only the holding folder is purged, before the PC-Private check' {
        $script:Cloud['pikpak:PC-Private/enc-_holding/2026-11-20'] = @{ Count = 1; Bytes = 10 }
        $script:HoldJson = '[{"Path":"2026-11-20/x.txt","ModTime":"2026-11-20T12:00:00Z"}]'
        $r = Invoke-Mig -Decisions @{ '_holding' = 'delete' }
        $r.Ok | Should -BeTrue -Because $r.Message
        $all = @($script:Calls | ForEach-Object { , (Get-PlainArgs $_) })
        $iHold = -1; $iSize = -1
        for ($i = 0; $i -lt $all.Count; $i++) {
            if ($all[$i][0] -ceq 'purge' -and $all[$i][1] -ceq 'pikpak:PC-Private/enc-_holding') { $iHold = $i }
            if ($all[$i][0] -ceq 'lsf' -and $all[$i] -contains '--files-only' -and $all[$i] -contains 'pikpak:PC-Private') { $iSize = $i }
        }
        $iHold | Should -BeGreaterThan -1
        $iSize | Should -BeGreaterThan $iHold
        @(Get-Calls 'purge' | ForEach-Object { $_[1] }) -join ',' | Should -BeExactly 'pikpak:PC-Private/enc-_holding'
        (Get-CloudFileCount -Path 'pikpak:PC-Private') | Should -Be 0
    }

    It 'nested old places (one old place inside another) stop before any move, naming both folders' {
        Write-MigConfig @{
            Pairs = @(
                @{ Name = 'Stuff'; Local = 'C:\Stuff'; Remote = 'Stuff'; Priority = 1 },
                @{ Name = 'Inner'; Local = 'C:\Other\Inner'; Remote = 'Stuff/Inner'; Priority = 2 }
            )
        }
        $script:OriginalConfigText = [IO.File]::ReadAllText($script:CfgPath)
        $script:Cloud['pikpak:PC-Mirror/Stuff'] = @{ Count = 1; Bytes = 1 }
        $script:Cloud['pikpak:PC-Mirror/Stuff/Inner'] = @{ Count = 1; Bytes = 1 }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'Inner is stored inside Stuff in PikPak (pikpak:PC-Mirror/Stuff/Inner is inside pikpak:PC-Mirror/Stuff), so they cannot be moved one at a time. Nothing was moved.'
        @(Get-Calls 'moveto').Count | Should -Be 0
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
    }

    It 'a case-only move goes through a temporary name, both steps verified (case-insensitive PikPak)' {
        Write-MigConfig @{ PrivatePaths = @(); Pairs = @(@{ Name = 'Docs'; Local = 'C:\Users\K\Docs'; Remote = 'c/users/k/docs'; Priority = 1 }) }
        $script:Cloud.Clear()
        $script:Cloud['pikpak:PC-Mirror/c/users/k/docs'] = @{ Count = 2; Bytes = 20 }
        $script:CaseInsensitive = $true
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        $temp = 'pikpak:PC-Mirror/C/Users/K/Docs.pikpak-move-' + (Get-TextHash -Lines @('docs')).Substring(0, 8)
        $mv = @(Get-Calls 'moveto')
        $mv.Count | Should -Be 2
        $mv[0][1] | Should -BeExactly 'pikpak:PC-Mirror/c/users/k/docs'
        $mv[0][2] | Should -BeExactly $temp
        $mv[1][1] | Should -BeExactly $temp
        $mv[1][2] | Should -BeExactly 'pikpak:PC-Mirror/C/Users/K/Docs'
        @($script:Cloud.Keys) -join ',' | Should -BeExactly 'pikpak:PC-Mirror/C/Users/K/Docs'
        @(Get-Calls 'size' | Where-Object { $_[1] -ceq $temp }).Count | Should -Be 1
        @(Get-Calls 'size' | Where-Object { $_[1] -ceq 'pikpak:PC-Mirror/C/Users/K/Docs' }).Count | Should -Be 1
        (Get-RawMirrorConfig -Path $script:CfgPath).Pairs[0].Remote | Should -BeExactly 'C/Users/K/Docs'
    }

    It 'a case-only move interrupted at the temporary name resumes from it' {
        Write-MigConfig @{ PrivatePaths = @(); Pairs = @(@{ Name = 'Docs'; Local = 'C:\Users\K\Docs'; Remote = 'c/users/k/docs'; Priority = 1 }) }
        $temp = 'pikpak:PC-Mirror/C/Users/K/Docs.pikpak-move-' + (Get-TextHash -Lines @('docs')).Substring(0, 8)
        $script:Cloud.Clear()
        $script:Cloud[$temp] = @{ Count = 2; Bytes = 20 }
        $script:CaseInsensitive = $true
        $st = New-MirrorState
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'Docs' = @{ Count = [long]2; Bytes = [long]20 } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        $mv = @(Get-Calls 'moveto')
        $mv.Count | Should -Be 1
        $mv[0][1] | Should -BeExactly $temp
        @($script:Cloud.Keys) -join ',' | Should -BeExactly 'pikpak:PC-Mirror/C/Users/K/Docs'
    }

    It 'a case-only move onto a separate existing folder (case-sensitive PikPak) never merges: it stops naming the place' {
        Write-MigConfig @{ PrivatePaths = @(); Pairs = @(@{ Name = 'Docs'; Local = 'C:\Users\K\Docs'; Remote = 'c/users/k/docs'; Priority = 1 }) }
        $script:OriginalConfigText = [IO.File]::ReadAllText($script:CfgPath)
        $script:Cloud.Clear()
        $script:Cloud['pikpak:PC-Mirror/c/users/k/docs'] = @{ Count = 2; Bytes = 20 }
        $script:Cloud['pikpak:PC-Mirror/C/Users/K/Docs'] = @{ Count = 7; Bytes = 70 }
        $temp = 'pikpak:PC-Mirror/C/Users/K/Docs.pikpak-move-' + (Get-TextHash -Lines @('docs')).Substring(0, 8)
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('PikPak already has a folder at pikpak:PC-Mirror/C/Users/K/Docs; nothing was replaced. Docs is kept at {0} for now. Remove or rename the folder at pikpak:PC-Mirror/C/Users/K/Docs in PikPak, then try again.' -f $temp)
        $script:Merged | Should -BeFalse
        $script:Cloud['pikpak:PC-Mirror/C/Users/K/Docs'].Count | Should -Be 7
        $script:Cloud[$temp].Count | Should -Be 2
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
    }

    It 'Layout = tree already: Already done, no rclone call' {
        Write-MigConfig @{ Layout = 'tree'; Pairs = @(@{ Name = 'Documents'; Local = 'C:\Users\K\OneDrive\Documents'; Remote = 'C/Users/K/OneDrive/Documents'; Priority = 1 }) }
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue
        $r.Message | Should -BeExactly 'Already done.'
        $script:Calls.Count | Should -Be 0
    }

    It 'R3: interrupted between the config save and the state cleanup, the next run removes the leftover Migration' {
        $null = Invoke-Mig
        $done = Get-MirrorState -StateDir $script:StateDir
        $done.Migration | Should -BeNullOrEmpty
        # The state as the interruption leaves it: the marks are written, Migration is still there.
        $done.Migration = @{ Done = [string[]]@('private:Normal', 'private:PrivateMock', 'Documents'); Measured = @{} }
        Save-MirrorState -StateDir $script:StateDir -State $done
        $identity = $done.Pairs['Documents'].Identity
        $script:Calls.Clear()
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue
        $r.Message | Should -BeExactly 'Already done.'
        $script:Calls.Count | Should -Be 0
        $after = Get-MirrorState -StateDir $script:StateDir
        $after.Migration | Should -BeNullOrEmpty
        $after.Pairs['Documents'].ResyncPending | Should -BeTrue
        $after.Pairs['Documents'].Identity | Should -BeExactly $identity
    }

    It 'R3: the state marks are written before the config is saved; a failed save stops, and the re-run completes cleanly' {
        $script:OrigSave = ${function:Save-MirrorConfig}
        $script:FailSave = $true
        Mock Save-MirrorConfig {
            if ($script:FailSave) { return @('the disk is full') }
            & $script:OrigSave -Path $Path -Config $Config
        }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeLike '*the disk is full*'
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
        $mid = Get-MirrorState -StateDir $script:StateDir
        $mid.Migration | Should -Not -BeNullOrEmpty
        @($mid.Migration.Done).Count | Should -Be 3
        $mid.Pairs['Documents'].ResyncPending | Should -BeTrue
        $mid.Pairs['private:Normal'].Identity | Should -Not -BeNullOrEmpty
        (Get-CloudFileCount -Path 'pikpak:PC-Private') | Should -Be 0

        $script:FailSave = $false
        $script:Calls.Clear()
        $r2 = Invoke-Mig
        $r2.Ok | Should -BeTrue -Because $r2.Message
        @(Get-Calls 'moveto').Count | Should -Be 0
        @(Get-Calls 'purge').Count | Should -Be 0
        (Get-RawMirrorConfig -Path $script:CfgPath).Layout | Should -BeExactly 'tree'
        $end = Get-MirrorState -StateDir $script:StateDir
        $end.Migration | Should -BeNullOrEmpty
        $end.Pairs['Documents'].ResyncPending | Should -BeTrue
    }

    It 'turns a planner failure into Ok = false with a plain message (no throw)' {
        Mock Get-MigrationPlan { throw 'migration-crypt-failed: rclone cryptdecode exited with code 1' }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'The encrypted folder names could not be worked out, so nothing was moved: rclone cryptdecode exited with code 1'
        @(Get-Calls 'moveto').Count | Should -Be 0
    }

    It 'fix 1: a new place inside another move''s old place stops before any move, naming both folders' {
        Write-MigConfig @{
            PrivatePaths = @()
            Pairs = @(
                @{ Name = 'Docs'; Local = 'C:\Docs'; Remote = 'Docs'; Priority = 1 },
                @{ Name = 'Backup'; Local = 'E:\Backup'; Remote = 'C'; Priority = 2 }
            )
        }
        $script:OriginalConfigText = [IO.File]::ReadAllText($script:CfgPath)
        $script:Cloud.Clear()
        $script:Cloud['pikpak:PC-Mirror/Docs'] = @{ Count = 1; Bytes = 1 }
        $script:Cloud['pikpak:PC-Mirror/C'] = @{ Count = 2; Bytes = 2 }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'The new place of Docs (pikpak:PC-Mirror/C/Docs) overlaps the old place of Backup (pikpak:PC-Mirror/C) in PikPak, so they cannot be moved one at a time. Nothing was moved.'
        $script:Calls | ForEach-Object { (Get-PlainArgs $_)[0] } | Should -Not -Contain 'moveto'
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
        Test-Path -LiteralPath (Join-Path $script:StateDir 'state.json') | Should -BeFalse
        # The preview refuses too (the check comes before it).
        (Invoke-Mig -Preview).Ok | Should -BeFalse
    }

    It 'fix 1: a new place above another move''s old place (or equal to it, ignoring case) stops too' {
        Write-MigConfig @{
            PrivatePaths = @()
            Pairs = @(
                @{ Name = 'Docs'; Local = 'C:\Docs'; Remote = 'Old/Docs'; Priority = 1 },
                @{ Name = 'Sub'; Local = 'E:\Sub'; Remote = 'c/docs/Sub'; Priority = 2 }
            )
        }
        $script:Cloud.Clear()
        $script:Cloud['pikpak:PC-Mirror/Old/Docs'] = @{ Count = 1; Bytes = 1 }
        $script:Cloud['pikpak:PC-Mirror/c/docs/Sub'] = @{ Count = 1; Bytes = 1 }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'The new place of Docs (pikpak:PC-Mirror/C/Docs) overlaps the old place of Sub (pikpak:PC-Mirror/c/docs/Sub) in PikPak, so they cannot be moved one at a time. Nothing was moved.'
        @(Get-Calls 'moveto').Count | Should -Be 0
    }

    It 'fix 1: an unconnected folder''s move to _unconnected is checked as well' {
        Write-MigConfig @{ Pairs = @(@{ Name = 'Odd'; Local = 'C:\Odd'; Remote = '_unconnected'; Priority = 1 }) }
        $script:Cloud['pikpak:PC-Mirror/_unconnected'] = @{ Count = 1; Bytes = 1 }
        $script:Cloud['pikpak:PC-Private/enc-Old'] = @{ Count = 1; Bytes = 5 }
        $r = Invoke-Mig -Decisions @{ 'enc-Old' = 'keep' }
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'The new place of Old (pikpak:PC-Mirror/_unconnected/enc-Old) overlaps the old place of Odd (pikpak:PC-Mirror/_unconnected) in PikPak, so they cannot be moved one at a time. Nothing was moved.'
        @(Get-Calls 'moveto').Count | Should -Be 0
    }

    It 'fix 2 (R6): -Preview returns Ok and the plan before the decisions are checked' {
        $script:Cloud['pikpak:PC-Private/enc-Old'] = @{ Count = 1; Bytes = 5 }
        $script:Cloud['pikpak:PC-Private/enc-_holding/2026-11-20'] = @{ Count = 1; Bytes = 10 }
        $script:HoldJson = '[{"Path":"2026-11-20/x.txt","ModTime":"2026-11-20T12:00:00Z"}]'
        $r = Invoke-Mig -Preview
        $r.Ok | Should -BeTrue
        $r.Message | Should -BeExactly '3 folder(s) to move.'
        $r.Plan.Unconnected[0].Name | Should -BeExactly 'Old'
        $r.Plan.Holding | Should -Not -BeNullOrEmpty
        foreach ($s in @($script:Calls | ForEach-Object { (Get-PlainArgs $_)[0] } | Sort-Object -Unique)) { $s | Should -BeIn @('config', 'lsf', 'lsjson', 'cryptdecode') }
        Test-Path -LiteralPath (Join-Path $script:StateDir 'state.json') | Should -BeFalse
    }

    It 'fix 2 (R6): -Preview still refuses on a failed key check' {
        $script:Hidden = @('enc-Normal')
        $r = Invoke-Mig -Preview
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly $script:KeyMessage
    }

    It 'fix 3 (R7): a folder never synced that is at neither place has nothing to move and counts as done' {
        $st = New-MirrorState
        $st.Pairs['private:Normal'] = @{ Seeded = $false }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $script:Cloud.Remove('pikpak:PC-Private/enc-Normal')
        $script:Cloud.Remove('pikpak:PC-Mirror/C-Users/OneDrive/Documents'); $script:Cloud.Remove('pikpak:PC-Mirror/C-Users/OneDrive/Documents/Sub')
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        @($r.Done | Sort-Object) -join ',' | Should -BeExactly 'Documents,private:Normal,private:PrivateMock'
        @(Get-Calls 'moveto').Count | Should -Be 1
        $state = Get-MirrorState -StateDir $script:StateDir
        $state.Pairs['private:Normal'].ResyncPending | Should -BeTrue
        $state.Pairs['Documents'].ResyncPending | Should -BeTrue
        (Get-RawMirrorConfig -Path $script:CfgPath).Layout | Should -BeExactly 'tree'
    }

    It 'fix 4 (R8): a keep move saves its size and where it went before moving' {
        $script:Cloud['pikpak:PC-Private/enc-Old'] = @{ Count = 1; Bytes = 5 }
        $script:LoseOn = 'pikpak:PC-Mirror/_unconnected/enc-Old'
        $r = Invoke-Mig -Decisions @{ 'enc-Old' = 'keep' }
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeLike 'Old was moved but its size does not match*'
        $saved = (Get-MirrorState -StateDir $script:StateDir).Migration.Measured['unconnected:enc-Old']
        $saved.Count | Should -Be 1
        $saved.Bytes | Should -Be 5
        $saved.Name | Should -BeExactly 'Old'
        $saved.To | Should -BeExactly 'pikpak:PC-Mirror/_unconnected/enc-Old'
        $saved.ToMeasure | Should -BeExactly "private,remote='pikpak:PC-Mirror/_unconnected':Old"
    }

    It 'fix 4 (R8): an interrupted keep (no longer listed in PC-Private) is verified on resume: whole -> done, short -> stop' {
        $st = New-MirrorState
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'unconnected:enc-Old' = @{ Count = [long]1; Bytes = [long]5; Name = 'Old'; To = 'pikpak:PC-Mirror/_unconnected/enc-Old'; ToMeasure = "private,remote='pikpak:PC-Mirror/_unconnected':Old" } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $script:Cloud['pikpak:PC-Mirror/_unconnected/enc-Old'] = @{ Count = 0; Bytes = 0 }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('Old was moved but its size does not match (before: 1 files, 5 bytes; after: 0 files, 0 bytes). Nothing else was changed; see {0}.' -f $script:Log)
        @(Get-Calls 'purge').Count | Should -Be 0
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText

        $script:Cloud['pikpak:PC-Mirror/_unconnected/enc-Old'] = @{ Count = 1; Bytes = 5 }
        $script:Calls.Clear()
        $r2 = Invoke-Mig
        $r2.Ok | Should -BeTrue -Because $r2.Message
        @(Get-Calls 'size' | Where-Object { $_[1] -ceq "private,remote='pikpak:PC-Mirror/_unconnected':Old" }).Count | Should -Be 1
        (Get-MirrorState -StateDir $script:StateDir).Migration | Should -BeNullOrEmpty
    }

    It 'fix 5: an interrupted move with both places holding files gets its own message (no remove-or-rename advice)' {
        $st = New-MirrorState
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'private:Normal' = @{ Count = [long]4; Bytes = [long]400 } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $script:Cloud['pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'] = @{ Count = 2; Bytes = 200 }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('An earlier move of Normal was interrupted; both pikpak:PC-Private/enc-Normal and pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal hold files. Nothing was changed; see {0}.' -f $script:Log)
        @(Get-Calls 'moveto').Count | Should -Be 0
    }

    It 'fix 6: a case-only move resumed at the temporary name stops when the temp does not match the saved size' {
        Write-MigConfig @{ PrivatePaths = @(); Pairs = @(@{ Name = 'Docs'; Local = 'C:\Users\K\Docs'; Remote = 'c/users/k/docs'; Priority = 1 }) }
        $temp = 'pikpak:PC-Mirror/C/Users/K/Docs.pikpak-move-' + (Get-TextHash -Lines @('docs')).Substring(0, 8)
        $script:Cloud.Clear()
        $script:Cloud[$temp] = @{ Count = 1; Bytes = 10 }
        $script:CaseInsensitive = $true
        $st = New-MirrorState
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'Docs' = @{ Count = [long]2; Bytes = [long]20 } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('Docs was moved but its size does not match (before: 2 files, 20 bytes; after: 1 files, 10 bytes). Nothing else was changed; see {0}.' -f $script:Log)
        @(Get-Calls 'moveto').Count | Should -Be 0
        $script:Cloud[$temp].Count | Should -Be 1
    }

    It 'final review 1: a started move (size saved) with both places missing and never Seeded stops as missing, nothing marked done' {
        $st = New-MirrorState
        $st.Pairs['private:Normal'] = @{ Seeded = $false }
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'private:Normal' = @{ Count = [long]4; Bytes = [long]400 } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $script:Cloud.Remove('pikpak:PC-Private/enc-Normal')
        $script:Cloud['pikpak:PC-Private/enc-Other'] = @{ Count = 0; Bytes = 0 }   # keeps the key check's counts equal
        $r = Invoke-Mig -Decisions @{ 'enc-Other' = 'keep' }
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'Normal is missing in PikPak (pikpak:PC-Private/enc-Normal).'
        @($r.Done) -contains 'private:Normal' | Should -BeFalse
        @((Get-MirrorState -StateDir $script:StateDir).Migration.Done) -contains 'private:Normal' | Should -BeFalse
        @(Get-Calls 'purge').Count | Should -Be 0
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
    }

    It 'final review 1: the same for a case-only move (size saved, nothing at either place, never Seeded)' {
        Write-MigConfig @{ PrivatePaths = @(); Pairs = @(@{ Name = 'Docs'; Local = 'C:\Users\K\Docs'; Remote = 'c/users/k/docs'; Priority = 1 }) }
        $script:OriginalConfigText = [IO.File]::ReadAllText($script:CfgPath)
        $script:Cloud.Clear()
        $script:CaseInsensitive = $true
        $st = New-MirrorState
        $st.Pairs['Docs'] = @{ Seeded = $false }
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'Docs' = @{ Count = [long]2; Bytes = [long]20 } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly 'Docs is missing in PikPak (pikpak:PC-Mirror/c/users/k/docs).'
        @($r.Done).Count | Should -Be 0
        @((Get-MirrorState -StateDir $script:StateDir).Migration.Done).Count | Should -Be 0
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
    }

    It 'final review 2: a PC-Private with stray files names the file count, the place and the log' {
        $script:Cloud['pikpak:PC-Private'] = @{ Count = 3; Bytes = 9 }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('PC-Private (pikpak:PC-Private) still holds 3 file(s), so it was kept. Nothing else was changed; see {0}.' -f $script:Log)
    }

    It 'R14: an interrupted move that left an empty old folder and a matching new place counts as done (the empty folder is not moved; rmdirs then clears it)' {
        $st = New-MirrorState
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'private:Normal' = @{ Count = [long]4; Bytes = [long]400 } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $script:Cloud['pikpak:PC-Private/enc-Normal'] = @{ Count = 0; Bytes = 0 }   # the empty source directory rclone kept
        $script:Cloud['pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'] = @{ Count = 4; Bytes = 400 }
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        @($r.Done) -contains 'private:Normal' | Should -BeTrue
        @(Get-Calls 'moveto' | Where-Object { $_[1] -ceq 'pikpak:PC-Private/enc-Normal' }).Count | Should -Be 0
        @(Get-Calls 'purge').Count | Should -Be 0
        @(Get-Calls 'rmdirs').Count | Should -Be 1
        $script:Cloud.ContainsKey('pikpak:PC-Private/enc-Normal') | Should -BeFalse
        $script:Cloud['pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'].Count | Should -Be 4
        (Get-RawMirrorConfig -Path $script:CfgPath).Layout | Should -BeExactly 'tree'
    }

    It 'R14: an empty old folder with a new place that does not match the saved size stops with the size-mismatch message' {
        $st = New-MirrorState
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'private:Normal' = @{ Count = [long]4; Bytes = [long]400 } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $script:Cloud['pikpak:PC-Private/enc-Normal'] = @{ Count = 0; Bytes = 0 }
        $script:Cloud['pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal'] = @{ Count = 3; Bytes = 390 }
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('Normal was moved but its size does not match (before: 4 files, 400 bytes; after: 3 files, 390 bytes). Nothing else was changed; see {0}.' -f $script:Log)
        @($r.Done) -contains 'private:Normal' | Should -BeFalse
        [IO.File]::ReadAllText($script:CfgPath) | Should -BeExactly $script:OriginalConfigText
    }

    It 'R14: a case-only move resumed at the temporary name with an empty old folder left behind continues from the temporary name' {
        Write-MigConfig @{ PrivatePaths = @(); Pairs = @(@{ Name = 'Docs'; Local = 'C:\Users\K\Docs'; Remote = 'c/users/k/docs'; Priority = 1 }) }
        $temp = 'pikpak:PC-Mirror/C/Users/K/Docs.pikpak-move-' + (Get-TextHash -Lines @('docs')).Substring(0, 8)
        $script:Cloud.Clear()
        $script:Cloud['pikpak:PC-Mirror/c/users/k/docs'] = @{ Count = 0; Bytes = 0 }
        $script:Cloud[$temp] = @{ Count = 2; Bytes = 20 }
        $st = New-MirrorState
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'Docs' = @{ Count = [long]2; Bytes = [long]20 } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $r = Invoke-Mig
        $r.Ok | Should -BeTrue -Because $r.Message
        $mv = @(Get-Calls 'moveto')
        $mv.Count | Should -Be 1
        $mv[0][1] | Should -BeExactly $temp
        $mv[0][2] | Should -BeExactly 'pikpak:PC-Mirror/C/Users/K/Docs'
    }

    It 'R14: a case-only move with an empty old folder and a temporary place that does not match stops with the size-mismatch message' {
        Write-MigConfig @{ PrivatePaths = @(); Pairs = @(@{ Name = 'Docs'; Local = 'C:\Users\K\Docs'; Remote = 'c/users/k/docs'; Priority = 1 }) }
        $temp = 'pikpak:PC-Mirror/C/Users/K/Docs.pikpak-move-' + (Get-TextHash -Lines @('docs')).Substring(0, 8)
        $script:Cloud.Clear()
        $script:Cloud['pikpak:PC-Mirror/c/users/k/docs'] = @{ Count = 0; Bytes = 0 }
        $script:Cloud[$temp] = @{ Count = 1; Bytes = 10 }
        $st = New-MirrorState
        $st.Migration = @{ Done = [string[]]@(); Measured = @{ 'Docs' = @{ Count = [long]2; Bytes = [long]20 } } }
        Save-MirrorState -StateDir $script:StateDir -State $st
        $r = Invoke-Mig
        $r.Ok | Should -BeFalse
        $r.Message | Should -BeExactly ('Docs was moved but its size does not match (before: 2 files, 20 bytes; after: 1 files, 10 bytes). Nothing else was changed; see {0}.' -f $script:Log)
        @(Get-Calls 'moveto').Count | Should -Be 0
    }

    It 'fix 7: a crypt remote based at the top of the remote is refused before anything is moved or purged' {
        foreach ($b in @('pikpak:', 'pikpak:/', 'pikpak: ')) {
            $script:ShowBase = $b
            $script:Calls.Clear()
            $r = Invoke-Mig
            $r.Ok | Should -BeFalse -Because $b
            $r.Message | Should -BeExactly "Your encrypted remote 'private' sits at the top of pikpak: instead of in a folder, so it cannot be moved or removed safely. Nothing was moved."
            @(Get-Calls 'moveto').Count | Should -Be 0
            @(Get-Calls 'purge').Count | Should -Be 0
            @(Get-Calls 'size').Count | Should -Be 0
        }
    }
}
