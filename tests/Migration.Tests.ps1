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
