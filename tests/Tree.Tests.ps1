BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')

    $script:cfg = @{
        Pairs        = @(
            @{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent'; Priority = 1 },
            @{ Name = 'B'; Local = 'D:\Parent\E\B'; Remote = 'D/Parent/E/B'; Priority = 1 }
        )
        PrivatePaths = @(
            @{ Name = 'E'; Path = 'D:\Parent\E' },
            @{ Name = 'S'; Path = 'd:\parent\e\b\s\'; Stopped = $true }
        )
    }
}

Describe 'Tree model' {
    It 'finds the nearest enclosing entry' {
        $b = @(Get-TreeEntries -Config $cfg | Where-Object { $_.Entry.Name -eq 'B' })[0]
        $b.Parent.Entry.Name | Should -Be 'E'
    }
    It 'has no parent for a top-level entry' {
        $p = @(Get-TreeEntries -Config $cfg | Where-Object { $_.Entry.Name -eq 'P' })[0]
        $p.Parent | Should -BeNullOrEmpty
    }
    It 'emits both lists with kind, local path and key' {
        $all = @(Get-TreeEntries -Config $cfg)
        $all.Count | Should -Be 4
        $s = @($all | Where-Object { $_.Entry.Name -eq 'S' })[0]
        $s.Kind | Should -Be 'private'
        $s.Local | Should -Be 'd:\parent\e\b\s'
        $s.Key | Should -Be 'd:\parent\e\b\s\'
        $s.Parent.Entry.Name | Should -Be 'B'
        @($all | Where-Object { $_.Entry.Name -eq 'P' })[0].Kind | Should -Be 'pair'
    }
    It 'inherits Stopped from an ancestor' {
        $c = $cfg.Clone(); $c.Pairs = @(@{Name='P';Local='D:\Parent';Remote='D/Parent';Priority=1;Stopped=$true}) + @($cfg.Pairs[1])
        @(Get-TreeEntries -Config $c | Where-Object { $_.Entry.Name -eq 'B' })[0].Stopped | Should -BeTrue
    }
    It 'does not stop an ancestor because a descendant is stopped' {
        @(Get-TreeEntries -Config $cfg | Where-Object { $_.Entry.Name -eq 'B' })[0].Stopped | Should -BeFalse
        @(Get-TreeEntries -Config $cfg | Where-Object { $_.Entry.Name -eq 'S' })[0].Stopped | Should -BeTrue
    }
    It 'inherits Paused from an ancestor, absent means false' {
        $c = $cfg.Clone(); $c.PrivatePaths = @(@{Name='E';Path='D:\Parent\E';Paused=$true}) + @($cfg.PrivatePaths[1])
        $all = @(Get-TreeEntries -Config $c)
        @($all | Where-Object { $_.Entry.Name -eq 'B' })[0].Paused | Should -BeTrue
        @($all | Where-Object { $_.Entry.Name -eq 'P' })[0].Paused | Should -BeFalse
    }
    It 'copes with a config that has no lists' {
        @(Get-TreeEntries -Config @{}).Count | Should -Be 0
    }
    It 'kind of a plain dir inside an encrypted folder inside a plain folder' {
        Get-DirectoryKind -Config $cfg -Path 'D:\Parent\E\x' | Should -Be 'private'
        Get-DirectoryKind -Config $cfg -Path 'D:\Parent\E\B\y' | Should -Be 'pair'
        Get-DirectoryKind -Config $cfg -Path 'C:\Elsewhere' | Should -Be 'pair'
    }
    It 'kind ignores case and trailing backslash, and a sibling prefix does not match' {
        Get-DirectoryKind -Config $cfg -Path 'd:\PARENT\e\' | Should -Be 'private'
        Get-DirectoryKind -Config $cfg -Path 'D:\Parent\Extra' | Should -Be 'pair'
    }
    It 'plain place' { Get-PlainPlace -Path 'H:\NewFolder\New folder\' | Should -Be 'H/NewFolder/New folder' }
    It 'plain place of a drive root' { Get-PlainPlace -Path 'H:\' | Should -Be 'H' }
    It 'segments are encrypted exactly where the directory is encrypted' {
        $s = @(Get-PlaceSegments -Config $cfg -Path 'D:\Parent\E\B')
        ($s | ForEach-Object { '{0}:{1}' -f $_.Name, $_.Encrypted }) -join ' ' |
            Should -Be 'D:False Parent:False E:True B:False'
    }
    It 'handles names with quotes, brackets, braces, spaces and diacritics' {
        $parent = 'D:\Caf' + [char]0xE9 + ' [x]\it''s {1}'
        $child = $parent + '\se-cret [y]'
        $c = @{
            Pairs        = @(@{ Name = 'Odd'; Local = $parent; Remote = 'x'; Priority = 1 })
            PrivatePaths = @(@{ Name = 'Sec'; Path = $child })
        }
        $sec = @(Get-TreeEntries -Config $c | Where-Object { $_.Entry.Name -eq 'Sec' })[0]
        $sec.Parent.Entry.Name | Should -Be 'Odd'
        Get-DirectoryKind -Config $c -Path ($child + '\inner') | Should -Be 'private'
        Get-DirectoryKind -Config $c -Path ($parent + '\other') | Should -Be 'pair'
        Get-PlainPlace -Path $child | Should -Be ('D/Caf' + [char]0xE9 + ' [x]/it''s {1}/se-cret [y]')
        $s = @(Get-PlaceSegments -Config $c -Path $child)
        ($s | ForEach-Object { '{0}={1}' -f $_.Name, $_.Encrypted }) -join '|' |
            Should -Be ('D=False|Caf' + [char]0xE9 + ' [x]=False|it''s {1}=False|se-cret [y]=True')
    }
    It 'a drive-root path has the drive as its only segment' {
        $s = @(Get-PlaceSegments -Config $cfg -Path 'D:\')
        $s.Count | Should -Be 1
        $s[0].Encrypted | Should -BeFalse
    }
}

Describe 'Tree encrypted names' {
    It 'parses rclone cryptdecode --reverse output and caches it' {
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("E `t gfrb4ecf4n937h7jpge2o9evhk") } }
        $script:TreeCryptCache = @{}
        (ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('E'))['E'] | Should -Be 'gfrb4ecf4n937h7jpge2o9evhk'
        $null = ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('E')
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'cryptdecode' -and $Arguments[1] -eq '--reverse' -and $Arguments[2] -eq 'private:' }
    }
    It 'throws crypt-names-failed on an rclone error' {
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = @() } }
        $script:TreeCryptCache = @{}
        { ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('X') } | Should -Throw 'crypt-names-failed*'
        $script:TreeCryptCache.Count | Should -Be 0
    }
    It 'throws crypt-names-failed when a name is missing from the output' {
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("A `t aaa") } }
        $script:TreeCryptCache = @{}
        { ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('A', 'B') } | Should -Throw 'crypt-names-failed*'
        $script:TreeCryptCache.Count | Should -Be 0
    }
    It 'asks rclone only for names that are not cached, and keeps names with spaces and diacritics' {
        $name = 'Caf' + [char]0xE9 + ' [x] it''s'
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("$name `t zzz") } }
        $script:TreeCryptCache = New-OrdinalTable
        $script:TreeCryptCache['private' + "`t" + 'A'] = 'aaa'
        $r = ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('A', $name)
        $r['A'] | Should -Be 'aaa'
        $r[$name] | Should -Be 'zzz'
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments -contains $name -and $Arguments -notcontains 'A' }
    }
    It 'ConvertTo-EncryptedNames keeps a leading and a trailing space' {
        # rclone prints '<name> <TAB> <encrypted>': one space each side of the tab
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @(" Lead `t encLead","Trail  `t encTrail") } }
        $script:TreeCryptCache = New-OrdinalTable
        $r = ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @(' Lead', 'Trail ')
        $r[' Lead'] | Should -BeExactly 'encLead'
        $r['Trail '] | Should -BeExactly 'encTrail'
        $r.Count | Should -Be 2
    }
    It 'returns an empty table for no names without calling rclone' {
        Mock Invoke-RcloneOutput { throw 'must not be called' }
        $script:TreeCryptCache = @{}
        (ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @()).Count | Should -Be 0
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
    }
    It 'keeps names that differ only in case apart (rclone crypt is case-sensitive)' {
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("Foo `t upper111", "foo `t lower222") } }
        $script:TreeCryptCache = @{}
        $r = ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('Foo', 'foo')
        $r['Foo'] | Should -BeExactly 'upper111'
        $r['foo'] | Should -BeExactly 'lower222'
        $r.Count | Should -Be 2
        # served from the cache the second time, still apart
        $r2 = ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('foo', 'Foo')
        $r2['Foo'] | Should -BeExactly 'upper111'
        $r2['foo'] | Should -BeExactly 'lower222'
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments -ccontains 'Foo' -and $Arguments -ccontains 'foo' }
    }
}

Describe 'Tree places and regions' {
    BeforeAll {
        $script:pcfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            Pairs = @(
                @{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent'; Priority = 1 },
                @{ Name = 'B'; Local = 'D:\Parent\E\B'; Remote = 'D/Parent/E/B'; Priority = 1 },
                @{ Name = 'Q'; Local = 'D:\Parent\Q'; Remote = 'D/Parent/Q'; Priority = 1; Stopped = $true }
            )
            PrivatePaths = @(
                @{ Name = 'E'; Path = 'D:\Parent\E' },
                @{ Name = 'T'; Path = 'D:\Top' }
            )
        }
    }
    BeforeEach {
        $script:TreeCryptCache = @{}
        Mock Invoke-RcloneOutput {
            $i = [array]::IndexOf($Arguments, '--')
            $names = @($Arguments | Select-Object -Skip ($i + 1))
            [pscustomobject]@{ ExitCode = 0; Output = @($names | ForEach-Object { "$_ `t enc-$_" }) }
        }
        $cfg = $script:pcfg
    }

    It 'places a plain folder inside an encrypted one' {
        (@(Get-SyncFolders -Config $cfg) | Where-Object Name -eq 'B').RemotePath | Should -Be 'pikpak:PC-Mirror/D/Parent/enc-E/B'
    }
    It 'places an encrypted folder through the overridden crypt remote' {
        (@(Get-SyncFolders -Config $cfg) | Where-Object Name -eq 'E').RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D/Parent':E"
    }
    It 'places an encrypted folder at a drive root' {
        (@(Get-SyncFolders -Config $cfg) | Where-Object Name -eq 'T').RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D':Top"
    }
    It 'regions: P excludes E on both sides and the stopped Q; E excludes B' {
        $r = @(Get-SyncRegions -Config $cfg)
        # T: top-level private (TopPriority 0). P, E, B share top-level P (Priority 1): then depth 0, 1, 2.
        ($r | ForEach-Object Name) -join ',' | Should -Be 'T,P,E,B'
        $p = $r | Where-Object Name -eq 'P'
        ($p.Excludes | ForEach-Object { '{0}|{1}' -f $_.PcRel, $_.EncLeaf }) -join ';' | Should -Be 'E|enc-E;Q|'
        # Encrypted: the excluded entry is private (E), not the stopped plain Q
        ($p.Excludes | ForEach-Object { '{0}={1}' -f $_.PcRel, $_.Encrypted }) -join ';' | Should -Be 'E=True;Q=False'
        (($r | Where-Object Name -eq 'E').Excludes | ForEach-Object PcRel) -join ';' | Should -Be 'B'
    }
    It 'flags a folder inside an encrypted folder (InEncrypted), not one whose own folder is encrypted' {
        $c = $cfg.Clone()
        $c.PrivatePaths = @($cfg.PrivatePaths) + @(@{ Name = 'N2'; Path = 'D:\Parent\E\N2' })
        $f = @(Get-SyncFolders -Config $c)
        ($f | Where-Object Name -eq 'B').InEncrypted | Should -BeTrue
        ($f | Where-Object Name -eq 'N2').InEncrypted | Should -BeTrue
        ($f | Where-Object Name -eq 'P').InEncrypted | Should -BeFalse
        ($f | Where-Object Name -eq 'E').InEncrypted | Should -BeFalse
        ($f | Where-Object Name -eq 'T').InEncrypted | Should -BeFalse
        (@(Get-SyncRegions -Config $c) | Where-Object Name -eq 'B').InEncrypted | Should -BeTrue
    }
    It 'a same-kind nested folder is not its own region' {
        $c = $cfg.Clone(); $c.Pairs = @($cfg.Pairs) + @(@{ Name = 'N'; Local = 'D:\Parent\N'; Remote = 'D/Parent/N'; Priority = 1 })
        @(Get-SyncRegions -Config $c | Where-Object Name -eq 'N').Count | Should -Be 0
    }
    It 'keeps owned same-kind regions disjoint at each depth' {
        $c = $cfg.Clone()
        $c.Pairs = @($cfg.Pairs) + @(
            @{ Name = 'N'; Local = 'D:\Parent\N'; Priority = 1; OwnRegion = $true },
            @{ Name = 'Deep'; Local = 'D:\Parent\N\Deep'; Priority = 1; OwnRegion = $true }
        )
        $regions = @(Get-SyncRegions -Config $c)
        ($regions.Name | Sort-Object) -join ',' | Should -Be 'B,Deep,E,N,P,T'
        (($regions | Where-Object Name -eq 'P').Excludes.PcRel) -join ',' | Should -Be 'E,N,Q'
        (($regions | Where-Object Name -eq 'N').Excludes.PcRel) -join ',' | Should -Be 'Deep'
    }
    It 'quotes an apostrophe in the base' {
        $c = @{ Remote='pikpak'; PrivateRemote='private'; MirrorRoot='PC-Mirror'; Pairs=@(); PrivatePaths=@(@{Name='A';Path="D:\Bob's\A"}) }
        (@(Get-SyncFolders -Config $c))[0].RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D/Bob''s':A"
    }
    It 'marks a region CryptError when names cannot be fetched' {
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = @() } }
        $script:TreeCryptCache = @{}
        (@(Get-SyncRegions -Config $cfg) | Where-Object Name -eq 'P').CryptError | Should -BeLike 'crypt-names-failed*'
    }

    It 'lists every folder without throwing when names cannot be fetched' {
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = @() } }
        $f = @(Get-SyncFolders -Config $cfg)
        $f.Count | Should -Be 5
        $b = $f | Where-Object Name -eq 'B'
        $b.RemotePath | Should -BeNullOrEmpty
        $b.CryptError | Should -BeLike 'crypt-names-failed*'
        ($f | Where-Object Name -eq 'E').RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D/Parent':E"
        ($f | Where-Object Name -eq 'P').CryptError | Should -BeNullOrEmpty
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly
    }
    It 'fetches encrypted names in one batch, and none when no segment needs one' {
        $null = @(Get-SyncRegions -Config $cfg)
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly
        $script:TreeCryptCache = @{}
        $c = @{ Remote='pikpak'; PrivateRemote='private'; MirrorRoot='PC-Mirror'; Pairs=@(@{Name='P';Local='D:\Parent';Remote='x';Priority=1}); PrivatePaths=@(@{Name='T';Path='D:\Top'}) }
        $null = @(Get-SyncRegions -Config $c)
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly
    }
    It 'places a same-kind nested encrypted folder under its region root' {
        $c = $cfg.Clone(); $c.PrivatePaths = @($cfg.PrivatePaths) + @(@{ Name = 'S'; Path = 'D:\Parent\E\x\S' })
        $s = @(Get-SyncFolders -Config $c) | Where-Object Name -eq 'S'
        $s.RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D/Parent':E/x/S"
        $s.Depth | Should -Be 2
        Should -Invoke Invoke-RcloneOutput -Times 0 -ParameterFilter { $Arguments -contains 'x' -or $Arguments -contains 'S' }
    }
    It 'places an encrypted folder inside a plain folder inside an encrypted one' {
        $c = $cfg.Clone(); $c.PrivatePaths = @($cfg.PrivatePaths) + @(@{ Name = 'Z'; Path = 'D:\Parent\E\B\Z' })
        (@(Get-SyncFolders -Config $c) | Where-Object Name -eq 'Z').RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D/Parent/enc-E/B':Z"
    }
    It 'places a private folder inside a plain folder inside a private folder inside a plain folder' {
        # private Z in pair B in private E in pair P: Z's base holds enc(E) (encrypted) and B (plain), never enc(B)
        $c = $cfg.Clone(); $c.PrivatePaths = @($cfg.PrivatePaths) + @(@{ Name = 'Z'; Path = 'D:\Parent\E\B\Z' })
        @(Test-MirrorConfig -Config @{
                Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
                LocalHolding = 'C:\hold'; StateDir = 'C:\State'; DailyBudgetGB = 8; MonthlyBudgetGB = 250; HoldingDays = 30
                Pairs = $c.Pairs; PrivatePaths = $c.PrivatePaths }).Count | Should -Be 0
        $f = @(Get-SyncFolders -Config $c)
        $z = $f | Where-Object Name -eq 'Z'
        $z.RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D/Parent/enc-E/B':Z"
        $z.RemotePath | Should -Not -BeLike '*enc-B*'
        $z.Depth | Should -Be 3
        $z.TopPriority | Should -Be 1
        $null = @(Get-SyncRegions -Config $c)
        (($f | Where-Object Name -eq 'B').RemotePath) | Should -Be 'pikpak:PC-Mirror/D/Parent/enc-E/B'
        $z.CryptError | Should -BeNullOrEmpty
    }
    It 'a private folder that is a drive root has no place: PlaceError, never a throw' {
        $c = @{ Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'
            Pairs = @(@{ Name = 'Docs'; Local = 'C:\Docs'; Remote = 'C/Docs'; Priority = 1 })
            PrivatePaths = @(@{ Name = 'Whole'; Path = 'D:\' }, @{ Name = 'Inner'; Path = 'D:\x\Inner' }) }
        $f = @{}
        { $script:got = @(Get-SyncFolders -Config $c) } | Should -Not -Throw
        $f = $script:got
        $f.Count | Should -Be 3
        foreach ($n in 'Whole', 'Inner') {
            $i = $f | Where-Object Name -eq $n
            $i.RemotePath | Should -BeNullOrEmpty
            $i.PlaceError | Should -BeLike 'place-invalid:*drive root*'
            $i.CryptError | Should -BeNullOrEmpty
        }
        $d = $f | Where-Object Name -eq 'Docs'
        $d.PlaceError | Should -BeNullOrEmpty
        $d.RemotePath | Should -Be 'pikpak:PC-Mirror/C/Docs'
        { $script:gotR = @(Get-SyncRegions -Config $c) } | Should -Not -Throw
        $w = $script:gotR | Where-Object Name -eq 'Whole'
        $w.PlaceError | Should -BeLike 'place-invalid:*'
        $w.RemotePath | Should -BeNullOrEmpty
    }
    It 'keeps the folder keys and adds the tree keys' {
        $f = @(Get-SyncFolders -Config $cfg)
        $b = $f | Where-Object Name -eq 'B'
        $b.Remote | Should -Be 'D/Parent/E/B'
        $b.StateKey | Should -Be 'B'
        $b.HoldLocal | Should -Be 'B'
        $b.HoldRemote | Should -Be 'pikpak:PC-Holding'
        $b.Depth | Should -Be 2
        $b.TopPriority | Should -Be 1
        $b.Priority | Should -Be 1
        $e = $f | Where-Object Name -eq 'E'
        $e.StateKey | Should -Be 'private:E'
        $e.HoldLocal | Should -Be '_private\E'
        $e.HoldRemote | Should -BeNullOrEmpty
        $e.Remote | Should -BeNullOrEmpty
        $e.Priority | Should -Be 0
        ($f | Where-Object Name -eq 'T').TopPriority | Should -Be 0
        ($f | Where-Object Name -eq 'Q').Stopped | Should -BeTrue
        ($f | Where-Object Name -eq 'P').Stopped | Should -BeFalse
        ($f | ForEach-Object Name) -join ',' | Should -Be 'T,P,E,Q,B'
    }
    It 'derives a pair Remote from its local path' {
        $c = @{ Remote='pikpak'; PrivateRemote='private'; MirrorRoot='PC-Mirror'; Pairs=@(@{Name='Docs';Local='C:\Users\me\Docs';Remote='Docs';Priority=1}); PrivatePaths=@() }
        $d = @(Get-SyncFolders -Config $c)[0]
        $d.Remote | Should -Be 'C/Users/me/Docs'
        $d.RemotePath | Should -Be 'pikpak:PC-Mirror/C/Users/me/Docs'
    }
    It 'New-SyncFolder still takes a config entry' {
        (New-SyncFolder -Config $cfg -Pair $cfg.Pairs[1]).RemotePath | Should -Be 'pikpak:PC-Mirror/D/Parent/enc-E/B'
        $e = New-SyncFolder -Config $cfg -Private $cfg.PrivatePaths[0]
        $e.RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D/Parent':E"
        $e.Depth | Should -Be 1
        $x = New-SyncFolder -Config $cfg -Pair @{ Name = 'X'; Local = 'D:\Parent\E\X'; Remote = 'whatever'; Priority = 2 }
        $x.RemotePath | Should -Be 'pikpak:PC-Mirror/D/Parent/enc-E/X'
        $x.Depth | Should -Be 2
    }
    It 'spells an encrypted folder the way its own entry does, whatever a nested path says' {
        # B's path spells P and E in lower case; PikPak has E's folder as enc(E) (crypt names are case-sensitive)
        $c = @{ Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'
            Pairs = @(@{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent'; Priority = 1 }, @{ Name = 'B'; Local = 'D:\parent\e\B'; Remote = 'x'; Priority = 1 })
            PrivatePaths = @(@{ Name = 'E'; Path = 'D:\Parent\E' }, @{ Name = 'S'; Path = 'D:\PARENT\e\b\s\Z' }) }
        $f = @(Get-SyncFolders -Config $c)
        ($f | Where-Object Name -eq 'B').RemotePath | Should -BeExactly 'pikpak:PC-Mirror/D/Parent/enc-E/B'
        ($f | Where-Object Name -eq 'S').RemotePath | Should -BeExactly "private,remote='pikpak:PC-Mirror/D/Parent/enc-E/B/s':Z"
        $r = @(Get-SyncRegions -Config $c)
        (($r | Where-Object Name -eq 'P').Excludes | ForEach-Object { '{0}|{1}' -f $_.PcRel, $_.EncLeaf }) -join ';' | Should -BeExactly 'E|enc-E'
        (($r | Where-Object Name -eq 'E').Excludes | ForEach-Object PcRel) -join ';' | Should -BeExactly 'B'
        (($r | Where-Object Name -eq 'B').Excludes | ForEach-Object { '{0}|{1}' -f $_.PcRel, $_.EncLeaf }) -join ';' | Should -BeExactly 's\Z|enc-Z'
    }
    It 'spells a folder between two entries as it is on disk, else as the deeper path says' {
        $root = Join-Path $TestDrive ('sp' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path (Join-Path $root 'Enc\Mid\B') -Force | Out-Null
        $c = @{ Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'
            Pairs = @(@{ Name = 'B'; Local = (Join-Path $root 'enc\mid\B'); Remote = 'x'; Priority = 1 },
                @{ Name = 'G'; Local = (Join-Path $root 'Enc\gone\G'); Remote = 'x'; Priority = 1 })
            PrivatePaths = @(@{ Name = 'E'; Path = (Join-Path $root 'Enc') }) }
        $base = 'pikpak:PC-Mirror/' + (Get-PlainPlace -Path $root)
        $f = @(Get-SyncFolders -Config $c)
        ($f | Where-Object Name -eq 'B').RemotePath | Should -BeExactly ($base + '/enc-Enc/enc-Mid/B')
        ($f | Where-Object Name -eq 'G').RemotePath | Should -BeExactly ($base + '/enc-Enc/enc-gone/G')
    }
    It 'sorts excludes ordinally, ignoring case (never by culture)' {
        $c = @{ Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; PrivatePaths = @()
            Pairs = @(@{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent'; Priority = 1 },
                @{ Name = 'X1'; Local = 'D:\Parent\A_X'; Remote = 'x'; Priority = 1; Stopped = $true },
                @{ Name = 'X2'; Local = 'D:\Parent\AB'; Remote = 'x'; Priority = 1; Stopped = $true },
                @{ Name = 'X3'; Local = 'D:\Parent\A-C'; Remote = 'x'; Priority = 1; Stopped = $true }) }
        ((@(Get-SyncRegions -Config $c) | Where-Object Name -eq 'P').Excludes | ForEach-Object PcRel) -join ',' | Should -BeExactly 'A-C,AB,A_X'
    }
    It 'sorts 0, 1 and 3 excludes (mixed case) without depending on the item array type' {
        function script:Mk($names) {
            $pairs = @(@{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent'; Priority = 1 })
            $i = 0
            foreach ($n in $names) { $i++; $pairs += @{ Name = "X$i"; Local = ('D:\Parent\' + $n); Remote = 'x'; Priority = 1; Stopped = $true } }
            @{ Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; PrivatePaths = @(); Pairs = $pairs }
        }
        $get = { param($c) @((@(Get-SyncRegions -Config $c) | Where-Object Name -eq 'P').Excludes | ForEach-Object PcRel) -join ',' }
        (& $get (script:Mk @())) | Should -BeExactly ''
        @((@(Get-SyncRegions -Config (script:Mk @())) | Where-Object Name -eq 'P').Excludes).Count | Should -Be 0
        (& $get (script:Mk @('only'))) | Should -BeExactly 'only'
        (& $get (script:Mk @('b', 'C', 'a'))) | Should -BeExactly 'a,b,C'
        (& $get (script:Mk @('Zed', 'alpha', 'Beta'))) | Should -BeExactly 'alpha,Beta,Zed'
        # items keep their own data after the sort
        $ex = @((@(Get-SyncRegions -Config (script:Mk @('b', 'C', 'a'))) | Where-Object Name -eq 'P').Excludes)
        $ex[0].PcRel | Should -BeExactly 'a'
        $ex[0].Encrypted | Should -BeFalse
    }
    It 'a paused nested folder is excluded from its region, an inherited stop is not a region' {
        $c = $cfg.Clone()
        $c.Pairs = @($cfg.Pairs) + @(@{ Name = 'N'; Local = 'D:\Parent\N'; Remote = 'D/Parent/N'; Priority = 1; Paused = $true })
        $c.PrivatePaths = @($cfg.PrivatePaths) + @(@{ Name = 'W'; Path = 'D:\Parent\Q\W' })
        $r = @(Get-SyncRegions -Config $c)
        @($r | Where-Object Name -eq 'W').Count | Should -Be 0
        (($r | Where-Object Name -eq 'P').Excludes | ForEach-Object PcRel) -join ';' | Should -Be 'E;N;Q'
    }
}

Describe 'Set-RegionEncryptedMarker' {
    BeforeAll {
        $script:mcfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            Pairs = @(@{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent'; Priority = 1 },
                @{ Name = 'O'; Local = 'D:\Other'; Remote = 'D/Other'; Priority = 2 })
            PrivatePaths = @(@{ Name = 'E'; Path = 'D:\Parent\E' })
        }
        $script:noPriv = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            Pairs = @(@{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent'; Priority = 1 }); PrivatePaths = @()
        }
    }
    BeforeEach {
        $script:TreeCryptCache = @{}
        $script:mfail = $false
        Mock Invoke-RcloneOutput {
            if ($script:mfail) { return [pscustomobject]@{ ExitCode = 1; Output = @() } }
            $i = [array]::IndexOf($Arguments, '--')
            $names = @($Arguments | Select-Object -Skip ($i + 1))
            [pscustomobject]@{ ExitCode = 0; Output = @($names | ForEach-Object { "$_ `t enc-$_" }) }
        }
    }
    AfterEach { $script:TreeCryptCache = $null }

    It 'gives every plain region the encrypted name of .pikpak-encrypted.json and returns it, encrypted regions nothing' {
        $r = @(Get-SyncRegions -Config $script:mcfg)
        Set-RegionEncryptedMarker -Config $script:mcfg -Regions $r -Cached $null | Should -BeExactly 'enc-.pikpak-encrypted.json'
        @($r | Where-Object Kind -eq 'pair' | ForEach-Object { [string]$_.EncryptedMarker }) | Should -Be @('enc-.pikpak-encrypted.json', 'enc-.pikpak-encrypted.json')
        ($r | Where-Object Kind -eq 'private').EncryptedMarker | Should -BeNullOrEmpty
        @($r | Where-Object { $_.CryptError }).Count | Should -Be 0
    }

    It 'prefers the name rclone gives over a cached one' {
        $r = @(Get-SyncRegions -Config $script:mcfg)
        Set-RegionEncryptedMarker -Config $script:mcfg -Regions $r -Cached 'old-cached' | Should -BeExactly 'enc-.pikpak-encrypted.json'
    }

    It 'falls back to the cached name when cryptdecode fails' {
        $r = @(Get-SyncRegions -Config $script:mcfg)   # names fetched while rclone still works
        $script:TreeCryptCache = @{}
        $script:mfail = $true
        Set-RegionEncryptedMarker -Config $script:mcfg -Regions $r -Cached 'cached-marker' | Should -BeExactly 'cached-marker'
        ($r | Where-Object Name -eq 'O').EncryptedMarker | Should -BeExactly 'cached-marker'
        ($r | Where-Object Name -eq 'O').CryptError | Should -BeNullOrEmpty
    }

    It 'fails every plain region closed (CryptError) when nothing can be had and encrypted folders exist' {
        $r = @(Get-SyncRegions -Config $script:mcfg)
        $script:TreeCryptCache = @{}
        $script:mfail = $true
        Set-RegionEncryptedMarker -Config $script:mcfg -Regions $r -Cached '' | Should -BeNullOrEmpty
        ($r | Where-Object Name -eq 'O').CryptError | Should -BeLike 'crypt-names-failed*'
        ($r | Where-Object Name -eq 'P').CryptError | Should -BeLike 'crypt-names-failed*'
        ($r | Where-Object Kind -eq 'private').CryptError | Should -BeNullOrEmpty
    }

    It 'without encrypted folders: uses a cached name and asks rclone nothing' {
        $r = @(Get-SyncRegions -Config $script:noPriv)
        Set-RegionEncryptedMarker -Config $script:noPriv -Regions $r -Cached 'cached-marker' | Should -BeExactly 'cached-marker'
        $r[0].EncryptedMarker | Should -BeExactly 'cached-marker'
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
    }

    It 'without encrypted folders and nothing cached: no marker name and no CryptError' {
        $r = @(Get-SyncRegions -Config $script:noPriv)
        Set-RegionEncryptedMarker -Config $script:noPriv -Regions $r -Cached $null | Should -BeNullOrEmpty
        $r[0].EncryptedMarker | Should -BeNullOrEmpty
        $r[0].CryptError | Should -BeNullOrEmpty
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
    }
}

Describe 'Tree: decoding and raw places' {
    BeforeAll {
        function script:Get-Calls([string]$Kind) {
            @($script:Calls | Where-Object {
                    if ($Kind -eq 'decode') { $_[0] -eq 'cryptdecode' -and $_[1] -ne '--reverse' }
                    elseif ($Kind -eq 'reverse') { $_[0] -eq 'cryptdecode' -and $_[1] -eq '--reverse' }
                    else { $_[0] -eq $Kind }
                })
        }
        $script:rcfg = @{ Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'
            Pairs = @(@{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent' }, @{ Name = 'B'; Local = 'D:\Parent\Locked\B'; Remote = 'D/Parent/Locked/B' })
            PrivatePaths = @(@{ Name = 'L'; Path = 'D:\Parent\Locked' }) }
    }
    BeforeEach {
        $script:TreeCryptCache = $null
        $script:Calls = New-Object System.Collections.Generic.List[object]
        $script:DecExit = 0
        $script:RevExit = 0
        # Answers by argument shape: 'enc-X' decodes to 'X', anything else fails to decrypt; --reverse gives 'enc-X'.
        Mock Invoke-RcloneOutput {
            $a = @($Arguments)
            $script:Calls.Add($a)
            $i = [array]::IndexOf($a, '--')
            $names = @($a | Select-Object -Skip ($i + 1))
            if ($a[0] -eq 'cryptdecode' -and $a[1] -eq '--reverse') {
                if ($script:RevExit -ne 0) { return [pscustomobject]@{ ExitCode = $script:RevExit; Output = @() } }
                return [pscustomobject]@{ ExitCode = 0; Output = @($names | ForEach-Object { "$_ `t enc-$_" }) }
            }
            if ($a[0] -eq 'cryptdecode') {
                if ($script:DecExit -ne 0) { return [pscustomobject]@{ ExitCode = $script:DecExit; Output = @() } }
                return [pscustomobject]@{ ExitCode = 0; Output = @($names | ForEach-Object {
                            if ($_ -like 'enc-*') { "$_ `t " + $_.Substring(4) } else { "$_ `t Failed to decrypt" } }) }
            }
            throw ('unexpected rclone call: ' + ($a -join ' '))
        }
    }
    AfterEach { $script:TreeCryptCache = $null }

    It 'ConvertFrom-EncryptedNames keeps only names that decrypt, in calls of at most 100' {
        $names = @('enc-A', 'plain') + @(1..150 | ForEach-Object { 'enc-s' + $_ })
        $t = ConvertFrom-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names $names
        $t['enc-A'] | Should -BeExactly 'A'; $t.ContainsKey('plain') | Should -BeFalse
        $t['enc-s150'] | Should -BeExactly 's150'
        $t.Count | Should -Be 151
        @(Get-Calls 'decode').Count | Should -Be 2   # 152 names -> 100 + 52
        @(Get-Calls 'decode')[0][1] | Should -BeExactly 'private:'
        @(Get-Calls 'decode')[0][2] | Should -BeExactly '--'
        @(Get-Calls 'decode')[0].Count | Should -Be 103
        @(Get-Calls 'decode')[1].Count | Should -Be 55
        @(Get-Calls 'decode' | Where-Object { $_ -contains '--log-file' }).Count | Should -Be 0
    }

    It 'ConvertFrom-EncryptedNames asks once per distinct name, case apart, and is not cached' {
        $t = ConvertFrom-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('enc-A', 'enc-A', 'enc-a')
        $t['enc-A'] | Should -BeExactly 'A'; $t['enc-a'] | Should -BeExactly 'a'
        @(Get-Calls 'decode')[0].Count | Should -Be 5
        $null = ConvertFrom-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('enc-A')
        @(Get-Calls 'decode').Count | Should -Be 2
    }

    It 'ConvertFrom-EncryptedNames throws crypt-decode-failed on a non-zero exit, and makes no call for no names' {
        $script:DecExit = 2
        { ConvertFrom-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('enc-A') } |
            Should -Throw 'crypt-decode-failed: rclone cryptdecode exit code 2'
        $script:Calls.Clear()
        (ConvertFrom-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @()).Count | Should -Be 0
        $script:Calls.Count | Should -Be 0
    }

    It 'Get-RawTreePath spells encrypted segments with their encrypted names and plain ones as they are' {
        $cfg = $script:rcfg
        Get-RawTreePath -Config $cfg -Path 'D:\Parent\Locked'   | Should -BeExactly 'D/Parent/enc-Locked'
        Get-RawTreePath -Config $cfg -Path 'D:\Parent\Locked\B' | Should -BeExactly 'D/Parent/enc-Locked/B'
        Get-RawTreePath -Config $cfg -Path 'D:\Parent'          | Should -BeExactly 'D/Parent'
    }

    It 'Get-RawTreePath makes no rclone call for a plain path, uses -Names when given, and throws crypt-names-failed when rclone fails' {
        $cfg = $script:rcfg
        Get-RawTreePath -Config $cfg -Path 'D:\Parent\Plain' | Should -BeExactly 'D/Parent/Plain'
        $script:Calls.Count | Should -Be 0
        $n = New-OrdinalTable; $n['Locked'] = 'given-L'
        Get-RawTreePath -Config $cfg -Path 'D:\Parent\Locked\B' -Names $n -Entries @(Get-TreeEntries -Config $cfg) |
            Should -BeExactly 'D/Parent/given-L/B'
        $script:Calls.Count | Should -Be 0
        { Get-RawTreePath -Config $cfg -Path 'D:\Parent\Locked' -Names (New-OrdinalTable) } | Should -Throw 'crypt-names-failed*'
        $script:RevExit = 1
        { Get-RawTreePath -Config $cfg -Path 'D:\Parent\Locked' } | Should -Throw 'crypt-names-failed*'
    }
}


Describe 'Tree: region of an entry' {
    It 'a nested same-kind entry belongs to its parent region; an other-kind one is its own; a stopped one has none' {
        $cfg = @{ Pairs = @(@{ Name='P'; Local='D:\Parent'; Remote='D/Parent'; Priority=1 }, @{ Name='Q'; Local='D:\Parent\Q'; Remote='D/Parent/Q'; Priority=1 },
                            @{ Name='S'; Local='D:\Parent\S'; Remote='D/Parent/S'; Priority=1; Stopped=$true })
                  PrivatePaths = @(@{ Name='L'; Path='D:\Parent\L' }) }
        $t = @(Get-TreeEntries -Config $cfg); $by = { param($n) @($t | Where-Object { $_.Entry.Name -eq $n })[0] }
        (Get-TreeRegionRoot -TreeEntry (& $by 'Q')).Entry.Name | Should -Be 'P'
        (Get-TreeRegionRoot -TreeEntry (& $by 'L')).Entry.Name | Should -Be 'L'
        (Get-TreeRegionRoot -TreeEntry (& $by 'P')).Entry.Name | Should -Be 'P'
        Get-TreeRegionRoot -TreeEntry (& $by 'S') | Should -BeNullOrEmpty
    }
    It 'goes up through several same-kind levels, and stops at an other-kind parent' {
        $cfg = @{ Pairs = @(@{ Name='A'; Local='D:\A'; Remote='D/A'; Priority=1 }, @{ Name='B'; Local='D:\A\B'; Remote='D/A/B'; Priority=1 },
                            @{ Name='C'; Local='D:\A\B\X\C'; Remote='D/A/B/X/C'; Priority=1 }, @{ Name='Deep'; Local='D:\A\B\X\E\Deep'; Remote='D/A/B/X/E/Deep'; Priority=1 })
                  PrivatePaths = @(@{ Name='E'; Path='D:\A\B\X\E' }) }
        $t = @(Get-TreeEntries -Config $cfg); $by = { param($n) @($t | Where-Object { $_.Entry.Name -eq $n })[0] }
        (Get-TreeRegionRoot -TreeEntry (& $by 'C')).Entry.Name | Should -Be 'A'
        (Get-TreeRegionRoot -TreeEntry (& $by 'Deep')).Entry.Name | Should -Be 'Deep'
    }
    It 'an entry under a stopped parent has no region either' {
        $cfg = @{ Pairs = @(@{ Name='P'; Local='D:\Parent'; Remote='D/Parent'; Priority=1; Stopped=$true }, @{ Name='Q'; Local='D:\Parent\Q'; Remote='D/Parent/Q'; Priority=1 }); PrivatePaths = @() }
        $t = @(Get-TreeEntries -Config $cfg)
        Get-TreeRegionRoot -TreeEntry (@($t | Where-Object { $_.Entry.Name -eq 'Q' })[0]) | Should -BeNullOrEmpty
    }
    It 'resolves an inherited descendant to its nearest owned same-kind region' {
        $cfg = @{ Pairs = @(); PrivatePaths = @(
            @{ Name = 'Vault'; Path = 'D:\Vault' },
            @{ Name = 'Owned'; Path = 'D:\Vault\Owned'; OwnRegion = $true },
            @{ Name = 'Leaf'; Path = 'D:\Vault\Owned\Leaf'; OwnRegion = $false }
        ) }
        $leaf = Get-TreeEntries -Config $cfg | Where-Object { $_.Entry.Name -eq 'Leaf' }
        (Get-TreeRegionRoot -TreeEntry $leaf).Entry.Name | Should -Be 'Owned'
    }
    It 'keeps an explicitly owned child stopped under a stopped parent' {
        $cfg = @{ Pairs = @(
            @{ Name = 'Top'; Local = 'D:\Top'; Priority = 1; Stopped = $true },
            @{ Name = 'Owned'; Local = 'D:\Top\Owned'; Priority = 1; OwnRegion = $true }
        ); PrivatePaths = @() }
        $child = Get-TreeEntries -Config $cfg | Where-Object { $_.Entry.Name -eq 'Owned' }
        Get-TreeRegionRoot -TreeEntry $child | Should -BeNullOrEmpty
        @(Get-SyncRegions -Config $cfg).Count | Should -Be 0
    }
}

Describe 'Tree: Get-AddTreePlan' {
    BeforeAll {
        $script:empty = @{ Pairs = @(); PrivatePaths = @() }
    }
    It 'records a set-up subfolder of the other kind, not one of the same kind' {
        $idL = New-FolderId; $idS = New-FolderId
        $found = @(@{ Path = 'D:\Parent\Lock'; Kind = 'private'; Id = $idL; Name = $null },
                   @{ Path = 'D:\Parent\Same'; Kind = 'pair'; Id = $idS; Name = $null })
        $p = Get-AddTreePlan -Config @{ Pairs = @(); PrivatePaths = @() } -Path 'D:\Parent' -Kind 'pair' -Found $found
        @($p.Record).Count | Should -Be 1; $p.Record[0].Path | Should -Be 'D:\Parent\Lock'; $p.Record[0].Kind | Should -Be 'private'
        $p.Record[0].Id | Should -Be $idL; $p.Record[0].Stopped | Should -BeFalse
        @($p.Inside | ForEach-Object { $_.State }) | Should -Be @('added')
        $p.Inside[0].Path | Should -Be 'D:\Parent\Lock'
        $p.Inside[0].Kind | Should -Be 'private'
        $p.Inside[0].Name | Should -BeNullOrEmpty
        $p.Inside[0].Configured | Should -BeFalse
        $p.Problem | Should -BeNullOrEmpty
    }
    It 'a plain folder set up inside a recorded encrypted one is recorded too (parent first)' {
        $found = @(@{ Path = 'D:\Parent\Lock\Open'; Kind = 'pair'; Id = (New-FolderId); Name = $null },
                   @{ Path = 'D:\Parent\Lock'; Kind = 'private'; Id = (New-FolderId); Name = $null },
                   @{ Path = 'D:\Parent\Lock\Deep'; Kind = 'private'; Id = (New-FolderId); Name = $null })
        $p = Get-AddTreePlan -Config $empty -Path 'D:\Parent' -Kind 'pair' -Found $found
        @($p.Record | ForEach-Object { $_.Path }) | Should -Be @('D:\Parent\Lock', 'D:\Parent\Lock\Open')
        @($p.Record | ForEach-Object { $_.Kind }) | Should -Be @('private', 'pair')
        @($p.Inside | ForEach-Object { $_.Path }) | Should -Be @('D:\Parent\Lock', 'D:\Parent\Lock\Open')
        # without the encrypted parent recorded, the plain folder is the kind it would get anyway
        $p2 = Get-AddTreePlan -Config $empty -Path 'D:\Parent' -Kind 'pair' -Found @($found[0])
        @($p2.Record).Count | Should -Be 0
        @($p2.Inside).Count | Should -Be 0
    }
    It 'lists configured entries under the folder with their state, and skips found items that are configured' {
        $idLock = New-FolderId
        $cfg = @{
            Pairs        = @(@{ Name = 'Q'; Local = 'D:\Parent\Q'; Remote = 'D/Parent/Q'; Priority = 1; Stopped = $true; Paused = $true },
                             @{ Name = 'Out'; Local = 'D:\Other'; Remote = 'D/Other'; Priority = 1 },
                             @{ Name = 'Top'; Local = 'D:\'; Remote = 'D'; Priority = 1 })
            PrivatePaths = @(@{ Name = 'Lock'; Path = 'd:\parent\lock'; Paused = $true; Id = $idLock },
                             @{ Name = 'K'; Path = 'D:\Parent\K' })
        }
        $found = @(@{ Path = 'D:\Parent\Lock'; Kind = 'private'; Id = $idLock; Name = $null },
                   @{ Path = 'D:\Parent\K'; Kind = 'pair'; Id = (New-FolderId); Name = $null },
                   @{ Path = 'D:\Parent\Lock\Open'; Kind = 'pair'; Id = (New-FolderId); Name = $null })
        $p = Get-AddTreePlan -Config $cfg -Path 'D:\Parent' -Kind 'pair' -Found $found
        $p.Problem | Should -BeNullOrEmpty
        @($p.Record | ForEach-Object { $_.Path }) | Should -Be @('D:\Parent\Lock\Open')
        $p.Record[0].Stopped | Should -BeFalse
        @($p.Inside | ForEach-Object { $_.State }) | Should -Be @('syncing', 'paused', 'added', 'stopped')
        @($p.Inside | ForEach-Object { $_.Name }) | Should -Be @('K', 'Lock', $null, 'Q')
        @($p.Inside | ForEach-Object { $_.Configured }) | Should -Be @($true, $true, $false, $true)
        @($p.Inside | ForEach-Object { $_.Kind }) | Should -Be @('private', 'private', 'pair', 'pair')
    }
    It 'a folder recorded inside a stopped entry is recorded stopped (added-stopped)' {
        $cfg = @{ Pairs = @(); PrivatePaths = @(@{ Name = 'Lock'; Path = 'D:\Parent\Lock'; Stopped = $true }) }
        $found = @(@{ Path = 'D:\Parent\Lock\Open'; Kind = 'pair'; Id = (New-FolderId); Name = $null },
                   @{ Path = 'D:\Parent\Lock\Open\Safe'; Kind = 'private'; Id = (New-FolderId); Name = $null })
        $p = Get-AddTreePlan -Config $cfg -Path 'D:\Parent' -Kind 'pair' -Found $found
        @($p.Record | ForEach-Object { $_.Stopped }) | Should -Be @($true, $true)
        @($p.Inside | ForEach-Object { $_.State }) | Should -Be @('stopped', 'added-stopped', 'added-stopped')
    }
    It 'a found ID used by a configured folder elsewhere, or two found with one ID, gives a Problem and no records' {
        $idX = New-FolderId
        $cfg = @{ Pairs = @(); PrivatePaths = @(@{ Name = 'Lock'; Path = 'D:\Elsewhere\Lock'; Id = $idX.ToUpperInvariant() }) }
        $found = @(@{ Path = 'D:\Parent\Other'; Kind = 'private'; Id = (New-FolderId); Name = $null },
                   @{ Path = 'D:\Parent\Copy'; Kind = 'private'; Id = $idX; Name = $null })
        $p = Get-AddTreePlan -Config $cfg -Path 'D:\Parent' -Kind 'pair' -Found $found
        $p.Problem | Should -BeExactly "D:\Parent\Copy has the same ID as 'Lock'. Add D:\Parent\Copy on its own first to choose what to do."
        @($p.Record).Count | Should -Be 0
        @($p.Inside | Where-Object { -not $_.Configured }).Count | Should -Be 0

        $idY = New-FolderId
        $found2 = @(@{ Path = 'D:\Parent\B'; Kind = 'private'; Id = $idY; Name = $null },
                    @{ Path = 'D:\Parent\A'; Kind = 'pair'; Id = $idY; Name = $null })
        $p2 = Get-AddTreePlan -Config $empty -Path 'D:\Parent' -Kind 'pair' -Found $found2
        $p2.Problem | Should -BeExactly 'D:\Parent\A and D:\Parent\B have the same ID. Add each on its own first to choose what to do.'
        @($p2.Record).Count | Should -Be 0

        # the configured folder itself, found at its own path, is no problem
        $cfg3 = @{ Pairs = @(); PrivatePaths = @(@{ Name = 'Lock'; Path = 'D:\Parent\Lock'; Id = $idX }) }
        $p3 = Get-AddTreePlan -Config $cfg3 -Path 'D:\Parent' -Kind 'pair' -Found @(@{ Path = 'D:\Parent\Lock'; Kind = 'private'; Id = $idX; Name = $null })
        $p3.Problem | Should -BeNullOrEmpty
        @($p3.Record).Count | Should -Be 0
    }
    It 'adding an encrypted folder records a plain set-up subfolder' {
        $name = 'Nh' + [char]0x1EA1 + 'c'
        $found = @(@{ Path = ('D:\Safe\' + $name); Kind = 'pair'; Id = (New-FolderId); Name = $null },
                   @{ Path = 'D:\Safe\Deep'; Kind = 'private'; Id = (New-FolderId); Name = $null })
        $p = Get-AddTreePlan -Config $empty -Path 'D:\Safe' -Kind 'private' -Found $found
        @($p.Record).Count | Should -Be 1
        $p.Record[0].Path | Should -BeExactly ('D:\Safe\' + $name)
        $p.Record[0].Kind | Should -Be 'pair'
        @($p.Inside | ForEach-Object { $_.State }) | Should -Be @('added')
    }
    It 'works without -Found and leaves out entries that are not strictly under the folder' {
        $cfg = @{ Pairs = @(@{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent'; Priority = 1 },
                            @{ Name = 'Pa'; Local = 'D:\ParentX\A'; Remote = 'D/ParentX/A'; Priority = 1 }); PrivatePaths = @() }
        $p = Get-AddTreePlan -Config $cfg -Path 'D:\Parent\' -Kind 'private'
        @($p.Inside).Count | Should -Be 0
        @($p.Record).Count | Should -Be 0
        $p.Problem | Should -BeNullOrEmpty
    }
}
