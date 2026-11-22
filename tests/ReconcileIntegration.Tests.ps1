# End-to-end: the reconcile pre-pass (ID files, ID index, server-side moves) with REAL rclone, against local folders
# only. Folders moved, copied and case-renamed on the PC must be moved in PikPak, never uploaded twice.
# rclone reads a throwaway config in $TestDrive ($env:RCLONE_CONFIG, restored in AfterAll): 'pikpak' is an alias of
# $TestDrive\cloud and 'private' a crypt over pikpak:PC-Private. The user's own rclone config is never read.
# (Isolation copied from TreeIntegration.Tests.ps1; the two files stay independent.)

BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

Describe 'ReconcileIntegration: moves, copies and case renames with real rclone' -Skip:$script:NoRclone {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')

        # Save every RCLONE_CONFIG* variable (RCLONE_CONFIG_<REMOTE>_<KEY> could redefine a remote), then clear them.
        $script:SavedEnv = @{}
        foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_CONFIG*' })) {
            $script:SavedEnv[$v.Name] = $v.Value
            Remove-Item -LiteralPath ('Env:' + $v.Name)
        }
        $script:Conf = Join-Path $TestDrive 'rclone.conf'
        $env:RCLONE_CONFIG = $script:Conf

        function Assert-ThrowawayConfig {
            # Before any rclone call: rclone must read the throwaway config in $TestDrive, nothing else.
            $td = [IO.Path]::GetFullPath([string]$TestDrive).TrimEnd('\') + '\'
            $rc = [string]$env:RCLONE_CONFIG
            if ([string]::IsNullOrEmpty($rc)) { throw 'RCLONE_CONFIG is not set' }
            $full = [IO.Path]::GetFullPath($rc)
            if (-not $full.StartsWith($td, [StringComparison]::OrdinalIgnoreCase)) {
                throw ("RCLONE_CONFIG '{0}' is not under TestDrive '{1}'" -f $full, $td)
            }
            $full | Should -BeExactly ([IO.Path]::GetFullPath($script:Conf))
        }

        function Invoke-TestRclone {
            param([string[]]$Arguments)
            Assert-ThrowawayConfig
            # stdout only (rclone logs NOTICEs on stderr, which would stop the test)
            $ErrorActionPreference = 'Continue'
            $out = & rclone @Arguments 2>$null | ForEach-Object { [string]$_ }
            @{ ExitCode = [int]$LASTEXITCODE; Output = @($out) }
        }

        function Write-TestFile {
            param([string]$Path, [string]$Text)
            [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
        }

        function Invoke-TestRun {
            Assert-ThrowawayConfig
            $before = [long](Get-MirrorState -StateDir $script:Cfg.StateDir).TransferredBytes
            $r = Invoke-MirrorRun -Config $script:Cfg -Now (Get-Date)
            $after = [long](Get-MirrorState -StateDir $script:Cfg.StateDir).TransferredBytes
            $r | Add-Member -NotePropertyName TestBytes -NotePropertyValue ($after - $before) -PassThru
        }

        function Get-CloudListing {
            # The whole alias root, relative paths (exact case), listed through the long spelling.
            $cloudLong = Join-Path $TestDrive 'cloud'
            @(Get-ChildItem -LiteralPath $cloudLong -Recurse -Force |
                ForEach-Object { $_.FullName.Substring($cloudLong.Length + 1) } | Sort-Object)
        }

        function Get-PrivateListing {
            # E's PikPak place, decrypted (relative paths of files and directories, '/'-separated).
            $r = Invoke-TestRclone @('lsf', '-R', $script:EPlace)
            $r.ExitCode | Should -Be 0
            @($r.Output | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('/') } | Sort-Object)
        }

        function Get-ChildNames {
            param([string]$Path)
            @(Get-ChildItem -LiteralPath $Path -Force | ForEach-Object { $_.Name } | Sort-Object)
        }

        # No real Windows notifications.
        Mock Send-MirrorToast { }
        Mock Show-MirrorToastNative { }

        $script:TreeCryptCache = $null

        # Every folder lives under the 8.3 short spelling of $TestDrive (bisync's listing file name holds both paths;
        # with the long GUID folder twice it passes Windows' 255-character limit). See TreeIntegration.Tests.ps1.
        $script:Root = (New-Object -ComObject Scripting.FileSystemObject).GetFolder([string]$TestDrive).ShortPath
        $script:SkipReason = $null
        if ([string]::IsNullOrEmpty($script:Root) -or $script:Root.Length -gt (([string]$TestDrive).Length - 20)) {
            $script:SkipReason = ("8.3 names are off on this volume (short path '{0}'); the bisync listing-name length limit would be hit" -f $script:Root)
        }

        # The throwaway remotes.
        $script:Cloud = Join-Path $script:Root 'cloud'
        New-Item -ItemType Directory -Path $script:Cloud -Force | Out-Null
        $r = Invoke-TestRclone @('config', 'create', 'pikpak', 'alias', ('remote=' + $script:Cloud), '--non-interactive')
        $r.ExitCode | Should -Be 0
        $r = Invoke-TestRclone @('config', 'create', 'private', 'crypt', 'remote=pikpak:PC-Private',
            'filename_encryption=standard', 'directory_name_encryption=true', 'password=testpw', 'password2=testsalt',
            '--obscure', '--non-interactive')
        $r.ExitCode | Should -Be 0
        $r = Invoke-TestRclone @('listremotes')
        @($r.Output | Where-Object { $_ } | Sort-Object) | Should -Be @('pikpak:', 'private:')

        # Two top-level folders side by side: Parent (synced, plain) and E (encrypted).
        $script:Pc = Join-Path $script:Root 'pc'
        $script:Parent = Join-Path $script:Pc 'Parent'
        $script:E = Join-Path $script:Pc 'E'
        New-Item -ItemType Directory -Path (Join-Path $script:Parent 'a\sub') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:E 'x') -Force | Out-Null
        Write-TestFile (Join-Path $script:Parent 'a\f1.txt') 'file one'
        Write-TestFile (Join-Path $script:Parent 'a\sub\f2.txt') 'file two'
        Write-TestFile (Join-Path $script:E 'x\e.txt') 'secret e'

        $global = Join-Path $TestDrive 'filters.txt'
        [IO.File]::WriteAllLines($global, [string[]]@('# global', '- Thumbs.db'), (New-Object Text.UTF8Encoding $false))
        $script:Cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            LocalHolding = (Join-Path $TestDrive 'holding'); StateDir = (Join-Path $TestDrive 'state')
            GlobalFiltersFile = $global
            HoldingDays = 30; MaxDeletePercent = 50; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
            StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'; Layout = 'tree'
            Pairs = @(
                @{ Name = 'Parent'; Local = $script:Parent; Remote = (Get-PlainPlace -Path $script:Parent); Priority = 1 }
            )
            PrivatePaths = @(@{ Path = $script:E; Name = 'E' })
        }
        @(Test-MirrorConfig -Config $script:Cfg) | Should -BeNullOrEmpty
        # Confirm the encrypted folder the way the app does (Confirm-PrivatePaths -> Save-PrivateConfirmation).
        Save-PrivateConfirmation -Config $script:Cfg | Should -BeTrue

        # Where the plain folder lands in PikPak (the alias root), and E's PikPak place (a crypt remote spec).
        $script:ParentPlace = Join-Path $script:Cloud (Join-Path 'PC-Mirror' ((Get-PlainPlace -Path $script:Parent).Replace('/', '\')))
        $eFolder = @(Get-SyncFolders -Config $script:Cfg | Where-Object { $_.Kind -eq 'private' })[0]
        [string]::IsNullOrEmpty([string]$eFolder.CryptError) | Should -BeTrue
        [string]::IsNullOrEmpty([string]$eFolder.PlaceError) | Should -BeTrue
        $script:EPlace = [string]$eFolder.RemotePath
    }

    AfterAll {
        $script:TreeCryptCache = $null
        Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
        if ($script:SavedEnv) {
            foreach ($k in @($script:SavedEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedEnv[$k] }
        }
    }

    It 'moves folders moved on the PC in PikPak (plain and encrypted), without uploading them again' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }

        # Run 1: the first upload.
        $r1 = Invoke-TestRun
        @($r1.Errors) | Should -BeNullOrEmpty
        @($r1.Ran | Sort-Object) | Should -Be @('Parent', 'private:E')
        Write-Host ("cloud after run 1:`n  " + ((Get-CloudListing) -join "`n  "))
        Write-Host ("E (decrypted) after run 1:`n  " + ((Get-PrivateListing) -join "`n  "))

        $aPlace = Join-Path $script:ParentPlace 'a'
        [IO.File]::ReadAllText((Join-Path $aPlace 'f1.txt')) | Should -BeExactly 'file one'
        [IO.File]::ReadAllText((Join-Path $aPlace 'sub\f2.txt')) | Should -BeExactly 'file two'
        Get-PrivateListing | Should -Contain 'x/e.txt'
        $script:IdA = (Read-DirectoryId -Path (Join-Path $script:Parent 'a')).Id
        $script:IdSub = (Read-DirectoryId -Path (Join-Path $script:Parent 'a\sub')).Id
        $idX = (Read-DirectoryId -Path (Join-Path $script:E 'x')).Id
        $script:IdA | Should -Not -BeNullOrEmpty
        $script:IdSub | Should -Not -BeNullOrEmpty
        $idX | Should -Not -BeNullOrEmpty
        $f1Time = (Get-Item -LiteralPath (Join-Path $aPlace 'f1.txt')).LastWriteTimeUtc

        # Files only PikPak has: they can only reach the new places by a server-side move (an upload from the PC
        # could not put them there).
        Write-TestFile (Join-Path $aPlace 'cloudonly.txt') 'cloud a'
        $tmp = Join-Path $TestDrive 'ecloud.txt'
        Write-TestFile $tmp 'cloud e'
        $r = Invoke-TestRclone @('copyto', $tmp, ($script:EPlace + '/x/ecloud.txt'))
        $r.ExitCode | Should -Be 0
        Remove-Item -LiteralPath $tmp

        # On the PC: Parent\a -> Parent\n\a, E\x -> E\y\x.
        New-Item -ItemType Directory -Path (Join-Path $script:Parent 'n') -Force | Out-Null
        Move-Item -LiteralPath (Join-Path $script:Parent 'a') -Destination (Join-Path $script:Parent 'n\a')
        New-Item -ItemType Directory -Path (Join-Path $script:E 'y') -Force | Out-Null
        Move-Item -LiteralPath (Join-Path $script:E 'x') -Destination (Join-Path $script:E 'y\x')

        # Run 2: reconcile moves both in PikPak, then the resyncs.
        $r2 = Invoke-TestRun
        Write-Host ("cloud after run 2:`n  " + ((Get-CloudListing) -join "`n  "))
        Write-Host ("E (decrypted) after run 2:`n  " + ((Get-PrivateListing) -join "`n  "))
        Write-Host ("run 2 transferred bytes: {0}" -f $r2.TestBytes)
        @($r2.Errors) | Should -BeNullOrEmpty
        $r2.Moved | Should -Be 2
        @($r2.Ran | Sort-Object) | Should -Be @('Parent', 'private:E')

        # plain: old place gone, the new place holds the files (and the PikPak-only one)
        Test-Path -LiteralPath $aPlace | Should -BeFalse
        $naPlace = Join-Path $script:ParentPlace 'n\a'
        [IO.File]::ReadAllText((Join-Path $naPlace 'f1.txt')) | Should -BeExactly 'file one'
        [IO.File]::ReadAllText((Join-Path $naPlace 'sub\f2.txt')) | Should -BeExactly 'file two'
        [IO.File]::ReadAllText((Join-Path $naPlace 'cloudonly.txt')) | Should -BeExactly 'cloud a'
        # f1.txt kept its run-1 modification time (moved, not uploaded again), and exists once
        (Get-Item -LiteralPath (Join-Path $naPlace 'f1.txt')).LastWriteTimeUtc | Should -Be $f1Time
        @(Get-CloudListing | Where-Object { (Split-Path $_ -Leaf) -ceq 'f1.txt' }).Count | Should -Be 1
        @(Get-CloudListing | Where-Object { (Split-Path $_ -Leaf) -ceq 'f2.txt' }).Count | Should -Be 1

        # encrypted: old place gone, the new place holds the files (and the PikPak-only one)
        $eList = Get-PrivateListing
        @($eList | Where-Object { $_ -ceq 'x' -or $_.StartsWith('x/') }) | Should -BeNullOrEmpty
        $eList | Should -Contain 'y/x/e.txt'
        $eList | Should -Contain 'y/x/ecloud.txt'
        $r = Invoke-TestRclone @('cat', ($script:EPlace + '/y/x/e.txt'))
        ($r.Output -join '') | Should -BeExactly 'secret e'

        # only ID files / sentinels went up in run 2
        $r2.TestBytes | Should -BeLessOrEqual 4096

        # the PikPak-only files came down to the moved folders on the PC (the resync after the move)
        [IO.File]::ReadAllText((Join-Path $script:Parent 'n\a\cloudonly.txt')) | Should -BeExactly 'cloud a'
        [IO.File]::ReadAllText((Join-Path $script:E 'y\x\ecloud.txt')) | Should -BeExactly 'cloud e'
        # the IDs travelled with the folders, and the index knows the new places
        (Read-DirectoryId -Path (Join-Path $script:Parent 'n\a')).Id | Should -BeExactly $script:IdA
        (Read-DirectoryId -Path (Join-Path $script:E 'y\x')).Id | Should -BeExactly $idX
        $index = Get-IdIndex -Config $script:Cfg
        $index[$script:IdA].Path | Should -BeExactly (Join-Path $script:Parent 'n\a')
        $index[$idX].Path | Should -BeExactly (Join-Path $script:E 'y\x')
    }

    It 'gives a folder copied on the PC its own IDs and uploads it beside the original' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $src = Join-Path $script:Parent 'n\a'
        $dst = Join-Path $script:Parent 'a2'
        # an Explorer-style copy: the hidden ID files come along
        Copy-Item -LiteralPath $src -Destination $dst -Recurse -Force
        (Read-DirectoryId -Path $dst).Id | Should -BeExactly $script:IdA
        (Read-DirectoryId -Path (Join-Path $dst 'sub')).Id | Should -BeExactly $script:IdSub

        $r3 = Invoke-TestRun
        Write-Host ("cloud after run 3:`n  " + ((Get-CloudListing) -join "`n  "))
        @($r3.Errors) | Should -BeNullOrEmpty
        $r3.Moved | Should -Be 0
        @($r3.Ran | Sort-Object) | Should -Be @('Parent', 'private:E')

        # the copy got new IDs, the original kept its own
        $idA2 = (Read-DirectoryId -Path $dst).Id
        $idA2Sub = (Read-DirectoryId -Path (Join-Path $dst 'sub')).Id
        $idA2 | Should -Not -BeNullOrEmpty
        $idA2Sub | Should -Not -BeNullOrEmpty
        $idA2 | Should -Not -Be $script:IdA
        $idA2Sub | Should -Not -Be $script:IdSub
        (Read-DirectoryId -Path $src).Id | Should -BeExactly $script:IdA
        (Read-DirectoryId -Path (Join-Path $src 'sub')).Id | Should -BeExactly $script:IdSub

        # both exist in PikPak, each with its own ID file
        $naPlace = Join-Path $script:ParentPlace 'n\a'
        $a2Place = Join-Path $script:ParentPlace 'a2'
        [IO.File]::ReadAllText((Join-Path $naPlace 'f1.txt')) | Should -BeExactly 'file one'
        [IO.File]::ReadAllText((Join-Path $naPlace 'cloudonly.txt')) | Should -BeExactly 'cloud a'
        [IO.File]::ReadAllText((Join-Path $a2Place 'f1.txt')) | Should -BeExactly 'file one'
        [IO.File]::ReadAllText((Join-Path $a2Place 'sub\f2.txt')) | Should -BeExactly 'file two'
        (ConvertFrom-DirectoryIdText -Text ([IO.File]::ReadAllText((Join-Path $naPlace '.pikpak-id')))).Id | Should -BeExactly $script:IdA
        (ConvertFrom-DirectoryIdText -Text ([IO.File]::ReadAllText((Join-Path $a2Place '.pikpak-id')))).Id | Should -BeExactly $idA2
        (ConvertFrom-DirectoryIdText -Text ([IO.File]::ReadAllText((Join-Path $a2Place 'sub\.pikpak-id')))).Id | Should -BeExactly $idA2Sub
        $index = Get-IdIndex -Config $script:Cfg
        $index[$script:IdA].Path | Should -BeExactly $src
        $index[$idA2].Path | Should -BeExactly $dst
    }

    It 'renames a folder in PikPak when only the case of its name changed on the PC' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $idN = (Read-DirectoryId -Path (Join-Path $script:Parent 'n')).Id
        $idN | Should -Not -BeNullOrEmpty
        # n -> N (two steps: Windows PowerShell refuses a case-only rename in one)
        $tmpName = Join-Path $script:Parent 'n-renaming'
        Rename-Item -LiteralPath (Join-Path $script:Parent 'n') -NewName 'n-renaming'
        Rename-Item -LiteralPath $tmpName -NewName 'N'
        @(Get-ChildNames $script:Parent | Where-Object { $_ -ceq 'N' }).Count | Should -Be 1
        @(Get-ChildNames $script:Parent | Where-Object { $_ -ceq 'n' }).Count | Should -Be 0

        $r4 = Invoke-TestRun
        Write-Host ("cloud after run 4:`n  " + ((Get-CloudListing) -join "`n  "))
        Write-Host ("run 4 transferred bytes: {0}" -f $r4.TestBytes)
        @($r4.Errors) | Should -BeNullOrEmpty
        $r4.Moved | Should -Be 1
        @($r4.Ran | Sort-Object) | Should -Be @('Parent', 'private:E')

        $names = Get-ChildNames $script:ParentPlace
        @($names | Where-Object { $_ -ceq 'N' }).Count | Should -Be 1
        @($names | Where-Object { $_ -ceq 'n' }).Count | Should -Be 0
        $NPlace = Join-Path $script:ParentPlace 'N'
        (Get-ChildNames $NPlace) | Should -Contain 'a'
        [IO.File]::ReadAllText((Join-Path $NPlace 'a\cloudonly.txt')) | Should -BeExactly 'cloud a'
        @(Get-CloudListing | Where-Object { (Split-Path $_ -Leaf) -ceq 'f1.txt' }).Count | Should -Be 2   # N\a and a2
        $r4.TestBytes | Should -BeLessOrEqual 4096
        (Get-IdIndex -Config $script:Cfg)[$idN].Path | Should -BeExactly (Join-Path $script:Parent 'N')
    }
}

Describe 'ReconcileIntegration: a nested encrypted folder, its moves and case renames with real rclone' -Skip:$script:NoRclone {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')

        # The same isolation as the Describe above: every RCLONE_CONFIG* variable saved and cleared, rclone reads a
        # throwaway config in $TestDrive only.
        $script:SavedEnv = @{}
        foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_CONFIG*' })) {
            $script:SavedEnv[$v.Name] = $v.Value
            Remove-Item -LiteralPath ('Env:' + $v.Name)
        }
        $script:Conf = Join-Path $TestDrive 'rclone.conf'
        $env:RCLONE_CONFIG = $script:Conf

        function Assert-ThrowawayConfig {
            $td = [IO.Path]::GetFullPath([string]$TestDrive).TrimEnd('\') + '\'
            $rc = [string]$env:RCLONE_CONFIG
            if ([string]::IsNullOrEmpty($rc)) { throw 'RCLONE_CONFIG is not set' }
            $full = [IO.Path]::GetFullPath($rc)
            if (-not $full.StartsWith($td, [StringComparison]::OrdinalIgnoreCase)) {
                throw ("RCLONE_CONFIG '{0}' is not under TestDrive '{1}'" -f $full, $td)
            }
            $full | Should -BeExactly ([IO.Path]::GetFullPath($script:Conf))
        }
        function Invoke-TestRclone {
            param([string[]]$Arguments)
            Assert-ThrowawayConfig
            $ErrorActionPreference = 'Continue'
            $out = & rclone @Arguments 2>$null | ForEach-Object { [string]$_ }
            @{ ExitCode = [int]$LASTEXITCODE; Output = @($out) }
        }
        function Write-TestFile {
            param([string]$Path, [string]$Text)
            [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
        }
        function Invoke-TestRun {
            Assert-ThrowawayConfig
            $before = [long](Get-MirrorState -StateDir $script:Cfg.StateDir).TransferredBytes
            $r = Invoke-MirrorRun -Config $script:Cfg -Now (Get-Date)
            $after = [long](Get-MirrorState -StateDir $script:Cfg.StateDir).TransferredBytes
            $r | Add-Member -NotePropertyName TestBytes -NotePropertyValue ($after - $before) -PassThru
        }
        function Get-CloudFiles {
            # Every file of the alias root (raw names, relative paths).
            $cloudLong = Join-Path $TestDrive 'cloud'
            @(Get-ChildItem -LiteralPath $cloudLong -Recurse -Force -File |
                ForEach-Object { $_.FullName.Substring($cloudLong.Length + 1) } | Sort-Object)
        }
        function Get-PcFiles {
            # Every file under Parent on the PC (relative paths), ID files, markers and sentinels left out.
            $base = (Get-Item -LiteralPath $script:Parent).FullName
            @(Get-ChildItem -LiteralPath $base -Recurse -Force -File |
                Where-Object { $_.Name -cne '.pikpak-id' -and $_.Name -cne 'RCLONE_TEST' -and $_.Name -notlike '.pikpak-*.json' } |
                ForEach-Object { $_.FullName.Substring($base.Length + 1) } | Sort-Object)
        }
        function Get-AListing {
            # A's PikPak place, decrypted (relative paths, '/'-separated).
            $r = Invoke-TestRclone @('lsf', '-R', $script:APlace)
            $r.ExitCode | Should -Be 0
            @($r.Output | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('/') } | Sort-Object)
        }
        function Get-ChildNames {
            param([string]$Path)
            @(Get-ChildItem -LiteralPath $Path -Force | ForEach-Object { $_.Name } | Sort-Object)
        }

        Mock Send-MirrorToast { }
        Mock Show-MirrorToastNative { }
        $script:TreeCryptCache = $null

        $script:Root = (New-Object -ComObject Scripting.FileSystemObject).GetFolder([string]$TestDrive).ShortPath
        $script:SkipReason = $null
        if ([string]::IsNullOrEmpty($script:Root) -or $script:Root.Length -gt (([string]$TestDrive).Length - 20)) {
            $script:SkipReason = ("8.3 names are off on this volume (short path '{0}'); the bisync listing-name length limit would be hit" -f $script:Root)
        }

        $script:Cloud = Join-Path $script:Root 'cloud'
        New-Item -ItemType Directory -Path $script:Cloud -Force | Out-Null
        (Invoke-TestRclone @('config', 'create', 'pikpak', 'alias', ('remote=' + $script:Cloud), '--non-interactive')).ExitCode | Should -Be 0
        (Invoke-TestRclone @('config', 'create', 'private', 'crypt', 'remote=pikpak:PC-Private',
                'filename_encryption=standard', 'directory_name_encryption=true', 'password=testpw', 'password2=testsalt',
                '--obscure', '--non-interactive')).ExitCode | Should -Be 0

        # Parent (synced) holds A (encrypted), which holds B (synced again).
        $script:Pc = Join-Path $script:Root 'pc'
        $script:Parent = Join-Path $script:Pc 'Parent'
        $script:A = Join-Path $script:Parent 'A'
        $script:B = Join-Path $script:A 'B'
        New-Item -ItemType Directory -Path (Join-Path $script:A 'x'), (Join-Path $script:A 'y'), $script:B -Force | Out-Null
        Write-TestFile (Join-Path $script:Parent 'p.txt') 'parent file'
        Write-TestFile (Join-Path $script:A 'x\e.txt') 'secret e'
        Write-TestFile (Join-Path $script:B 'b.txt') 'plain b'

        $global = Join-Path $TestDrive 'filters.txt'
        [IO.File]::WriteAllLines($global, [string[]]@('# global', '- Thumbs.db'), (New-Object Text.UTF8Encoding $false))
        $script:Cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            LocalHolding = (Join-Path $TestDrive 'holding'); StateDir = (Join-Path $TestDrive 'state')
            GlobalFiltersFile = $global
            HoldingDays = 30; MaxDeletePercent = 50; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
            StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'; Layout = 'tree'
            Pairs = @(
                @{ Name = 'Parent'; Local = $script:Parent; Remote = (Get-PlainPlace -Path $script:Parent); Priority = 1 },
                @{ Name = 'B'; Local = $script:B; Remote = (Get-PlainPlace -Path $script:B); Priority = 1 }
            )
            PrivatePaths = @(@{ Path = $script:A; Name = 'A' })
        }
        @(Test-MirrorConfig -Config $script:Cfg) | Should -BeNullOrEmpty
        Save-PrivateConfirmation -Config $script:Cfg | Should -BeTrue
        $folders = @(Get-SyncFolders -Config $script:Cfg)
        $aFolder = @($folders | Where-Object { $_.Kind -eq 'private' })[0]
        [string]::IsNullOrEmpty([string]$aFolder.CryptError) | Should -BeTrue
        $script:APlace = [string]$aFolder.RemotePath
        $script:BPlace = [string](@($folders | Where-Object { $_.Name -eq 'B' -and $_.Kind -eq 'pair' })[0]).RemotePath
    }

    AfterAll {
        $script:TreeCryptCache = $null
        Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
        if ($script:SavedEnv) {
            foreach ($k in @($script:SavedEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedEnv[$k] }
        }
    }

    It 'moves and case-renames folders inside the encrypted folder server-side, with no second copy and no stray download' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }

        # Run 1: the first upload of all three.
        $r1 = Invoke-TestRun
        @($r1.Errors) | Should -BeNullOrEmpty
        @($r1.Ran | Sort-Object) | Should -Be @('B', 'Parent', 'private:A')
        Get-AListing | Should -Contain 'x/e.txt'
        # B is synced plain beside A's encrypted files, never as an encrypted copy inside A
        Get-AListing | Should -Not -Contain 'B'
        $r = Invoke-TestRclone @('cat', ($script:BPlace + '/b.txt'))
        ($r.Output -join '') | Should -BeExactly 'plain b'
        $idX = (Read-DirectoryId -Path (Join-Path $script:A 'x')).Id
        $idX | Should -Not -BeNullOrEmpty
        (Read-DirectoryId -Path (Join-Path $script:A 'x')).Kind | Should -Be 'private'

        # A file only PikPak has, placed through the crypt remote: only a server-side move takes it along.
        $tmp = Join-Path $TestDrive 'ecloud.txt'
        Write-TestFile $tmp 'cloud e'
        (Invoke-TestRclone @('copyto', $tmp, ($script:APlace + '/x/ecloud.txt'))).ExitCode | Should -Be 0
        Remove-Item -LiteralPath $tmp
        $cloudCount = @(Get-CloudFiles).Count

        # Run 2: A\x -> A\y\x.
        Move-Item -LiteralPath (Join-Path $script:A 'x') -Destination (Join-Path $script:A 'y\x')
        $r2 = Invoke-TestRun
        Write-Host ("cloud after run 2:`n  " + ((Get-CloudFiles) -join "`n  "))
        @($r2.Errors) | Should -BeNullOrEmpty
        $r2.Moved | Should -Be 1
        $l = Get-AListing
        @($l | Where-Object { $_ -ceq 'x' -or $_.StartsWith('x/') }) | Should -BeNullOrEmpty
        $l | Should -Contain 'y/x/e.txt'
        $l | Should -Contain 'y/x/ecloud.txt'
        $r2.TestBytes | Should -BeLessOrEqual 4096
        @(Get-CloudFiles).Count | Should -Be $cloudCount

        # Run 3: A\y\x -> A\y\X (a case-only rename of an encrypted folder; two steps on Windows).
        Rename-Item -LiteralPath (Join-Path $script:A 'y\x') -NewName 'x-renaming'
        Rename-Item -LiteralPath (Join-Path $script:A 'y\x-renaming') -NewName 'X'
        $r3 = Invoke-TestRun
        Write-Host ("cloud after run 3:`n  " + ((Get-CloudFiles) -join "`n  "))
        @($r3.Errors) | Should -BeNullOrEmpty
        $r3.Moved | Should -Be 1
        @($r3.Ran | Sort-Object) | Should -Be @('B', 'Parent', 'private:A')
        $l = Get-AListing
        $l | Should -Contain 'y/X/e.txt'
        $l | Should -Contain 'y/X/ecloud.txt'
        @($l | Where-Object { $_ -ceq 'y/x' -or $_.StartsWith('y/x/') }) | Should -BeNullOrEmpty
        # one encrypted copy of each file, nothing extra anywhere in PikPak
        @($l | Where-Object { $_ -like '*/e.txt' }).Count | Should -Be 1
        @(Get-CloudFiles).Count | Should -Be $cloudCount
        $r3.TestBytes | Should -BeLessOrEqual 4096
        (Get-IdIndex -Config $script:Cfg)[$idX].Path | Should -BeExactly (Join-Path $script:A 'y\X')

        # The PC holds exactly its own files plus the PikPak-only one (brought down by the merge after the move):
        # no second copy, no undecrypted name, no conflict copy.
        Get-PcFiles | Should -Be @(@('A\B\b.txt', 'A\y\X\e.txt', 'A\y\X\ecloud.txt', 'p.txt') | Sort-Object)
        @(Get-ChildNames (Join-Path $script:A 'y')) | Should -BeExactly @('.pikpak-id', 'X')
    }
}
