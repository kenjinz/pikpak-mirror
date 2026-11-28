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
            StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'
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
        $script:toasts[0].Message | Should -BeExactly 'The old copy of Docs in PikPak was not deleted: a folder you sync is inside it or uses its place. Check it in PikPak and delete it yourself if you don''t need it.'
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
        $script:toasts[-1].Message | Should -BeExactly 'The old copy of Docs in PikPak was not deleted: a folder you sync is inside it or uses its place. Check it in PikPak and delete it yourself if you don''t need it.'
        # the place spelled in other case is the same place
        $c = New-Case -Back
        $c.State.PendingOldCopies.Clear()
        Add-PendingOldCopy -State $c.State -Raw $c.OldRaw.ToUpperInvariant() -Id $c.Id -Name 'Docs' -Kind 'private' -Now $script:Now
        $null = Invoke-Case $c @('Docs')
        $script:purges.Count | Should -Be 0
        $c.State.PendingOldCopies.Count | Should -Be 0
    }

    It 'never purges when a configured folder''s marker is inside, or the top marker carries another Id; drops the record and says so' {
        $guard = 'The old copy of Docs in PikPak was not deleted: a folder you sync is inside it or uses its place. Check it in PikPak and delete it yourself if you don''t need it.'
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
    AfterEach { $script:TreeCryptCache = $null }
    BeforeEach {
        # encrypted names from a fake cryptdecode (never real rclone): '<name>' -> 'enc-<name>'
        Mock Invoke-RcloneOutput {
            $i = [array]::IndexOf([string[]]$Arguments, '--')
            [pscustomobject]@{ ExitCode = 0; Output = [string[]]@($Arguments | Select-Object -Skip ($i + 1) | ForEach-Object { "$_`tenc-$_" }) }
        } -ParameterFilter { $Arguments[0] -eq 'cryptdecode' }
        $script:TreeCryptCache = $null
        $script:calls = New-Object System.Collections.Generic.List[object]
        $script:toasts = New-Object System.Collections.Generic.List[string]
        $script:responder = $null
        Mock Invoke-Rclone {
            $script:calls.Add([string[]]$Arguments)
            $r = $null
            if ($script:responder) { $r = & $script:responder ([string[]]$Arguments) }
            if ($null -eq $r) { $r = @{} }
            $exit = 0; $bh = $false
            if ($r.ContainsKey('ExitCode')) { $exit = $r.ExitCode }
            if ($r.ContainsKey('BudgetHit')) { $bh = $r.BudgetHit }
            [pscustomobject]@{ ExitCode = $exit; Bytes = [long]0; LogFile = (Get-ArgValue $Arguments '--log-file'); NeedsResync = $false; EmptyListing = $null; BudgetHit = $bh; StuckUploads = [string[]]@(); TooManyDeletes = [bool]$r['TooManyDeletes'] }
        }
        Mock Send-MirrorToast { $script:toasts.Add($Message) }
        # never a real rclone call to PikPak from the sync's reconcile pass: the region listing is faked, a PikPak
        # listing, read or move is "not found"
        Mock Invoke-RcloneOutput { Get-FakeDirListing ([string[]]$Arguments) } -ParameterFilter { Test-DirListing ([string[]]$Arguments) }
        Mock Invoke-RcloneOutput { @{ ExitCode = 3; Output = [string[]]@() } } -ParameterFilter { $Arguments[0] -ne 'cryptdecode' -and -not (Test-DirListing ([string[]]$Arguments)) }
        $script:root = New-TestRoot
        $script:docs = Join-Path $script:root 'watch\Docs'
    }

    It 'changes nothing when the last sync fails' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $before = [IO.File]::ReadAllBytes($path)
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 1 } } }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.OldCopyDeleted | Should -BeFalse
        $r.Message | Should -Match '^Docs was not changed: it could not be synced one last time \('
        [IO.File]::ReadAllBytes($path) | Should -Be $before
        @(Get-Purges).Count | Should -Be 0
        @(Get-Bisyncs).Count | Should -Be 1
        (Get-MirrorState -StateDir $raw.StateDir).Pairs.ContainsKey('Docs') | Should -BeTrue
        $script:toasts | Should -Contain $r.Message
    }

    It 'changes nothing when a sync is already running (lock held)' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $before = [IO.File]::ReadAllBytes($path)
        $h = Enter-MirrorLock -StateDir $raw.StateDir
        try { $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now }
        finally { Exit-MirrorLock -Handle $h }
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'a sync is already running'
        $script:calls.Count | Should -Be 0
        [IO.File]::ReadAllBytes($path) | Should -Be $before
        $script:toasts.Count | Should -Be 1
    }

    It 'changes nothing when today''s transfer limit is reached' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $s = Get-MirrorState -StateDir $raw.StateDir
        $s.DayStopped = '2026-10-24'
        Save-MirrorState -StateDir $raw.StateDir -State $s
        $before = [IO.File]::ReadAllBytes($path)
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'transfer limit'
        $script:calls.Count | Should -Be 0
        [IO.File]::ReadAllBytes($path) | Should -Be $before
    }

    It 'changes nothing when the last sync is cut off by the transfer limit' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $before = [IO.File]::ReadAllBytes($path)
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; BudgetHit = $true } } }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        @(Get-Purges).Count | Should -Be 0
        [IO.File]::ReadAllBytes($path) | Should -Be $before
    }

    It 'changes nothing when the folder is missing or the encrypted folders are not confirmed' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' }) -PrivatePaths @(@{ Name = 'S'; Dir = 'S' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $before = [IO.File]::ReadAllBytes($path)
        Remove-Item -LiteralPath $script:docs -Recurse -Force
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'not found'
        New-Item -ItemType Directory -Path $script:docs -Force | Out-Null
        $s = Get-MirrorState -StateDir $raw.StateDir
        $s.PrivateConfirmedHash = 'other'
        Save-MirrorState -StateDir $raw.StateDir -State $s
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'not confirmed'
        @(Get-Bisyncs).Count | Should -Be 0
        @(Get-Purges).Count | Should -Be 0
        [IO.File]::ReadAllBytes($path) | Should -Be $before
    }

    It 'changes nothing when the plan is refused' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'plain' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'is not an encrypted folder'
        $script:calls.Count | Should -Be 0
        $script:toasts.Count | Should -Be 1
    }

    It 'switches, forgets the old state, purges the old copy and syncs the new form' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' }, @{ Name = 'Music'; Dir = 'Music'; Remote = 'D/Music' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $cfg = Get-MirrorConfig -Path $path
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(-1) | Out-Null
        $s = Get-MirrorState -StateDir $cfg.StateDir
        $s.Notified['Docs|other'] = '2026-10-23'
        $s.Notified['Music|other'] = '2026-10-23'
        Save-MirrorState -StateDir $cfg.StateDir -State $s
        $oldFilter = Join-Path $cfg.StateDir 'filters\Docs.txt'
        Test-Path -LiteralPath $oldFilter | Should -BeTrue
        $work = Join-Path $cfg.StateDir 'bisync'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        # derived places make real session names longer than a Windows file name can be under TestDrive
        Mock Get-BisyncSessionName { 'L' + (Get-TextHash -Lines @($Local)).Substring(0, 12) + '..R' + (Get-TextHash -Lines @($RemotePath)).Substring(0, 12) }
        $docsFolder = @(Get-SyncFolders -Config $cfg | Where-Object { $_.StateKey -eq 'Docs' })[0]
        $musicFolder = @(Get-SyncFolders -Config $cfg | Where-Object { $_.StateKey -eq 'Music' })[0]
        $docsSession = Get-BisyncSessionName -Local $docsFolder.Local -RemotePath $docsFolder.RemotePath
        $musicSession = Get-BisyncSessionName -Local $musicFolder.Local -RemotePath $musicFolder.RemotePath
        foreach ($f in @("$docsSession.path1.lst", "$docsSession.path2.lst", "$musicSession.path1.lst", "$musicSession.path2.lst")) {
            [IO.File]::WriteAllText((Join-Path $work $f), 'x')
        }
        $script:calls.Clear()

        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now

        $r.Changed | Should -BeTrue
        $r.OldCopyDeleted | Should -BeTrue
        $c = $script:calls.ToArray()
        $c.Count | Should -Be 4
        $c[0][0] | Should -Be 'bisync'
        $c[0][2] | Should -BeExactly (Get-PairPlace $script:docs)
        $c[0] | Should -Not -Contain '--resync'
        $c[1][0] | Should -Be 'purge'
        $c[1][1] | Should -BeExactly (Get-PairPlace $script:docs)
        $c[2][0] | Should -Be 'copyto'
        $c[2][2] | Should -BeExactly ((Get-PrivPlace $script:docs) + '/RCLONE_TEST')
        $c[3][0] | Should -Be 'bisync'
        $c[3][2] | Should -BeExactly (Get-PrivPlace $script:docs)
        $c[3] | Should -Contain '--resync'
        $new = Get-MirrorConfig -Path $path
        @($new.Pairs | ForEach-Object { $_.Name }) | Should -Be @('Music')
        @($new.PrivatePaths).Count | Should -Be 1
        $new.PrivatePaths[0].Name | Should -BeExactly 'Docs'
        Test-Path -LiteralPath ($path + '.bak') | Should -BeTrue
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.Pairs.ContainsKey('Docs') | Should -BeFalse
        $st.Pairs.ContainsKey('private:Docs') | Should -BeTrue
        $st.Pairs['private:Docs']['Seeded'] | Should -BeTrue
        $st.Pairs['Music']['Seeded'] | Should -BeTrue
        $st.PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config $new)
        $st.Notified.ContainsKey('Docs|other') | Should -BeFalse
        $st.Notified['Music|other'] | Should -Be '2026-10-23'
        Test-Path -LiteralPath $oldFilter | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $cfg.StateDir 'filters\Music.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $work "$docsSession.path1.lst") | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $work "$docsSession.path2.lst") | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $work "$musicSession.path1.lst") | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $work "$musicSession.path2.lst") | Should -BeTrue
        $script:toasts.Count | Should -Be 1
        $script:toasts[0] | Should -BeExactly $r.Message
        $r.Message | Should -Match 'Docs is now an encrypted folder'
        $r.Message | Should -Match ([regex]::Escape('PikPak/PC-Mirror/' + (Get-PlainPlace -Path $script:docs)))
        $r.Message | Should -Not -Match ([regex]::Escape('pikpak:'))
        $log = [IO.File]::ReadAllText((Join-Path $cfg.StateDir ('logs\' + (Get-Date).ToString('yyyy-MM-dd') + '.log')))
        $log | Should -Match 'purge'
        $log | Should -Match ([regex]::Escape((Get-PairPlace $script:docs)))
    }

    It 'keeps the old copy when not asked to delete it' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.OldCopyDeleted | Should -BeFalse
        @(Get-Purges).Count | Should -Be 0
        $r.Message | Should -Match ([regex]::Escape('The old copy is still in PikPak at PikPak/PC-Mirror/' + (Get-PlainPlace -Path $script:docs) + '.'))
        $r.Message | Should -Not -Match ([regex]::Escape('pikpak:'))
        (Get-MirrorState -StateDir $raw.StateDir).Pairs.ContainsKey('Docs') | Should -BeFalse
    }

    It 'reports a failed purge without undoing the change' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $script:responder = { param($a) if ($a[0] -eq 'purge') { @{ ExitCode = 1 } } }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.OldCopyDeleted | Should -BeFalse
        $r.Message | Should -Match 'could not be deleted'
        @((Get-MirrorConfig -Path $path).PrivatePaths).Count | Should -Be 1
        @(Get-Bisyncs)[-1][2] | Should -BeExactly (Get-PrivPlace $script:docs)
    }

    It 'counts a missing old copy as nothing to delete' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $script:responder = { param($a) if ($a[0] -eq 'purge') { @{ ExitCode = 3 } } }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.OldCopyDeleted | Should -BeTrue
        @(Get-Purges)[0][1] | Should -BeExactly (Get-PairPlace $script:docs)
        $r.Message | Should -Match 'no old copy'
        $r.Message | Should -Not -Match 'pikpak:'
    }

    It 'refuses to delete an encrypted folder''s old copy (its crypt place) and changes nothing' {
        # Part 4 rebuilds deleting the old copy of an encrypted folder for the tree places.
        $raw = New-RawConfig -Root $script:root -PrivatePaths @(@{ Name = 'Docs'; Dir = 'Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $before = [IO.File]::ReadAllBytes($path)
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'plain' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'cannot be deleted safely'
        $script:calls.Count | Should -Be 0
        [IO.File]::ReadAllBytes($path) | Should -Be $before
    }

    It 'says the upload continues when the first sync in the new form hits the transfer limit' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $script:responder = { param($a) if ($a[0] -eq 'bisync' -and $a[2] -like 'private,*') { @{ ExitCode = 7; BudgetHit = $true } } }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.Message | Should -Match 'continues at the next syncs'
    }

    It 'makes an encrypted folder inside a synced folder part of it again' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' }) -PrivatePaths @(@{ Name = 'Secret'; Dir = 'Docs\Secret' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $cfg = Get-MirrorConfig -Path $path
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(-1) | Out-Null
        $script:calls.Clear()
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path (Join-Path $script:docs 'Secret') -To 'plain' -Now $script:Now
        $r.Changed | Should -BeTrue
        $c = @($script:calls | Where-Object { $_[0] -ne 'copyto' })
        $c[0][2] | Should -BeExactly (Get-PrivPlace (Join-Path $script:docs 'Secret'))
        $c[1][0] | Should -Be 'bisync'
        $c[1][2] | Should -BeExactly (Get-PairPlace $script:docs)
        $c[1] | Should -Contain '--resync'   # its filters lost the exclude of Secret
        @(Get-Purges).Count | Should -Be 0
        $new = Get-MirrorConfig -Path $path
        @($new.Pairs).Count | Should -Be 1
        @($new.PrivatePaths | Where-Object { $_ }).Count | Should -Be 0
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.Pairs.ContainsKey('private:Secret') | Should -BeFalse
        $st.Pairs['Docs']['Seeded'] | Should -BeTrue
        $r.Message | Should -Match 'part of the synced folder'
    }

    It 'C1: removes the encrypted ID file before the old copy is purged, so the synced folder takes it in again' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' }) -PrivatePaths @(@{ Name = 'Secret'; Dir = 'Docs\Secret' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $secret = Join-Path $script:docs 'Secret'
        $null = Write-FolderMarker -Folder @{ Kind = 'private'; Name = 'Secret'; Local = $secret; RemotePath = (Get-PrivPlace $secret); Id = (New-FolderId) } -Now $script:Now
        $marker = Join-Path $secret '.pikpak-encrypted.json'
        # Part 4: deleting the old copy of an encrypted folder (its crypt place) is refused for now, nothing is touched
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $secret -To 'plain' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'cannot be deleted safely'
        @(Get-Purges).Count | Should -Be 0
        [IO.File]::Exists($marker) | Should -BeTrue
    }

    It 'C1: when the encrypted ID file cannot be removed, the old copy is not purged and the message says so' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' }) -PrivatePaths @(@{ Name = 'Secret'; Dir = 'Docs\Secret' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $secret = Join-Path $script:docs 'Secret'
        Mock Remove-FolderMarkerFile { throw 'access denied' }
        # Part 4: deleting the old copy of an encrypted folder (its crypt place) is refused for now, before the ID file
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $secret -To 'plain' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'cannot be deleted safely'
        @(Get-Purges).Count | Should -Be 0
        Should -Invoke Remove-FolderMarkerFile -Times 0
    }

    It 'C1: a standalone encrypted folder made normal keeps no encrypted ID file problem (the run rewrites it as synced)' {
        $raw = New-RawConfig -Root $script:root -PrivatePaths @(@{ Name = 'Secret'; Dir = 'Secret' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $secret = Join-Path $script:root 'watch\Secret'
        Mock Remove-FolderMarkerFile { throw 'must not be called for a standalone folder' }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $secret -To 'plain' -Now $script:Now
        $r.Changed | Should -BeTrue
        Should -Invoke Remove-FolderMarkerFile -Times 0
    }

    It 'touches only the changed folder when a folder of the other kind has the same name' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' }) -PrivatePaths @(@{ Name = 'Docs'; Dir = 'Private\Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $cfg = Get-MirrorConfig -Path $path
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(-1) | Out-Null
        $s = Get-MirrorState -StateDir $cfg.StateDir
        $s.Notified['private:Docs|other'] = '2026-10-23'
        Save-MirrorState -StateDir $cfg.StateDir -State $s
        $privBefore = $s.Pairs['private:Docs']
        $privFilter = Join-Path $cfg.StateDir 'filters\private\Docs.txt'
        $privFilterBytes = [IO.File]::ReadAllBytes($privFilter)
        # derived places make real session names longer than a Windows file name can be under TestDrive
        Mock Get-BisyncSessionName { 'L' + (Get-TextHash -Lines @($Local)).Substring(0, 12) + '..R' + (Get-TextHash -Lines @($RemotePath)).Substring(0, 12) }
        $privFolder = @(Get-SyncFolders -Config $cfg | Where-Object { $_.StateKey -eq 'private:Docs' })[0]
        $privSession = Get-BisyncSessionName -Local $privFolder.Local -RemotePath $privFolder.RemotePath
        $work = Join-Path $cfg.StateDir 'bisync'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $work "$privSession.path1.lst"), 'x')
        $script:calls.Clear()

        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now

        $r.Changed | Should -BeTrue
        @(Get-Purges).Count | Should -Be 1
        @(Get-Purges)[0][1] | Should -BeExactly (Get-PairPlace $script:docs)
        # the new encrypted folder 'Docs (2)' is the crypt place of its own folder (leaf = the folder's name)
        @(Get-Bisyncs | ForEach-Object { $_[2] }) | Should -Be @((Get-PairPlace $script:docs), (Get-PrivPlace $script:docs))
        $new = Get-MirrorConfig -Path $path
        @($new.PrivatePaths | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Docs', 'Docs (2)')
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.Pairs.ContainsKey('Docs') | Should -BeFalse
        $st.Pairs['private:Docs']['LastRun'] | Should -Be $privBefore['LastRun']
        $st.Pairs['private:Docs']['Seeded'] | Should -BeTrue
        $st.Notified['private:Docs|other'] | Should -Be '2026-10-23'
        [IO.File]::ReadAllBytes($privFilter) | Should -Be $privFilterBytes
        Test-Path -LiteralPath (Join-Path $work "$privSession.path1.lst") | Should -BeTrue
        $st.Pairs.ContainsKey('private:Docs (2)') | Should -BeTrue
    }

    It 'starts clean when a folder is changed and changed back' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $cfg = Get-MirrorConfig -Path $path
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(-1) | Out-Null
        (Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now).Changed | Should -BeTrue
        # the new pair gets a fresh remote; keep the test on the same plain remote as before
        Mock New-MirrorPair { @{ Name = 'Docs'; Local = (ConvertTo-MirrorPath $Path); Remote = (Get-PlainPlace -Path $Path); Priority = 3 } }
        $script:calls.Clear()
        # (back without deleting the encrypted old copy: deleting a crypt place waits for Part 4)
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'plain' -Now $script:Now
        $r.Changed | Should -BeTrue
        $b = @(Get-Bisyncs)
        $b[0][2] | Should -BeExactly (Get-PrivPlace $script:docs)
        $b[0] | Should -Not -Contain '--resync'
        @(Get-Purges).Count | Should -Be 0
        $b[-1][2] | Should -BeExactly (Get-PairPlace $script:docs)
        $b[-1] | Should -Contain '--resync'
        $st = Get-MirrorState -StateDir $cfg.StateDir
        $st.Pairs.ContainsKey('private:Docs') | Should -BeFalse
    }

    It 'forgets leftover state of the new form''s key before its first sync' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $cfg = Get-MirrorConfig -Path $path
        $future = New-SyncFolder -Config $cfg -Private @{ Path = $script:docs; Name = 'Docs' }
        $hash = (Update-FolderFilterFile -Config $cfg -Folder $future).Hash
        $s = Get-MirrorState -StateDir $raw.StateDir
        # an encrypted folder of this name was removed earlier, its state stayed behind (same filters, same mapping)
        $s.Pairs['private:Docs'] = @{ Seeded = $true; FilterHash = $hash; Identity = (Get-FolderIdentity -Folder $future); LastExit = 0; LastRun = $null }
        Save-MirrorState -StateDir $raw.StateDir -State $s
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        @(Get-Bisyncs)[-1] | Should -Contain '--resync'
    }

    It 'leaves a valid config and state if it stops right after the switch' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $cfg = Get-MirrorConfig -Path $path
        Invoke-MirrorRun -Config $cfg -Now $script:Now.AddDays(-1) | Out-Null
        # everything after the switch breaks: the delete and the first sync in the new form
        $script:responder = { param($a) if ($a[0] -eq 'purge' -or ($a -join ' ') -match 'private,remote=') { throw 'interrupted' } }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.OldCopyDeleted | Should -BeFalse
        @($script:toasts | Where-Object { $_ -eq $r.Message }).Count | Should -Be 1
        # the lock was released
        $h = Enter-MirrorLock -StateDir $cfg.StateDir
        $h | Should -Not -BeNullOrEmpty
        Exit-MirrorLock -Handle $h
        $new = Get-MirrorConfig -Path $path
        @(Test-MirrorConfig -Config $new) | Should -BeNullOrEmpty
        $script:responder = $null
        $script:calls.Clear()
        $run = Invoke-MirrorRun -Config $new -Now $script:Now.AddHours(1)
        @($run.Errors) | Should -BeNullOrEmpty
        $b = @(Get-Bisyncs)
        $b.Count | Should -Be 1
        $b[0][2] | Should -BeExactly (Get-PrivPlace $script:docs)
        $b[0] | Should -Contain '--resync'
        @($script:calls | Where-Object { $_[1] -like 'pikpak:PC-Mirror*' }).Count | Should -Be 0
    }

    It 'tells the truth when clearing the old state fails after the switch' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        Mock Clear-FolderSyncState { throw 'disk full' }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.OldCopyDeleted | Should -BeFalse
        $r.Message | Should -Match '^Docs is now an encrypted folder\.'
        $r.Message | Should -Match ([regex]::Escape('The old copy in PikPak at PikPak/PC-Mirror/' + (Get-PlainPlace -Path $script:docs) + ' was not deleted because the old sync state could not be cleared'))
        $r.Message | Should -Match 'disk full'
        @(Get-Purges).Count | Should -Be 0   # never delete the old copy while its old state may linger
        # F1: the first sync in the new form is not run on top of state that was not cleared
        @(Get-Bisyncs | Where-Object { $_[2] -ceq (Get-PrivPlace $script:docs) }).Count | Should -Be 0
        $r.Message | Should -Match 'first encrypted sync did not run'
        $r.Message | Should -Match 'it runs at the next sync'
        $script:toasts.Count | Should -Be 1
        $script:toasts[0] | Should -BeExactly $r.Message
        @((Get-MirrorConfig -Path $path).PrivatePaths).Count | Should -Be 1
    }

    It 'tells the truth when the delete cannot be started' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $script:responder = { param($a) if ($a[0] -eq 'purge') { throw 'rclone missing' } }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.OldCopyDeleted | Should -BeFalse
        $r.Message | Should -Match '^Docs is now an encrypted folder\.'
        $r.Message | Should -Match ([regex]::Escape('The old copy in PikPak at PikPak/PC-Mirror/' + (Get-PlainPlace -Path $script:docs) + ' may not have been deleted'))
        $r.Message | Should -Match 'rclone missing'
        $r.Message | Should -Match 'It was synced in its new form'
        $script:toasts.Count | Should -Be 1
    }

    It 'tells the truth when the first sync in the new form throws' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        Mock Invoke-MirrorRun { throw 'state.json is locked' } -ParameterFilter { @($OnlyFolders) -contains 'private:Docs' }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue
        $r.OldCopyDeleted | Should -BeTrue
        $r.Message | Should -Match '^Docs is now an encrypted folder\.'
        $r.Message | Should -Match ([regex]::Escape('The old copy in PikPak at PikPak/PC-Mirror/' + (Get-PlainPlace -Path $script:docs) + ' was deleted'))
        $r.Message | Should -Match 'The first encrypted sync did not run \(state\.json is locked\); it runs at the next sync\.'
        $script:toasts.Count | Should -Be 1
    }

    It 'changes nothing when the last sync hits the delete safety stop' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $before = [IO.File]::ReadAllBytes($path)
        $script:responder = { param($a) if ($a[0] -eq 'bisync') { @{ ExitCode = 7; TooManyDeletes = $true } } }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'would be deleted'
        @(Get-Purges).Count | Should -Be 0
        [IO.File]::ReadAllBytes($path) | Should -Be $before
    }

    It 'changes nothing while this month''s transfer limit is reached' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $s = Get-MirrorState -StateDir $raw.StateDir
        $s.MonthStopped = '2026-10'
        Save-MirrorState -StateDir $raw.StateDir -State $s
        $before = [IO.File]::ReadAllBytes($path)
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'transfer limit'
        $script:calls.Count | Should -Be 0
        [IO.File]::ReadAllBytes($path) | Should -Be $before
    }

    It 'changes a folder with an old copy that cannot be deleted when it is kept, and refuses when it is to be deleted' {
        # the old copy that cannot be deleted safely: an encrypted folder's crypt place (until Part 4)
        $raw = New-RawConfig -Root $script:root -PrivatePaths @(@{ Name = 'Docs'; Dir = 'Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $before = [IO.File]::ReadAllBytes($path)
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'plain' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'cannot be deleted safely'
        $script:calls.Count | Should -Be 0
        [IO.File]::ReadAllBytes($path) | Should -Be $before
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'plain' -Now $script:Now
        $r.Changed | Should -BeTrue
        @(Get-Purges).Count | Should -Be 0
        $r.Message | Should -Match 'The old copy is still in PikPak'
        $r.Message | Should -Not -Match 'delete'
    }

    It 'changes nothing when the settings file changed while the last sync ran' {
        $raw = New-RawConfig -Root $script:root -Pairs @(@{ Name = 'Docs'; Dir = 'Docs'; Remote = 'D/Docs' })
        $path = New-ConfigFile -Root $script:root -Raw $raw
        $script:cfgPath = $path
        $script:responder = {
            param($a)
            if ($a[0] -eq 'bisync') {
                $x = Get-RawMirrorConfig -Path $script:cfgPath
                $x['BwLimit'] = '1M'
                $null = Save-MirrorConfig -Path $script:cfgPath -Config $x
            }
        }
        $r = Invoke-MirrorFolderConversion -ConfigPath $path -Path $script:docs -To 'encrypted' -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeFalse
        $r.Message | Should -Match 'settings were changed'
        @(Get-Purges).Count | Should -Be 0
        (Get-RawMirrorConfig -Path $path).BwLimit | Should -Be '1M'
        @((Get-MirrorConfig -Path $path).Pairs).Count | Should -Be 1
    }
}

Describe 'Convert-Folder.ps1' {
    It 'is a thin entry point with -ConfigPath -Path -To -DeleteOldCopy' {
        $file = Join-Path $PSScriptRoot '..\scripts\Convert-Folder.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $file).ProviderPath, [ref]$tokens, [ref]$errs)
        @($errs) | Should -BeNullOrEmpty
        $names = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($n in 'ConfigPath', 'Path', 'To', 'DeleteOldCopy') { $names | Should -Contain $n }
        $text = [IO.File]::ReadAllText((Resolve-Path $file).ProviderPath)
        $text | Should -Match 'Invoke-MirrorFolderConversion'
        $text | Should -Match 'Get-Date'
    }
}
