BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
    # No test of this file may read the user's rclone config (it holds a live account): an rclone call that is not
    # mocked (cryptdecode for encrypted names, say) reads an empty throwaway config in $TestDrive instead. Every
    # RCLONE_CONFIG* variable is saved here and put back in AfterAll.
    $script:SavedRcloneEnv = @{}
    foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_CONFIG*' })) {
        $script:SavedRcloneEnv[$v.Name] = $v.Value
        Remove-Item -LiteralPath ('Env:' + $v.Name)
    }
    $script:ThrowawayRcloneConf = Join-Path $TestDrive 'isolated-rclone.conf'
    [IO.File]::WriteAllText($script:ThrowawayRcloneConf, '')
    $env:RCLONE_CONFIG = $script:ThrowawayRcloneConf

    $script:Now = [datetime]'2026-10-24T13:45:10'

    function New-TestRoot {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $root
    }

    function New-RawConfig {
        # A raw config whose every local path lives under $Root. Pairs: @{Name; Dir (under <root>\watch); Remote}.
        # PrivatePaths: @{Name; Dir (under <root>\watch)}. Folders are created.
        param([string]$Root, [object[]]$Pairs = @(), [object[]]$PrivatePaths = @())
        $watch = Join-Path $Root 'watch'
        New-Item -ItemType Directory -Path $watch -Force | Out-Null
        $global = Join-Path $Root 'filters.txt'
        if (-not (Test-Path -LiteralPath $global)) {
            [IO.File]::WriteAllLines($global, [string[]]@('# global', '- Thumbs.db'), (New-Object Text.UTF8Encoding $false))
        }
        $pairList = @()
        foreach ($p in $Pairs) {
            $local = Join-Path $watch $p.Dir
            New-Item -ItemType Directory -Path $local -Force | Out-Null
            $prio = 1
            if ($p.ContainsKey('Priority')) { $prio = $p.Priority }
            # Layout 'tree': the Remote is the folder's place (derived from Local); the given Remote is not used.
            $pairList += @{ Name = $p.Name; Local = $local; Remote = (Get-PlainPlace -Path $local); Priority = $prio }
        }
        $privList = @()
        foreach ($v in $PrivatePaths) {
            $path = Join-Path $watch $v.Dir
            New-Item -ItemType Directory -Path $path -Force | Out-Null
            $privList += @{ Path = $path; Name = $v.Name }
        }
        @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            LocalHolding = (Join-Path $Root 'holding'); StateDir = (Join-Path $Root 'state')
            GlobalFiltersFile = $global
            HoldingDays = 30; MaxDeletePercent = 10; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
            StaleRunDays = 3; LogKeepDays = 60
            PrivatePaths = $privList; Pairs = $pairList; Layout = 'tree'
        }
    }

    function New-ConfigFile {
        # Writes the raw config to <root>\config\mirror.config.psd1 with the app's writer and confirms its
        # encrypted folders in a seeded state (every folder Seeded, as after earlier syncs). Returns the path.
        param([string]$Root, [hashtable]$Raw, [switch]$Unseeded)
        $dir = Join-Path $Root 'config'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $path = Join-Path $dir 'mirror.config.psd1'
        $errs = @(Save-MirrorConfig -Path $path -Config $Raw)
        $errs | Should -BeNullOrEmpty
        $cfg = Get-MirrorConfig -Path $path
        $s = Get-MirrorState -StateDir $cfg.StateDir
        $s.PrivateConfirmedHash = Get-PrivatePathsHash -Config $cfg
        Save-MirrorState -StateDir $cfg.StateDir -State $s
        $path
    }

    function Get-ArgValue {
        param([string[]]$A, [string]$Name)
        $i = [array]::IndexOf($A, $Name)
        if ($i -ge 0) { $A[$i + 1] }
    }

    function Get-PairPlace {
        # A synced folder's PikPak place: it follows the folder's path (Get-PlainPlace), whatever the config's Remote says.
        param([string]$Local)
        'pikpak:PC-Mirror/' + (Get-PlainPlace -Path $Local)
    }

    function Get-PrivPlace {
        # An encrypted folder's place (its parent plain): the crypt remote rooted at the parent's PikPak folder.
        param([string]$Local)
        "private,remote='pikpak:PC-Mirror/" + (Get-PlainPlace -Path (Split-Path -Path $Local -Parent)) + "':" + (Split-Path -Path $Local -Leaf)
    }

    function Get-Bisyncs { @($script:calls | Where-Object { $_[0] -eq 'bisync' }) }
    function Get-Purges { @($script:calls | Where-Object { $_[0] -eq 'purge' }) }

    function Test-DirListing {
        # True for the region directory listing (Get-RegionDirectories): `rclone lsf -R --dirs-only ...`.
        param([string[]]$A)
        $A[0] -eq 'lsf' -and @($A) -contains '--dirs-only'
    }

    function Get-FakeDirListing {
        # What `rclone lsf -R --dirs-only --filter-from <f> [--exclude-if-present <n>] <dir>` lists, for the tests:
        # every directory under <dir> as 'a/b/', leaving out the filter file's '- /<rel>/**' excludes and folders
        # holding the --exclude-if-present file (with everything under them). Exit 3 when <dir> is missing.
        param([string[]]$A)
        $dir = $A[$A.Count - 1]
        if (-not [IO.Directory]::Exists($dir)) { return @{ ExitCode = 3; Output = [string[]]@() } }
        $filter = Get-ArgValue $A '--filter-from'
        $ex = New-Object System.Collections.Generic.List[string]
        if ($filter -and [IO.File]::Exists($filter)) {
            foreach ($l in [IO.File]::ReadAllLines($filter)) { if ($l -match '^- /(.+)/\*\*$') { $ex.Add($Matches[1].Replace('/', '\')) } }
        }
        $present = Get-ArgValue $A '--exclude-if-present'
        $out = New-Object System.Collections.Generic.List[string]
        $walk = $null
        $walk = {
            param($abs, $rel)
            foreach ($d in @([IO.Directory]::GetDirectories($abs) | Sort-Object)) {
                $name = [IO.Path]::GetFileName($d)
                $r = $name
                if ($rel) { $r = $rel + '\' + $name }
                if (@($ex | Where-Object { $_ -ieq $r }).Count -gt 0) { continue }
                if ($present -and [IO.File]::Exists([IO.Path]::Combine($d, $present))) { continue }
                $out.Add($r.Replace('\', '/') + '/')
                & $walk $d $r
            }
        }
        & $walk $dir ''
        @{ ExitCode = 0; Output = $out.ToArray() }
    }
}

AfterAll {
    Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
    if ($script:SavedRcloneEnv) {
        foreach ($k in @($script:SavedRcloneEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedRcloneEnv[$k] }
    }
}

Describe 'Get-BisyncSessionName' {
    It 'names a folder pair the way rclone bisync names its listing files' {
        # Names seen in a real bisync workdir of this app.
        Get-BisyncSessionName -Local 'H:\Data\Photos\Album' -RemotePath 'Pikpak remote:PC-Mirror/H/Data/Photos/Album' |
            Should -BeExactly 'H__Data_Photos_Album..Pikpak_remote_PC-Mirror_H_Data_Photos_Album'
        Get-BisyncSessionName -Local 'C:\Users\Alex\Documents' -RemotePath 'Pikpak remote:PC-Mirror/C-Users/Documents' |
            Should -BeExactly 'C__Users_Alex_Documents..Pikpak_remote_PC-Mirror_C-Users_Documents'
        Get-BisyncSessionName -Local 'D:\PrivateMock' -RemotePath 'private:PrivateMock' | Should -BeExactly 'D__PrivateMock..private_PrivateMock'
    }

    It 'refuses an empty side' {
        { Get-BisyncSessionName -Local '' -RemotePath 'private:A' } | Should -Throw
        { Get-BisyncSessionName -Local 'D:\A' -RemotePath '' } | Should -Throw
    }
}

Describe 'Convert: listing names' {
    It 'a plain folder uses the plain session name' {
        $f = @{ Kind = 'pair'; Local = 'H:\Data\Photos\Album'; RemotePath = 'Pikpak remote:PC-Mirror/H/Data/Photos/Album' }
        Get-FolderSessionName -Config @{ PrivateRemote = 'private' } -Folder $f |
            Should -BeExactly 'H__Data_Photos_Album..Pikpak_remote_PC-Mirror_H_Data_Photos_Album'
    }
    It 'an encrypted folder is <local>..private_<leaf>' {
        $f = @{ Kind = 'private'; Local = 'D:\Parent\Locked'; RemotePath = "private,remote='pikpak:PC-Mirror/D/Parent':Locked" }
        Get-FolderSessionName -Config @{ PrivateRemote = 'private' } -Folder $f | Should -BeExactly 'D__Parent_Locked..private_Locked'
    }
    It 'the listing length is the session plus 14, counted in UTF-16 units, and $null without a place' {
        $n = 'Nh' + [char]0x1EA1 + 'c'
        $f = @{ Kind = 'pair'; Local = ('D:\' + $n); RemotePath = ('pikpak:PC-Mirror/D/' + $n) }
        Get-FolderListingNameLength -Config @{} -Folder $f | Should -Be ((Get-FolderSessionName -Config @{} -Folder $f).Length + 14)
        Get-FolderListingNameLength -Config @{} -Folder @{ Kind = 'pair'; Local = 'D:\X'; RemotePath = $null } | Should -BeNullOrEmpty
    }
}

Describe 'Remove-BisyncListings' {
    It 'deletes the listing files of exactly one session' {
        $dir = Join-Path (New-TestRoot) 'bisync'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $mine = 'D__w_Docs..pikpak_PC-Mirror_D_Docs'
        $suffixes = @('.path1.lst', '.path2.lst', '.path1.lst-old', '.path2.lst-new', '.path1.lst-err', '.path1.lst-dry-new', '.lck', '.copy1to2.que')
        $others = @(
            'D__w_Docs..private_Docs.path1.lst',                     # same folder, other remote
            'D__w_Docs2..pikpak_PC-Mirror_D_Docs2.path1.lst',        # name that starts the same
            'X..D__w_Docs..pikpak_PC-Mirror_D_Docs.path1.lst',       # contains the session
            'D__w_Docs..pikpak_PC-Mirror_D_Docs.notes.txt',          # not a bisync file
            'D__w_Docs..pikpak_PC-Mirror_D_Docs_more.path1.lst'
        )
        foreach ($s in $suffixes) { [IO.File]::WriteAllText((Join-Path $dir ($mine + $s)), 'x') }
        foreach ($o in $others) { [IO.File]::WriteAllText((Join-Path $dir $o), 'x') }
        $removed = @(Remove-BisyncListings -WorkDir $dir -Session $mine)
        $removed.Count | Should -Be $suffixes.Count
        @(Get-ChildItem -LiteralPath $dir -File | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @($others | Sort-Object)
    }

    It 'does nothing when the work folder does not exist' {
        @(Remove-BisyncListings -WorkDir (Join-Path (New-TestRoot) 'nope') -Session 'a..b').Count | Should -Be 0
    }

    It 'refuses a session name that is not <path1>..<path2>' {
        $dir = New-TestRoot
        foreach ($s in @('', '..', 'a..', '..b', 'ab', 'a..b\c', '*..b')) {
            { Remove-BisyncListings -WorkDir $dir -Session $s } | Should -Throw -Because "session '$s'"
        }
    }
}

Describe 'Get-FolderConversionPlan' {
    BeforeAll {
        function Set-EntryFields {
            # Sets fields on the config entry named -Name (Pairs first, then PrivatePaths).
            param([hashtable]$Raw, [string]$Name, [hashtable]$Fields)
            $e = @(@($Raw.Pairs) + @($Raw.PrivatePaths) | Where-Object { $_ -and [string]$_.Name -ceq $Name }) | Select-Object -First 1
            if ($null -eq $e) { throw "no entry $Name" }
            foreach ($k in $Fields.Keys) { $e[$k] = $Fields[$k] }
        }
        function Add-Ids {
            # Gives every entry of -Raw an Id (a fresh GUID) and returns Name -> Id.
            param([hashtable]$Raw)
            $ids = @{}
            foreach ($e in @(@($Raw.Pairs) + @($Raw.PrivatePaths) | Where-Object { $_ })) {
                $e.Id = [guid]::NewGuid().ToString(); $ids[[string]$e.Name] = $e.Id
            }
            $ids
        }
        function Get-PlanError {
            param([hashtable]$Raw, [string]$Path, [string]$To)
            $msg = $null
            try { $null = Get-FolderConversionPlan -Config $Raw -Path $Path -To $To } catch { $msg = $_.Exception.Message }
            $msg
        }
    }
    BeforeEach {
        # encrypted names from a fake cryptdecode (never real rclone): '<name>' -> 'enc-<name>'
        Mock Invoke-RcloneOutput {
            $i = [array]::IndexOf([string[]]$Arguments, '--')
            [pscustomobject]@{ ExitCode = 0; Output = [string[]]@($Arguments | Select-Object -Skip ($i + 1) | ForEach-Object { "$_`tenc-$_" }) }
        } -ParameterFilter { $Arguments[0] -eq 'cryptdecode' }
        $script:TreeCryptCache = $null
    }
    AfterEach { $script:TreeCryptCache = $null }

    It 'plain top-level folder to encrypted: entry moves list, keeps its Id, own region before and after' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Music'; Dir = 'Music' })
        $ids = Add-Ids $raw
        $raw.Pairs[0].Id = $ids['Docs'].ToUpperInvariant()
        $docs = Join-Path $root 'watch\Docs'
        $p = Get-FolderConversionPlan -Config $raw -Path $docs -To 'encrypted'
        $p.FromSetUp | Should -BeTrue
        $p.From.Kind | Should -Be 'pair'
        $p.From.StateKey | Should -BeExactly 'Docs'
        $p.Id | Should -BeExactly $ids['Docs'].ToLowerInvariant()
        @($p.NewConfig.Pairs | Where-Object { $_ } | ForEach-Object { $_.Name }) | Should -Be @('Music')
        @($p.NewConfig.PrivatePaths | Where-Object { $_ }).Count | Should -Be 1
        $p.NewConfig.PrivatePaths[0].Path | Should -Be $docs
        $p.NewConfig.PrivatePaths[0].Name | Should -BeExactly 'Docs'
        $p.NewConfig.PrivatePaths[0].Id | Should -BeExactly $ids['Docs'].ToLowerInvariant()
        [object]::ReferenceEquals($p.NewEntry, $p.NewConfig.PrivatePaths[0]) | Should -BeTrue
        $p.NewKind | Should -Be 'private'
        $p.NewName | Should -BeExactly 'Docs'
        $p.OldRegionKey | Should -BeExactly 'Docs'
        $p.NewRegionKey | Should -BeExactly 'private:Docs'
        $p.LastSyncKeys | Should -Be @('Docs')
        $p.NewSyncKeys | Should -Be @('private:Docs')
        @($p.Moves).Count | Should -Be 0
        $p.Note | Should -BeNullOrEmpty
        $p.OldCopyPlace | Should -BeExactly ('in PikPak at PikPak/PC-Mirror/' + (Get-PlainPlace -Path $docs))
        # the input is not changed
        @($raw.Pairs).Count | Should -Be 2
        @($raw.PrivatePaths).Count | Should -Be 0
        # a top-level encrypted folder made plain is a pair of its own
        $raw = New-RawConfig -Root $root -PrivatePaths @(@{ Name = 'Vault'; Dir = 'Vault' })
        $ids = Add-Ids $raw
        $p = Get-FolderConversionPlan -Config $raw -Path (Join-Path $root 'watch\Vault') -To 'plain'
        $expected = New-MirrorPair -Path (Join-Path $root 'watch\Vault') -Config $raw
        foreach ($k in 'Name', 'Local', 'Remote', 'Priority') { $p.NewEntry[$k] | Should -Be $expected[$k] }
        $p.NewEntry.Id | Should -BeExactly $ids['Vault']
        @($p.NewConfig.PrivatePaths | Where-Object { $_ }).Count | Should -Be 0
        $p.OldRegionKey | Should -BeExactly 'private:Vault'
        $p.NewRegionKey | Should -BeExactly $expected.Name
        $p.OldCopyPlace | Should -Match 'with a scrambled name'
    }

    It 'names the new encrypted folder like adding one does (unique, never _holding)' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'H'; Dir = '_holding' }) `
            -PrivatePaths @(@{ Name = 'docs'; Dir = 'Other' })
        $null = Add-Ids $raw
        (Get-FolderConversionPlan -Config $raw -Path (Join-Path $root 'watch\Docs') -To 'encrypted').NewName | Should -BeExactly 'Docs (2)'
        (Get-FolderConversionPlan -Config $raw -Path (Join-Path $root 'watch\_holding') -To 'encrypted').NewName | Should -BeExactly '_holding (2)'
    }

    It 'moves every set-up folder inside, whatever its state, top-most only, with old and new flags' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(
            @{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' }, @{ Name = 'Deep'; Dir = 'Docs\Kept\Deep' },
            @{ Name = 'Sub'; Dir = 'Docs\x\Sub' }) -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Docs\Lock' })
        $ids = Add-Ids $raw
        Set-EntryFields $raw 'Kept' @{ Stopped = $true }
        Set-EntryFields $raw 'Sub' @{ Paused = $true }
        $p = Get-FolderConversionPlan -Config $raw -Path (Join-Path $root 'watch\Docs') -To 'encrypted'
        $m = @($p.Moves)
        @($m | ForEach-Object { $_.Path }) | Should -Be @((Join-Path $root 'watch\Docs\Kept'), (Join-Path $root 'watch\Docs\Lock'), (Join-Path $root 'watch\Docs\x\Sub'))
        @($m | ForEach-Object { $_.Name }) | Should -Be @('Kept', 'Lock', 'Sub')
        @($m | ForEach-Object { $_.Kind }) | Should -Be @('pair', 'private', 'pair')
        @($m | ForEach-Object { $_.Id }) | Should -Be @($ids['Kept'], $ids['Lock'], $ids['Sub'])
        $base = '0' * ((Get-PlainPlace -Path (Join-Path $root 'watch\Docs')).Split('/').Count - 2)   # segments above Docs
        $m[0].FromFlags | Should -BeExactly ($base + '00')
        $m[0].ToFlags | Should -BeExactly ($base + '10')
        $m[1].FromFlags | Should -BeExactly ($base + '01')
        $m[1].ToFlags | Should -BeExactly ($base + '11')
        $m[2].FromFlags | Should -BeExactly ($base + '000')
        $m[2].ToFlags | Should -BeExactly ($base + '110')   # x, not set up, is inside Docs too
        # the folders inside keep their entries (and their own state) in the new config
        @($p.NewConfig.Pairs | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Deep', 'Kept', 'Sub')
        @($p.NewConfig.PrivatePaths | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Docs', 'Lock')
        (@($p.NewConfig.Pairs | Where-Object { $_.Name -eq 'Kept' })[0]).Stopped | Should -BeTrue
    }

    It 'moves a set-up folder inside that is missing on the PC too (Review Focus 3)' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Gone'; Dir = 'Docs\Gone' }) `
            -PrivatePaths @(@{ Name = 'Lost'; Dir = 'Docs\Lost' })
        $ids = Add-Ids $raw
        Remove-Item -LiteralPath (Join-Path $root 'watch\Docs\Gone') -Recurse -Force
        Remove-Item -LiteralPath (Join-Path $root 'watch\Docs\Lost') -Recurse -Force
        $p = Get-FolderConversionPlan -Config $raw -Path (Join-Path $root 'watch\Docs') -To 'encrypted'
        $m = @($p.Moves)
        @($m | ForEach-Object { $_.Path }) | Should -Be @((Join-Path $root 'watch\Docs\Gone'), (Join-Path $root 'watch\Docs\Lost'))
        @($m | ForEach-Object { $_.Id }) | Should -Be @($ids['Gone'], $ids['Lost'])
        $base = '0' * ((Get-PlainPlace -Path (Join-Path $root 'watch\Docs')).Split('/').Count - 2)
        $m[0].FromFlags | Should -BeExactly ($base + '00')
        $m[0].ToFlags | Should -BeExactly ($base + '10')
        $m[1].FromFlags | Should -BeExactly ($base + '01')
        $m[1].ToFlags | Should -BeExactly ($base + '11')
    }

    It 'keeps a folder that becomes nested in a folder of the same kind as an entry of its own (D9)' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }) -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Docs\Lock' })
        $ids = Add-Ids $raw
        $p = Get-FolderConversionPlan -Config $raw -Path (Join-Path $root 'watch\Docs\Lock') -To 'plain'
        @($p.NewConfig.Pairs | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Docs', 'Lock')
        (@($p.NewConfig.Pairs | Where-Object { $_.Name -eq 'Lock' })[0]).Id | Should -BeExactly $ids['Lock']
        @($p.NewConfig.PrivatePaths | Where-Object { $_ }).Count | Should -Be 0
        $p.OldRegionKey | Should -BeExactly 'private:Lock'
        $p.NewRegionKey | Should -BeExactly 'Docs'
        $p.Note | Should -BeExactly "Lock is then synced as part of 'Docs'."
        @($p.LastSyncKeys | Sort-Object) | Should -Be @('Docs', 'private:Lock')
        $p.NewSyncKeys | Should -Be @('Docs')
        @(Test-ConversionConfig -Config $p.NewConfig) | Should -BeNullOrEmpty
    }

    It 'changes a subfolder that is not set up, taking the ID in its ID file (D10)' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $null = Add-Ids $raw
        $plain = Join-Path $root 'watch\Docs\Plain'
        New-Item -ItemType Directory -Path $plain -Force | Out-Null
        $id = [guid]::NewGuid().ToString()
        $null = Write-DirectoryId -Path $plain -Id $id -Kind 'pair' -Set $false
        $p = Get-FolderConversionPlan -Config $raw -Path $plain -To 'encrypted'
        $p.FromSetUp | Should -BeFalse
        $p.From.Kind | Should -Be 'pair'
        $p.From.Local | Should -Be $plain
        $p.Id | Should -BeExactly $id
        $p.NewEntry.Path | Should -BeExactly $plain
        $p.NewEntry.Name | Should -BeExactly 'Plain'
        $p.NewEntry.Id | Should -BeExactly $id
        $p.NewKind | Should -Be 'private'
        @($p.NewConfig.Pairs | ForEach-Object { $_.Name }) | Should -Be @('Docs')
        @($p.NewConfig.PrivatePaths | ForEach-Object { $_.Name }) | Should -Be @('Plain')
        $p.OldRegionKey | Should -BeExactly 'Docs'
        $p.NewRegionKey | Should -BeExactly 'private:Plain'
        $p.LastSyncKeys | Should -Be @('Docs')
        @($p.NewSyncKeys | Sort-Object) | Should -Be @('Docs', 'private:Plain')
        $p.Note | Should -BeNullOrEmpty
        # the input is not changed (the virtual entry lives in a copy)
        @($raw.Pairs).Count | Should -Be 1
        @($raw.PrivatePaths).Count | Should -Be 0
        # no ID file: a new ID
        $other = Join-Path $root 'watch\Docs\Other'
        New-Item -ItemType Directory -Path $other -Force | Out-Null
        $p = Get-FolderConversionPlan -Config $raw -Path $other -To 'encrypted'
        Test-FolderId $p.Id | Should -BeTrue
        $p.Id | Should -BeExactly $p.Id.ToLowerInvariant()
        $p.NewEntry.Id | Should -BeExactly $p.Id
        # a not-set-up folder inside an encrypted folder made plain
        $raw = New-RawConfig -Root $root -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Lock' })
        $null = Add-Ids $raw
        $inner = Join-Path $root 'watch\Lock\Inner'
        New-Item -ItemType Directory -Path $inner -Force | Out-Null
        $p = Get-FolderConversionPlan -Config $raw -Path $inner -To 'plain'
        $p.From.Kind | Should -Be 'private'
        $p.NewKind | Should -Be 'pair'
        $p.NewEntry.Local | Should -Be $inner
        $p.OldRegionKey | Should -BeExactly 'private:Lock'
        $p.NewRegionKey | Should -BeExactly ([string]$p.NewEntry.Name)
    }

    It 'touched regions include the region around the folder and every region inside it, never paused or stopped ones' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(
            @{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Open'; Dir = 'Docs\Area\Lock\Open' }, @{ Name = 'Music'; Dir = 'Music' }) `
            -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Docs\Area\Lock' }, @{ Name = 'Pz'; Dir = 'Docs\Area\Pz' },
            @{ Name = 'St'; Dir = 'Docs\Area\St' }, @{ Name = 'Lock2'; Dir = 'Docs\Area\Lock2' })
        $null = Add-Ids $raw
        Set-EntryFields $raw 'Pz' @{ Paused = $true }
        Set-EntryFields $raw 'St' @{ Stopped = $true }
        $p = Get-FolderConversionPlan -Config $raw -Path (Join-Path $root 'watch\Docs\Area') -To 'encrypted'
        @($p.LastSyncKeys | Sort-Object) | Should -Be @('Docs', 'Open', 'private:Lock', 'private:Lock2')
        @($p.NewSyncKeys | Sort-Object) | Should -Be @('Docs', 'Open', 'private:Area')
        @($p.Moves | ForEach-Object { $_.Name }) | Should -Be @('Lock', 'Lock2', 'Pz', 'St')
    }

    It 'refuses: old layout, not synced, missing, link, already that kind (set up and inherited), stopped, paused, place error, ID-file cases, inner folder without an Id' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }) -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Lock' })
        $ids = Add-Ids $raw
        $w = Join-Path $root 'watch'
        # 1. old layout
        $old = @{} + $raw; $old.Remove('Layout')
        Get-PlanError $old (Join-Path $w 'Docs') 'encrypted' |
            Should -BeExactly "Changing a folder's kind needs the folder tree in PikPak. Open PikPak Sync to reorganise PikPak first."
        $old.Layout = 'flat'
        Get-PlanError $old (Join-Path $w 'Docs') 'encrypted' | Should -Match '^Changing a folder''s kind needs the folder tree'
        # 2. not synced
        $p = Join-Path $w 'Elsewhere'
        Get-PlanError $raw $p 'encrypted' | Should -BeExactly ('{0} is not a folder you sync.' -f $p)
        Get-PlanError $raw '' 'encrypted' | Should -Not -BeNullOrEmpty
        # 3. missing, link
        $p = Join-Path $w 'Docs\Nope'
        Get-PlanError $raw $p 'encrypted' | Should -BeExactly ("The folder {0} wasn't found." -f $p)
        $target = Join-Path $root 'target'
        New-Item -ItemType Directory -Path $target -Force | Out-Null
        $link = Join-Path $w 'Docs\Link'
        New-Item -ItemType Junction -Path $link -Value $target | Out-Null
        Get-PlanError $raw $link 'encrypted' | Should -BeExactly ('{0} is a link. PikPak Sync does not follow links.' -f $link)
        New-Item -ItemType Directory -Path (Join-Path $link 'Below') -Force | Out-Null
        $p = Join-Path $link 'Below'
        Get-PlanError $raw $p 'encrypted' | Should -BeExactly ('{0} is a link. PikPak Sync does not follow links.' -f $p)
        # 4. already that kind
        $p = Join-Path $w 'Docs'
        Get-PlanError $raw $p 'plain' | Should -BeExactly ('{0} is already a synced folder.' -f $p)
        $p = Join-Path $w 'Lock'
        Get-PlanError $raw $p 'encrypted' | Should -BeExactly ('{0} is already an encrypted folder.' -f $p)
        $p = Join-Path $w 'Docs\Sub'
        New-Item -ItemType Directory -Path $p -Force | Out-Null
        Get-PlanError $raw $p 'plain' | Should -BeExactly ("{0} is inside the synced folder 'Docs', so it is readable in PikPak already." -f $p)
        $p = Join-Path $w 'Lock\Inner'
        New-Item -ItemType Directory -Path $p -Force | Out-Null
        Get-PlanError $raw $p 'encrypted' | Should -BeExactly ("{0} is inside the encrypted folder 'Lock', so it is encrypted already." -f $p)
        # 5. stopped, paused (named by the top-most entry with its own flag)
        $raw2 = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' })
        $null = Add-Ids $raw2
        Set-EntryFields $raw2 'Docs' @{ Stopped = $true }
        Set-EntryFields $raw2 'Kept' @{ Stopped = $true }
        Get-PlanError $raw2 (Join-Path $w 'Docs\Kept') 'encrypted' | Should -BeExactly 'Start Docs first, then change it.'
        Get-PlanError $raw2 (Join-Path $w 'Docs\Sub') 'encrypted' | Should -BeExactly 'Start Docs first, then change it.'
        Set-EntryFields $raw2 'Docs' @{ Stopped = $false; Paused = $true }
        Set-EntryFields $raw2 'Kept' @{ Stopped = $false }
        Get-PlanError $raw2 (Join-Path $w 'Docs\Kept') 'encrypted' | Should -BeExactly 'Resume Docs first, then change it.'
        Get-PlanError $raw2 (Join-Path $w 'Docs') 'encrypted' | Should -BeExactly 'Resume Docs first, then change it.'
        # 7. ID-file cases
        $plain = Join-Path $w 'Docs\Plain'
        New-Item -ItemType Directory -Path $plain -Force | Out-Null
        $null = Write-DirectoryId -Path $plain -Id ([guid]::NewGuid().ToString()) -Kind 'private' -Set $true
        Get-PlanError $raw $plain 'encrypted' |
            Should -BeExactly ('The ID file of {0} says it was set up as an encrypted folder. Use Add a folder on it to keep that kind.' -f $plain)
        $null = Write-DirectoryId -Path $plain -Id $ids['Lock'] -Kind 'pair' -Set $false
        Get-PlanError $raw $plain 'encrypted' |
            Should -BeExactly ("{0} has the same ID as 'Lock'. Use Add a folder on it to choose what to do." -f $plain)
        $fs = [IO.File]::Open((Join-Path $plain '.pikpak-id'), 'Open', 'Read', 'None')
        try {
            Get-PlanError $raw $plain 'encrypted' | Should -BeExactly ("The ID file of {0} couldn't be read. Try again." -f $plain)
        }
        finally { $fs.Dispose() }
        # 8. a folder set up inside without an Id
        $raw3 = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' })
        $null = Add-Ids $raw3
        Set-EntryFields $raw3 'Kept' @{ Id = $null }
        Get-PlanError $raw3 (Join-Path $w 'Docs') 'encrypted' |
            Should -BeExactly ('A folder set up inside {0} has no ID yet. Let it sync once, then try again.' -f (Join-Path $w 'Docs'))
        # 6. place error: an encrypted folder at a drive root has no place
        $drive = [IO.Path]::GetPathRoot($root)
        $raw4 = New-RawConfig -Root $root
        $raw4.PrivatePaths = @(@{ Path = $drive; Name = 'R'; Id = [guid]::NewGuid().ToString() })
        Get-PlanError $raw4 $drive 'plain' |
            Should -BeExactly ("{0} can't be changed now: its place in PikPak couldn't be worked out. Try again later." -f $drive)
        # 6. crypt error: the encrypted names its place needs cannot be had (a synced folder inside an encrypted one)
        $raw5 = New-RawConfig -Root $root -Pairs @(@{ Name = 'In'; Dir = 'Lock\In' }) -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Lock' })
        $null = Add-Ids $raw5
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = [string[]]@() } } -ParameterFilter { $Arguments[0] -eq 'cryptdecode' }
        $script:TreeCryptCache = $null
        $p = Join-Path $w 'Lock\In'
        Get-PlanError $raw5 $p 'encrypted' |
            Should -BeExactly ("{0} can't be changed now: its place in PikPak couldn't be worked out. Try again later." -f $p)
    }

    It 'a set-up folder without an Id gets a new one' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $p = Get-FolderConversionPlan -Config $raw -Path (Join-Path $root 'watch\Docs') -To 'encrypted'
        Test-FolderId $p.Id | Should -BeTrue
        $p.NewEntry.Id | Should -BeExactly $p.Id
        $p.From.Id | Should -BeNullOrEmpty
    }

    It 'a drive-root folder made encrypted is refused by the new settings check' {
        $root = New-TestRoot
        $drive = [IO.Path]::GetPathRoot($root)
        $raw = New-RawConfig -Root $root
        $raw.Pairs = @(@{ Name = 'R'; Local = $drive; Remote = (Get-PlainPlace -Path $drive); Priority = 1; Id = [guid]::NewGuid().ToString() })
        $p = Get-FolderConversionPlan -Config $raw -Path $drive -To 'encrypted'
        $errs = @(Test-ConversionConfig -Config $p.NewConfig)
        $errs | Should -Not -BeNullOrEmpty
        ($errs -join ' ') | Should -Match 'drive root'
    }

    It 'Resolve-ConversionPlaces gives the old and new raw places with one cryptdecode call' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $null = Add-Ids $raw
        $cfg = Get-MirrorConfig -Path (New-ConfigFile -Root $root -Raw $raw)
        $docs = Join-Path $root 'watch\Docs'
        $p = Get-FolderConversionPlan -Config $raw -Path $docs -To 'encrypted'
        $script:TreeCryptCache = $null
        $r = Resolve-ConversionPlaces -Config $cfg -Plan $p
        $r.OldRaw | Should -BeExactly (Get-PlainPlace -Path $docs)
        $r.NewRaw | Should -BeExactly ((Get-PlainPlace -Path (Join-Path $root 'watch')) + '/enc-Docs')
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'cryptdecode' }
    }

    It 'Resolve-ConversionPlaces asks for the names of both places at once' {
        $root = New-TestRoot
        $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'In'; Dir = 'Docs\Lock\In' }) -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Docs\Lock' })
        $null = Add-Ids $raw
        $cfg = Get-MirrorConfig -Path (New-ConfigFile -Root $root -Raw $raw)
        $p = Get-FolderConversionPlan -Config $raw -Path (Join-Path $root 'watch\Docs\Lock\In') -To 'encrypted'
        $script:TreeCryptCache = $null
        $script:cryptCalls = New-Object System.Collections.Generic.List[object]
        Mock Invoke-RcloneOutput {
            $script:cryptCalls.Add([string[]]$Arguments)
            $i = [array]::IndexOf([string[]]$Arguments, '--')
            [pscustomobject]@{ ExitCode = 0; Output = [string[]]@($Arguments | Select-Object -Skip ($i + 1) | ForEach-Object { "$_`tenc-$_" }) }
        } -ParameterFilter { $Arguments[0] -eq 'cryptdecode' }
        $r = Resolve-ConversionPlaces -Config $cfg -Plan $p
        $docs = Get-PlainPlace -Path (Join-Path $root 'watch\Docs')
        $r.OldRaw | Should -BeExactly ($docs + '/enc-Lock/In')
        $r.NewRaw | Should -BeExactly ($docs + '/enc-Lock/enc-In')
        $script:cryptCalls.Count | Should -Be 1
        # and a failure propagates
        $script:TreeCryptCache = $null
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = [string[]]@() } } -ParameterFilter { $Arguments[0] -eq 'cryptdecode' }
        { Resolve-ConversionPlaces -Config $cfg -Plan $p } | Should -Throw 'crypt-names-failed*'
    }

    It 'finds the folder whatever the spelling (case, trailing backslash, non-ASCII leaf)' {
        $root = New-TestRoot
        $n = 'Nh' + [char]0x1EA1 + 'c'
        $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Music'; Dir = $n })
        $null = Add-Ids $raw
        $dir = Join-Path $root ('watch\' + $n)
        foreach ($ask in @($dir.ToUpperInvariant(), ($dir + '\'), $dir.ToLowerInvariant())) {
            $p = Get-FolderConversionPlan -Config $raw -Path $ask -To 'encrypted'
            $p.FromSetUp | Should -BeTrue -Because $ask
            $p.From.StateKey | Should -BeExactly 'Music'
            $p.NewEntry.Path | Should -BeExactly $dir
            $p.NewName | Should -BeExactly $n
        }
        # a subfolder that is not set up is recorded in the tree spelling, whatever was asked
        $sub = Join-Path $dir 'Plain'
        New-Item -ItemType Directory -Path $sub -Force | Out-Null
        $p = Get-FolderConversionPlan -Config $raw -Path ($sub.ToUpperInvariant() + '\') -To 'encrypted'
        $p.FromSetUp | Should -BeFalse
        $p.NewEntry.Path | Should -BeExactly $sub
    }

    It 'names the tree place of an encrypted copy, never PC-Private' {
        Get-ConversionCopyPlace -Folder @{ Kind = 'private'; RemotePath = "private,remote='pikpak:PC-Mirror/D/Parent':Locked" } |
            Should -BeExactly 'in PikPak under PikPak/PC-Mirror/D/Parent, with a scrambled name (only PikPak Sync can read it)'
        Get-ConversionCopyPlace -Folder @{ Kind = 'private'; RemotePath = "private,remote='pikpak:PC-Mirror/D/It''s':X" } |
            Should -Match "PikPak/PC-Mirror/D/It's,"
        Get-ConversionCopyPlace -Folder @{ Kind = 'private'; RemotePath = $null } |
            Should -BeExactly 'in PikPak, with a scrambled name (only PikPak Sync can read it)'
        Get-ConversionCopyPlace -Folder @{ Kind = 'private'; RemotePath = 'not a crypt override' } |
            Should -BeExactly 'in PikPak, with a scrambled name (only PikPak Sync can read it)'
        Get-ConversionCopyPlace -Folder @{ Kind = 'private'; RemotePath = "private,remote='pikpak:PC-Mirror/D/Parent':Locked" } |
            Should -Not -Match 'PC-Private'
    }
}


Describe 'Old copies' {
    # Invoke-PendingOldCopyDeletes and its checks: the old copy of a folder whose kind was changed is deleted in PikPak
    # only after a run synced the region that now holds the folder and both sides measure the same (Review Focus 1),
    # and never when the place is (or holds) a configured folder's (Review Focus 2). Logs name folder Ids only (5).
    BeforeAll {
        function New-MarkerJson {
            param([string]$Id, [string]$Kind = 'synced')
            '{"app":"pikpak-mirror","version":1,"id":"' + $Id + '","kind":"' + $Kind + '","name":"X"}'
        }
        function New-Case {
            # Docs (Id $Id) was a synced folder and is encrypted now; Music is a synced folder beside it. -Name: the
            # folder's name (Docs). -Back: Docs is a synced folder again (changed back before the old copy went).
            # -Paused: Docs is paused. Returns @{ Root; Config; Id; MusicId; Local; OldRaw; State; Regions; Key;
            # Filters; Ctx }.
            param([string]$Name = 'Docs', [switch]$Back, [switch]$Paused)
            $root = New-TestRoot
            if ($Back) { $raw = New-RawConfig -Root $root -Pairs @(@{ Name = $Name; Dir = $Name }, @{ Name = 'Music'; Dir = 'Music' }) }
            else { $raw = New-RawConfig -Root $root -Pairs @(@{ Name = 'Music'; Dir = 'Music' }) -PrivatePaths @(@{ Name = $Name; Dir = $Name }) }
            $id = [guid]::NewGuid().ToString(); $musicId = [guid]::NewGuid().ToString()
            foreach ($e in @(@($raw.Pairs) + @($raw.PrivatePaths) | Where-Object { $_ })) {
                if ([string]$e.Name -ceq 'Music') { $e.Id = $musicId } else { $e.Id = $id; if ($Paused) { $e.Paused = $true } }
            }
            $local = Join-Path $root ('watch\' + $Name)
            $oldRaw = Get-PlainPlace -Path $local
            $state = New-MirrorState
            Add-PendingOldCopy -State $state -Raw $oldRaw -Id $id -Name $Name -Kind 'pair' -Now $script:Now
            $regions = @(Get-SyncRegions -Config $raw)
            $key = 'private:' + $Name
            if ($Back) { $key = $Name }
            $filters = @{}
            foreach ($r in $regions) { $filters[[string]$r.StateKey] = Join-Path $root ('filters-' + ([string]$r.StateKey).Replace(':', '_') + '.txt') }
            @{
                Root = $root; Config = $raw; Id = $id; MusicId = $musicId; Local = $local; OldRaw = $oldRaw; State = $state
                Regions = $regions; Key = $key; Filters = $filters; Ctx = @{ StateDir = $raw.StateDir; Now = $script:Now; LogCounter = 0 }
            }
        }
        function Invoke-Case {
            param([hashtable]$C, [string[]]$Ran)
            Invoke-PendingOldCopyDeletes -Config $C.Config -State $C.State -Ran $Ran -Regions $C.Regions -FilterFiles $C.Filters -Context $C.Ctx -Now $script:Now
        }
        function Get-Region { param([hashtable]$C, [string]$Key) @($C.Regions | Where-Object { [string]$_.StateKey -ceq $Key })[0] }
        function Add-StoppedPair {
            # Adds a stopped synced folder <root>\watch\<Dir> (its own Id) to the case's config; returns its place.
            param([hashtable]$C, [string]$Name, [string]$Dir)
            $local = Join-Path $C.Root ('watch\' + $Dir)
            New-Item -ItemType Directory -Path $local -Force | Out-Null
            $C.Config.Pairs = @(@($C.Config.Pairs) | Where-Object { $_ }) + @(@{
                    Name = $Name; Local = $local; Remote = (Get-PlainPlace -Path $local); Priority = 1
                    Id = [guid]::NewGuid().ToString(); Stopped = $true
                })
            $C.Regions = @(Get-SyncRegions -Config $C.Config)
            Get-PlainPlace -Path $local
        }
    }
    BeforeEach {
        $script:TreeCryptCache = $null
        # size: $script:sizes[<place>] = @{ Code; Count; Bytes } (default: 2 files, 10 bytes); lsf: $script:lsf =
        # @{ Code; Out }; cat: $script:cats[<source>] = marker text or an exit code (default: not found, exit 3)
        $script:sizes = @{}
        $script:lsf = @{ Code = 0; Out = @() }
        $script:cats = @{}
        $script:outCalls = New-Object System.Collections.Generic.List[object]
        Mock Invoke-RcloneOutput {
            $a = [string[]]$Arguments
            if ($a[0] -eq 'cryptdecode') {
                $i = [array]::IndexOf($a, '--')
                return [pscustomobject]@{ ExitCode = 0; Output = [string[]]@($a | Select-Object -Skip ($i + 1) | ForEach-Object { "$_`tenc-$_" }) }
            }
            $script:outCalls.Add($a)
            if ($a[0] -eq 'size') {
                $s = $script:sizes[$a[1]]
                if ($null -eq $s) { $s = @{ Code = 0; Count = 2; Bytes = 10 } }
                if ($s.Code -ne 0) { return [pscustomobject]@{ ExitCode = $s.Code; Output = [string[]]@() } }
                return [pscustomobject]@{ ExitCode = 0; Output = [string[]]@(('{"count":' + $s.Count + ',"bytes":' + $s.Bytes + '}')) }
            }
            if ($a[0] -eq 'lsf') { return [pscustomobject]@{ ExitCode = $script:lsf.Code; Output = [string[]]@($script:lsf.Out) } }
            if ($a[0] -eq 'cat') {
                if (-not $script:cats.ContainsKey($a[1])) { return [pscustomobject]@{ ExitCode = 3; Output = [string[]]@() } }
                $v = $script:cats[$a[1]]
                if ($v -is [int]) { return [pscustomobject]@{ ExitCode = $v; Output = [string[]]@() } }
                return [pscustomobject]@{ ExitCode = 0; Output = [string[]]@($v) }
            }
            throw ('unexpected rclone call: ' + ($a -join ' '))
        }
        $script:purges = New-Object System.Collections.Generic.List[object]
        $script:purgeExit = 0
        Mock Invoke-Rclone {
            $script:purges.Add([string[]]$Arguments)
            [pscustomobject]@{ ExitCode = $script:purgeExit; Bytes = 0; LogFile = $null; BudgetHit = $false }
        }
        $script:toasts = New-Object System.Collections.Generic.List[object]
        Mock Send-MirrorToast { $script:toasts.Add(@{ Message = $Message; LogMessage = $LogMessage }) }
        $script:logs = New-Object System.Collections.Generic.List[string]
        Mock Write-MirrorLog { $script:logs.Add($Message) }
    }
    AfterEach { $script:TreeCryptCache = $null }

    It 'Test-RegionCopyComplete is Ok only when both sides match in count and bytes, measured with --filter-from and the exclude-if-present flags' {
        $c = New-Case
        $rg = Get-Region $c $c.Key
        $f = $c.Filters[$c.Key]
        $pc = [string]$rg.Local; $pk = [string]$rg.RemotePath
        $r = Test-RegionCopyComplete -Region $rg -FilterFile $f
        $r.Ok | Should -BeTrue
        $r.Pc.Count | Should -Be 2
        $r.PikPak.Bytes | Should -Be 10
        $sz = @($script:outCalls | Where-Object { $_[0] -eq 'size' })
        $sz.Count | Should -Be 2
        @($sz | ForEach-Object { $_[1] }) | Should -Be @($pc, $pk)
        foreach ($x in $sz) {
            (Get-ArgValue $x '--filter-from') | Should -BeExactly $f
            (Get-ArgValue $x '--exclude-if-present') | Should -BeExactly '.pikpak-sync.json'
            # the filters match as the sync matches them (bisync runs with --ignore-case: THUMBS.DB is left out too)
            $x | Should -Contain '--ignore-case'
            $x | Should -Not -Contain '--checksum'
            # only the check file at the top counts, on both sides, as in the sync
            ($x -join ' ').Contains('--filter + /RCLONE_TEST --filter - RCLONE_TEST') | Should -BeTrue -Because ($x -join ' ')
        }
        $script:sizes[$pk] = @{ Code = 0; Count = 1; Bytes = 10 }
        (Test-RegionCopyComplete -Region $rg -FilterFile $f).Ok | Should -BeFalse
        $script:sizes[$pk] = @{ Code = 0; Count = 2; Bytes = 9 }
        (Test-RegionCopyComplete -Region $rg -FilterFile $f).Ok | Should -BeFalse
        # not in PikPak at all
        $script:sizes[$pk] = @{ Code = 3 }
        $r = Test-RegionCopyComplete -Region $rg -FilterFile $f
        $r.Ok | Should -BeFalse
        $null -eq $r.PikPak | Should -BeTrue
        # a failed measure is not Ok, and says only the exception's type
        $script:sizes[$pk] = @{ Code = 1 }
        $r = Test-RegionCopyComplete -Region $rg -FilterFile $f
        $r.Ok | Should -BeFalse
        $r.Why | Should -BeExactly 'RuntimeException'
        # a synced region measures with its own flags (.pikpak-encrypted.json)
        $m = Get-Region $c 'Music'
        $script:outCalls.Clear()
        (Test-RegionCopyComplete -Region $m -FilterFile 'x.txt').Ok | Should -BeTrue
        $msz = @($script:outCalls | Where-Object { $_[0] -eq 'size' })
        $msz.Count | Should -Be 2
        foreach ($x in $msz) { (Get-ArgValue $x '--exclude-if-present') | Should -BeExactly '.pikpak-encrypted.json' }
    }

    It 'deletes the old copy only after its region synced this run and both sides match' {
        $c = New-Case
        $script:lsf = @{ Code = 0; Out = @('.pikpak-sync.json', 'a/b.txt') }
        $script:cats[('pikpak:PC-Mirror/' + $c.OldRaw + '/.pikpak-sync.json')] = (New-MarkerJson $c.Id)
        $r = Invoke-Case $c @('Music', $c.Key.ToUpperInvariant())
        @($r.Deleted) | Should -Be @($c.Id)
        $script:purges.Count | Should -Be 1
        $script:purges[0][0] | Should -Be 'purge'
        $script:purges[0][1] | Should -BeExactly ('pikpak:PC-Mirror/' + $c.OldRaw)
        (Get-ArgValue $script:purges[0] '--log-file') | Should -Match 'purge-old-copy'
        $c.State.PendingOldCopies.Count | Should -Be 0
        $script:toasts.Count | Should -Be 1
        $script:toasts[0].Message | Should -BeExactly 'The old copy of Docs was deleted from PikPak after its new copy was checked. It is in PikPak''s trash.'
        $script:toasts[0].LogMessage | Should -Match ('folder Id ' + $c.Id)
        $script:toasts[0].LogMessage | Should -Not -Match 'Docs'
        # the marker listing was of the old place
        $l = @($script:outCalls | Where-Object { $_[0] -eq 'lsf' })
        $l.Count | Should -Be 1
        $l[0][-1] | Should -BeExactly ('pikpak:PC-Mirror/' + $c.OldRaw)
        # its own top markers are listed for sure, and only a listed one is read
        $l[0] | Should -Contain '/.pikpak-sync.json'
        $l[0] | Should -Contain '/enc-.pikpak-encrypted.json'
        @($script:outCalls | Where-Object { $_[0] -eq 'cat' } | ForEach-Object { $_[1] }) | Should -Be @('pikpak:PC-Mirror/' + $c.OldRaw + '/.pikpak-sync.json')
        # measured before the purge
        $order = @($script:outCalls | ForEach-Object { $_[0] })
        $order[0] | Should -Be 'size'
    }

    It 'keeps the record when the region did not run, was cut by the budget, or the sizes differ' {
        $c = New-Case
        # not run this time (another region ran; or a budget cut: a cut region is not in -Ran)
        foreach ($ran in @(@(), @('Music'))) {
            $r = Invoke-Case $c $ran
            @($r.Deleted).Count | Should -Be 0
            @($r.Waiting) | Should -Be @($c.Id)
        }
        @($script:outCalls | Where-Object { $_[0] -eq 'size' }).Count | Should -Be 0
        $script:logs.Count | Should -Be 0
        # synced, but the new copy is short (an upload cut off, a file changed between the sync and the measure)
        $rg = Get-Region $c $c.Key
        $script:sizes[[string]$rg.RemotePath] = @{ Code = 0; Count = 1; Bytes = 5 }
        $r = Invoke-Case $c @($c.Key)
        @($r.Deleted).Count | Should -Be 0
        $script:purges.Count | Should -Be 0
        $c.State.PendingOldCopies.Count | Should -Be 1
        @($script:logs) | Should -Contain ('old copy of folder Id {0} waits: the new copy is not complete yet (PC 2 files, 10 bytes; PikPak 1 files, 5 bytes)' -f $c.Id)
        # a measure that fails waits too, naming the exception type only
        $script:logs.Clear()
        $script:sizes[[string]$rg.RemotePath] = @{ Code = 1 }
        $null = Invoke-Case $c @($c.Key)
        @($script:logs) | Should -Contain ('old copy of folder Id {0} waits: the new copy is not complete yet (RuntimeException)' -f $c.Id)
        $script:purges.Count | Should -Be 0
        $script:toasts.Count | Should -Be 0
        # a paused folder is left out of its region's sync: its new copy is not checked, the record stays
        $p = New-Case -Paused
        $script:sizes.Clear()
        $r = Invoke-Case $p @($p.Key, 'Music')
        @($r.Deleted).Count | Should -Be 0
        $p.State.PendingOldCopies.Count | Should -Be 1
        $script:purges.Count | Should -Be 0
    }

    It 'never purges a place that is a configured folder''s place again (changed back before the delete)' {
        # Docs became encrypted and was made a synced folder again before its old (plain) copy went: that copy is
        # its live place now.
        $c = New-Case -Back
        $script:lsf = @{ Code = 0; Out = @('.pikpak-sync.json') }
        $script:cats[('pikpak:PC-Mirror/' + $c.OldRaw + '/.pikpak-sync.json')] = (New-MarkerJson $c.Id)
        $r = Invoke-Case $c @('Docs')
        $script:purges.Count | Should -Be 0
        @($r.Dropped) | Should -Be @($c.Id)
        $c.State.PendingOldCopies.Count | Should -Be 0
        $script:toasts.Count | Should -Be 1
        $script:toasts[0].Message | Should -BeExactly 'The old copy of Docs in PikPak was not deleted: a folder you sync is inside it or uses its place, or it holds another folder''s ID file. Do not delete it as it is: see RECOVERY.md, "An old copy was not deleted".'
        $script:toasts[0].LogMessage | Should -Not -Match 'Docs'
        # a stopped configured folder at the place counts too (stopped ones included)
        $c = New-Case
        $stoppedPlace = Add-StoppedPair -C $c -Name 'Old' -Dir 'Old'
        $c.State.PendingOldCopies.Clear()
        Add-PendingOldCopy -State $c.State -Raw $stoppedPlace -Id $c.Id -Name 'Docs' -Kind 'pair' -Now $script:Now
        $script:purges.Clear(); $script:toasts.Clear()
        $r = Invoke-Case $c @($c.Key)
        $script:purges.Count | Should -Be 0
        @($r.Dropped) | Should -Be @($c.Id)
        $c.State.PendingOldCopies.Count | Should -Be 0
        $script:toasts[-1].Message | Should -BeExactly 'The old copy of Docs in PikPak was not deleted: a folder you sync is inside it or uses its place, or it holds another folder''s ID file. Do not delete it as it is: see RECOVERY.md, "An old copy was not deleted".'
        # the place spelled in other case is the same place
        $c = New-Case -Back
        $c.State.PendingOldCopies.Clear()
        Add-PendingOldCopy -State $c.State -Raw $c.OldRaw.ToUpperInvariant() -Id $c.Id -Name 'Docs' -Kind 'private' -Now $script:Now
        $null = Invoke-Case $c @('Docs')
        $script:purges.Count | Should -Be 0
        $c.State.PendingOldCopies.Count | Should -Be 0
    }

    It 'never purges when a configured folder''s marker is inside, or the top marker carries another Id; drops the record and says so' {
        $guard = 'The old copy of Docs in PikPak was not deleted: a folder you sync is inside it or uses its place, or it holds another folder''s ID file. Do not delete it as it is: see RECOVERY.md, "An old copy was not deleted".'
        # a marker below the place belongs to Music (moved in there in PikPak)
        $c = New-Case
        $base = 'pikpak:PC-Mirror/' + $c.OldRaw
        $script:lsf = @{ Code = 0; Out = @('.pikpak-sync.json', 'x/.pikpak-sync.json') }
        $script:cats[$base + '/.pikpak-sync.json'] = (New-MarkerJson $c.Id)
        $script:cats[$base + '/x/.pikpak-sync.json'] = (New-MarkerJson $c.MusicId)
        $r = Invoke-Case $c @($c.Key)
        $script:purges.Count | Should -Be 0
        @($r.Dropped) | Should -Be @($c.Id)
        $c.State.PendingOldCopies.Count | Should -Be 0
        $script:toasts[-1].Message | Should -BeExactly $guard
        # an encrypted marker below the place of a configured folder (read through the crypt at its own folder)
        $c = New-Case
        $base = 'pikpak:PC-Mirror/' + $c.OldRaw
        $script:lsf = @{ Code = 0; Out = @('in/enc-.pikpak-encrypted.json') }
        $script:cats[("private,remote='" + $base + "/in':.pikpak-encrypted.json")] = (New-MarkerJson $c.MusicId 'encrypted')
        $null = Invoke-Case $c @($c.Key)
        $script:purges.Count | Should -Be 0
        $c.State.PendingOldCopies.Count | Should -Be 0
        # the top marker carries another folder's Id
        $c = New-Case
        $base = 'pikpak:PC-Mirror/' + $c.OldRaw
        $script:lsf = @{ Code = 0; Out = @('.pikpak-sync.json') }
        $script:cats[$base + '/.pikpak-sync.json'] = (New-MarkerJson ([guid]::NewGuid().ToString()))
        $null = Invoke-Case $c @($c.Key)
        $script:purges.Count | Should -Be 0
        $c.State.PendingOldCopies.Count | Should -Be 0
        $script:toasts[-1].Message | Should -BeExactly $guard
        # a configured folder's place is below the place (no marker needed)
        $c = New-Case
        $c.State.PendingOldCopies.Clear()
        $above = Get-PlainPlace -Path (Join-Path $c.Root 'watch')
        Add-PendingOldCopy -State $c.State -Raw $above -Id $c.Id -Name 'Docs' -Kind 'pair' -Now $script:Now
        $script:lsf = @{ Code = 0; Out = @() }
        $null = Invoke-Case $c @($c.Key)
        $script:purges.Count | Should -Be 0
        $c.State.PendingOldCopies.Count | Should -Be 0
        # ... also when that folder is stopped (stopped ones included)
        $c = New-Case
        $c.Config.Pairs[0].Stopped = $true
        $c.Regions = @(Get-SyncRegions -Config $c.Config)
        $c.State.PendingOldCopies.Clear()
        Add-PendingOldCopy -State $c.State -Raw (Get-PlainPlace -Path (Join-Path $c.Root 'watch')) -Id $c.Id -Name 'Docs' -Kind 'pair' -Now $script:Now
        $script:lsf = @{ Code = 0; Out = @() }
        $r = Invoke-Case $c @($c.Key)
        $script:purges.Count | Should -Be 0
        @($r.Dropped) | Should -Be @($c.Id)
        $c.State.PendingOldCopies.Count | Should -Be 0
        # a stopped configured folder's marker below the place (moved there in PikPak) counts too
        $c = New-Case
        $c.Config.Pairs[0].Stopped = $true
        $c.Regions = @(Get-SyncRegions -Config $c.Config)
        $base = 'pikpak:PC-Mirror/' + $c.OldRaw
        $script:lsf = @{ Code = 0; Out = @('x/.pikpak-sync.json') }
        $script:cats[$base + '/x/.pikpak-sync.json'] = (New-MarkerJson $c.MusicId)
        $r = Invoke-Case $c @($c.Key)
        $script:purges.Count | Should -Be 0
        @($r.Dropped) | Should -Be @($c.Id)
        # a place that is not a folder below the mirror root's drive folder is never purged
        $c = New-Case
        $c.State.PendingOldCopies.Clear()
        Add-PendingOldCopy -State $c.State -Raw 'D' -Id $c.Id -Name 'Docs' -Kind 'pair' -Now $script:Now
        $null = Invoke-Case $c @($c.Key)
        $script:purges.Count | Should -Be 0
        $c.State.PendingOldCopies.Count | Should -Be 0
    }

    It 'keeps the record when the marker listing fails and tries again later' {
        $c = New-Case
        $script:lsf = @{ Code = 1; Out = @() }
        $r = Invoke-Case $c @($c.Key)
        $script:purges.Count | Should -Be 0
        @($r.Waiting) | Should -Be @($c.Id)
        $c.State.PendingOldCopies.Count | Should -Be 1
        $script:toasts.Count | Should -Be 0
        @($script:logs | Where-Object { $_ -match ('^old copy of folder Id {0}: the check failed \(\w+\); tried again at the next sync$' -f $c.Id) }).Count | Should -Be 1
        # a marker that cannot be read: the same
        $script:logs.Clear()
        $base = 'pikpak:PC-Mirror/' + $c.OldRaw
        $script:lsf = @{ Code = 0; Out = @('.pikpak-sync.json') }
        $script:cats[$base + '/.pikpak-sync.json'] = 1
        $null = Invoke-Case $c @($c.Key)
        $script:purges.Count | Should -Be 0
        $c.State.PendingOldCopies.Count | Should -Be 1
        @($script:logs | Where-Object { $_ -match 'the check failed' }).Count | Should -Be 1
        # and the next run, with PikPak readable again, deletes it
        $script:cats[$base + '/.pikpak-sync.json'] = (New-MarkerJson $c.Id)
        $r = Invoke-Case $c @($c.Key)
        @($r.Deleted) | Should -Be @($c.Id)
        $c.State.PendingOldCopies.Count | Should -Be 0
    }

    It 'drops the record without deleting when the folder is no longer set up' {
        $c = New-Case
        $c.Config.PrivatePaths = @()
        $c.Regions = @(Get-SyncRegions -Config $c.Config)
        $r = Invoke-Case $c @('Music')
        $script:purges.Count | Should -Be 0
        $script:outCalls.Count | Should -Be 0
        @($r.Dropped) | Should -Be @($c.Id)
        $c.State.PendingOldCopies.Count | Should -Be 0
        $script:toasts.Count | Should -Be 1
        $script:toasts[0].Message | Should -BeExactly 'The old copy of Docs in PikPak was not deleted: the folder is no longer set up. Delete it in PikPak yourself if you don''t need it.'
        $script:toasts[0].LogMessage | Should -Match ('folder Id ' + $c.Id)
        $script:toasts[0].LogMessage | Should -Not -Match 'Docs'
        # a stopped folder is still set up: kept, quietly
        $c = New-Case
        $c.Config.PrivatePaths[0].Stopped = $true
        $c.Regions = @(Get-SyncRegions -Config $c.Config)
        $script:toasts.Clear()
        $null = Invoke-Case $c @('Music')
        $c.State.PendingOldCopies.Count | Should -Be 1
        $script:toasts.Count | Should -Be 0
        $script:purges.Count | Should -Be 0
    }

    It 'purges through the plain remote at <Remote>:<MirrorRoot>/<raw>, never a crypt override' {
        # Docs was encrypted and is a synced folder now: its old copy has a scrambled name beside it
        $c = New-Case -Back
        $parent = Get-PlainPlace -Path (Join-Path $c.Root 'watch')
        $old = $parent + '/enc-Docs'
        $c.State.PendingOldCopies.Clear()
        Add-PendingOldCopy -State $c.State -Raw $old -Id $c.Id -Name 'Docs' -Kind 'private' -Now $script:Now
        $script:lsf = @{ Code = 0; Out = @('enc-.pikpak-encrypted.json') }
        $script:cats[("private,remote='pikpak:PC-Mirror/" + $old + "':.pikpak-encrypted.json")] = (New-MarkerJson $c.Id 'encrypted')
        $r = Invoke-Case $c @('Docs')
        @($r.Deleted) | Should -Be @($c.Id)
        $script:purges.Count | Should -Be 1
        $script:purges[0][1] | Should -BeExactly ('pikpak:PC-Mirror/' + $old)
        foreach ($x in $script:purges[0]) { $x | Should -Not -BeLike 'private*' }
        # its own top marker was read through the crypt rooted at the old place
        @($script:outCalls | Where-Object { $_[0] -eq 'cat' -and $_[1] -eq ("private,remote='pikpak:PC-Mirror/" + $old + "':.pikpak-encrypted.json") }).Count | Should -Be 1
        # gone already (exit 3): the record goes, no toast
        $c.State.PendingOldCopies.Clear(); $script:toasts.Clear(); $script:purges.Clear()
        Add-PendingOldCopy -State $c.State -Raw $old -Id $c.Id -Name 'Docs' -Kind 'private' -Now $script:Now
        $script:purgeExit = 3
        $null = Invoke-Case $c @('Docs')
        $c.State.PendingOldCopies.Count | Should -Be 0
        $script:toasts.Count | Should -Be 0
        # a failed purge keeps it and logs the exit and the log file
        Add-PendingOldCopy -State $c.State -Raw $old -Id $c.Id -Name 'Docs' -Kind 'private' -Now $script:Now
        $script:purgeExit = 1
        $script:purges.Clear()
        $r = Invoke-Case $c @('Docs')
        $c.State.PendingOldCopies.Count | Should -Be 1
        @($r.Waiting) | Should -Be @($c.Id)
        $log = Get-ArgValue $script:purges[0] '--log-file'
        @($script:logs) | Should -Contain ('deleting the old copy of folder Id {0} failed (exit 1, see {1})' -f $c.Id, $log)
    }

    It 'logs only folder Ids: no raw place, PC path or Name in the log' {
        # an encrypted folder named Lock (its old plain copy is at .../watch/Lock): every outcome logs its Id only
        $c = New-Case -Name 'Lock'
        $rg = Get-Region $c $c.Key
        $base = 'pikpak:PC-Mirror/' + $c.OldRaw
        # waits
        $script:sizes[[string]$rg.RemotePath] = @{ Code = 0; Count = 1; Bytes = 5 }
        $null = Invoke-Case $c @($c.Key)
        $script:sizes[[string]$rg.RemotePath] = @{ Code = 1 }
        $null = Invoke-Case $c @($c.Key)
        $script:sizes.Clear()
        # the check fails
        $script:lsf = @{ Code = 1; Out = @() }
        $null = Invoke-Case $c @($c.Key)
        # the purge fails, then works
        $script:lsf = @{ Code = 0; Out = @('.pikpak-sync.json') }
        $script:cats[$base + '/.pikpak-sync.json'] = (New-MarkerJson $c.Id)
        $script:purgeExit = 1
        $null = Invoke-Case $c @($c.Key)
        $script:purgeExit = 0
        $null = Invoke-Case $c @($c.Key)
        $c.State.PendingOldCopies.Count | Should -Be 0
        # refused by the guard; no longer set up
        Add-PendingOldCopy -State $c.State -Raw $c.OldRaw -Id $c.Id -Name 'Lock' -Kind 'pair' -Now $script:Now
        $script:cats[$base + '/.pikpak-sync.json'] = (New-MarkerJson $c.MusicId)
        $null = Invoke-Case $c @($c.Key)
        Add-PendingOldCopy -State $c.State -Raw $c.OldRaw -Id $c.Id -Name 'Lock' -Kind 'pair' -Now $script:Now
        $c.Config.PrivatePaths = @()
        $c.Regions = @(Get-SyncRegions -Config $c.Config)
        $null = Invoke-Case $c @('Music')
        $script:logs.Count | Should -BeGreaterThan 3
        $script:toasts.Count | Should -Be 3
        foreach ($m in @(@($script:logs) + @($script:toasts | ForEach-Object { $_.LogMessage }))) {
            $m | Should -Not -Match 'Lock'
            $m | Should -Not -Match ([regex]::Escape((Join-Path $c.Root 'watch')))
            $m | Should -Not -Match ([regex]::Escape($c.OldRaw))
        }
    }
}

Describe 'Invoke-MirrorFolderConversion' {
    # The job in its new order (D2): plan, free space, last sync of the touched regions, under the lock the moves of
    # the set-up folders inside, the config switch, markers, state (and the pending old copy), then the backup and
    # the first sync. Invoke-MirrorRun is mocked (its step 5b deletes the old copy; Run.Tests pins that).
    BeforeAll {
        function New-Job {
            # Writes the config (every entry with an Id) and returns @{ Path; Raw; Ids (Name -> Id); Cfg }.
            param([object[]]$Pairs = @(), [object[]]$PrivatePaths = @())
            $raw = New-RawConfig -Root $script:root -Pairs $Pairs -PrivatePaths $PrivatePaths
            $ids = @{}
            foreach ($e in @(@($raw.Pairs) + @($raw.PrivatePaths) | Where-Object { $_ })) {
                $e.Id = [guid]::NewGuid().ToString(); $ids[[string]$e.Name] = $e.Id
            }
            $path = New-ConfigFile -Root $script:root -Raw $raw
            $script:jobPath = $path
            @{ Path = $path; Raw = $raw; Ids = $ids; Cfg = (Get-MirrorConfig -Path $path) }
        }
        function Get-Place { param([string]$Local) 'pikpak:PC-Mirror/' + (Get-PlainPlace -Path $Local) }
        function Get-WatchPlace { 'pikpak:PC-Mirror/' + (Get-PlainPlace -Path (Join-Path $script:root 'watch')) }
        function Get-Moves { @($script:outCalls | Where-Object { $_[0] -eq 'moveto' }) }
        function Get-Item { param($Config, [string]$Key) @(Get-SyncFolders -Config $Config | Where-Object { [string]$_.StateKey -ceq $Key })[0] }
    }
    BeforeEach {
        $script:TreeCryptCache = $null
        $script:events = New-Object System.Collections.Generic.List[string]
        $script:outCalls = New-Object System.Collections.Generic.List[object]
        # PikPak as far as the moves see it: the raw places that exist (lsf exit 0), changed by every moveto.
        $script:pk = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        $script:moveFail = $null
        $script:sizeR = @{ Code = 0; Bytes = 100MB }
        $script:aboutR = @{ Code = 0; Total = 6GB; Used = 1GB }
        $script:jobPath = $null
        $script:privAtMove = $null
        Mock Invoke-RcloneOutput {
            $a = [string[]]$Arguments
            if ($a[0] -eq 'cryptdecode') {
                $i = [array]::IndexOf($a, '--')
                return [pscustomobject]@{ ExitCode = 0; Output = [string[]]@($a | Select-Object -Skip ($i + 1) | ForEach-Object { "$_`tenc-$_" }) }
            }
            $script:outCalls.Add($a)
            if ($a[0] -eq 'size') {
                $script:events.Add('size')
                if ($script:sizeR.Code -ne 0) { return [pscustomobject]@{ ExitCode = $script:sizeR.Code; Output = [string[]]@() } }
                return [pscustomobject]@{ ExitCode = 0; Output = [string[]]@(('{"count":3,"bytes":' + $script:sizeR.Bytes + '}')) }
            }
            if ($a[0] -eq 'about') {
                $script:events.Add('about')
                if ($script:aboutR.Code -ne 0) { return [pscustomobject]@{ ExitCode = $script:aboutR.Code; Output = [string[]]@() } }
                $free = [long]$script:aboutR.Total - [long]$script:aboutR.Used
                return [pscustomobject]@{ ExitCode = 0; Output = [string[]]@(('{"total":' + $script:aboutR.Total + ',"used":' + $script:aboutR.Used + ',"free":' + $free + '}')) }
            }
            if ($a[0] -eq 'lsf') {
                if ($script:pk.Contains($a[1])) { return [pscustomobject]@{ ExitCode = 0; Output = [string[]]@('x.txt') } }
                return [pscustomobject]@{ ExitCode = 3; Output = [string[]]@() }
            }
            if ($a[0] -eq 'moveto') {
                $script:events.Add('moveto')
                if ($script:jobPath) { $script:privAtMove = @(@((Get-RawMirrorConfig -Path $script:jobPath).PrivatePaths) | Where-Object { $_ }).Count }
                if ($null -ne $script:moveFail -and (& $script:moveFail $a[1] $a[2])) { return [pscustomobject]@{ ExitCode = 1; Output = [string[]]@() } }
                [void]$script:pk.Remove($a[1]); [void]$script:pk.Add($a[2])
                return [pscustomobject]@{ ExitCode = 0; Output = [string[]]@() }
            }
            throw ('unexpected rclone call: ' + ($a -join ' '))
        }
        Mock Invoke-Rclone {
            $script:events.Add('rclone:' + $Arguments[0])
            [pscustomobject]@{ ExitCode = 0; Bytes = [long]0; LogFile = $null; BudgetHit = $false }
        }
        $script:runs = New-Object System.Collections.Generic.List[object]
        $script:onRun = $null
        $script:runResult = $null
        Mock Invoke-MirrorRun {
            $keys = [string[]]@($OnlyFolders)
            $script:runs.Add($keys)
            $script:events.Add('run:' + ($keys -join ','))
            if ($null -ne $script:onRun) { $null = & $script:onRun $keys $Config }
            if ($null -ne $script:runResult) { return (& $script:runResult $keys) }
            [pscustomobject]@{ Ran = $keys; Skipped = [string[]]@(); Errors = [string[]]@(); Moved = 0 }
        }
        $script:toasts = New-Object System.Collections.Generic.List[object]
        Mock Send-MirrorToast { $script:toasts.Add(@{ Message = $Message; LogMessage = $LogMessage }) }
        $script:logs = New-Object System.Collections.Generic.List[string]
        Mock Write-MirrorLog { $script:logs.Add($Message) }
        Mock Publish-ConfigBackup { $script:events.Add('backup'); @{ Uploaded = $true; Skipped = $false; Error = $null } }
        $script:root = New-TestRoot
        $script:docs = Join-Path $script:root 'watch\Docs'
    }
    AfterEach { $script:TreeCryptCache = $null }

    It 'runs in order: space, last sync of LastSyncKeys, moves, save, markers, state, backup, first sync of NewSyncKeys; nothing purged by the job itself' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' }, @{ Name = 'Music'; Dir = 'Music' })
        $kept = Join-Path $script:docs 'Kept'
        $keptFrom = Get-Place $kept
        $keptTo = (Get-WatchPlace) + '/enc-Docs/Kept'
        [void]$script:pk.Add($keptFrom)
        $script:seen = @{}
        $script:onRun = {
            param($keys, $c)
            $raw = Get-RawMirrorConfig -Path $script:jobPath
            $script:seen[$script:runs.Count] = @{
                Priv = @(@($raw.PrivatePaths) | Where-Object { $_ }).Count
                Marker = [IO.File]::Exists((Join-Path $script:docs '.pikpak-encrypted.json'))
                State = (Get-MirrorState -StateDir $c.StateDir)
            }
        }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        @($script:events) | Should -Be @('size', 'about', 'run:Docs', 'moveto', 'backup', 'run:private:Docs,Kept')
        # the last sync ran on the old config, the move before the save, the first sync after markers and state
        $script:seen[1].Priv | Should -Be 0
        $script:privAtMove | Should -Be 0
        $script:seen[2].Priv | Should -Be 1
        $script:seen[2].Marker | Should -BeTrue
        $script:seen[2].State.PendingOldCopies.ContainsKey((Get-PlainPlace -Path $script:docs).ToLowerInvariant()) | Should -BeTrue
        $script:seen[2].State.Pairs['Kept']['ResyncPending'] | Should -BeTrue
        # the set-up folder inside is moved server-side to its place inside the now encrypted folder
        $m = @(Get-Moves)
        $m.Count | Should -Be 1
        $m[0][1] | Should -BeExactly $keptFrom
        $m[0][2] | Should -BeExactly $keptTo
        [IO.File]::Exists((Join-Path $j.Cfg.StateDir 'id-index.json')) | Should -BeTrue
        $r.Message | Should -Match ([regex]::Escape('1 folder(s) set up inside it kept their kind and were moved in PikPak, not uploaded again.'))
        # the job deletes nothing itself: no rclone purge (the run's step 5b does it once verified)
        Should -Invoke Invoke-Rclone -Times 0 -Exactly
        $script:toasts.Count | Should -Be 1
        $script:toasts[0].Message | Should -BeExactly $r.Message
        $script:toasts[0].LogMessage | Should -BeExactly ('Change of kind of folder Id {0}: changed' -f $j.Ids['Docs'])
    }

    It 'not enough free space: nothing synced, moved or saved; the message gives both sizes' {
        Format-ConversionSize -Bytes 1610612736 | Should -BeExactly '1.5 GB'
        Format-ConversionSize -Bytes 1GB | Should -BeExactly '1.0 GB'
        Format-ConversionSize -Bytes (300MB) | Should -BeExactly '300 MB'
        Format-ConversionSize -Bytes 1 | Should -BeExactly '1 MB'
        Format-ConversionSize -Bytes 0 | Should -BeExactly '0 MB'
        Format-ConversionSize -Bytes (-5MB) | Should -BeExactly '0 MB'
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' })
        [void]$script:pk.Add((Get-Place (Join-Path $script:docs 'Kept')))
        $before = [IO.File]::ReadAllBytes($j.Path)
        $script:sizeR = @{ Code = 0; Bytes = 1GB }
        $script:aboutR = @{ Code = 0; Total = 2GB; Used = 1536MB }   # 512 MB free; 1 GB + 128 MB needed
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.OldCopyPending | Should -BeFalse
        $r.Message | Should -BeExactly 'Docs was not changed: there is not enough free space in PikPak (512 MB free, 1.1 GB needed: the new copy is uploaded before the old one is deleted). Free up space in PikPak first.'
        $script:runs.Count | Should -Be 0
        @(Get-Moves).Count | Should -Be 0
        [IO.File]::ReadAllBytes($j.Path) | Should -Be $before
        Should -Invoke Publish-ConfigBackup -Times 0 -Exactly
        # measured: the PC folder through the global filters, without the set-up folder inside (it is moved)
        $sz = @($script:outCalls | Where-Object { $_[0] -eq 'size' })
        $sz.Count | Should -Be 1
        $sz[0][1] | Should -BeExactly $script:docs
        $sz[0] | Should -Contain '--json'
        (Get-ArgValue $sz[0] '--filter-from') | Should -BeExactly $j.Cfg.GlobalFiltersFile
        (Get-ArgValue $sz[0] '--exclude') | Should -BeExactly '/Kept/**'
        $ab = @($script:outCalls | Where-Object { $_[0] -eq 'about' })
        $ab[0] | Should -Contain 'pikpak:'
        $ab[0] | Should -Contain '--json'
        $script:toasts[0].LogMessage | Should -BeExactly ('Change of kind of folder Id {0}: not changed' -f $j.Ids['Docs'])
        # more used than the account holds: no free space, said as 0
        $script:aboutR = @{ Code = 0; Total = 1GB; Used = 2GB }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Message | Should -Match ([regex]::Escape('(0 MB free, 1.1 GB needed:'))
        $script:runs.Count | Should -Be 0
    }

    It 'rclone about failing: nothing changed' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $before = [IO.File]::ReadAllBytes($j.Path)
        $script:aboutR = @{ Code = 1 }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -BeExactly "Docs was not changed: PikPak's free space couldn't be checked. Try again."
        $script:runs.Count | Should -Be 0
        [IO.File]::ReadAllBytes($j.Path) | Should -Be $before
        { Get-RemoteFreeBytes -Config $j.Cfg } | Should -Throw 'about-failed: exit 1'
        # the size measure failing too
        $script:aboutR = @{ Code = 0; Total = 6GB; Used = 1GB }
        $script:sizeR = @{ Code = 1 }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -BeExactly "Docs was not changed: PikPak's free space couldn't be checked. Try again."
        $script:runs.Count | Should -Be 0
        { Get-ConversionUploadBytes -Config $j.Cfg -Path $script:docs -Exclude @() } | Should -Throw 'size-failed*'
        [IO.File]::ReadAllBytes($j.Path) | Should -Be $before
    }

    It 'a failed move of a set-up folder inside: the moves made are moved back and the config is unchanged' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' }, @{ Name = 'Sub'; Dir = 'Docs\x\Sub' }) `
            -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Docs\Lock' })
        $keptFrom = Get-Place (Join-Path $script:docs 'Kept')
        $keptTo = (Get-WatchPlace) + '/enc-Docs/Kept'
        $lockFrom = (Get-Place $script:docs) + '/enc-Lock'
        $subFrom = Get-Place (Join-Path $script:docs 'x\Sub')
        foreach ($p in @($keptFrom, $lockFrom, $subFrom)) { [void]$script:pk.Add($p) }
        $script:moveFail = { param($f, $t) $f -ceq $lockFrom }
        $before = [IO.File]::ReadAllBytes($j.Path)
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match "^Docs was not changed: the folders set up inside it couldn't be moved in PikPak \(.+\)\. Nothing was changed\.$"
        $m = @(Get-Moves)
        $m.Count | Should -Be 3
        @($m[0][1], $m[0][2]) | Should -Be @($keptFrom, $keptTo)
        $m[1][1] | Should -BeExactly $lockFrom
        @($m[2][1], $m[2][2]) | Should -Be @($keptTo, $keptFrom)   # moved back; Sub never moved (deferred)
        @($script:pk | Sort-Object) | Should -Be @(@($keptFrom, $lockFrom, $subFrom) | Sort-Object)
        [IO.File]::ReadAllBytes($j.Path) | Should -Be $before
        $script:runs.Count | Should -Be 1
        Should -Invoke Publish-ConfigBackup -Times 0 -Exactly
        (Get-MirrorState -StateDir $j.Cfg.StateDir).PendingOldCopies.Count | Should -Be 0
        [IO.File]::Exists((Join-Path $script:docs '.pikpak-encrypted.json')) | Should -BeFalse
        [IO.File]::Exists((Join-Path $j.Cfg.StateDir 'id-index.json')) | Should -BeTrue
    }

    It 'a move back that fails too says so honestly (not "Nothing was changed")' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' }) -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Docs\Lock' })
        $keptFrom = Get-Place (Join-Path $script:docs 'Kept')
        $keptTo = (Get-WatchPlace) + '/enc-Docs/Kept'
        $lockFrom = (Get-Place $script:docs) + '/enc-Lock'
        foreach ($p in @($keptFrom, $lockFrom)) { [void]$script:pk.Add($p) }
        $script:moveFail = { param($f, $t) $f -ceq $lockFrom -or $f -ceq $keptTo }
        $before = [IO.File]::ReadAllBytes($j.Path)
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Not -Match 'Nothing was changed'
        $r.Message | Should -Match "^Docs was not changed: the folders set up inside it couldn't be moved in PikPak \(.+\), and some that were already moved couldn't be moved back\. The settings were not changed, but PikPak needs sorting out: open PikPak Sync \(log: .+\)\.$"
        $script:pk.Contains($keptTo) | Should -BeTrue
        [IO.File]::ReadAllBytes($j.Path) | Should -Be $before
        $script:runs.Count | Should -Be 1
    }

    It 'the moves log folder Ids only, also inside an encrypted folder (one dropped, one failed)' {
        $j = New-Job -Pairs @(@{ Name = 'Kept'; Dir = 'Lock\Sub\Kept' }, @{ Name = 'Photos'; Dir = 'Lock\Sub\Photos' }) -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Lock' })
        $sub = Join-Path $script:root 'watch\Lock\Sub'
        # Kept was never synced (not in PikPak: dropped); moving Photos fails
        $photosFrom = (Get-WatchPlace) + '/enc-Lock/enc-Sub/Photos'
        [void]$script:pk.Add($photosFrom)
        $script:moveFail = { param($f, $t) $f -ceq $photosFrom }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $sub -To 'plain' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        @(Get-Moves).Count | Should -Be 1
        $script:logs.Count | Should -BeGreaterThan 0
        foreach ($l in $script:logs) {
            $l | Should -Not -Match 'Lock'
            $l | Should -Not -Match 'Kept'
            $l | Should -Not -Match 'Photos'
            $l | Should -Not -Match 'Sub'
            $l | Should -Not -Match ([regex]::Escape($script:root))
            $l | Should -Not -Match 'PC-Mirror'
        }
        ($script:logs -join "`n") | Should -Match ([regex]::Escape(('reconcile: folder Id {0} is no longer on PikPak; its move was dropped' -f $j.Ids['Kept'])))
        ($script:logs -join "`n") | Should -Match ([regex]::Escape(('reconcile: moving folder Id {0} failed (RuntimeException)' -f $j.Ids['Photos'])))
    }

    It 'a failed save of the ID index after the moves is logged by its type and the change goes on' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' })
        [void]$script:pk.Add((Get-Place (Join-Path $script:docs 'Kept')))
        Mock Save-IdIndex { throw (New-Object IO.IOException ('locked ' + $Config.StateDir)) }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        @(Get-Moves).Count | Should -Be 1
        ($script:logs -join "`n") | Should -Match 'saving the ID index failed \(IOException\)'
        ($script:logs -join "`n") | Should -Not -Match ([regex]::Escape($script:root))
    }

    It 'a failed save of the new settings moves the set-up folders inside back' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' })
        $keptFrom = Get-Place (Join-Path $script:docs 'Kept')
        $keptTo = (Get-WatchPlace) + '/enc-Docs/Kept'
        [void]$script:pk.Add($keptFrom)
        $before = [IO.File]::ReadAllBytes($j.Path)
        Mock Save-MirrorConfig { @('disk full') }
        $job = New-ConversionActivity -StateDir $j.Cfg.StateDir -Name 'Docs' -To encrypted -DeleteOldCopy $true
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now -ActivityJob $job
        $r.Changed | Should -BeFalse
        $r.Message | Should -BeExactly 'Docs was not changed: the new settings could not be saved (disk full).'
        $m = @(Get-Moves)
        $m.Count | Should -Be 2
        @($m[1][1], $m[1][2]) | Should -Be @($keptTo, $keptFrom)
        $script:pk.Contains($keptFrom) | Should -BeTrue
        [IO.File]::ReadAllBytes($j.Path) | Should -Be $before
        $script:runs.Count | Should -Be 1
        $activity = @(Get-ConversionActivity $j.Cfg.StateDir)[0]
        $activity.Outcome | Should -Be 'unchanged'
        $activity.Switched | Should -BeFalse
    }

    It 'a missing source in PikPak (never synced) is no failure' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' })
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        @(Get-Moves).Count | Should -Be 0
        $r.Message | Should -Not -Match 'set up inside it kept'
        $script:runs.Count | Should -Be 2
        @((Get-MirrorConfig -Path $j.Path).PrivatePaths).Count | Should -Be 1
    }

    It 'writes the new marker and the ID file before the first sync (no .pikpak-sync.json left in an encrypted root)' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $null = Write-FolderMarker -Folder (Get-Item $j.Cfg 'Docs') -Now $script:Now
        $null = Write-DirectoryId -Path $script:docs -Id $j.Ids['Docs'] -Kind 'pair' -Set $true
        [IO.File]::Exists((Join-Path $script:docs '.pikpak-sync.json')) | Should -BeTrue
        $script:seen = $null
        $script:onRun = {
            param($keys, $c)
            if ($script:runs.Count -eq 2) {
                $script:seen = @{
                    Enc = [IO.File]::Exists((Join-Path $script:docs '.pikpak-encrypted.json'))
                    Sync = [IO.File]::Exists((Join-Path $script:docs '.pikpak-sync.json'))
                    Id = (Read-DirectoryId -Path $script:docs)
                    Marker = (Read-FolderMarker -Path $script:docs)
                }
            }
        }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $script:seen.Enc | Should -BeTrue
        $script:seen.Sync | Should -BeFalse
        $script:seen.Id.Id | Should -BeExactly $j.Ids['Docs'].ToLowerInvariant()
        $script:seen.Id.Kind | Should -BeExactly 'private'
        $script:seen.Id.Set | Should -BeTrue
        $script:seen.Marker.Id | Should -BeExactly $j.Ids['Docs'].ToLowerInvariant()
    }

    It 'a failed marker write: changed, but no pending old copy, and the message names the file' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        Mock Write-FolderMarker { throw (New-Object UnauthorizedAccessException 'denied') }
        $job = New-ConversionActivity -StateDir $j.Cfg.StateDir -Name 'Docs' -To encrypted -DeleteOldCopy $true
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now -ActivityJob $job
        $r.Changed | Should -BeTrue
        $r.OldCopyPending | Should -BeFalse
        $r.OldCopyDeleted | Should -BeFalse
        (Get-MirrorState -StateDir $j.Cfg.StateDir).PendingOldCopies.Count | Should -Be 0
        $file = Join-Path $script:docs '.pikpak-encrypted.json'
        $r.Message | Should -Match ([regex]::Escape(("The old copy in PikPak at PikPak/PC-Mirror/{0} was not deleted because {1} couldn't be written (UnauthorizedAccessException); fix that file, then delete the old copy in PikPak yourself." -f (Get-PlainPlace -Path $script:docs), $file)))
        ($script:logs -join "`n") | Should -Match 'UnauthorizedAccessException'
        ($script:logs -join "`n") | Should -Not -Match ([regex]::Escape($script:root))
        $script:runs.Count | Should -Be 2
        $activity = @(Get-ConversionActivity $j.Cfg.StateDir)[0]
        $activity.Outcome | Should -Be 'follow-up'
        $activity.Switched | Should -BeTrue
        $activity.OldCopy | Should -Be 'unverified'
    }

    It 'records the pending old copy with the old raw place, and drops one at the new place (changed back)' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $oldRaw = Get-PlainPlace -Path $script:docs
        $newRaw = (Get-PlainPlace -Path (Join-Path $script:root 'watch')) + '/enc-Docs'
        $s = Get-MirrorState -StateDir $j.Cfg.StateDir
        # Docs was encrypted before and made plain; its encrypted old copy still waits (it is the new place now)
        Add-PendingOldCopy -State $s -Raw $newRaw -Id $j.Ids['Docs'] -Name 'Docs' -Kind 'private' -Now $script:Now
        Add-PendingOldCopy -State $s -Raw 'X/Other' -Id ([guid]::NewGuid().ToString()) -Name 'Other' -Kind 'pair' -Now $script:Now
        Save-MirrorState -StateDir $j.Cfg.StateDir -State $s
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $st = Get-MirrorState -StateDir $j.Cfg.StateDir
        @($st.PendingOldCopies.Keys | Sort-Object) | Should -Be @(@($oldRaw.ToLowerInvariant(), 'x/other') | Sort-Object)
        $rec = $st.PendingOldCopies[$oldRaw.ToLowerInvariant()]
        $rec.Raw | Should -BeExactly $oldRaw
        $rec.Id | Should -BeExactly $j.Ids['Docs'].ToLowerInvariant()
        $rec.Name | Should -BeExactly 'Docs'
        $rec.Kind | Should -BeExactly 'pair'
        $r.OldCopyPending | Should -BeTrue
        $r.OldCopyDeleted | Should -BeFalse
        # changed back before that old copy went, without deleting: the record at the (new) plain place is dropped
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'plain' -Now $script:Now
        $r.Changed | Should -BeTrue
        $st = Get-MirrorState -StateDir $j.Cfg.StateDir
        @($st.PendingOldCopies.Keys) | Should -Be @('x/other')
        $r.OldCopyPending | Should -BeFalse
        $r.Message | Should -Match 'The old copy is still in PikPak under PikPak/'
    }

    It 'marks ResyncPending and the new Identity for every touched region (no mapping toast)' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' })
        $s = Get-MirrorState -StateDir $j.Cfg.StateDir
        $s.Pairs['Docs'] = @{ Seeded = $true; FilterHash = 'h'; Identity = 'old'; LastExit = 0; LastRun = $null }
        Save-MirrorState -StateDir $j.Cfg.StateDir -State $s
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -Now $script:Now
        $r.Changed | Should -BeTrue
        $new = Get-MirrorConfig -Path $j.Path
        $st = Get-MirrorState -StateDir $j.Cfg.StateDir
        $st.Pairs.ContainsKey('Docs') | Should -BeFalse
        foreach ($k in @('private:Docs', 'Kept')) {
            $st.Pairs[$k]['ResyncPending'] | Should -BeTrue -Because $k
            $st.Pairs[$k]['Identity'] | Should -BeExactly (Get-FolderIdentity -Folder (Get-Item $new $k)) -Because $k
        }
        $st.PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config $new)
        $script:toasts.Count | Should -Be 1
        @($script:toasts | Where-Object { $_.Message -match 'mapping changed' }).Count | Should -Be 0
    }

    It 'forgets an encrypted folder''s bisync listings under rclone''s own session name' {
        $j = New-Job -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Lock' })
        $lock = Join-Path $script:root 'watch\Lock'
        $item = Get-Item $j.Cfg 'private:Lock'
        $session = Get-FolderSessionName -Config $j.Cfg -Folder $item
        $session | Should -Match '\.\.private_Lock$'
        $work = Join-Path $j.Cfg.StateDir 'bisync'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        foreach ($f in @("$session.path1.lst", "$session.path2.lst", 'other..x.path1.lst')) { [IO.File]::WriteAllText((Join-Path $work $f), 'x') }
        $filter = Get-FolderFilterPath -Config $j.Cfg -Folder $item
        New-Item -ItemType Directory -Path (Split-Path $filter -Parent) -Force | Out-Null
        [IO.File]::WriteAllText($filter, 'x')
        $s = Get-MirrorState -StateDir $j.Cfg.StateDir
        $s.Pairs['private:Lock'] = @{ Seeded = $true; FilterHash = 'h'; Identity = 'i'; LastExit = 0; LastRun = $null }
        Save-MirrorState -StateDir $j.Cfg.StateDir -State $s
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $lock -To 'plain' -Now $script:Now
        $r.Changed | Should -BeTrue
        [IO.File]::Exists((Join-Path $work "$session.path1.lst")) | Should -BeFalse
        [IO.File]::Exists((Join-Path $work "$session.path2.lst")) | Should -BeFalse
        [IO.File]::Exists((Join-Path $work 'other..x.path1.lst')) | Should -BeTrue
        [IO.File]::Exists($filter) | Should -BeFalse
        (Get-MirrorState -StateDir $j.Cfg.StateDir).Pairs.ContainsKey('private:Lock') | Should -BeFalse
    }

    It 'reports deleted, pending, or kept old copy from the state after the first sync' {
        $place = 'in PikPak at PikPak/PC-Mirror/'
        # deleted: the first sync's step 5b verified the new copy and removed the record
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $script:onRun = {
            param($keys, $c)
            if ($script:runs.Count -eq 2) {
                $s = Get-MirrorState -StateDir $c.StateDir
                $s.PendingOldCopies = @{}
                Save-MirrorState -StateDir $c.StateDir -State $s
            }
        }
        $script:deletedId = $j.Ids['Docs']
        $script:runResult = {
            param($keys)
            $oc = $null
            if ($script:runs.Count -eq 2) { $oc = @{ Deleted = [string[]]@($script:deletedId.ToLowerInvariant()); Waiting = [string[]]@(); Dropped = [string[]]@() } }
            [pscustomobject]@{ Ran = $keys; Skipped = [string[]]@(); Errors = [string[]]@(); Moved = 0; OldCopies = $oc }
        }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $script:runResult = $null
        $r.OldCopyDeleted | Should -BeTrue
        $r.OldCopyPending | Should -BeFalse
        $r.Message | Should -BeExactly ("Docs is now an encrypted folder. The old copy {0}{1} was deleted after the new copy was checked; it is in PikPak's trash. It was synced in its new form." -f $place, (Get-PlainPlace -Path $script:docs))
        # pending: the record is still there after the first sync
        $script:root = New-TestRoot; $script:docs = Join-Path $script:root 'watch\Docs'
        $script:onRun = $null
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.OldCopyDeleted | Should -BeFalse
        $r.OldCopyPending | Should -BeTrue
        $r.Message | Should -Match ([regex]::Escape(('The old copy {0}{1} is deleted once the new copy is complete and checked; the upload continues at the next syncs.' -f $place, (Get-PlainPlace -Path $script:docs))))
        # kept: not asked to delete it
        $script:root = New-TestRoot; $script:docs = Join-Path $script:root 'watch\Docs'
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -Now $script:Now
        $r.OldCopyDeleted | Should -BeFalse
        $r.OldCopyPending | Should -BeFalse
        $r.Message | Should -Match ([regex]::Escape(('The old copy is still {0}{1}.' -f $place, (Get-PlainPlace -Path $script:docs))))
        (Get-MirrorState -StateDir $j.Cfg.StateDir).PendingOldCopies.Count | Should -Be 0
    }

    It 'M5: claims a deletion only for an Id the first sync deleted; a record a guard dropped is not "deleted"' {
        $place = 'in PikPak at PikPak/PC-Mirror/'
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        # the first sync's step 5b dropped the record (a guard refused it): it is gone from the state, nothing deleted
        $script:onRun = {
            param($keys, $c)
            if ($script:runs.Count -eq 2) {
                $s = Get-MirrorState -StateDir $c.StateDir
                $s.PendingOldCopies = @{}
                Save-MirrorState -StateDir $c.StateDir -State $s
            }
        }
        $script:droppedId = $j.Ids['Docs']
        $script:runResult = {
            param($keys)
            $oc = $null
            if ($script:runs.Count -eq 2) { $oc = @{ Deleted = [string[]]@(); Waiting = [string[]]@(); Dropped = [string[]]@($script:droppedId.ToLowerInvariant()) } }
            [pscustomobject]@{ Ran = $keys; Skipped = [string[]]@(); Errors = [string[]]@(); Moved = 0; OldCopies = $oc }
        }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.OldCopyDeleted | Should -BeFalse
        $r.OldCopyPending | Should -BeFalse
        $r.Message | Should -Not -Match 'was deleted'
        $r.Message | Should -Match ([regex]::Escape(('The old copy {0}{1} was not deleted (a safety check refused it, or it is gone already). See RECOVERY.md, "An old copy was not deleted", before you delete anything.' -f $place, (Get-PlainPlace -Path $script:docs))))
        $r.Message | Should -Not -Match 'delete it yourself'
        # the record gone but no result from the run (it threw after step 5b): no deletion claimed either
        $script:root = New-TestRoot; $script:docs = Join-Path $script:root 'watch\Docs'
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $script:runs.Clear()
        $script:runResult = {
            param($keys)
            if ($script:runs.Count -eq 2) { throw 'state.json is locked' }
            [pscustomobject]@{ Ran = $keys; Skipped = [string[]]@(); Errors = [string[]]@(); Moved = 0 }
        }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.OldCopyDeleted | Should -BeFalse
        $r.Message | Should -Not -Match 'was deleted'
        $r.Message | Should -Match ([regex]::Escape('before you delete anything.'))
        $r.Message | Should -Not -Match 'delete it yourself'
    }

    It 'I2: encrypting a subfolder of a synced folder records the new excludes in its region state (no "delete any plain copy" toast next run)' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $sub = Join-Path $script:docs 'Sub'
        New-Item -ItemType Directory -Path $sub -Force | Out-Null
        $s = Get-MirrorState -StateDir $j.Cfg.StateDir
        $s.Pairs['Docs'] = @{ Seeded = $true; FilterHash = 'h'; FilterExcludes = ''; Identity = 'i'; LastExit = 0; LastRun = $null }
        Save-MirrorState -StateDir $j.Cfg.StateDir -State $s
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $sub -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $new = Get-MirrorConfig -Path $j.Path
        $rg = @(Get-SyncRegions -Config $new | Where-Object { [string]$_.StateKey -ceq 'Docs' })[0]
        $want = (@(New-RegionFilterRules -Region $rg -GlobalRulesPath $new.GlobalFiltersFile -ExcludesOnly) -join "`n")
        $want | Should -Match ([regex]::Escape('- /Sub/**'))
        $want | Should -Match ([regex]::Escape('- /enc-Sub/**'))
        $ps = (Get-MirrorState -StateDir $j.Cfg.StateDir).Pairs['Docs']
        $ps['FilterExcludes'] | Should -BeExactly $want
        $ps['ResyncPending'] | Should -BeTrue
    }

    It 'M4: the job removes a stale AcceptRemoteId from every region state it touches' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' }, @{ Name = 'Kept'; Dir = 'Docs\Kept' })
        $s = Get-MirrorState -StateDir $j.Cfg.StateDir
        $s.Pairs['Kept'] = @{ Seeded = $true; FilterHash = 'h'; Identity = 'i'; LastExit = 0; LastRun = $null; AcceptRemoteId = $true }
        $s.Pairs['private:Docs'] = @{ AcceptRemoteId = $true }
        Save-MirrorState -StateDir $j.Cfg.StateDir -State $s
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -Now $script:Now
        $r.Changed | Should -BeTrue
        $st = Get-MirrorState -StateDir $j.Cfg.StateDir
        foreach ($k in @('private:Docs', 'Kept')) {
            $st.Pairs[$k]['ResyncPending'] | Should -BeTrue -Because $k
            $st.Pairs[$k].ContainsKey('AcceptRemoteId') | Should -BeFalse -Because $k
        }
    }

    It 'logs only folder Ids, also for a subfolder of an encrypted folder; the toast still names the folder' {
        $j = New-Job -PrivatePaths @(@{ Name = 'Lock'; Dir = 'Lock' })
        $sub = Join-Path $script:root 'watch\Lock\Sub'
        New-Item -ItemType Directory -Path $sub -Force | Out-Null
        $check = {
            param([string]$Id)
            $script:logs.Count | Should -BeGreaterThan 0
            foreach ($l in $script:logs) {
                $l | Should -Match ('^Change of kind: folder Id {0} ' -f [regex]::Escape($Id))
                $l | Should -Not -Match 'Lock'
                $l | Should -Not -Match 'Sub'
                $l | Should -Not -Match ([regex]::Escape($script:root))
            }
            $script:toasts.Count | Should -Be 1
            $script:toasts[0].LogMessage | Should -BeExactly ('Change of kind of folder Id {0}: changed' -f $Id)
            $script:toasts[0].Message | Should -Match 'Sub'
        }
        # Lock\Sub (not set up, encrypted as part of Lock) made plain
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $sub -To 'plain' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $e = @((Get-RawMirrorConfig -Path $j.Path).Pairs | Where-Object { $_ -and [string]$_.Local -like '*\Lock\Sub' })[0]
        $e | Should -Not -BeNullOrEmpty
        & $check ([string]$e.Id)
        # and the plain Lock\Sub made encrypted again
        $script:logs.Clear(); $script:toasts.Clear()
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $sub -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        & $check ([string]$e.Id)
        # a change that is refused logs Ids only too
        $script:logs.Clear(); $script:toasts.Clear()
        $script:aboutR = @{ Code = 1 }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $sub -To 'plain' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        foreach ($l in $script:logs) { $l | Should -Not -Match 'Lock|Sub'; $l | Should -Not -Match ([regex]::Escape($script:root)) }
        $script:toasts[0].LogMessage | Should -BeExactly ('Change of kind of folder Id {0}: not changed' -f $e.Id)
    }

    It 'changes nothing when the last sync fails, or the settings file changed while it ran' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $before = [IO.File]::ReadAllBytes($j.Path)
        $script:runResult = { param($keys) [pscustomobject]@{ Ran = [string[]]@(); Skipped = [string[]]@(); Errors = [string[]]@('bisync failed'); Moved = 0 } }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -BeExactly 'Docs was not changed: it could not be synced one last time (bisync failed).'
        [IO.File]::ReadAllBytes($j.Path) | Should -Be $before
        $script:runs.Count | Should -Be 1
        # the settings changed meanwhile
        $script:runResult = $null
        $script:onRun = {
            param($keys, $c)
            $x = Get-RawMirrorConfig -Path $script:jobPath
            $x['HoldingDays'] = 31
            $null = Save-MirrorConfig -Path $script:jobPath -Config $x
        }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -BeExactly 'Docs was not changed: the settings were changed in the meantime. Try again.'
        (Get-RawMirrorConfig -Path $j.Path).HoldingDays | Should -Be 31
        @((Get-MirrorConfig -Path $j.Path).PrivatePaths | Where-Object { $_ }).Count | Should -Be 0
    }

    It 'changes nothing when a sync starts between the last sync and the switch (lock held)' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $before = [IO.File]::ReadAllBytes($j.Path)
        $script:held = $null
        $script:onRun = { param($keys, $c) $script:held = Enter-MirrorLock -StateDir $c.StateDir }
        $wait = $script:ConversionLockWaitSeconds
        $script:ConversionLockWaitSeconds = 1
        try { $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now }
        finally { $script:ConversionLockWaitSeconds = $wait; if ($null -ne $script:held) { Exit-MirrorLock -Handle $script:held } }
        $r.Changed | Should -BeFalse
        $r.Message | Should -BeExactly 'Docs was not changed: a sync started in the meantime. Try again when it has finished.'
        [IO.File]::ReadAllBytes($j.Path) | Should -Be $before
    }

    It 'changes nothing when the plan is refused' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'plain' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -BeExactly ('{0} was not changed: {0} is already a synced folder.' -f $script:docs)
        $script:outCalls.Count | Should -Be 0
        $script:runs.Count | Should -Be 0
        $script:toasts.Count | Should -Be 1
    }

    It 'tells the truth when the sync state cannot be updated after the switch: no pending old copy, no first sync' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        Mock Clear-FolderSyncState { throw 'disk full' }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.OldCopyPending | Should -BeFalse
        $r.Message | Should -Match '^Docs is now an encrypted folder\.'
        $r.Message | Should -Match ([regex]::Escape(('The old copy in PikPak at PikPak/PC-Mirror/{0} was not deleted because the old sync state could not be cleared; delete it in PikPak yourself.' -f (Get-PlainPlace -Path $script:docs))))
        $r.Message | Should -Match 'disk full'
        $r.Message | Should -Match 'The first encrypted sync did not run because the old sync state could not be cleared; it runs at the next sync\.'
        $script:runs.Count | Should -Be 1
        (Get-MirrorState -StateDir $j.Cfg.StateDir).PendingOldCopies.Count | Should -Be 0
        ($script:logs -join "`n") | Should -Not -Match 'disk full'
    }

    It 'tells the truth when the first sync throws or stops at the transfer limit' {
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $script:runResult = {
            param($keys)
            if ($script:runs.Count -eq 2) { throw 'state.json is locked' }
            [pscustomobject]@{ Ran = $keys; Skipped = [string[]]@(); Errors = [string[]]@(); Moved = 0 }
        }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.OldCopyPending | Should -BeTrue
        $r.Message | Should -Match 'The first encrypted sync did not run \(state\.json is locked\); it runs at the next sync\.$'
        ($script:logs -join "`n") | Should -Not -Match 'state\.json is locked'
        $script:root = New-TestRoot; $script:docs = Join-Path $script:root 'watch\Docs'
        $j = New-Job -Pairs @(@{ Name = 'Docs'; Dir = 'Docs' })
        $script:runs.Clear()
        $script:runResult = {
            param($keys)
            if ($script:runs.Count -eq 2) { return [pscustomobject]@{ Ran = [string[]]@(); Skipped = [string[]]@('budget'); Errors = [string[]]@(); Moved = 0 } }
            [pscustomobject]@{ Ran = $keys; Skipped = [string[]]@(); Errors = [string[]]@(); Moved = 0 }
        }
        $r = Invoke-MirrorFolderConversion -ConfigPath $j.Path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.Message | Should -Match 'Its upload continues at the next syncs \(transfer limit\)\.$'
    }
}

Describe 'Convert-Folder.ps1' {
    It 'is a thin entry point with -ConfigPath -Path -To -DeleteOldCopy; a stop logs only its type' {
        $file = Join-Path $PSScriptRoot '..\scripts\Convert-Folder.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $file).ProviderPath, [ref]$tokens, [ref]$errs)
        @($errs) | Should -BeNullOrEmpty
        $names = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($n in 'ConfigPath', 'Path', 'To', 'DeleteOldCopy') { $names | Should -Contain $n }
        $text = [IO.File]::ReadAllText((Resolve-Path $file).ProviderPath)
        $text | Should -Match 'Invoke-MirrorFolderConversion'
        $text | Should -Match 'Get-Date'
        $text | Should -Match ([regex]::Escape("'Change of kind stopped ({0})'"))
        $text | Should -Match '-LogMessage'
        # the log never gets the message (it names the folder)
        $text | Should -Not -Match 'Change of kind finished'
        $text | Should -Not -Match 'Write-MirrorLog -Config \$config -Message \$text'
    }
}
