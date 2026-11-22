# Region directory listing with REAL rclone against local folders (no remotes needed).
# rclone reads an empty throwaway config in $TestDrive ($env:RCLONE_CONFIG, restored in AfterAll).

BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

Describe 'Reconcile: Get-RegionDirectories lists a region through its filters' -Skip:$script:NoRclone {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        $script:SavedEnv = @{}
        foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_CONFIG*' })) {
            $script:SavedEnv[$v.Name] = $v.Value
            Remove-Item -LiteralPath ('Env:' + $v.Name)
        }
        $script:Conf = Join-Path $TestDrive 'rclone.conf'
        [IO.File]::WriteAllText($script:Conf, '')
        $env:RCLONE_CONFIG = $script:Conf

        $script:Filter = Join-Path $TestDrive 'filter.txt'
        [IO.File]::WriteAllLines($script:Filter, [string[]]@('- /E/**', '- node_modules/**'), (New-Object Text.UTF8Encoding $false))
    }
    AfterAll {
        Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
        if ($script:SavedEnv) {
            foreach ($k in @($script:SavedEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedEnv[$k] }
        }
    }

    It 'lists the root first, then the directories, leaving out filtered ones' {
        $root = Join-Path $TestDrive 'r1'
        foreach ($d in @('a\b', 'node_modules\x', 'E')) { New-Item -ItemType Directory -Path (Join-Path $root $d) -Force | Out-Null }
        $region = @{ Kind = 'private'; Local = $root; StateKey = 'k'; Excludes = @() }
        $got = @(Get-RegionDirectories -Region $region -FilterFile $script:Filter)
        $got | Should -Be @('', 'a', 'a\b')
    }

    It 'a pair region does not list a child that holds .pikpak-encrypted.json' {
        $root = Join-Path $TestDrive 'r2'
        foreach ($d in @('a\b', 'S\inner')) { New-Item -ItemType Directory -Path (Join-Path $root $d) -Force | Out-Null }
        [IO.File]::WriteAllText((Join-Path $root 'S\.pikpak-encrypted.json'), '{}')
        $region = @{ Kind = 'pair'; Local = $root; StateKey = 'k'; Excludes = @() }
        @(Get-RegionDirectories -Region $region -FilterFile $script:Filter) | Should -Be @('', 'a', 'a\b')
        # A private region has no such cut.
        $region.Kind = 'private'
        @(Get-RegionDirectories -Region $region -FilterFile $script:Filter) | Should -Be @('', 'a', 'a\b', 'S', 'S\inner')
    }

    It 'sorts every parent before its children, even with a space or other name next to it' {
        $root = Join-Path $TestDrive 'r3'
        foreach ($d in @('a\b\c', 'a b', 'a-x', 'A2', 'z')) { New-Item -ItemType Directory -Path (Join-Path $root $d) -Force | Out-Null }
        $region = @{ Kind = 'private'; Local = $root; StateKey = 'k'; Excludes = @() }
        $got = @(Get-RegionDirectories -Region $region -FilterFile $script:Filter)
        $got[0] | Should -Be ''
        foreach ($p in $got) {
            if ($p -eq '' -or $p.IndexOf('\') -lt 0) { continue }
            $parent = $p.Substring(0, $p.LastIndexOf('\'))
            [array]::IndexOf($got, $parent) | Should -BeGreaterOrEqual 0
            [array]::IndexOf($got, $parent) | Should -BeLessThan ([array]::IndexOf($got, $p))
        }
        @($got | Sort-Object -Unique).Count | Should -Be $got.Count
        $got.Count | Should -Be 8
    }

    It 'lists names with spaces, brackets and diacritics' {
        $root = Join-Path $TestDrive 'r4'
        $odd = @(('Mu sic [2024]\Caf' + [char]0xE9), ('Ng' + [char]0x1B0 + [char]0x1EDD + 'i Vi' + [char]0x1EC7 + 't'))
        foreach ($d in $odd) { New-Item -ItemType Directory -Path (Join-Path $root $d) -Force | Out-Null }
        $region = @{ Kind = 'private'; Local = $root; StateKey = 'k'; Excludes = @() }
        $got = @(Get-RegionDirectories -Region $region -FilterFile $script:Filter)
        $got | Should -Contain ('Mu sic [2024]')
        $got | Should -Contain ('Mu sic [2024]\Caf' + [char]0xE9)
        $got | Should -Contain $odd[1]
        $got.Count | Should -Be 4
    }

    It 'applies the filter file case-insensitively, as the sync does' {
        $root = Join-Path $TestDrive 'r5'
        foreach ($d in @('e\inner', 'Node_Modules\x', 'keep')) { New-Item -ItemType Directory -Path (Join-Path $root $d) -Force | Out-Null }
        $region = @{ Kind = 'private'; Local = $root; StateKey = 'k'; Excludes = @() }
        @(Get-RegionDirectories -Region $region -FilterFile $script:Filter) | Should -Be @('', 'keep')
    }

    It 'throws dir-list-failed when the folder does not exist' {
        $region = @{ Kind = 'private'; Local = (Join-Path $TestDrive 'nope'); StateKey = 'k'; Excludes = @() }
        { Get-RegionDirectories -Region $region -FilterFile $script:Filter } | Should -Throw 'dir-list-failed: rclone lsf exit code * for *nope'
    }
}

Describe 'Reconcile: ID index and places' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
    }
    BeforeEach {
        $script:cfg = @{
            Remote       = 'pikpak'
            MirrorRoot   = 'PC-Mirror'
            StateDir     = (Join-Path $TestDrive ('state' + [guid]::NewGuid().ToString('N')))
            Pairs        = @(
                @{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent'; Priority = 1 },
                @{ Name = 'B'; Local = 'D:\Parent\E\B'; Remote = 'D/Parent/E/B'; Priority = 1 }
            )
            PrivatePaths = @(@{ Name = 'E'; Path = 'D:\Parent\E' })
        }
        New-Item -ItemType Directory -Path $script:cfg.StateDir -Force | Out-Null
        $script:TreeCryptCache = $null
    }

    It 'round-trips an index through Save-IdIndex and Get-IdIndex' {
        $a = [guid]::NewGuid().ToString(); $b = [guid]::NewGuid().ToString()
        $idx = New-OrdinalTable
        $idx[$a] = @{ Path = 'D:\Parent\E'; Flags = '01'; Kind = 'private' }
        $idx[$b] = @{ Path = ('D:\Caf' + [char]0xE9 + ' [x]\it''s'); Flags = '00'; Kind = 'pair' }
        Save-IdIndex -Config $script:cfg -Index $idx
        $file = Join-Path $script:cfg.StateDir 'id-index.json'
        [IO.File]::Exists($file) | Should -BeTrue
        [IO.File]::Exists($file + '.tmp') | Should -BeFalse
        $bytes = [IO.File]::ReadAllBytes($file)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) | Should -BeFalse
        $got = Get-IdIndex -Config $script:cfg
        $got.Count | Should -Be 2
        $got[$a].Path | Should -Be 'D:\Parent\E'
        $got[$a].Flags | Should -Be '01'
        $got[$a].Kind | Should -Be 'private'
        $got[$b].Path | Should -Be ('D:\Caf' + [char]0xE9 + ' [x]\it''s')
        $got[$b].Flags | Should -Be '00'
        $got[$b].Kind | Should -Be 'pair'
        # Ordinal: an upper-cased ID is a different key.
        $got.ContainsKey($a.ToUpperInvariant()) | Should -BeFalse
    }

    It 'saving again replaces the file' {
        $a = [guid]::NewGuid().ToString()
        $idx = New-OrdinalTable
        $idx[$a] = @{ Path = 'D:\x'; Flags = '0'; Kind = 'pair' }
        Save-IdIndex -Config $script:cfg -Index $idx
        $idx[$a] = @{ Path = 'D:\y'; Flags = '0'; Kind = 'pair' }
        Save-IdIndex -Config $script:cfg -Index $idx
        (Get-IdIndex -Config $script:cfg)[$a].Path | Should -Be 'D:\y'
        Save-IdIndex -Config $script:cfg -Index (New-OrdinalTable)
        (Get-IdIndex -Config $script:cfg).Count | Should -Be 0
    }

    It 'a missing index file gives an empty table without a log line' {
        Mock Write-MirrorLog { }
        $got = Get-IdIndex -Config $script:cfg
        $got.Count | Should -Be 0
        Should -Invoke Write-MirrorLog -Times 0 -Exactly
    }

    It 'a corrupt index file gives an empty table, logs it, and does not throw' {
        Mock Write-MirrorLog { }
        [IO.File]::WriteAllText((Join-Path $script:cfg.StateDir 'id-index.json'), '{ not json ][')
        $got = $null
        { $script:got = Get-IdIndex -Config $script:cfg } | Should -Not -Throw
        $script:got.Count | Should -Be 0
        Should -Invoke Write-MirrorLog -Times 1 -Exactly
    }

    It 'drops entries that are malformed' {
        Mock Write-MirrorLog { }
        $a = [guid]::NewGuid().ToString()
        $json = '{"' + $a + '":{"path":"D:\\ok","flags":"0","kind":"pair"},"bad1":{"path":"D:\\x","flags":"0","kind":"weird"},"bad2":5}'
        [IO.File]::WriteAllText((Join-Path $script:cfg.StateDir 'id-index.json'), $json)
        $got = Get-IdIndex -Config $script:cfg
        $got.Count | Should -Be 1
        $got[$a].Path | Should -Be 'D:\ok'
        # The dropped entries are logged once, with their count and IDs.
        Should -Invoke Write-MirrorLog -Times 1 -Exactly -ParameterFilter { $Message -like '*dropped 2 malformed entries*bad1*bad2*' }
    }

    It 'Get-PlaceFlags marks the encrypted segments after the drive' {
        Get-PlaceFlags -Config $script:cfg -Path 'D:\Parent\E\B' | Should -Be '010'
        Get-PlaceFlags -Config $script:cfg -Path 'D:\Parent' | Should -Be '0'
        Get-PlaceFlags -Config $script:cfg -Path 'D:\' | Should -Be ''
    }

    It 'ConvertTo-RawPlace swaps flagged segments for their encrypted names with one rclone call' {
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("E `t enc-E") } }
        ConvertTo-RawPlace -Config $script:cfg -Path 'D:\Parent\E\B' -Flags '010' | Should -Be 'pikpak:PC-Mirror/D/Parent/enc-E/B'
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'cryptdecode' -and $Arguments -contains 'E' }
    }

    It 'ConvertTo-RawPlace encrypts several flagged segments in a single call' {
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("E `t enc-E", "B `t enc-B") } }
        ConvertTo-RawPlace -Config $script:cfg -Path 'D:\Parent\E\B' -Flags '011' | Should -Be 'pikpak:PC-Mirror/D/Parent/enc-E/enc-B'
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly
    }

    It 'ConvertTo-RawPlace with all-zero flags makes no rclone call and spells the path as the tree does' {
        Mock Invoke-RcloneOutput { throw 'must not be called' }
        # 'd:\Parent' is covered by the configured pair 'D:\Parent', so it takes that spelling; 'Some Dir' does not
        # exist on disk, so it stays as given.
        ConvertTo-RawPlace -Config $script:cfg -Path 'd:\parent\Some Dir\' -Flags '00' | Should -Be 'pikpak:PC-Mirror/D/Parent/Some Dir'
        ConvertTo-RawPlace -Config $script:cfg -Path 'D:\' -Flags '' | Should -Be 'pikpak:PC-Mirror/D'
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
    }

    It 'ConvertTo-RawPlace takes the configured spelling of a mis-cased encrypted segment' {
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("E `t enc-E") } }
        ConvertTo-RawPlace -Config $script:cfg -Path 'd:\parent\e\B' -Flags '010' | Should -Be 'pikpak:PC-Mirror/D/Parent/enc-E/B'
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments -ccontains 'E' -and $Arguments -cnotcontains 'e' }
    }

    It 'ConvertTo-RawPlace lets a crypt-names-failed throw propagate' {
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = @() } }
        { ConvertTo-RawPlace -Config $script:cfg -Path 'D:\Parent\E' -Flags '01' } | Should -Throw 'crypt-names-failed*'
    }

    It 'ConvertTo-RawPlace rejects flags that do not match the path' {
        { ConvertTo-RawPlace -Config $script:cfg -Path 'D:\Parent\E' -Flags '0' } | Should -Throw
    }
}
