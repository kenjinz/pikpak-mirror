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
