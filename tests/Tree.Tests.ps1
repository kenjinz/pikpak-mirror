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
