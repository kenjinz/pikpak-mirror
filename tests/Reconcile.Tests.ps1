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

    It 'a private region does not list a child that holds .pikpak-sync.json (a set-up synced folder moved in)' {
        $root = Join-Path $TestDrive 'r2b'
        foreach ($d in @('a', 'P\inner')) { New-Item -ItemType Directory -Path (Join-Path $root $d) -Force | Out-Null }
        [IO.File]::WriteAllText((Join-Path $root 'P\.pikpak-sync.json'), '{}')
        $region = @{ Kind = 'private'; Local = $root; StateKey = 'k'; Excludes = @() }
        @(Get-RegionDirectories -Region $region -FilterFile $script:Filter) | Should -Be @('', 'a')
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

Describe 'BoundedReconcile: target directory settlement' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
    }

    BeforeEach {
        $script:target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:item = Join-Path $script:target 'Item'
        $script:fresh = Join-Path $script:target 'Fresh'
        $script:outside = $script:target + '-other'
        New-Item -ItemType Directory -Path $script:item, $script:fresh, $script:outside -Force | Out-Null
        $script:rootId = New-FolderId
        $script:id = New-FolderId
        $script:stateDir = $script:target + '-state'
        $script:cfg = @{
            Remote = 'pikpak'; MirrorRoot = 'PC-Mirror'; StateDir = $script:stateDir; Layout = 'tree'
            Pairs = @(@{ Name = 'Target'; Local = $script:target; Remote = (Get-PlainPlace -Path $script:target); Priority = 1; Id = $script:rootId })
            PrivatePaths = @()
        }
        $script:region = Get-SyncRegions -Config $script:cfg
        $script:index = New-OrdinalTable
        $script:index[$script:rootId] = @{ Path = $script:target; Kind = 'pair'; Flags = (Get-PlaceFlags -Config $script:cfg -Path $script:target) }
        $script:searched = Get-IdSearched -Config $script:cfg
        $null = Write-DirectoryId -Path $script:target -Id $script:rootId -Kind pair -Set $true
        Mock Find-RemoteDirectoryIds { throw 'A bounded target must not search the remote tree.' }
        Mock Get-RegionDirectories { throw 'The target directories are already supplied.' }
        Mock Invoke-RcloneOutput { throw 'No rclone call is needed to settle these local IDs.' }
    }

    It 'defers before writing anything when an ID is <Evidence>' -ForEach @(
        @{ Evidence = 'unindexed and unsearched' }
        @{ Evidence = 'indexed outside with a missing marker' }
        @{ Evidence = 'indexed outside with a different marker' }
        @{ Evidence = 'indexed outside with a corrupt marker' }
    ) {
        $null = Write-DirectoryId -Path $script:item -Id $script:id -Kind pair -Set $false
        if ($Evidence -like 'indexed outside*') {
            $script:index[$script:id] = @{ Path = $script:outside; Kind = 'pair'; Flags = (Get-PlaceFlags -Config $script:cfg -Path $script:outside) }
        }
        if ($Evidence -like '*different marker') {
            $null = Write-DirectoryId -Path $script:outside -Id (New-FolderId) -Kind pair -Set $false
        }
        if ($Evidence -like '*corrupt marker') {
            [IO.File]::WriteAllText((Join-Path $script:outside '.pikpak-id'), '{')
        }
        Save-IdIndex -Config $script:cfg -Index $script:index
        Save-IdSearched -Config $script:cfg -Searched $script:searched
        $files = @(
            (Join-Path $script:item '.pikpak-id')
            (Join-Path $script:stateDir 'id-index.json')
            (Join-Path $script:stateDir 'id-searched.json')
        )
        $hashes = @($files | ForEach-Object { (Get-FileHash -LiteralPath $_).Hash }) -join ','
        $indexBefore = $script:index.Count
        $r = Resolve-TargetDirectoryIds -Config $script:cfg -Region $script:region -Directories @('', 'Fresh', 'Item') -Index $script:index -Searched $script:searched
        $r.Deferred | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:fresh '.pikpak-id') | Should -BeFalse
        (@($files | ForEach-Object { (Get-FileHash -LiteralPath $_).Hash }) -join ',') | Should -BeExactly $hashes
        $script:index.Count | Should -Be $indexBefore
        $script:searched.Count | Should -Be 0
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
        Should -Invoke Get-RegionDirectories -Times 0 -Exactly
    }

    It 'mints both a new directory ID and a copy whose outside keeper still exists' {
        $null = Write-DirectoryId -Path $script:item -Id $script:id -Kind pair -Set $false
        $null = Write-DirectoryId -Path $script:outside -Id $script:id -Kind pair -Set $true
        $script:index[$script:id] = @{ Path = $script:outside; Kind = 'pair'; Flags = (Get-PlaceFlags -Config $script:cfg -Path $script:outside) }
        $outsideMarker = Join-Path $script:outside '.pikpak-id'
        $before = (Get-FileHash -LiteralPath $outsideMarker).Hash
        $r = Resolve-TargetDirectoryIds -Config $script:cfg -Region $script:region -Directories @('', 'Fresh', 'Item') -Index $script:index -Searched $script:searched
        $r.Deferred | Should -BeFalse
        $copyId = (Read-DirectoryId -Path $script:item).Id
        $freshId = (Read-DirectoryId -Path $script:fresh).Id
        Test-FolderId $copyId | Should -BeTrue
        Test-FolderId $freshId | Should -BeTrue
        $copyId | Should -Not -Be $script:id
        $copyId | Should -Not -Be $freshId
        $script:searched.Contains($copyId) | Should -BeTrue
        $script:searched.Contains($freshId) | Should -BeTrue
        (Get-FileHash -LiteralPath $outsideMarker).Hash | Should -BeExactly $before
        @(Get-ChildItem -LiteralPath $script:outside -Force).Count | Should -Be 1
    }

    It 'agrees with full reconcile for an ID <Evidence> without doing full listings' -ForEach @(
        @{ Evidence = 'indexed at the same path' }
        @{ Evidence = 'already searched' }
    ) {
        $null = Write-DirectoryId -Path $script:item -Id $script:id -Kind pair -Set $false
        if ($Evidence -like 'indexed*') {
            $script:index[$script:id] = @{ Path = $script:item; Kind = 'pair'; Flags = (Get-PlaceFlags -Config $script:cfg -Path $script:item) }
        }
        else { $null = $script:searched.Add($script:id) }
        $bounded = Resolve-TargetDirectoryIds -Config $script:cfg -Region $script:region -Directories @('', 'Item') -Index $script:index -Searched $script:searched
        $bounded.Deferred | Should -BeFalse
        Should -Invoke Get-RegionDirectories -Times 0 -Exactly
        Mock Get-RegionDirectories { @('', 'Item') }
        Mock Update-FolderFilterFile { @{ Path = 'fixture-filter' } }
        $full = Invoke-RunReconcile -Config $script:cfg -Regions @($script:region) -AllRegions @($script:region) -Index $script:index -Searched $script:searched -Context @{}
        $full.Skips.Count | Should -Be 0
        $boundedItem = $bounded.Dirs | Where-Object Rel -eq 'Item'
        $fullItem = $full.Dirs['Target'] | Where-Object Rel -eq 'Item'
        $boundedItem.Id | Should -Be $script:id
        foreach ($field in 'Id', 'Path', 'Kind', 'Set', 'Flags') { $boundedItem[$field] | Should -BeExactly $fullItem[$field] }
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
    }

    It 'plans an intra-target move with both endpoints under the target' {
        $from = Join-Path $script:target 'Old'
        $null = Write-DirectoryId -Path $script:item -Id $script:id -Kind pair -Set $false
        $script:index[$script:id] = @{ Path = $from; Kind = 'pair'; Flags = (Get-PlaceFlags -Config $script:cfg -Path $from) }
        $r = Resolve-TargetDirectoryIds -Config $script:cfg -Region $script:region -Directories @('', 'Item') -Index $script:index -Searched $script:searched
        $r.Deferred | Should -BeFalse
        @($r.Moves).Count | Should -Be 1
        $r.Moves[0].Id | Should -Be $script:id
        $r.Moves[0].FromPath | Should -BeExactly $from
        $r.Moves[0].ToPath | Should -BeExactly $script:item
    }

    It 'keeps a config-pinned ID with its configured outside entry' {
        $script:cfg.Pairs += @{ Name = 'Outside'; Local = $script:outside; Remote = (Get-PlainPlace -Path $script:outside); Priority = 2; Id = $script:id }
        $null = Write-DirectoryId -Path $script:item -Id $script:id -Kind pair -Set $false
        $r = Resolve-TargetDirectoryIds -Config $script:cfg -Region $script:region -Directories @('', 'Item') -Index $script:index -Searched $script:searched
        $r.Deferred | Should -BeFalse
        $newId = (Read-DirectoryId -Path $script:item).Id
        Test-FolderId $newId | Should -BeTrue
        $newId | Should -Not -Be $script:id
        $script:searched.Contains($newId) | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:outside '.pikpak-id') | Should -BeFalse
    }

    It 'leaves an other-kind identity marker untouched and reports its Problem' {
        $null = Write-DirectoryId -Path $script:item -Id $script:id -Kind private -Set $true
        $file = Join-Path $script:item '.pikpak-id'
        $hash = (Get-FileHash -LiteralPath $file).Hash
        $r = Resolve-TargetDirectoryIds -Config $script:cfg -Region $script:region -Directories @('', 'Item') -Index $script:index -Searched $script:searched
        @($r.Problems | Where-Object Path -eq $script:item).Kind | Should -Contain 'folder-identity-mismatch'
        (Get-FileHash -LiteralPath $file).Hash | Should -BeExactly $hash
        @($r.Dirs | Where-Object Rel -eq 'Item').Count | Should -Be 0
    }

    It 'defers a still-parked temp place after only its bounded probe' {
        $parked = Join-Path $script:target '.pikpak-move-parked'
        $flags = Get-PlaceFlags -Config $script:cfg -Path $parked
        $script:index[$script:id] = @{ Path = $parked; Kind = 'pair'; Flags = $flags }
        $script:parkedRemote = ConvertTo-RawPlace -Config $script:cfg -Path $parked -Flags $flags
        Mock Invoke-RcloneOutput { @{ ExitCode = 0; Output = [string[]]@('held.txt') } } -ParameterFilter {
            $Arguments[0] -eq 'lsf' -and $Arguments -contains $script:parkedRemote -and $Arguments -contains '--max-depth'
        }
        $r = Resolve-TargetDirectoryIds -Config $script:cfg -Region $script:region -Directories @('', 'Fresh') -Index $script:index -Searched $script:searched
        $r.Deferred | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:fresh '.pikpak-id') | Should -BeFalse
        $script:index[$script:id].Path | Should -BeExactly $parked
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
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

    It 'a corrupt index file never puts its content, a path or the file name in the log' {
        $script:logged = New-Object System.Collections.Generic.List[string]
        Mock Write-MirrorLog { $script:logged.Add([string]$Message) }
        $secret = 'D:\Parent\SecretVault'
        $json = '{"' + [guid]::NewGuid().ToString() + '":{"path":"' + $secret.Replace('\', '\\') + '","flags":"01","kind":"private"},,'
        $file = Join-Path $script:cfg.StateDir 'id-index.json'
        [IO.File]::WriteAllText($file, $json)
        (Get-IdIndex -Config $script:cfg).Count | Should -Be 0
        $script:logged.Count | Should -Be 1
        $script:logged[0] | Should -Not -Match 'SecretVault'
        $script:logged[0] | Should -Not -Match 'Parent'
        $script:logged[0] | Should -Not -Match ([regex]::Escape($script:cfg.StateDir))
        $script:logged[0] | Should -Not -Match 'id-index\.json'
        [IO.File]::Exists($file + '.bad') | Should -BeTrue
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

    It 'reads and writes index keys lower-cased' {
        $a = [guid]::NewGuid().ToString()
        $json = '{"' + $a.ToUpperInvariant() + '":{"path":"D:\\ok","flags":"0","kind":"pair"}}'
        [IO.File]::WriteAllText((Join-Path $script:cfg.StateDir 'id-index.json'), $json)
        $got = Get-IdIndex -Config $script:cfg
        $got.ContainsKey($a) | Should -BeTrue
        $idx = New-OrdinalTable
        $idx[$a.ToUpperInvariant()] = @{ Path = 'D:\x'; Flags = '0'; Kind = 'pair' }
        Save-IdIndex -Config $script:cfg -Index $idx
        [IO.File]::ReadAllText((Join-Path $script:cfg.StateDir 'id-index.json')) | Should -Match ([regex]::Escape($a))
        (Get-IdIndex -Config $script:cfg).ContainsKey($a) | Should -BeTrue
    }

    It 'an unreadable index file is kept as id-index.json.bad' {
        Mock Write-MirrorLog { }
        $file = Join-Path $script:cfg.StateDir 'id-index.json'
        [IO.File]::WriteAllText($file, '{ not json ][')
        (Get-IdIndex -Config $script:cfg).Count | Should -Be 0
        [IO.File]::ReadAllText($file + '.bad') | Should -BeExactly '{ not json ]['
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

    It 'Get-PlaceFlags and ConvertTo-RawPlace take prebuilt tree entries' {
        $entries = @(Get-TreeEntries -Config $script:cfg)
        Mock Get-TreeEntries { throw 'must not be built again' }
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("E `t enc-E") } }
        Get-PlaceFlags -Config $script:cfg -Path 'D:\Parent\E\B' -Entries $entries | Should -Be '010'
        ConvertTo-RawPlace -Config $script:cfg -Path 'D:\Parent\E\B' -Flags '010' -Entries $entries | Should -Be 'pikpak:PC-Mirror/D/Parent/enc-E/B'
    }

    It 'ConvertTo-RawPlace -AsGiven keeps the given case of every segment, also under an 8.3 short folder name' {
        $long = Join-Path $TestDrive 'A long folder name for 8dot3'
        New-Item -ItemType Directory -Path (Join-Path $long 'y\X') -Force | Out-Null
        $short = (New-Object -ComObject Scripting.FileSystemObject).GetFolder($long).ShortPath
        if ($short -ceq $long) { Set-ItResult -Skipped -Because '8.3 names are off on this volume'; return }
        $given = Join-Path $short 'y\x'
        $flags = '0' * (@($given.Split('\') | Where-Object { $_ }).Count - 1)
        $raw = ConvertTo-RawPlace -Config $script:cfg -Path $given -Flags $flags -AsGiven
        $raw | Should -BeLike '*/A long folder name for 8dot3/y/x'
        $raw.EndsWith('/y/x', [StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'ConvertTo-RawPlace rejects flags that do not match the path' {
        { ConvertTo-RawPlace -Config $script:cfg -Path 'D:\Parent\E' -Flags '0' } | Should -Throw
    }
}

Describe 'Reconcile: Update-DirectoryIds ensures IDs and settles copied folders over the whole run' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        function script:New-Dirs([string]$Root, [string[]]$Rels) {
            New-Item -ItemType Directory -Path $Root -Force | Out-Null
            foreach ($r in $Rels) { if ($r -ne '') { New-Item -ItemType Directory -Path (Join-Path $Root $r) -Force | Out-Null } }
        }
        function script:Get-IdB64([string]$Dir) { [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $Dir '.pikpak-id'))) }
        function script:Set-Ids([string]$Root, [string[]]$Rels, [string]$Id) {
            foreach ($p in $Rels) {
                $d = $Root
                if ($p -ne '') { $d = Join-Path $Root $p }
                Write-DirectoryId -Path $d -Id $Id -Kind pair -Set $false | Out-Null
            }
        }
        function script:New-Root([string]$Prefix) { Join-Path $TestDrive ($Prefix + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
        function script:Assert-UniqueIds($Dirs) {
            $ids = @($Dirs | ForEach-Object { $_.Id })
            @($ids | Sort-Object -Unique).Count | Should -Be $ids.Count
        }
    }
    BeforeEach {
        Mock Write-MirrorLog { }
        $script:root = New-Root 'R'
        $script:cfgId = [guid]::NewGuid().ToString()
        $script:cfg = @{
            Remote = 'pikpak'; MirrorRoot = 'PC-Mirror'
            StateDir = (Join-Path $TestDrive ('state' + [guid]::NewGuid().ToString('N')))
            Pairs = @(@{ Name = 'P'; Local = $script:root; Remote = 'x'; Priority = 1; Id = $script:cfgId })
            PrivatePaths = @()
        }
        $script:region = @{ Kind = 'pair'; Local = $script:root; StateKey = 'kR'; Id = $script:cfgId }
        $script:TreeCryptCache = $null
    }

    It 'takes -Config, -Listings and -Index (mandatory), and no -Seen' {
        $c = Get-Command Update-DirectoryIds
        foreach ($n in @('Config', 'Listings', 'Index')) {
            @($c.Parameters[$n].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count | Should -Be 1
        }
        $c.Parameters.ContainsKey('Seen') | Should -BeFalse
    }

    It 'gives new directories IDs (New), and the root the config Id with Set' {
        $rels = @('', 'a', 'a\b')
        New-Dirs $script:root $rels
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index (New-OrdinalTable)
        @($r.Problems).Count | Should -Be 0
        $d = @($r.Dirs)
        $d.Count | Should -Be 3
        $d[0].Rel | Should -Be ''
        $d[0].Path | Should -Be $script:root
        $d[0].Id | Should -Be $script:cfgId
        $d[0].Set | Should -BeTrue
        $d[0].New | Should -BeTrue
        $d[1].Rel | Should -Be 'a'
        $d[1].Path | Should -Be (Join-Path $script:root 'a')
        (Test-FolderId $d[1].Id) | Should -BeTrue
        $d[1].Set | Should -BeFalse
        $d[1].New | Should -BeTrue
        $d[2].New | Should -BeTrue
        foreach ($e in $d) {
            $e.StateKey | Should -Be 'kR'
            $e.Kind | Should -Be 'pair'
            $e.Flags | Should -Be (Get-PlaceFlags -Config $script:cfg -Path $e.Path)
            $f = Read-DirectoryId -Path $e.Path
            $f.Id | Should -Be $e.Id
            $f.Kind | Should -Be 'pair'
            $f.Set | Should -Be $e.Set
        }
        Assert-UniqueIds $d
    }

    It 'rewrites a different root ID to the config Id and keeps the other directories IDs' {
        $rels = @('', 'a')
        New-Dirs $script:root $rels
        $old = [guid]::NewGuid().ToString(); $aId = [guid]::NewGuid().ToString()
        Write-DirectoryId -Path $script:root -Id $old -Kind pair -Set $true | Out-Null
        Write-DirectoryId -Path (Join-Path $script:root 'a') -Id $aId -Kind private -Set $false | Out-Null
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index (New-OrdinalTable)
        $d = @($r.Dirs)
        $d[0].Id | Should -Be $script:cfgId
        $d[0].New | Should -BeFalse
        (Read-DirectoryId -Path $script:root).Id | Should -Be $script:cfgId
        $d[1].Id | Should -Be $aId
        $d[1].New | Should -BeFalse
        # The kind is the region's.
        (Read-DirectoryId -Path (Join-Path $script:root 'a')).Kind | Should -Be 'pair'
    }

    It 'a root without a config Id keeps or gets its own ID' {
        $script:region.Id = $null
        $script:cfg.Pairs[0].Id = $null
        New-Dirs $script:root @('')
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = @('') }) -Index (New-OrdinalTable)
        (Test-FolderId @($r.Dirs)[0].Id) | Should -BeTrue
        @($r.Dirs)[0].Set | Should -BeTrue
        @($r.Dirs)[0].New | Should -BeTrue
    }

    It 'a copied folder a2 (index has a): a keeps its IDs, a2 and its children get new ones' {
        $rels = @('', 'a', 'a\x', 'a2', 'a2\x')
        New-Dirs $script:root $rels
        $aId = [guid]::NewGuid().ToString(); $xId = [guid]::NewGuid().ToString()
        Set-Ids $script:root @('a', 'a2') $aId
        Set-Ids $script:root @('a\x', 'a2\x') $xId
        $idx = New-OrdinalTable
        $idx[$aId] = @{ Path = (Join-Path $script:root 'a'); Flags = '0'; Kind = 'pair' }
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index $idx
        @($r.Problems).Count | Should -Be 0
        $d = @($r.Dirs)
        $d[1].Id | Should -Be $aId; $d[1].New | Should -BeFalse
        $d[2].Id | Should -Be $xId; $d[2].New | Should -BeFalse
        $d[3].Id | Should -Not -Be $aId; $d[3].New | Should -BeTrue
        $d[4].Id | Should -Not -Be $xId; $d[4].New | Should -BeTrue
        (Read-DirectoryId -Path (Join-Path $script:root 'a2')).Id | Should -Be $d[3].Id
        (Read-DirectoryId -Path (Join-Path $script:root 'a2\x')).Id | Should -Be $d[4].Id
        (Read-DirectoryId -Path (Join-Path $script:root 'a')).Id | Should -Be $aId
        Assert-UniqueIds $d
    }

    It 'a copy listed before the original (index has the original): the copy and its children are renewed' {
        $rels = @('', 'Copy of a', 'Copy of a\x', 'a', 'a\x')
        New-Dirs $script:root $rels
        $aId = [guid]::NewGuid().ToString(); $xId = [guid]::NewGuid().ToString()
        Set-Ids $script:root @('a', 'Copy of a') $aId
        Set-Ids $script:root @('a\x', 'Copy of a\x') $xId
        $idx = New-OrdinalTable
        # Mis-cased: compared case-insensitively.
        $idx[$aId] = @{ Path = (Join-Path $script:root 'a').ToUpperInvariant(); Flags = '0'; Kind = 'pair' }
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index $idx
        $d = @($r.Dirs)
        $d[1].Id | Should -Not -Be $aId; $d[1].New | Should -BeTrue
        $d[2].Id | Should -Not -Be $xId; $d[2].New | Should -BeTrue
        $d[3].Id | Should -Be $aId; $d[3].New | Should -BeFalse
        $d[4].Id | Should -Be $xId; $d[4].New | Should -BeFalse
    }

    It 'both copies unindexed: the first keeps the IDs, the second is renewed' {
        $rels = @('', 'a', 'a\x', 'b', 'b\x')
        New-Dirs $script:root $rels
        $aId = [guid]::NewGuid().ToString(); $xId = [guid]::NewGuid().ToString()
        Set-Ids $script:root @('a', 'b') $aId
        Set-Ids $script:root @('a\x', 'b\x') $xId
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index (New-OrdinalTable)
        @($r.Problems).Count | Should -Be 0
        $d = @($r.Dirs)
        $d[1].Id | Should -Be $aId
        $d[2].Id | Should -Be $xId
        $d[3].Id | Should -Not -Be $aId; $d[3].New | Should -BeTrue
        $d[4].Id | Should -Not -Be $xId; $d[4].New | Should -BeTrue
        (Read-DirectoryId -Path (Join-Path $script:root 'b\x')).Id | Should -Be $d[4].Id
    }

    It 'a duplicate across regions (unindexed): the earlier region keeps it, no two Dirs share an ID' {
        $other = New-Root 'O'
        New-Dirs $other @('', 'a')
        New-Dirs $script:root @('', 'a')
        $aId = [guid]::NewGuid().ToString()
        Set-Ids $other @('a') $aId
        Set-Ids $script:root @('a') $aId
        $oRegion = @{ Kind = 'private'; Local = $other; StateKey = 'kO'; Id = $null }
        $r = Update-DirectoryIds -Config $script:cfg -Index (New-OrdinalTable) -Listings @(
            @{ Region = $oRegion; Directories = @('', 'a') }, @{ Region = $script:region; Directories = @('', 'a') })
        $d = @($r.Dirs)
        $d.Count | Should -Be 4
        $d[1].StateKey | Should -Be 'kO'
        $d[1].Id | Should -Be $aId
        $d[3].StateKey | Should -Be 'kR'
        $d[3].Id | Should -Not -Be $aId
        $d[3].New | Should -BeTrue
        Assert-UniqueIds $d
    }

    It 'an earlier region''s holder gives up the ID when the index has it in a later region, and Dirs agree' {
        $other = New-Root 'O'
        New-Dirs $other @('')
        New-Dirs $script:root @('', 'a')
        $aId = [guid]::NewGuid().ToString()
        Set-Ids $script:root @('a') $aId
        Write-DirectoryId -Path $other -Id $aId -Kind private -Set $true | Out-Null
        $oRegion = @{ Kind = 'private'; Local = $other; StateKey = 'kO'; Id = $null }
        $idx = New-OrdinalTable
        $idx[$aId] = @{ Path = (Join-Path $script:root 'a'); Flags = '0'; Kind = 'pair' }
        $r = Update-DirectoryIds -Config $script:cfg -Index $idx -Listings @(
            @{ Region = $oRegion; Directories = @('') }, @{ Region = $script:region; Directories = @('', 'a') })
        $d = @($r.Dirs)
        $d[0].Path | Should -Be $other
        $d[0].Id | Should -Not -Be $aId
        $d[0].New | Should -BeTrue
        (Read-DirectoryId -Path $other).Id | Should -Be $d[0].Id
        (Read-DirectoryId -Path $other).Kind | Should -Be 'private'
        $d[2].Id | Should -Be $aId
        $d[2].New | Should -BeFalse
        Assert-UniqueIds $d
    }

    It 'a set-up root copied into another region (unindexed, both orders) keeps its config Id; the copy is renewed' {
        foreach ($order in @('copy-first', 'root-first')) {
            $rA = New-Root 'A'; $rB = New-Root 'B'
            $idA = [guid]::NewGuid().ToString(); $idB = [guid]::NewGuid().ToString(); $xId = [guid]::NewGuid().ToString()
            New-Dirs $rA @('', 'x')
            New-Dirs $rB @('', 'A2', 'A2\x')
            Write-DirectoryId -Path $rA -Id $idA -Kind pair -Set $true | Out-Null
            Write-DirectoryId -Path $rB -Id $idB -Kind pair -Set $true | Out-Null
            Write-DirectoryId -Path (Join-Path $rB 'A2') -Id $idA -Kind pair -Set $true | Out-Null
            Set-Ids $rA @('x') $xId
            Set-Ids $rB @('A2\x') $xId
            $script:cfg.Pairs = @(
                @{ Name = 'A'; Local = $rA; Remote = 'a'; Priority = 1; Id = $idA },
                @{ Name = 'B'; Local = $rB; Remote = 'b'; Priority = 1; Id = $idB })
            $la = @{ Region = @{ Kind = 'pair'; Local = $rA; StateKey = 'kA'; Id = $idA }; Directories = @('', 'x') }
            $lb = @{ Region = @{ Kind = 'pair'; Local = $rB; StateKey = 'kB'; Id = $idB }; Directories = @('', 'A2', 'A2\x') }
            $listings = @($la, $lb)
            if ($order -eq 'copy-first') { $listings = @($lb, $la) }
            $r = Update-DirectoryIds -Config $script:cfg -Listings $listings -Index (New-OrdinalTable)
            @($r.Problems).Count | Should -Be 0
            $d = @($r.Dirs)
            $byPath = @{}
            foreach ($e in $d) { $byPath[$e.Path] = $e }
            $byPath[$rA].Id | Should -Be $idA
            $byPath[$rA].Set | Should -BeTrue
            (Read-DirectoryId -Path $rA).Id | Should -Be $idA
            $byPath[(Join-Path $rA 'x')].Id | Should -Be $xId
            $a2 = $byPath[(Join-Path $rB 'A2')]
            $a2.Id | Should -Not -Be $idA
            $a2.Set | Should -BeFalse
            $a2.New | Should -BeTrue
            (Read-DirectoryId -Path (Join-Path $rB 'A2')).Id | Should -Be $a2.Id
            (Read-DirectoryId -Path (Join-Path $rB 'A2')).Set | Should -BeFalse
            $byPath[(Join-Path $rB 'A2\x')].Id | Should -Not -Be $xId
            Assert-UniqueIds $d
        }
    }

    It 'the index at a third path: one Problem for the top-most directory, files untouched' {
        $rels = @('', 'a', 'a\x', 'b', 'b\x')
        New-Dirs $script:root $rels
        $aId = [guid]::NewGuid().ToString(); $xId = [guid]::NewGuid().ToString()
        Set-Ids $script:root @('a', 'b') $aId
        Set-Ids $script:root @('a\x', 'b\x') $xId
        $before = @{}
        foreach ($p in @('a', 'a\x', 'b', 'b\x')) { $before[$p] = Get-IdB64 (Join-Path $script:root $p) }
        $idx = New-OrdinalTable
        $idx[$aId] = @{ Path = (Join-Path $script:root 'old'); Flags = '0'; Kind = 'pair' }
        $idx[$xId] = @{ Path = (Join-Path $script:root 'old\x'); Flags = '00'; Kind = 'pair' }
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index $idx
        $pr = @($r.Problems)
        $pr.Count | Should -Be 1
        $pr[0].StateKey | Should -Be 'kR'
        $pr[0].Path | Should -Be (Join-Path $script:root 'a')
        $pr[0].Id | Should -Be $aId
        $pr[0].Message | Should -Be ('Two folders carry the same ID: {0} and {1}. Open PikPak Sync to choose.' -f (Join-Path $script:root 'a'), (Join-Path $script:root 'b'))
        foreach ($p in @('a', 'a\x', 'b', 'b\x')) { Get-IdB64 (Join-Path $script:root $p) | Should -Be $before[$p] }
        # Both holders and the folders under them are neither written nor returned.
        @($r.Dirs | ForEach-Object { $_.Rel }) | Should -Be @('')
        Assert-UniqueIds @($r.Dirs)
    }

    It 'CASE3: a child ID indexed at the later copy does not rewrite anything under the unsettled pair' {
        $rels = @('', 'a', 'a\x', 'b', 'b\x')
        New-Dirs $script:root $rels
        $aId = [guid]::NewGuid().ToString(); $xId = [guid]::NewGuid().ToString()
        Set-Ids $script:root @('a', 'b') $aId
        Set-Ids $script:root @('a\x', 'b\x') $xId
        $before = @{}
        foreach ($p in @('a', 'a\x', 'b', 'b\x')) { $before[$p] = Get-IdB64 (Join-Path $script:root $p) }
        $idx = New-OrdinalTable
        $idx[$aId] = @{ Path = (Join-Path $script:root 'old'); Flags = '0'; Kind = 'pair' }
        $idx[$xId] = @{ Path = (Join-Path $script:root 'b\x'); Flags = '00'; Kind = 'pair' }
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index $idx
        @($r.Problems).Count | Should -Be 1
        @($r.Problems)[0].Path | Should -Be (Join-Path $script:root 'a')
        foreach ($p in @('a', 'a\x', 'b', 'b\x')) { Get-IdB64 (Join-Path $script:root $p) | Should -Be $before[$p] }
        Assert-UniqueIds @($r.Dirs)
    }

    It 'an unsettled pair gives the same result for both region orders, and an ID indexed inside it stays unsettled' {
        $results = @{}
        foreach ($order in @('R1-first', 'R2-first')) {
            $r1 = New-Root 'P'; $r2 = New-Root 'Q'
            $id1 = [guid]::NewGuid().ToString(); $id2 = [guid]::NewGuid().ToString()
            $aId = [guid]::NewGuid().ToString(); $xId = [guid]::NewGuid().ToString()
            New-Dirs $r1 @('', 'o')
            New-Dirs $r2 @('', 'a', 'a\x', 'b', 'c')
            Set-Ids $r1 @('o') $xId
            Set-Ids $r2 @('a\x', 'c') $xId
            Set-Ids $r2 @('a', 'b') $aId
            $script:cfg.Pairs = @(
                @{ Name = 'P'; Local = $r1; Remote = 'p'; Priority = 1; Id = $id1 },
                @{ Name = 'Q'; Local = $r2; Remote = 'q'; Priority = 1; Id = $id2 })
            $l1 = @{ Region = @{ Kind = 'pair'; Local = $r1; StateKey = 'k1'; Id = $id1 }; Directories = @('', 'o') }
            $l2 = @{ Region = @{ Kind = 'pair'; Local = $r2; StateKey = 'k2'; Id = $id2 }; Directories = @('', 'a', 'a\x', 'b', 'c') }
            $idx = New-OrdinalTable
            $idx[$xId] = @{ Path = (Join-Path $r2 'a\x'); Flags = '00'; Kind = 'pair' }
            $idx[$aId] = @{ Path = (Join-Path $r2 'old'); Flags = '0'; Kind = 'pair' }
            $watched = @((Join-Path $r1 'o'), (Join-Path $r2 'a'), (Join-Path $r2 'a\x'), (Join-Path $r2 'b'), (Join-Path $r2 'c'))
            $before = @{}
            foreach ($p in $watched) { $before[$p] = Get-IdB64 $p }
            $listings = @($l1, $l2)
            if ($order -eq 'R2-first') { $listings = @($l2, $l1) }
            $r = Update-DirectoryIds -Config $script:cfg -Listings $listings -Index $idx
            foreach ($p in $watched) { Get-IdB64 $p | Should -Be $before[$p] }
            $pr = @($r.Problems)
            $pr.Count | Should -Be 1
            $pr[0].Path | Should -Be (Join-Path $r2 'a')
            $paths = @($r.Dirs | ForEach-Object { $_.Path.Replace($r1, 'R1').Replace($r2, 'R2') } | Sort-Object)
            # The pair, R1\o (its ID indexed inside the pair) and R2\c are neither written nor returned.
            $paths | Should -Be @('R1', 'R2')
            Assert-UniqueIds @($r.Dirs)
            $results[$order] = ($paths -join '|')
        }
        $results['R1-first'] | Should -Be $results['R2-first']
    }

    It 'two contested IDs that depend on each other give the same Problems and Dirs for both region orders' {
        $results = @{}
        foreach ($order in @('R1-first', 'R2-first')) {
            $r1 = New-Root 'P'; $r2 = New-Root 'Q'
            $yId = [guid]::NewGuid().ToString(); $xId = [guid]::NewGuid().ToString()
            New-Dirs $r1 @('', 'a2')
            New-Dirs $r2 @('', 'b1', 'b1\a1', 'b2')
            Set-Ids $r2 @('b1', 'b2') $yId
            Set-Ids $r2 @('b1\a1') $xId
            Set-Ids $r1 @('a2') $xId
            $script:cfg.Pairs = @()
            $idx = New-OrdinalTable
            $idx[$yId] = @{ Path = (Join-Path $r1 'a2\deep'); Flags = '00'; Kind = 'private' }
            $idx[$xId] = @{ Path = (Join-Path $r2 'oldx'); Flags = '00'; Kind = 'private' }
            $l1 = @{ Region = @{ Kind = 'private'; Local = $r1; StateKey = 'k1'; Id = $null }; Directories = @('', 'a2') }
            $l2 = @{ Region = @{ Kind = 'private'; Local = $r2; StateKey = 'k2'; Id = $null }; Directories = @('', 'b1', 'b1\a1', 'b2') }
            $watched = @((Join-Path $r1 'a2'), (Join-Path $r2 'b1'), (Join-Path $r2 'b1\a1'), (Join-Path $r2 'b2'))
            $before = @{}
            foreach ($p in $watched) { $before[$p] = Get-IdB64 $p }
            $listings = @($l1, $l2)
            if ($order -eq 'R2-first') { $listings = @($l2, $l1) }
            $r = Update-DirectoryIds -Config $script:cfg -Listings $listings -Index $idx
            foreach ($p in $watched) { Get-IdB64 $p | Should -Be $before[$p] }
            $norm = { param($s) $s.Replace($r1, 'R1').Replace($r2, 'R2') }
            $probs = @($r.Problems | ForEach-Object { (& $norm $_.Path) + ' ' + $(if ($_.Id -eq $xId) { 'X' } else { 'Y' }) + ' ' + (& $norm $_.Message) } | Sort-Object)
            $probs | Should -Be @(
                ('R1\a2 X Two folders carry the same ID: R1\a2 and R2\b1\a1. Open PikPak Sync to choose.'),
                ('R2\b1 Y Two folders carry the same ID: R2\b1 and R2\b2. Open PikPak Sync to choose.'))
            $paths = @($r.Dirs | ForEach-Object { & $norm $_.Path } | Sort-Object)
            $paths | Should -Be @('R1', 'R2')
            $results[$order] = (($probs -join '|') + '#' + ($paths -join '|'))
        }
        $results['R1-first'] | Should -Be $results['R2-first']
    }

    It 'a nested same-kind set-up folder carries its config Id with Set' {
        $nestedId = [guid]::NewGuid().ToString()
        $rels = @('', 'n', 'n\x')
        New-Dirs $script:root $rels
        $old = [guid]::NewGuid().ToString()
        Write-DirectoryId -Path (Join-Path $script:root 'n') -Id $old -Kind pair -Set $false | Out-Null
        $script:cfg.Pairs = @($script:cfg.Pairs[0], @{ Name = 'N'; Local = (Join-Path $script:root 'n'); Remote = 'x/n'; Priority = 1; Id = $nestedId.ToUpperInvariant() })
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index (New-OrdinalTable)
        @($r.Problems).Count | Should -Be 0
        $d = @($r.Dirs)
        $d[1].Id | Should -BeExactly $nestedId
        $d[1].Set | Should -BeTrue
        $f = Read-DirectoryId -Path (Join-Path $script:root 'n')
        $f.Id | Should -BeExactly $nestedId
        $f.Set | Should -BeTrue
        $d[2].Set | Should -BeFalse
    }

    It 'compares config Ids lower-cased: an upper-cased config Id pins its folder' {
        $script:region.Id = $script:cfgId.ToUpperInvariant()
        $script:cfg.Pairs[0].Id = $script:cfgId.ToUpperInvariant()
        New-Dirs $script:root @('')
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = @('') }) -Index (New-OrdinalTable)
        @($r.Dirs)[0].Id | Should -BeExactly $script:cfgId
        (Read-DirectoryId -Path $script:root).Id | Should -BeExactly $script:cfgId
    }

    It 'marks the IDs it creates as Minted (not a root that took its config Id, not an existing ID)' {
        $rels = @('', 'a', 'b')
        New-Dirs $script:root $rels
        $bId = [guid]::NewGuid().ToString()
        Write-DirectoryId -Path (Join-Path $script:root 'b') -Id $bId -Kind pair -Set $false | Out-Null
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index (New-OrdinalTable)
        $d = @($r.Dirs)
        $d[0].Minted | Should -BeFalse
        $d[1].Minted | Should -BeTrue
        $d[2].Minted | Should -BeFalse
    }

    It 'never overwrites an ID file set up as the other kind: a Problem for its region, its subtree untouched' {
        $rels = @('', 'a', 'S', 'S\in')
        New-Dirs $script:root $rels
        $sId = [guid]::NewGuid().ToString(); $inId = [guid]::NewGuid().ToString()
        Write-DirectoryId -Path (Join-Path $script:root 'S') -Id $sId -Kind private -Set $true | Out-Null
        Write-DirectoryId -Path (Join-Path $script:root 'S\in') -Id $inId -Kind private -Set $false | Out-Null
        $before = @{}
        foreach ($p in @('S', 'S\in')) { $before[$p] = Get-IdB64 (Join-Path $script:root $p) }
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index (New-OrdinalTable)
        foreach ($p in @('S', 'S\in')) { Get-IdB64 (Join-Path $script:root $p) | Should -Be $before[$p] }
        $pr = @($r.Problems)
        $pr.Count | Should -Be 1
        $pr[0].StateKey | Should -Be 'kR'
        $pr[0].Kind | Should -Be 'folder-identity-mismatch'
        $pr[0].Message | Should -BeExactly ('The folder {0} was set up as an encrypted folder elsewhere; it was not changed. Open PikPak Sync to sort it out.' -f (Join-Path $script:root 'S'))
        @($r.Dirs | ForEach-Object { $_.Rel }) | Should -Be @('', 'a')
    }

    It 'rewrites an ID file set up as the other kind when the index has it at this very path (its kind was changed in place)' {
        $rels = @('', 'S')
        New-Dirs $script:root $rels
        $sId = [guid]::NewGuid().ToString()
        Write-DirectoryId -Path (Join-Path $script:root 'S') -Id $sId -Kind private -Set $true | Out-Null
        $idx = New-OrdinalTable
        $idx[$sId] = @{ Path = (Join-Path $script:root 'S'); Flags = '1'; Kind = 'private' }
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index $idx
        @($r.Problems).Count | Should -Be 0
        $f = Read-DirectoryId -Path (Join-Path $script:root 'S')
        $f.Id | Should -Be $sId
        $f.Kind | Should -Be 'pair'
        $f.Set | Should -BeFalse
    }

    It 'reports every path a blocked ID touches: all holders, the spread and the index paths' {
        $r1 = New-Root 'P'; $r2 = New-Root 'Q'; $r3 = New-Root 'Z'
        $aId = [guid]::NewGuid().ToString(); $xId = [guid]::NewGuid().ToString()
        New-Dirs $r1 @('', 'o')
        New-Dirs $r2 @('', 'a', 'a\x')
        New-Dirs $r3 @('', 'b')
        Set-Ids $r1 @('o') $xId
        Set-Ids $r2 @('a\x') $xId
        Set-Ids $r2 @('a') $aId
        Set-Ids $r3 @('b') $aId
        $script:cfg.Pairs = @()
        $idx = New-OrdinalTable
        $idx[$aId] = @{ Path = 'X:\elsewhere\old'; Flags = '00'; Kind = 'pair' }
        $idx[$xId] = @{ Path = (Join-Path $r2 'a\x'); Flags = '00'; Kind = 'pair' }
        $mk = { param($r, $k, $rels) @{ Region = @{ Kind = 'pair'; Local = $r; StateKey = $k; Id = $null }; Directories = $rels } }
        $r = Update-DirectoryIds -Config $script:cfg -Index $idx -Listings @((& $mk $r1 'k1' @('', 'o')), (& $mk $r2 'k2' @('', 'a', 'a\x')), (& $mk $r3 'k3' @('', 'b')))
        $bp = @($r.BlockedPaths)
        foreach ($p in @((Join-Path $r1 'o'), (Join-Path $r2 'a'), (Join-Path $r2 'a\x'), (Join-Path $r3 'b'), 'X:\elsewhere\old')) { $bp | Should -Contain $p }
        @($r.Dirs | ForEach-Object { $_.Path } | Sort-Object) | Should -Be @(@($r1, $r2, $r3) | Sort-Object)
    }

    It 'builds the tree entries once, or not at all with -Entries' {
        $rels = @('', 'a', 'a\b', 'c')
        New-Dirs $script:root $rels
        $entries = @(Get-TreeEntries -Config $script:cfg)
        Mock Get-TreeEntries { @() }
        $null = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index (New-OrdinalTable)
        Should -Invoke Get-TreeEntries -Times 1 -Exactly
        $null = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index (New-OrdinalTable) -Entries $entries
        Should -Invoke Get-TreeEntries -Times 1 -Exactly
    }

    It 'a directory whose ID cannot be written is a Problem, not an abort' {
        $rels = @('', 'a', 'gone')
        New-Dirs $script:root @('', 'a')
        $r = Update-DirectoryIds -Config $script:cfg -Listings @(@{ Region = $script:region; Directories = $rels }) -Index (New-OrdinalTable)
        $gone = Join-Path $script:root 'gone'
        $pr = @($r.Problems)
        $pr.Count | Should -Be 1
        $pr[0].Path | Should -Be $gone
        $pr[0].StateKey | Should -Be 'kR'
        $pr[0].Message | Should -Be ('Could not write the folder ID in {0}.' -f $gone)
        @($r.Dirs | ForEach-Object { $_.Rel }) | Should -Be @('', 'a')
    }
}


Describe 'Reconcile: Get-ReconcilePlan plans PikPak moves from the PC tree' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        function script:D([string]$Path, [string]$Id, [string]$Flags = '', [string]$Kind = 'pair', [bool]$New = $false) {
            @{ StateKey = 'k'; Rel = ''; Path = $Path; Id = $Id; Kind = $Kind; Set = $false; Flags = $Flags; New = $New }
        }
        function script:E([string]$Path, [string]$Flags = '', [string]$Kind = 'pair') {
            @{ Path = $Path; Flags = $Flags; Kind = $Kind }
        }
        function script:Idx([hashtable]$Map) {
            $t = New-OrdinalTable
            foreach ($k in $Map.Keys) { $t[$k] = $Map[$k] }
            , $t
        }
    }

    It 'an unchanged tree plans nothing' {
        $ix = Idx @{ 'I1' = (E 'D:\P' '0'); 'I2' = (E 'D:\P\a' '00') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P' 'I1' '0'), (D 'D:\P\a' 'I2' '00')) -Index $ix
        @($p.Moves).Count | Should -Be 0
        @($p.Unknown).Count | Should -Be 0
    }

    It 'a moved directory is one move' {
        $ix = Idx @{ 'I1' = (E 'D:\P' '0'); 'I2' = (E 'D:\P\a' '00') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P' 'I1' '0'), (D 'D:\P\x' 'I3' '00' 'pair' $true), (D 'D:\P\x\a' 'I2' '000')) -Index $ix
        @($p.Moves).Count | Should -Be 1
        $m = $p.Moves[0]
        $m.Id | Should -Be 'I2'
        $m.FromPath | Should -Be 'D:\P\a'
        $m.FromFlags | Should -Be '00'
        $m.ToPath | Should -Be 'D:\P\x\a'
        $m.ToFlags | Should -Be '000'
        $m.CaseOnly | Should -BeFalse
        @($p.Unknown).Count | Should -Be 0
    }

    It 'a parent and its child moved together plan only the parent move' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00'); 'I2' = (E 'D:\P\a\b' '000'); 'I3' = (E 'D:\P\a\b\c' '0000') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\z\a' 'I1' '000'), (D 'D:\P\z\a\b' 'I2' '0000'), (D 'D:\P\z\a\b\c' 'I3' '00000')) -Index $ix
        @($p.Moves).Count | Should -Be 1
        $p.Moves[0].Id | Should -Be 'I1'
    }

    It 'a child that moved elsewhere inside a moved parent is a move of its own' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00'); 'I2' = (E 'D:\P\a\b' '000') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\z\a' 'I1' '000'), (D 'D:\P\z\a\q' 'I2' '0000')) -Index $ix
        @($p.Moves | ForEach-Object { $_.Id }) | Should -Be @('I1', 'I2')
        $p.Moves[1].FromPath | Should -Be 'D:\P\z\a\b'
        $p.Moves[1].ToPath | Should -Be 'D:\P\z\a\q'
    }

    It 'a child whose flags changed under a moved parent is a move of its own' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00'); 'I2' = (E 'D:\P\a\b' '000') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\z\a' 'I1' '000'), (D 'D:\P\z\a\b' 'I2' '0001')) -Index $ix
        @($p.Moves | ForEach-Object { $_.Id }) | Should -Be @('I1', 'I2')
        $p.Moves[1].FromFlags | Should -Be '0000'
    }

    It 'plans a parent before its child whatever the order of the list' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00'); 'I2' = (E 'D:\P\a\b' '000') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\z\a\b' 'I2' '0000'), (D 'D:\P\z\a' 'I1' '000')) -Index $ix
        @($p.Moves | ForEach-Object { $_.Id }) | Should -Be @('I1')
    }

    It 'a nested region root is judged after the outer directory that holds it' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00'); 'I2' = (E 'D:\P\a\inner' '000') }
        # The inner region is listed first (run order), the outer directory second.
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\z\a\inner' 'I2' '0000'), (D 'D:\P\z\a' 'I1' '000')) -Index $ix
        @($p.Moves | ForEach-Object { $_.Id }) | Should -Be @('I1')
    }

    It 'a kind change plans no move' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00' 'pair') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\x\a' 'I1' '000' 'private')) -Index $ix
        @($p.Moves).Count | Should -Be 0
        @($p.Unknown).Count | Should -Be 0
    }

    It 'a case-only rename is a CaseOnly move' {
        $ix = Idx @{ 'I1' = (E 'D:\P\Abc' '00') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\abc' 'I1' '00')) -Index $ix
        @($p.Moves).Count | Should -Be 1
        $p.Moves[0].CaseOnly | Should -BeTrue
        $p.Moves[0].FromPath | Should -Be 'D:\P\Abc'
        $p.Moves[0].ToPath | Should -Be 'D:\P\abc'
    }

    It 'a case-only rename of a parent explains its children' {
        $ix = Idx @{ 'I1' = (E 'D:\P\Abc' '00'); 'I2' = (E 'D:\P\Abc\k' '000') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\abc' 'I1' '00'), (D 'D:\P\abc\k' 'I2' '000')) -Index $ix
        @($p.Moves | ForEach-Object { $_.Id }) | Should -Be @('I1')
    }

    It 'a child renamed in case under a moved parent is a move of its own' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00'); 'I2' = (E 'D:\P\a\K' '000') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\z\a' 'I1' '000'), (D 'D:\P\z\a\k' 'I2' '0000')) -Index $ix
        @($p.Moves | ForEach-Object { $_.Id }) | Should -Be @('I1', 'I2')
        $p.Moves[1].CaseOnly | Should -BeTrue
        $p.Moves[1].FromPath | Should -Be 'D:\P\z\a\K'
        $p.Moves[1].ToPath | Should -Be 'D:\P\z\a\k'
    }

    It 'a flags-only change is a real move, not CaseOnly' {
        $ix = Idx @{ 'I1' = (E 'D:\P\E\B' '010') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\E\B' 'I1' '000')) -Index $ix
        @($p.Moves).Count | Should -Be 1
        $p.Moves[0].FromFlags | Should -Be '010'
        $p.Moves[0].ToFlags | Should -Be '000'
        $p.Moves[0].CaseOnly | Should -BeFalse
    }

    It 'a directory left at its old path while its parent moved away is moved back, after the parent' {
        # a renamed to b, a new folder a created, c moved into it: plan a -> b, then b\c -> a\c.
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00'); 'I2' = (E 'D:\P\a\c' '000') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\b' 'I1' '00'), (D 'D:\P\a' 'I5' '00' 'pair' $true), (D 'D:\P\a\c' 'I2' '000')) -Index $ix
        @($p.Moves).Count | Should -Be 2
        $p.Moves[0].Id | Should -Be 'I1'
        $p.Moves[0].FromPath | Should -Be 'D:\P\a'
        $p.Moves[0].ToPath | Should -Be 'D:\P\b'
        $p.Moves[1].Id | Should -Be 'I2'
        $p.Moves[1].FromPath | Should -Be 'D:\P\b\c'
        $p.Moves[1].FromFlags | Should -Be '000'
        $p.Moves[1].ToPath | Should -Be 'D:\P\a\c'
        $p.Moves[1].CaseOnly | Should -BeFalse
    }

    It 'a child that moved elsewhere inside a moved parent starts from where its parent carried it' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00'); 'I2' = (E 'D:\P\a\b' '000'); 'I3' = (E 'D:\P\a\b\c' '0000') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\z\a' 'I1' '000'), (D 'D:\P\z\a\q' 'I2' '0000'), (D 'D:\P\z\a\q\c' 'I3' '00000')) -Index $ix
        @($p.Moves | ForEach-Object { $_.Id }) | Should -Be @('I1', 'I2')
        $p.Moves[1].FromPath | Should -Be 'D:\P\z\a\b'
        $p.Moves[1].FromFlags | Should -Be '0000'
    }

    It 'plans nothing beneath a directory whose kind changed' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00' 'pair'); 'I2' = (E 'D:\P\a\b' '000' 'pair') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\x\a' 'I1' '000' 'private'), (D 'D:\P\x\a\b' 'I2' '0000' 'private'), (D 'D:\P\x\a\b\c' 'I3' '00000' 'private' $true)) -Index $ix
        @($p.Moves).Count | Should -Be 0
        @($p.Unknown).Count | Should -Be 0
    }

    It 'an ID that is not new and not indexed is Unknown' {
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\a' 'I9' '00')) -Index (Idx @{})
        @($p.Unknown) | Should -Be @('I9')
        @($p.Moves).Count | Should -Be 0
    }

    It 'new directories are neither moves nor Unknown' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\n' 'I7' '00' 'pair' $true), (D 'D:\P\a' 'I1' '00' 'pair' $false)) -Index $ix
        @($p.Moves).Count | Should -Be 0
        @($p.Unknown).Count | Should -Be 0
    }

    It 'a new directory that carries an indexed ID (a copy given a new ID) is not a move' {
        $ix = Idx @{ 'I1' = (E 'D:\P\a' '00') }
        $p = Get-ReconcilePlan -Dirs @((D 'D:\P\b' 'I1' '00' 'pair' $true)) -Index $ix
        @($p.Moves).Count | Should -Be 0
    }

    It 'empty input gives an empty plan' {
        $p = Get-ReconcilePlan -Dirs @() -Index (Idx @{})
        @($p.Moves).Count | Should -Be 0
        @($p.Unknown).Count | Should -Be 0
    }
}

Describe 'Reconcile: Find-RemoteDirectoryIds searches PikPak for IDs the index has never seen' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        $script:ids = @{
            Plain = '11111111-1111-1111-1111-111111111111'
            Enc   = '22222222-2222-2222-2222-222222222222'
            Other = '33333333-3333-3333-3333-333333333333'
            Child = '44444444-4444-4444-4444-444444444444'
        }
        function script:Body([string]$Id, [string]$Kind = 'pair') { '{"id":"' + $Id + '","kind":"' + $Kind + '","set":false}' }
        # Sets what the mocked rclone answers; $script:Calls records every call (argument arrays) in order.
        # A cat target missing from $Bodies fails with exit code 3.
        function script:Set-Rclone([string[]]$Listing, [hashtable]$Bodies, [int]$ListExit = 0, [int]$EncExit = 0, [int]$DecExit = 0) {
            $script:Listing = $Listing; $script:Bodies = $Bodies; $script:ListExit = $ListExit; $script:EncExit = $EncExit
            $script:DecExit = $DecExit
            $script:Calls = New-Object System.Collections.Generic.List[object]
        }
        function script:Get-Calls([string]$Kind) {
            @($script:Calls | Where-Object {
                    if ($Kind -eq 'decode') { $_[0] -eq 'cryptdecode' -and $_[1] -ne '--reverse' } else { $_[0] -eq $Kind }
                })
        }
    }
    BeforeEach {
        Mock Write-MirrorLog { }
        $script:cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'
            StateDir = (Join-Path $TestDrive ('state' + [guid]::NewGuid().ToString('N')))
            Pairs = @(@{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent'; Priority = 1 })
            PrivatePaths = @()
        }
        $script:TreeCryptCache = $null
        Set-Rclone @() @{}
        # Answers every rclone call by its argument shape.
        Mock Invoke-RcloneOutput {
            $a = @($Arguments)
            $script:Calls.Add($a)
            if ($a[0] -eq 'lsf') { return [pscustomobject]@{ ExitCode = $script:ListExit; Output = $script:Listing } }
            if ($a[0] -eq 'cryptdecode' -and $a[1] -eq '--reverse') {
                return [pscustomobject]@{ ExitCode = $script:EncExit; Output = @(".pikpak-id `t enc-id") }
            }
            if ($a[0] -eq 'cryptdecode') {
                if ($script:DecExit -ne 0) { return [pscustomobject]@{ ExitCode = $script:DecExit; Output = @() } }
                $out = New-Object System.Collections.Generic.List[string]
                foreach ($s in $a[3..($a.Count - 1)]) {
                    if ($s -like 'enc-*') { $out.Add("$s `t " + $s.Substring(4)) } else { $out.Add("$s `t Failed to decrypt") }
                }
                return [pscustomobject]@{ ExitCode = 0; Output = $out.ToArray() }
            }
            if ($a[0] -eq 'cat') {
                $body = $script:Bodies[$a[1]]
                if ($null -eq $body) { return [pscustomobject]@{ ExitCode = 3; Output = @() } }
                return [pscustomobject]@{ ExitCode = 0; Output = @($body) }
            }
            throw ('unexpected rclone call: ' + ($a -join ' '))
        }
    }

    It 'finds a plain ID file, an encrypted folder and a plain child below it, with Path, Flags and Kind' {
        Set-Rclone @('D/Parent/plain/.pikpak-id', 'D/Parent/enc-E/enc-id', 'D/Parent/enc-E/x/.pikpak-id') @{
            'pikpak:PC-Mirror/D/Parent/plain/.pikpak-id'                = (Body $script:ids.Plain)
            "private,remote='pikpak:PC-Mirror/D/Parent/enc-E':.pikpak-id" = (Body $script:ids.Enc 'private')
            'pikpak:PC-Mirror/D/Parent/enc-E/x/.pikpak-id'              = (Body $script:ids.Child)
        }
        $r = Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain, $script:ids.Enc, $script:ids.Child) -LogFile 'x.log'
        $r.Count | Should -Be 3
        $r[$script:ids.Plain].Path | Should -Be 'D:\Parent\plain'
        $r[$script:ids.Plain].Flags | Should -Be '00'
        $r[$script:ids.Plain].Kind | Should -Be 'pair'
        $r[$script:ids.Enc].Path | Should -Be 'D:\Parent\E'
        $r[$script:ids.Enc].Flags | Should -Be '01'
        $r[$script:ids.Enc].Kind | Should -Be 'private'
        $r[$script:ids.Child].Path | Should -Be 'D:\Parent\E\x'
        $r[$script:ids.Child].Flags | Should -Be '010'
        $r[$script:ids.Child].Kind | Should -Be 'pair'
    }

    It 'lists once with both include patterns and decodes only the matched paths, in one call' {
        Set-Rclone @('D/Parent/plain/.pikpak-id', 'D/Parent/enc-E/x/.pikpak-id', 'D/Other/zzz/.pikpak-id') @{
            'pikpak:PC-Mirror/D/Parent/enc-E/x/.pikpak-id' = (Body $script:ids.Child)
        }
        $r = Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Child) -LogFile 'x.log'
        $r.Count | Should -Be 1
        $ls = @(Get-Calls 'lsf')
        $ls.Count | Should -Be 1
        ($ls[0] -join ' ') | Should -BeLike 'lsf -R --files-only --include **/.pikpak-id --include **/enc-id pikpak:PC-Mirror *'
        $dec = @(Get-Calls 'decode')
        $dec.Count | Should -Be 1
        $dec[0][1] | Should -Be 'private:'
        $dec[0][2] | Should -Be '--'
        $asked = @($dec[0][3..($dec[0].Count - 1)])
        $asked.Count | Should -Be 3
        foreach ($s in 'Parent', 'enc-E', 'x') { $asked | Should -Contain $s }
    }

    It 'decodes in calls of at most 100 segments' {
        $deep = (1..150 | ForEach-Object { 'enc-s' + $_ }) -join '/'
        Set-Rclone @('D/' + $deep + '/.pikpak-id') @{ ('pikpak:PC-Mirror/D/' + $deep + '/.pikpak-id') = (Body $script:ids.Plain) }
        $r = Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log'
        $r[$script:ids.Plain].Flags | Should -Be ('1' * 150)
        $dec = @(Get-Calls 'decode')
        $dec.Count | Should -Be 2
        foreach ($d in $dec) { ($d.Count - 3) | Should -BeLessOrEqual 100 }
    }

    It 'does not read further ID files once every requested ID is found' {
        Set-Rclone @('D/Parent/a/.pikpak-id', 'D/Parent/b/.pikpak-id', 'D/Parent/c/.pikpak-id') @{
            'pikpak:PC-Mirror/D/Parent/a/.pikpak-id' = (Body $script:ids.Other)
            'pikpak:PC-Mirror/D/Parent/b/.pikpak-id' = (Body $script:ids.Plain)
            'pikpak:PC-Mirror/D/Parent/c/.pikpak-id' = (Body $script:ids.Enc)
        }
        $r = Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log'
        $r.Count | Should -Be 1
        $r[$script:ids.Plain].Path | Should -Be 'D:\Parent\b'
        $cats = @(Get-Calls 'cat')
        $cats.Count | Should -Be 2
        @($cats | Where-Object { $_[1] -like '*/c/*' }).Count | Should -Be 0
    }

    It 'leaves a requested ID out when it is not on PikPak, and skips non-JSON and foreign bodies' {
        Set-Rclone @('D/Parent/a/.pikpak-id', 'D/Parent/c/.pikpak-id') @{
            'pikpak:PC-Mirror/D/Parent/a/.pikpak-id' = 'not json'
            'pikpak:PC-Mirror/D/Parent/c/.pikpak-id' = (Body $script:ids.Other)
        }
        (Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log').Count | Should -Be 0
    }

    It 'a cat failure while a requested ID is still unfound throws, after reading what can be read' {
        Set-Rclone @('D/Parent/a/.pikpak-id', 'D/Parent/b/.pikpak-id', 'D/Parent/c/.pikpak-id') @{
            'pikpak:PC-Mirror/D/Parent/b/.pikpak-id' = (Body $script:ids.Other)
            'pikpak:PC-Mirror/D/Parent/c/.pikpak-id' = (Body $script:ids.Plain)
        }
        { Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain, $script:ids.Enc) -LogFile 'x.log' } |
            Should -Throw 'id-search-failed: 1 ID file(s) could not be read'
        @(Get-Calls 'cat').Count | Should -Be 3
    }

    It 'a cat failure does not throw when every requested ID was found anyway' {
        Set-Rclone @('D/Parent/a/.pikpak-id', 'D/Parent/b/.pikpak-id') @{
            'pikpak:PC-Mirror/D/Parent/b/.pikpak-id' = (Body $script:ids.Plain)
        }
        $r = Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log'
        $r[$script:ids.Plain].Path | Should -Be 'D:\Parent\b'
    }

    It 'a requested ID in two files: the ordinal-first raw path wins, whatever the listing order' {
        $bodies = @{
            'pikpak:PC-Mirror/D/Parent/a/.pikpak-id' = (Body $script:ids.Plain)
            'pikpak:PC-Mirror/D/Parent/b/.pikpak-id' = (Body $script:ids.Plain)
        }
        Set-Rclone @('D/Parent/b/.pikpak-id', 'D/Parent/a/.pikpak-id') $bodies
        (Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log')[$script:ids.Plain].Path | Should -Be 'D:\Parent\a'
        Set-Rclone @('D/Parent/a/.pikpak-id', 'D/Parent/b/.pikpak-id') $bodies
        (Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log')[$script:ids.Plain].Path | Should -Be 'D:\Parent\a'
    }

    It 'reads in strictly ordinal raw-path order (uppercase before lowercase)' {
        $bodies = New-OrdinalTable   # a plain hashtable would treat the two keys as one
        $bodies['pikpak:PC-Mirror/D/b/.pikpak-id'] = (Body $script:ids.Plain)
        $bodies['pikpak:PC-Mirror/D/B/.pikpak-id'] = (Body $script:ids.Plain)
        Set-Rclone @('D/b/.pikpak-id', 'D/B/.pikpak-id') $bodies
        (Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log')[$script:ids.Plain].Path | Should -Be 'D:\B'
    }

    It 'a segment that fails to decrypt is plain' {
        Set-Rclone @('D/Parent/enc-E/Plain Dir/.pikpak-id') @{
            'pikpak:PC-Mirror/D/Parent/enc-E/Plain Dir/.pikpak-id' = (Body $script:ids.Plain)
        }
        $r = Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log'
        $r[$script:ids.Plain].Path | Should -Be 'D:\Parent\E\Plain Dir'
        $r[$script:ids.Plain].Flags | Should -Be '010'
    }

    It 'a cryptdecode that exits non-zero throws id-search-failed' {
        Set-Rclone @('D/Parent/a/.pikpak-id') @{ 'pikpak:PC-Mirror/D/Parent/a/.pikpak-id' = (Body $script:ids.Plain) } -DecExit 1
        { Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log' } | Should -Throw 'id-search-failed*cryptdecode*'
    }

    It 'without PrivatePaths and without an encrypted name it searches plain files, with no decode call, and logs it' {
        Set-Rclone @('D/Parent/plain/.pikpak-id') @{
            'pikpak:PC-Mirror/D/Parent/plain/.pikpak-id' = (Body $script:ids.Plain)
        } -EncExit 1
        $r = Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log'
        $r[$script:ids.Plain].Path | Should -Be 'D:\Parent\plain'
        $r[$script:ids.Plain].Flags | Should -Be '00'
        @(Get-Calls 'decode').Count | Should -Be 0
        $ls = @(Get-Calls 'lsf')
        @($ls[0] | Where-Object { $_ -eq '--include' }).Count | Should -Be 1
        Should -Invoke Write-MirrorLog -Times 1 -Exactly -ParameterFilter { $Message -like '*crypt*' }
    }

    It 'with PrivatePaths and no encrypted name it throws id-search-failed before listing' {
        $script:cfg.PrivatePaths = @(@{ Name = 'E'; Path = 'D:\Parent\E' })
        Set-Rclone @('D/Parent/plain/.pikpak-id') @{} -EncExit 1
        { Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log' } | Should -Throw 'id-search-failed*'
        @(Get-Calls 'lsf').Count | Should -Be 0
    }

    It 'throws id-search-failed when the listing fails' {
        Set-Rclone @() @{} -ListExit 1
        { Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log' } | Should -Throw 'id-search-failed*'
    }

    It 'a listing that exits 3 (MirrorRoot not found) is an empty result, not a throw' {
        Set-Rclone @() @{} -ListExit 3
        (Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log').Count | Should -Be 0
    }

    It 'with no requested IDs makes no rclone call' {
        (Find-RemoteDirectoryIds -Config $script:cfg -Ids @() -LogFile 'x.log').Count | Should -Be 0
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
    }

    It 'an empty listing finds nothing and decodes nothing' {
        (Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log').Count | Should -Be 0
        @(Get-Calls 'decode').Count | Should -Be 0
    }

    It 'a body whose kind is not pair or private is not reported' {
        Set-Rclone @('D/Parent/a/.pikpak-id') @{
            'pikpak:PC-Mirror/D/Parent/a/.pikpak-id' = (Body $script:ids.Plain 'weird')
        }
        (Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log').Count | Should -Be 0
    }

    It 'an ID file directly under the drive is the drive root' {
        Set-Rclone @('D/.pikpak-id') @{ 'pikpak:PC-Mirror/D/.pikpak-id' = (Body $script:ids.Plain) }
        $r = Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log'
        $r[$script:ids.Plain].Path | Should -Be 'D:\'
        $r[$script:ids.Plain].Flags | Should -Be ''
        @(Get-Calls 'decode').Count | Should -Be 0
    }

    It 'keeps the drive segment as listed and reports IDs lower-cased' {
        $script:cfg.Pairs = @(@{ Name = 'P'; Local = 'd:\Parent'; Remote = 'd/Parent'; Priority = 1 })
        $want = 'aaaaaaaa-1111-1111-1111-111111111111'
        Set-Rclone @('d/Parent/a/.pikpak-id') @{ 'pikpak:PC-Mirror/d/Parent/a/.pikpak-id' = (Body $want.ToUpperInvariant()) }
        $r = Find-RemoteDirectoryIds -Config $script:cfg -Ids @($want.ToUpperInvariant()) -LogFile 'x.log'
        @($r.Keys) | Should -Be @($want)
        $r[$want].Path | Should -BeExactly 'd:\Parent\a'
    }

    It 'a first segment that is not a single drive letter is ignored' {
        Set-Rclone @('Docs/a/.pikpak-id', '1/a/.pikpak-id', '.pikpak-id') @{
            'pikpak:PC-Mirror/Docs/a/.pikpak-id' = (Body $script:ids.Plain)
            'pikpak:PC-Mirror/1/a/.pikpak-id'    = (Body $script:ids.Plain)
        }
        (Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Plain) -LogFile 'x.log').Count | Should -Be 0
        @(Get-Calls 'cat').Count | Should -Be 0
    }

    It 'an apostrophe in an encrypted ID file parent is doubled in the connection-string override' {
        Set-Rclone @("D/Par'ent/enc-E/enc-id") @{
            "private,remote='pikpak:PC-Mirror/D/Par''ent/enc-E':.pikpak-id" = (Body $script:ids.Enc 'private')
        }
        $r = Find-RemoteDirectoryIds -Config $script:cfg -Ids @($script:ids.Enc) -LogFile 'x.log'
        $r[$script:ids.Enc].Path | Should -Be "D:\Par'ent\E"
        $r[$script:ids.Enc].Flags | Should -Be '01'
    }
}

Describe 'Reconcile: Invoke-ReconcileMoves moves PikPak folders server-side' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        function script:M([string]$Id, [string]$From, [string]$FromFlags, [string]$To, [string]$ToFlags, [bool]$CaseOnly = $false) {
            @{ Id = $Id; FromPath = $From; FromFlags = $FromFlags; ToPath = $To; ToFlags = $ToFlags; CaseOnly = $CaseOnly }
        }
        function script:Idx([hashtable]$Map) {
            $t = New-OrdinalTable
            foreach ($k in $Map.Keys) { $t[$k] = $Map[$k] }
            , $t
        }
        function script:E([string]$Path, [string]$Flags) { @{ Path = $Path; Flags = $Flags; Kind = 'pair' } }
        # A fake PikPak: $script:Dirs is the set of raw directory places that exist (case-insensitive, as PikPak is).
        # lsf answers 0 / 3 from it; moveto moves a place and everything under it. $script:FailMove decides
        # (from, to) -> fail with exit 1. $script:Calls records every call.
        function script:Set-Remote([string[]]$Dirs) {
            $script:Dirs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            foreach ($d in $Dirs) { [void]$script:Dirs.Add($d) }
            $script:Calls = New-Object System.Collections.Generic.List[object]
            $script:FailMove = { param($f, $t) $false }
        }
        function script:Get-Calls([string]$Verb) { @($script:Calls | Where-Object { $_[0] -eq $Verb }) }
        function script:Has([string]$Place) { $script:Dirs.Contains($Place) }
    }
    BeforeEach {
        Mock Write-MirrorLog { }
        $script:cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'
            StateDir = (Join-Path $TestDrive ('state' + [guid]::NewGuid().ToString('N')))
            Pairs = @(@{ Name = 'P'; Local = 'Q:\P'; Remote = 'Q/P'; Priority = 1 })
            PrivatePaths = @()
        }
        $script:TreeCryptCache = $null
        $script:CryptCodes = $false
        $script:log = 'C:\logs\run.log'
        Set-Remote @()
        Mock Invoke-RcloneOutput {
            $a = @($Arguments)
            $script:Calls.Add($a)
            if ($a[0] -eq 'cryptdecode' -and $a[1] -eq '--reverse') {
                # Case-sensitive fake crypt; with $script:CryptCodes the name is its code points, so names differing
                # only in case also differ on the case-insensitive fake store (as real encrypted names do).
                $out = @(foreach ($s in $a[3..($a.Count - 1)]) {
                        if ($script:CryptCodes) { "$s `t enc-" + ((@($s.ToCharArray()) | ForEach-Object { [int]$_ }) -join '.') }
                        else { "$s `t enc-$s" }
                    })
                return [pscustomobject]@{ ExitCode = 0; Output = $out }
            }
            $li = [array]::IndexOf($a, '--log-file')
            if ($li -lt 0 -or $a[$li + 1] -ne $script:log -or $a -notcontains 'INFO') { throw ('not logged: ' + ($a -join ' ')) }
            if ($a[0] -eq 'lsf') {
                if ($script:Dirs.Contains($a[1])) { return [pscustomobject]@{ ExitCode = 0; Output = @() } }
                return [pscustomobject]@{ ExitCode = 3; Output = @() }
            }
            if ($a[0] -eq 'moveto') {
                $f = $a[1]; $t = $a[2]
                # FailMove: $true = fails; 'moved' = moves but reports a failure.
                $fr = & $script:FailMove $f $t
                if ($fr -is [bool] -and $fr) { return [pscustomobject]@{ ExitCode = 1; Output = @() } }
                foreach ($d in @($script:Dirs)) {
                    if ($d.Equals($f, [StringComparison]::OrdinalIgnoreCase)) { [void]$script:Dirs.Remove($d); [void]$script:Dirs.Add($t) }
                    elseif ($d.StartsWith($f + '/', [StringComparison]::OrdinalIgnoreCase)) {
                        [void]$script:Dirs.Remove($d); [void]$script:Dirs.Add($t + $d.Substring($f.Length))
                    }
                }
                if ($fr -is [string] -and $fr -eq 'moved') { return [pscustomobject]@{ ExitCode = 1; Output = @() } }
                return [pscustomobject]@{ ExitCode = 0; Output = @() }
            }
            throw ('unexpected rclone call: ' + ($a -join ' '))
        }
    }

    It 'moves a folder and rewrites the index entries of its subtree' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/a/b')
        $ix = Idx @{ 'I1' = (E 'Q:\P\a' '00'); 'I2' = (E 'Q:\P\a\b' '000'); 'I3' = (E 'Q:\P\ab' '00') }
        $plan = @{ Moves = @((M 'I1' 'Q:\P\a' '00' 'Q:\P\x\a' '000')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Moved).Count | Should -Be 1
        @($r.Failed).Count | Should -Be 0
        @($r.Dropped).Count | Should -Be 0
        @($r.Deferred).Count | Should -Be 0
        $m = @(Get-Calls 'moveto')
        $m.Count | Should -Be 1
        $m[0][1] | Should -Be 'pikpak:PC-Mirror/Q/P/a'
        $m[0][2] | Should -Be 'pikpak:PC-Mirror/Q/P/x/a'
        @(Get-Calls 'lsf' | ForEach-Object { $_[1] }) | Should -Be @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/x/a')
        (@(Get-Calls 'lsf')[0] -join ' ') | Should -BeLike '*--max-depth 1*'
        $ix['I1'].Path | Should -Be 'Q:\P\x\a'
        $ix['I1'].Flags | Should -Be '000'
        $ix['I2'].Path | Should -Be 'Q:\P\x\a\b'
        $ix['I2'].Flags | Should -Be '0000'
        $ix['I2'].Kind | Should -Be 'pair'
        $ix['I3'].Path | Should -Be 'Q:\P\ab'
    }

    It 'a normal run logs a dropped or failed move of an encrypted folder by its Id only; plain moves keep their paths' {
        $script:logged = New-Object System.Collections.Generic.List[string]
        Mock Write-MirrorLog { $script:logged.Add([string]$Message) }
        # Lock and Vault are encrypted (flag 1), Sub is plain inside Vault (flags 011); the first move's source is gone from PikPak,
        # the second one's moveto fails; Plain1/Plain2 are the same two cases on plain folders.
        Set-Remote @('pikpak:PC-Mirror/Q/P/enc-Vault/enc-Sub', 'pikpak:PC-Mirror/Q/P/Plain2')
        $ix = Idx @{ 'I1' = (E 'Q:\P\Lock' '01'); 'I2' = (E 'Q:\P\Vault\Sub' '011'); 'I3' = (E 'Q:\P\Plain1' '00'); 'I4' = (E 'Q:\P\Plain2' '00') }
        $plan = @{ Moves = @(
                (M 'I1' 'Q:\P\Lock' '01' 'Q:\P\Moved\Lock' '001'),
                (M 'I3' 'Q:\P\Plain1' '00' 'Q:\P\Moved\Plain1' '000'),
                (M 'I2' 'Q:\P\Vault\Sub' '011' 'Q:\P\Moved\Sub' '000'),
                (M 'I4' 'Q:\P\Plain2' '00' 'Q:\P\Moved\Plain2' '000')); Unknown = @() }
        $script:FailMove = { param($f, $t) $true }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Dropped).Count | Should -Be 2
        @($r.Failed).Count | Should -Be 1
        $all = $script:logged -join "`n"
        $all | Should -Match 'folder Id I1 is no longer on PikPak'
        $all | Should -Match 'moving folder Id I2 failed \(\w+\)'
        $encLines = ($script:logged | Where-Object { $_ -notmatch 'Plain' }) -join "`n"
        $encLines | Should -Match 'I1'
        $encLines | Should -Not -Match 'Lock|Vault|Sub|Q:\\|PC-Mirror'
        $all | Should -Match ([regex]::Escape('Q:\P\Plain1 is no longer on PikPak (pikpak:PC-Mirror/Q/P/Plain1)'))
    }

    It 'a failed plain move still logs its paths and the error text' {
        $script:logged = New-Object System.Collections.Generic.List[string]
        Mock Write-MirrorLog { $script:logged.Add([string]$Message) }
        Set-Remote @('pikpak:PC-Mirror/Q/P/Plain2')
        $ix = Idx @{ 'I4' = (E 'Q:\P\Plain2' '00') }
        $script:FailMove = { param($f, $t) $true }
        $null = Invoke-ReconcileMoves -Config $script:cfg -Plan @{ Moves = @((M 'I4' 'Q:\P\Plain2' '00' 'Q:\P\Moved\Plain2' '000')); Unknown = @() } -Index $ix -LogFile $script:log
        ($script:logged -join "`n") | Should -Match ([regex]::Escape('moving Q:\P\Plain2 to Q:\P\Moved\Plain2 failed: rclone moveto exit code 1'))
    }

    It 'moves encrypted segments by their encrypted names on the plain remote' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/enc-a')
        $ix = Idx @{ 'I1' = (E 'Q:\P\a' '01') }
        $plan = @{ Moves = @((M 'I1' 'Q:\P\a' '01' 'Q:\P\x\a' '001')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Moved).Count | Should -Be 1
        $m = @(Get-Calls 'moveto')
        $m[0][1] | Should -Be 'pikpak:PC-Mirror/Q/P/enc-a'
        $m[0][2] | Should -Be 'pikpak:PC-Mirror/Q/P/x/enc-a'
        $ix['I1'].Flags | Should -Be '001'
    }

    It 'a target that already exists is a folder-identity-mismatch and nothing is moved' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/x/a')
        $ix = Idx @{ 'I1' = (E 'Q:\P\a' '00') }
        $plan = @{ Moves = @((M 'I1' 'Q:\P\a' '00' 'Q:\P\x\a' '000')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Moved).Count | Should -Be 0
        @($r.Failed).Count | Should -Be 1
        $r.Failed[0].Kind | Should -Be 'folder-identity-mismatch'
        $r.Failed[0].Message | Should -Be 'PikPak already has a folder at Q:\P\x\a; it was not replaced. Open PikPak Sync to sort it out.'
        $r.Failed[0].Move.Id | Should -Be 'I1'
        @(Get-Calls 'moveto').Count | Should -Be 0
        $ix['I1'].Path | Should -Be 'Q:\P\a'
    }

    It 'a missing source is Dropped and its index entries are removed, and the plan goes on' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/c')
        $ix = Idx @{ 'I1' = (E 'Q:\P\a' '00'); 'I2' = (E 'Q:\P\a\b' '000'); 'I3' = (E 'Q:\P\c' '00') }
        $plan = @{ Moves = @((M 'I1' 'Q:\P\a' '00' 'Q:\P\x\a' '000'), (M 'I3' 'Q:\P\c' '00' 'Q:\P\y' '00')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Dropped).Count | Should -Be 1
        $r.Dropped[0].Id | Should -Be 'I1'
        @($r.Failed).Count | Should -Be 0
        @($r.Moved).Count | Should -Be 1
        $r.Moved[0].Id | Should -Be 'I3'
        $ix.ContainsKey('I1') | Should -BeFalse
        $ix.ContainsKey('I2') | Should -BeFalse
        $ix['I3'].Path | Should -Be 'Q:\P\y'
        Has 'pikpak:PC-Mirror/Q/P/y' | Should -BeTrue
    }

    It 'a case-only rename goes through a temporary name with two moveto calls' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/abc')
        $ix = Idx @{ 'I1' = (E 'Q:\P\abc' '00') }
        $plan = @{ Moves = @((M 'I1' 'Q:\P\abc' '00' 'Q:\P\ABC' '00' $true)); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Moved).Count | Should -Be 1
        $m = @(Get-Calls 'moveto')
        $m.Count | Should -Be 2
        $m[0][1] | Should -BeExactly 'pikpak:PC-Mirror/Q/P/abc'
        $m[0][2] | Should -MatchExactly '^pikpak:PC-Mirror/Q/P/ABC\.pikpak-move-[0-9a-f]{8}$'
        $m[1][1] | Should -BeExactly $m[0][2]
        $m[1][2] | Should -BeExactly 'pikpak:PC-Mirror/Q/P/ABC'
        $ix['I1'].Path | Should -BeExactly 'Q:\P\ABC'
        Has 'pikpak:PC-Mirror/Q/P/ABC' | Should -BeTrue
        $script:Dirs.Count | Should -Be 1
    }

    It 'a case-only rename onto a different folder already there is undone and is a folder-identity-mismatch' {
        # A case-sensitive store: the fake answers the target from a separate set.
        Set-Remote @('pikpak:PC-Mirror/Q/P/abc')
        $script:Other = 'pikpak:PC-Mirror/Q/P/ABC'
        Mock Invoke-RcloneOutput {
            $a = @($Arguments)
            $script:Calls.Add($a)
            if ($a[0] -eq 'lsf') {
                if ($a[1] -ceq $script:Other -or $script:Dirs.Contains($a[1])) { return [pscustomobject]@{ ExitCode = 0; Output = @() } }
                return [pscustomobject]@{ ExitCode = 3; Output = @() }
            }
            if ($a[0] -eq 'moveto') { [void]$script:Dirs.Remove($a[1]); [void]$script:Dirs.Add($a[2]); return [pscustomobject]@{ ExitCode = 0; Output = @() } }
            throw ('unexpected rclone call: ' + ($a -join ' '))
        }
        $ix = Idx @{ 'I1' = (E 'Q:\P\abc' '00') }
        $plan = @{ Moves = @((M 'I1' 'Q:\P\abc' '00' 'Q:\P\ABC' '00' $true)); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        $r.Failed[0].Kind | Should -Be 'folder-identity-mismatch'
        $m = @(Get-Calls 'moveto')
        $m.Count | Should -Be 2
        $m[1][1] | Should -BeExactly $m[0][2]
        $m[1][2] | Should -BeExactly 'pikpak:PC-Mirror/Q/P/abc'
        $ix['I1'].Path | Should -BeExactly 'Q:\P\abc'
    }

    It 'a moveto failure is move-failed with the log path, and the index is unchanged' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a')
        $script:FailMove = { param($f, $t) $true }
        $ix = Idx @{ 'I1' = (E 'Q:\P\a' '00') }
        $plan = @{ Moves = @((M 'I1' 'Q:\P\a' '00' 'Q:\P\x\a' '000')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Failed).Count | Should -Be 1
        $r.Failed[0].Kind | Should -Be 'move-failed'
        $r.Failed[0].Message | Should -BeLike ('*' + $script:log + '*')
        @($r.Moved).Count | Should -Be 0
        $ix['I1'].Path | Should -Be 'Q:\P\a'
    }

    It 'a failed move stops the plan: the rest are Deferred and no further moveto is made' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/x/a', 'pikpak:PC-Mirror/Q/P/c', 'pikpak:PC-Mirror/Q/P/d')
        $ix = Idx @{ 'I1' = (E 'Q:\P\c' '00'); 'I2' = (E 'Q:\P\a' '00'); 'I3' = (E 'Q:\P\d' '00') }
        $plan = @{
            Moves   = @((M 'I1' 'Q:\P\c' '00' 'Q:\P\c2' '00'), (M 'I2' 'Q:\P\a' '00' 'Q:\P\x\a' '000'), (M 'I3' 'Q:\P\d' '00' 'Q:\P\d2' '00'))
            Unknown = @()
        }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Moved | ForEach-Object { $_.Id }) | Should -Be @('I1')
        @($r.Failed).Count | Should -Be 1
        $r.Failed[0].Move.Id | Should -Be 'I2'
        @($r.Deferred | ForEach-Object { $_.Id }) | Should -Be @('I3')
        @(Get-Calls 'moveto').Count | Should -Be 1
        @(Get-Calls 'lsf' | Where-Object { $_[1] -like '*/d' }).Count | Should -Be 0
        $ix['I3'].Path | Should -Be 'Q:\P\d'
    }

    It 'a moveto failure also stops the plan' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/d')
        $script:FailMove = { param($f, $t) $f -like '*/a' }
        $ix = Idx @{ 'I2' = (E 'Q:\P\a' '00'); 'I3' = (E 'Q:\P\d' '00') }
        $plan = @{ Moves = @((M 'I2' 'Q:\P\a' '00' 'Q:\P\x\a' '000'), (M 'I3' 'Q:\P\d' '00' 'Q:\P\d2' '00')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        $r.Failed[0].Kind | Should -Be 'move-failed'
        @($r.Deferred | ForEach-Object { $_.Id }) | Should -Be @('I3')
        @(Get-Calls 'moveto').Count | Should -Be 1
    }

    It 'a swap of a and b parks one folder at a temporary name and ends with the entries swapped' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/a/k', 'pikpak:PC-Mirror/Q/P/b')
        $ix = Idx @{ 'IA' = (E 'Q:\P\a' '00'); 'IK' = (E 'Q:\P\a\k' '000'); 'IB' = (E 'Q:\P\b' '00') }
        # PC: a renamed to b and b to a. Plan (as Get-ReconcilePlan gives it): IB b->a, then IA a->b.
        $plan = @{ Moves = @((M 'IB' 'Q:\P\b' '00' 'Q:\P\a' '00'), (M 'IA' 'Q:\P\a' '00' 'Q:\P\b' '00')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Failed).Count | Should -Be 0
        @($r.Deferred).Count | Should -Be 0
        @($r.Moved | ForEach-Object { $_.Id }) | Should -Be @('IB', 'IA')
        $m = @(Get-Calls 'moveto')
        $m.Count | Should -Be 3
        $m[0][1] | Should -Be 'pikpak:PC-Mirror/Q/P/a'
        $m[0][2] | Should -Match '^pikpak:PC-Mirror/Q/P/a\.pikpak-move-[0-9a-f]{8}$'
        $m[1][1] | Should -Be 'pikpak:PC-Mirror/Q/P/b'
        $m[1][2] | Should -Be 'pikpak:PC-Mirror/Q/P/a'
        $m[2][1] | Should -Be $m[0][2]
        $m[2][2] | Should -Be 'pikpak:PC-Mirror/Q/P/b'
        $ix['IB'].Path | Should -Be 'Q:\P\a'
        $ix['IA'].Path | Should -Be 'Q:\P\b'
        $ix['IK'].Path | Should -Be 'Q:\P\b\k'
        $ix['IK'].Flags | Should -Be '000'
        Has 'pikpak:PC-Mirror/Q/P/b/k' | Should -BeTrue
        $script:Dirs.Count | Should -Be 3
    }

    It 'a chain a->b, b->c in that order converges in one run' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/b')
        $ix = Idx @{ 'IA' = (E 'Q:\P\a' '00'); 'IB' = (E 'Q:\P\b' '00') }
        $plan = @{ Moves = @((M 'IA' 'Q:\P\a' '00' 'Q:\P\b' '00'), (M 'IB' 'Q:\P\b' '00' 'Q:\P\c' '00')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Failed).Count | Should -Be 0
        @($r.Moved | ForEach-Object { $_.Id }) | Should -Be @('IA', 'IB')
        $ix['IA'].Path | Should -Be 'Q:\P\b'
        $ix['IB'].Path | Should -Be 'Q:\P\c'
        Has 'pikpak:PC-Mirror/Q/P/b' | Should -BeTrue
        Has 'pikpak:PC-Mirror/Q/P/c' | Should -BeTrue
        $script:Dirs.Count | Should -Be 2
    }

    It 'a target inside a folder that a later move takes away is cleared by parking that folder' {
        # IA moves into b's old place b\s while b itself moves to z afterwards.
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/b', 'pikpak:PC-Mirror/Q/P/b/s')
        $ix = Idx @{ 'IA' = (E 'Q:\P\a' '00'); 'IB' = (E 'Q:\P\b' '00'); 'IS' = (E 'Q:\P\b\s' '000') }
        $plan = @{ Moves = @((M 'IA' 'Q:\P\a' '00' 'Q:\P\b\s' '000'), (M 'IB' 'Q:\P\b' '00' 'Q:\P\z' '00')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Failed).Count | Should -Be 0
        $ix['IA'].Path | Should -Be 'Q:\P\b\s'
        $ix['IB'].Path | Should -Be 'Q:\P\z'
        $ix['IS'].Path | Should -Be 'Q:\P\z\s'
        Has 'pikpak:PC-Mirror/Q/P/b/s' | Should -BeTrue
        Has 'pikpak:PC-Mirror/Q/P/z/s' | Should -BeTrue
    }

    It 'a parked folder is moved back when the move it made room for fails' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/b')
        $script:FailMove = { param($f, $t) $f -like '*/P/b' }
        $ix = Idx @{ 'IA' = (E 'Q:\P\a' '00'); 'IB' = (E 'Q:\P\b' '00') }
        $plan = @{ Moves = @((M 'IB' 'Q:\P\b' '00' 'Q:\P\a' '00'), (M 'IA' 'Q:\P\a' '00' 'Q:\P\b' '00')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        $r.Failed[0].Kind | Should -Be 'move-failed'
        @($r.Deferred | ForEach-Object { $_.Id }) | Should -Be @('IA')
        $r.Deferred[0].FromPath | Should -Be 'Q:\P\a'
        # The destination is checked free before the move back.
        $n = [int]$script:Calls.Count
        $prev = @($script:Calls[$n - 2])
        ($prev[0] + ' ' + $prev[1]) | Should -Be 'lsf pikpak:PC-Mirror/Q/P/a'
        @($script:Calls[$n - 1])[0] | Should -Be 'moveto'
        $ix['IA'].Path | Should -Be 'Q:\P\a'
        $ix['IB'].Path | Should -Be 'Q:\P\b'
        Has 'pikpak:PC-Mirror/Q/P/a' | Should -BeTrue
        $script:Dirs.Count | Should -Be 2
    }

    It 'does not change the plan moves it was given' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/b')
        $ix = Idx @{ 'IA' = (E 'Q:\P\a' '00'); 'IB' = (E 'Q:\P\b' '00') }
        $plan = @{ Moves = @((M 'IB' 'Q:\P\b' '00' 'Q:\P\a' '00'), (M 'IA' 'Q:\P\a' '00' 'Q:\P\b' '00')); Unknown = @() }
        $null = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        $plan.Moves[1].FromPath | Should -Be 'Q:\P\a'
    }

    It 'an encrypted case-only rename of a folder on disk is moved from its old spelling and the entry survives' {
        $script:CryptCodes = $true
        $root = Join-Path $TestDrive ('cs' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path (Join-Path $root 'ABC') -Force | Out-Null
        $script:cfg.Pairs = @(@{ Name = 'R'; Local = $root; Remote = 'R'; Priority = 1 })
        $zero = '0' * (@($root.Split('\') | Where-Object { $_ }).Count - 1)
        $base = ConvertTo-RawPlace -Config $script:cfg -Path $root -Flags $zero
        $encOld = 'enc-97.98.99'; $encNew = 'enc-65.66.67'
        Set-Remote @(($base + '/' + $encOld))
        $ix = Idx @{ 'I1' = (E ($root + '\abc') ($zero + '1')) }
        $plan = @{ Moves = @((M 'I1' ($root + '\abc') ($zero + '1') ($root + '\ABC') ($zero + '1') $true)); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Dropped).Count | Should -Be 0
        @($r.Failed).Count | Should -Be 0
        @($r.Moved).Count | Should -Be 1
        $m = @(Get-Calls 'moveto')
        $m.Count | Should -Be 2
        $m[0][1] | Should -BeExactly ($base + '/' + $encOld)
        $m[1][2] | Should -BeExactly ($base + '/' + $encNew)
        Has ($base + '/' + $encNew) | Should -BeTrue
        $script:Dirs.Count | Should -Be 1
        $ix.ContainsKey('I1') | Should -BeTrue
        $ix['I1'].Path | Should -BeExactly ($root + '\ABC')
    }

    It 'ConvertTo-RawPlace -AsGiven keeps the given spelling of a folder spelled differently on disk' {
        $root = Join-Path $TestDrive ('ag' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path (Join-Path $root 'ABC') -Force | Out-Null
        $script:cfg.Pairs = @(@{ Name = 'R'; Local = $root; Remote = 'R'; Priority = 1 })
        $zero = '0' * (@($root.Split('\') | Where-Object { $_ }).Count)
        (ConvertTo-RawPlace -Config $script:cfg -Path ($root + '\abc') -Flags $zero) | Should -MatchExactly '/ABC$'
        (ConvertTo-RawPlace -Config $script:cfg -Path ($root + '\abc') -Flags $zero -AsGiven) | Should -MatchExactly '/abc$'
    }

    It 'a target that only matches a later move From case-insensitively is a mismatch and nothing is parked' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/b')
        $ix = Idx @{ 'IA' = (E 'Q:\P\a' '00'); 'IB' = (E 'Q:\P\b' '00') }
        $plan = @{ Moves = @((M 'IA' 'Q:\P\a' '00' 'Q:\P\B' '00'), (M 'IB' 'Q:\P\b' '00' 'Q:\P\z' '00')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        @($r.Failed).Count | Should -Be 1
        $r.Failed[0].Kind | Should -Be 'folder-identity-mismatch'
        @($r.Deferred | ForEach-Object { $_.Id }) | Should -Be @('IB')
        $r.Deferred[0].FromPath | Should -Be 'Q:\P\b'
        @(Get-Calls 'moveto').Count | Should -Be 0
        Has 'pikpak:PC-Mirror/Q/P/a' | Should -BeTrue
        Has 'pikpak:PC-Mirror/Q/P/b' | Should -BeTrue
        $script:Dirs.Count | Should -Be 2
        $ix['IA'].Path | Should -Be 'Q:\P\a'
        $ix['IB'].Path | Should -Be 'Q:\P\b'
    }

    It 'a parked folder whose place got taken stays parked and the index points at it' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/a', 'pikpak:PC-Mirror/Q/P/b')
        # b -> a reports a failure although PikPak did move it: a is taken again.
        $script:FailMove = { param($f, $t) if ($f -like '*/P/b') { 'moved' } else { $false } }
        $ix = Idx @{ 'IA' = (E 'Q:\P\a' '00'); 'IB' = (E 'Q:\P\b' '00') }
        $plan = @{ Moves = @((M 'IB' 'Q:\P\b' '00' 'Q:\P\a' '00'), (M 'IA' 'Q:\P\a' '00' 'Q:\P\b' '00')); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        $r.Failed[0].Kind | Should -Be 'move-failed'
        @(Get-Calls 'moveto').Count | Should -Be 2
        $ix['IA'].Path | Should -Match '^Q:\\P\\a\.pikpak-move-[0-9a-f]{8}$'
        $r.Deferred[0].FromPath | Should -Be $ix['IA'].Path
        Has ('pikpak:PC-Mirror/Q/P/' + $ix['IA'].Path.Substring(5)) | Should -BeTrue
    }

    It 'a case-only rename whose second step fails is moved back to its free old place' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/abc')
        $script:FailMove = { param($f, $t) $f -like '*.pikpak-move-*' -and $t -clike '*/ABC' }
        $ix = Idx @{ 'I1' = (E 'Q:\P\abc' '00') }
        $plan = @{ Moves = @((M 'I1' 'Q:\P\abc' '00' 'Q:\P\ABC' '00' $true)); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        $r.Failed[0].Kind | Should -Be 'move-failed'
        $m = @(Get-Calls 'moveto')
        $m.Count | Should -Be 3
        $m[2][2] | Should -BeExactly 'pikpak:PC-Mirror/Q/P/abc'
        Has 'pikpak:PC-Mirror/Q/P/abc' | Should -BeTrue
        $script:Dirs.Count | Should -Be 1
        $ix['I1'].Path | Should -BeExactly 'Q:\P\abc'
    }

    It 'a case-only rename is left at its temporary place when its old place got taken' {
        Set-Remote @('pikpak:PC-Mirror/Q/P/abc')
        # The second step fails, and meanwhile another folder appeared at the old place.
        $script:FailMove = {
            param($f, $t)
            if ($f -like '*.pikpak-move-*') { [void]$script:Dirs.Add('pikpak:PC-Mirror/Q/P/abc'); return $true }
            $false
        }
        $ix = Idx @{ 'I1' = (E 'Q:\P\abc' '00') }
        $plan = @{ Moves = @((M 'I1' 'Q:\P\abc' '00' 'Q:\P\ABC' '00' $true)); Unknown = @() }
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan $plan -Index $ix -LogFile $script:log
        $r.Failed[0].Kind | Should -Be 'move-failed'
        @(Get-Calls 'moveto').Count | Should -Be 2
        $ix['I1'].Path | Should -MatchExactly '^Q:\\P\\ABC\.pikpak-move-[0-9a-f]{8}$'
        Has ('pikpak:PC-Mirror/Q/P/' + $ix['I1'].Path.Substring(5)) | Should -BeTrue
    }

    It 'a Dropped move is logged' {
        Set-Remote @()
        $ix = Idx @{ 'I1' = (E 'Q:\P\a' '00') }
        $null = Invoke-ReconcileMoves -Config $script:cfg -Plan @{ Moves = @((M 'I1' 'Q:\P\a' '00' 'Q:\P\x' '00')); Unknown = @() } -Index $ix -LogFile $script:log
        Should -Invoke Write-MirrorLog -Times 1 -Exactly -ParameterFilter { $Message -like '*Q:\P\a*dropped*' }
    }

    It 'an empty plan makes no rclone call' {
        $r = Invoke-ReconcileMoves -Config $script:cfg -Plan @{ Moves = @(); Unknown = @() } -Index (New-OrdinalTable) -LogFile $script:log
        @($r.Moved).Count | Should -Be 0
        $script:Calls.Count | Should -Be 0
    }
}

Describe 'Reconcile: Get-RegionForPath finds the region that holds a PC path' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        $script:regs = @(
            @{ StateKey = 'Outer'; Local = 'Q:\Data' },
            @{ StateKey = 'private:Inner'; Local = 'Q:\Data\Vault' },
            @{ StateKey = 'Other'; Local = 'Q:\DataX' }
        )
        function Get-Owner { param([string]$Path) $r = Get-RegionForPath -Regions $script:regs -Path $Path; if ($null -ne $r) { $r.StateKey } }
    }

    It 'the region root itself and a path under it belong to that region' {
        Get-Owner 'Q:\Data' | Should -Be 'Outer'
        Get-Owner 'Q:\Data\a\b' | Should -Be 'Outer'
    }

    It 'a nested region root is the closer ancestor' {
        Get-Owner 'Q:\Data\Vault' | Should -Be 'private:Inner'
        Get-Owner 'Q:\Data\Vault\deep\er' | Should -Be 'private:Inner'
        Get-Owner 'Q:\Data\Vault2' | Should -Be 'Outer'
    }

    It 'compares by prefix keys, case-insensitively, and not by a bare string prefix' {
        Get-Owner 'q:\data\VAULT\x\' | Should -Be 'private:Inner'
        Get-Owner 'Q:\DataX\y' | Should -Be 'Other'
        Get-Owner 'Q:\Dat' | Should -BeNullOrEmpty
        Get-Owner 'R:\Data' | Should -BeNullOrEmpty
    }

    It 'a temporary .pikpak-move- place belongs to the region around it' {
        Get-Owner 'Q:\Data\a.pikpak-move-0123abcd' | Should -Be 'Outer'
        Get-Owner 'Q:\Data\Vault.pikpak-move-0123abcd' | Should -Be 'Outer'
    }

    It 'no regions: $null' {
        Get-RegionForPath -Regions @() -Path 'Q:\Data' | Should -BeNullOrEmpty
    }
}

Describe 'Reconcile: the searched set (IDs searched for in PikPak and not found)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
    }
    BeforeEach {
        $script:scfg = @{ StateDir = (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) }
    }

    It 'is empty without a file, and round-trips through id-searched.json (sorted, beside id-index.json)' {
        $s = Get-IdSearched -Config $script:scfg
        $s.GetType().Name | Should -Be 'HashSet`1'
        $s.Count | Should -Be 0
        $a = 'bbbbbbbb-0000-4000-8000-000000000000'; $b = 'aaaaaaaa-0000-4000-8000-000000000000'
        [void]$s.Add($a); [void]$s.Add($b)
        Save-IdSearched -Config $script:scfg -Searched $s
        $file = Join-Path $script:scfg.StateDir 'id-searched.json'
        [IO.File]::ReadAllText($file) | Should -BeExactly ('["{0}","{1}"]' -f $b, $a)
        $back = Get-IdSearched -Config $script:scfg
        $back.Count | Should -Be 2
        $back.Contains($a) | Should -BeTrue
        $back.Contains($a.ToUpperInvariant()) | Should -BeFalse
        Save-IdSearched -Config $script:scfg -Searched (New-Object 'System.Collections.Generic.HashSet[string]')
        [IO.File]::ReadAllText($file) | Should -BeExactly '[]'
        (Get-IdSearched -Config $script:scfg).Count | Should -Be 0
    }

    It 'reads and writes IDs lower-cased; an unreadable file is kept as id-searched.json.bad' {
        New-Item -ItemType Directory -Path $script:scfg.StateDir -Force | Out-Null
        $file = Join-Path $script:scfg.StateDir 'id-searched.json'
        [IO.File]::WriteAllText($file, '["AAAAAAAA-0000-4000-8000-000000000000"]')
        @(Get-IdSearched -Config $script:scfg) | Should -BeExactly @('aaaaaaaa-0000-4000-8000-000000000000')
        $s = New-Object 'System.Collections.Generic.HashSet[string]'
        [void]$s.Add('BBBBBBBB-0000-4000-8000-000000000000')
        Save-IdSearched -Config $script:scfg -Searched $s
        [IO.File]::ReadAllText($file) | Should -BeExactly '["bbbbbbbb-0000-4000-8000-000000000000"]'
        Mock Write-MirrorLog { }
        [IO.File]::WriteAllText($file, '{oops')
        (Get-IdSearched -Config $script:scfg).Count | Should -Be 0
        [IO.File]::ReadAllText($file + '.bad') | Should -BeExactly '{oops'
    }

    It 'an unreadable file is an empty set; entries that are no GUID are dropped' {
        New-Item -ItemType Directory -Path $script:scfg.StateDir -Force | Out-Null
        $file = Join-Path $script:scfg.StateDir 'id-searched.json'
        [IO.File]::WriteAllText($file, '{oops')
        Mock Write-MirrorLog { }
        (Get-IdSearched -Config $script:scfg).Count | Should -Be 0
        [IO.File]::WriteAllText($file, '["x","aaaaaaaa-0000-4000-8000-000000000000"]')
        @(Get-IdSearched -Config $script:scfg) | Should -BeExactly @('aaaaaaaa-0000-4000-8000-000000000000')
    }
}
Describe 'Invoke-RunReconcile targeted scope' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
    }

    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $cfg = @{
            Layout = 'tree'; Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            StateDir = (Join-Path $root 'state'); LocalHolding = (Join-Path $root 'holding')
            GlobalFiltersFile = (Join-Path $root 'filters.txt'); PrivatePaths = @(); Pairs = @()
        }
        foreach ($name in 'A', 'B', 'C') {
            $local = Join-Path $root $name
            $null = New-Item -ItemType Directory -Path $local -Force
            $cfg.Pairs += @{ Name = $name; Local = $local; Remote = (Get-PlainPlace -Path $local); Priority = 1 }
        }
        [IO.File]::WriteAllText($cfg.GlobalFiltersFile, '')
        $regions = @(Get-SyncRegions -Config $cfg)
        $reconcileArgs = @{
            Config = $cfg; Regions = $regions; AllRegions = $regions; Index = @{}
            Searched = (New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase))
            Context = @{ StateDir = $cfg.StateDir; Now = [datetime]'2026-12-03'; LogCounter = 0 }
        }
        Mock Find-RemoteDirectoryIds { throw 'Fixture IDs should not require a remote search.' }
    }

    It 'reports listed regions, directories and listing time in Metrics' {
        $null = New-Item -ItemType Directory -Path (Join-Path $cfg.Pairs[1].Local 'one'), (Join-Path $cfg.Pairs[2].Local 'one\two') -Force
        Mock Get-RegionDirectories {
            ''
            if ($Region.StateKey -in 'B', 'C') { 'one' }
            if ($Region.StateKey -eq 'C') { 'one\two' }
        }
        $result = Invoke-RunReconcile @reconcileArgs
        $result.Skips.Count | Should -Be 0
        $result.Metrics.Listed | Should -Be 3
        $result.Metrics.Dirs | Should -Be 6
        $result.Metrics.ListMs | Should -BeGreaterOrEqual 0
        $result.Metrics.IdSearchIds | Should -Be 0
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
    }

    Context 'move across regions' {
        BeforeEach {
            Mock Get-RegionDirectories { '' }
            $script:TargetMove = @{
                Id = (New-FolderId); FromPath = (Join-Path $cfg.Pairs[0].Local 'X'); ToPath = (Join-Path $cfg.Pairs[1].Local 'X')
            }
            Mock Get-ReconcilePlan { @{ Unknown = @(); Moves = @($script:TargetMove) } }
            Mock Invoke-ReconcileMoves { @{ Moved = @($Plan.Moves); Dropped = @(); Failed = @(); Deferred = @() } }
        }

        It 'ExpandSelected adds the <End> region of a cross-region move' -TestCases @(
            @{ End = 'source'; Selected = 'B'; Added = 'A' }
            @{ End = 'destination'; Selected = 'A'; Added = 'B' }
        ) {
            param($Selected, $Added)
            $result = Invoke-RunReconcile @reconcileArgs -Selected @($Selected) -ExpandSelected
            ($result.Added -join ',') | Should -BeExactly $Added
            $result.Moved | Should -Be 1
            $result.Skips.Count | Should -Be 0
            (($result.Forced | Sort-Object) -join ',') | Should -BeExactly 'A,B'
        }

        It 'ExpandSelected revisits earlier moves when they become connected to the selection' {
            $second = @{
                Id = (New-FolderId); FromPath = (Join-Path $cfg.Pairs[1].Local 'Y'); ToPath = (Join-Path $cfg.Pairs[2].Local 'Y')
            }
            $script:TargetChainedMoves = @($second, $script:TargetMove)
            Mock Get-ReconcilePlan { @{ Unknown = @(); Moves = $script:TargetChainedMoves } }
            $result = Invoke-RunReconcile @reconcileArgs -Selected @('A') -ExpandSelected
            (($result.Added | Sort-Object) -join ',') | Should -BeExactly 'B,C'
            $result.Moved | Should -Be 2
            $result.Skips.Count | Should -Be 0
        }

        It 'M0M1 review ExpandSelected makes a move into the selection from a prior path without an owner' {
            $script:TargetMove.FromPath = Join-Path $root 'FormerRegion\X'
            $result = Invoke-RunReconcile @reconcileArgs -Selected @('B') -ExpandSelected
            $result.Added | Should -BeNullOrEmpty
            $result.Skips.ContainsKey('B') | Should -BeFalse
            $result.Moved | Should -Be 1
            ($result.Forced -join ',') | Should -BeExactly 'B'
            Should -Invoke Invoke-ReconcileMoves -Times 1 -Exactly -ParameterFilter {
                $Plan.Moves.Count -eq 1 -and $Plan.Moves[0].FromPath -eq $script:TargetMove.FromPath
            }
        }

        It 'ExpandSelected keeps the move deferred when the partner is <Condition>' -TestCases @(
            @{ Condition = 'paused' }
            @{ Condition = 'unlisted' }
            @{ Condition = 'skipped' }
        ) {
            param($Condition)
            if ($Condition -eq 'paused') { ($regions | Where-Object StateKey -eq 'B').Paused = $true }
            if ($Condition -eq 'unlisted') { $reconcileArgs.Regions = @($regions | Where-Object StateKey -ne 'B') }
            if ($Condition -eq 'skipped') { Mock Get-RegionDirectories { throw 'dir-list-failed: fixture' } -ParameterFilter { $Region.StateKey -eq 'B' } }
            $result = Invoke-RunReconcile @reconcileArgs -Selected @('A') -ExpandSelected
            $result.Added | Should -BeNullOrEmpty
            $result.Skips['A'].Kind | Should -Be 'move-deferred'
            Should -Invoke Invoke-ReconcileMoves -Times 0 -Exactly
        }

        It 'without ExpandSelected the move into an unselected region stays deferred' {
            $result = Invoke-RunReconcile @reconcileArgs -Selected @('A')
            $result.Skips['A'].Kind | Should -Be 'move-deferred'
            Should -Invoke Invoke-ReconcileMoves -Times 0 -Exactly
        }
    }
}
