# End-to-end: the tree engine (Invoke-MirrorRun) with REAL rclone, against local folders only.
# rclone reads a throwaway config in $TestDrive ($env:RCLONE_CONFIG, restored in AfterAll): 'pikpak' is an alias of
# $TestDrive\cloud and 'private' a crypt over pikpak:PC-Private. The user's own rclone config is never read.

BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

Describe 'TreeIntegration: end-to-end tree sync with real rclone' -Skip:$script:NoRclone {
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

        function Get-EncName {
            param([string]$Name)
            $r = Invoke-TestRclone @('cryptdecode', '--reverse', 'private:', '--', $Name)
            $r.ExitCode | Should -Be 0
            $line = @($r.Output | Where-Object { $_.IndexOf("`t") -ge 0 })[0]
            $line.Substring($line.IndexOf("`t") + 1).Trim()
        }

        function Get-RelDirs {
            param([string]$Root)
            $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\')
            @(Get-ChildItem -LiteralPath $Root -Recurse -Directory -Force |
                ForEach-Object { $_.FullName.Substring($rootFull.Length + 1) } | Sort-Object)
        }

        function Write-TestFile {
            param([string]$Path, [string]$Text)
            [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
        }

        # No real Windows notifications.
        Mock Send-MirrorToast { }
        Mock Show-MirrorToastNative { }

        $script:TreeCryptCache = $null

        # Every folder lives under the 8.3 short spelling of $TestDrive. bisync names its listing files
        # <path1>..<path2> as ONE file name, and here path2 is the alias resolved to $TestDrive\cloud\PC-Mirror\
        # followed by the whole PC path again: with the long GUID folder twice that name passes Windows' 255-character
        # limit ("The filename, directory name, or volume label syntax is incorrect"). The short spelling keeps it under.
        $script:Root = (New-Object -ComObject Scripting.FileSystemObject).GetFolder([string]$TestDrive).ShortPath
        # Without 8.3 names ShortPath is the long path itself: the suite is skipped (see the It) instead of failing
        # opaquely inside bisync.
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

        # The tree: Parent (plain) > E (encrypted) > B (plain).
        $script:Pc = Join-Path $script:Root 'pc'
        $script:Parent = Join-Path $script:Pc 'Parent'
        $script:E = Join-Path $script:Parent 'E'
        $script:B = Join-Path $script:E 'B'
        New-Item -ItemType Directory -Path $script:B -Force | Out-Null
        Write-TestFile (Join-Path $script:Parent 's1.txt') 'plain one'
        Write-TestFile (Join-Path $script:E 'e.txt') 'secret e'
        Write-TestFile (Join-Path $script:B 'b.txt') 'plain b'
        $script:PcDirsBefore = Get-RelDirs $script:Pc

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
                @{ Name = 'B'; Local = $script:B; Remote = (Get-PlainPlace -Path $script:B); Priority = 2 }
            )
            PrivatePaths = @(@{ Path = $script:E; Name = 'E' })
        }
        @(Test-MirrorConfig -Config $script:Cfg) | Should -BeNullOrEmpty
        # Confirm the encrypted folders the way the app does (Confirm-PrivatePaths -> Save-PrivateConfirmation).
        Save-PrivateConfirmation -Config $script:Cfg | Should -BeTrue

        # Where the plain tree lands in PikPak (the alias root).
        $script:ParentPlace = Join-Path $script:Cloud (Join-Path 'PC-Mirror' ((Get-PlainPlace -Path $script:Parent).Replace('/', '\')))
        $script:EncE = Get-EncName 'E'
        $script:EncB = Get-EncName 'B'
        $script:EncEtxt = Get-EncName 'e.txt'
    }

    AfterAll {
        $script:TreeCryptCache = $null
        Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
        if ($script:SavedEnv) {
            foreach ($k in @($script:SavedEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedEnv[$k] }
        }
    }

    It 'syncs the plain, encrypted and nested plain folder to their tree places in two runs' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        Assert-ThrowawayConfig
        $r1 = Invoke-MirrorRun -Config $script:Cfg -Now (Get-Date)
        @($r1.Errors) | Should -BeNullOrEmpty
        @($r1.Ran | Sort-Object) | Should -Be @('B', 'Parent', 'private:E')

        Write-TestFile (Join-Path $script:Parent 's2.txt') 'plain two'
        Assert-ThrowawayConfig
        $r2 = Invoke-MirrorRun -Config $script:Cfg -Now (Get-Date)
        @($r2.Errors) | Should -BeNullOrEmpty
        @($r2.Ran | Sort-Object) | Should -Be @('B', 'Parent', 'private:E')

        # listed through the long spelling (the one Get-ChildItem reports), relative to the alias root
        $cloudLong = Join-Path $TestDrive 'cloud'
        $script:CloudListing = @(Get-ChildItem -LiteralPath $cloudLong -Recurse -Force |
            ForEach-Object { $_.FullName.Substring($cloudLong.Length + 1) } | Sort-Object)
        Write-Host ("cloud tree:`n  " + ($script:CloudListing -join "`n  "))

        # the plain folder, readable, at the place of its path
        [IO.File]::ReadAllText((Join-Path $script:ParentPlace 's1.txt')) | Should -BeExactly 'plain one'
        [IO.File]::ReadAllText((Join-Path $script:ParentPlace 's2.txt')) | Should -BeExactly 'plain two'
        # its top level: the plain files, one encrypted directory (E), bisync's sentinel, nothing else
        $top = @(Get-ChildItem -LiteralPath $script:ParentPlace -Force | ForEach-Object { $_.Name } | Sort-Object)
        # (and its directory ID file, which the PikPak ID search reads)
        $top | Should -Be @(@('.pikpak-id', 'RCLONE_TEST', 's1.txt', 's2.txt', $script:EncE) | Sort-Object)
        (ConvertFrom-DirectoryIdText -Text ([IO.File]::ReadAllText((Join-Path $script:ParentPlace '.pikpak-id')))).Id |
            Should -BeExactly (Read-DirectoryId -Path $script:Parent).Id
        Test-Path -LiteralPath (Join-Path $script:ParentPlace $script:EncE) -PathType Container | Should -BeTrue

        # inside enc(E): the encrypted e.txt (and sentinel), and the nested plain folder B, readable
        $encDir = Join-Path $script:ParentPlace $script:EncE
        $inE = @(Get-ChildItem -LiteralPath $encDir -Force | ForEach-Object { $_.Name })
        $inE | Should -Contain $script:EncEtxt
        $inE | Should -Contain 'B'
        $inE | Should -Not -Contain 'e.txt'
        @($inE | Where-Object { $_ -notin @($script:EncEtxt, 'B', (Get-EncName 'RCLONE_TEST'), (Get-EncName '.pikpak-id')) }) | Should -BeNullOrEmpty
        [IO.File]::ReadAllText((Join-Path $encDir 'B\b.txt')) | Should -BeExactly 'plain b'
        # e.txt decrypts back through the crypt remote
        $r = Invoke-TestRclone @('cat', ("private,remote='pikpak:PC-Mirror/{0}':E/e.txt" -f (Get-PlainPlace -Path $script:Parent)))
        $r.ExitCode | Should -Be 0
        ($r.Output -join '') | Should -BeExactly 'secret e'

        # no readable E anywhere in PikPak, no encrypted copy of B, nothing plain of E's content
        @($script:CloudListing | Where-Object { (Split-Path $_ -Leaf) -ceq 'E' }) | Should -BeNullOrEmpty
        @($script:CloudListing | Where-Object { (Split-Path $_ -Leaf) -ceq $script:EncB }) | Should -BeNullOrEmpty
        @($script:CloudListing | Where-Object { (Split-Path $_ -Leaf) -ceq 'e.txt' }) | Should -BeNullOrEmpty
        # B exists exactly once (inside enc(E)) and its file once
        @($script:CloudListing | Where-Object { (Split-Path $_ -Leaf) -ceq 'b.txt' }).Count | Should -Be 1

        # the PC files are untouched
        [IO.File]::ReadAllText((Join-Path $script:Parent 's1.txt')) | Should -BeExactly 'plain one'
        [IO.File]::ReadAllText((Join-Path $script:Parent 's2.txt')) | Should -BeExactly 'plain two'
        [IO.File]::ReadAllText((Join-Path $script:E 'e.txt')) | Should -BeExactly 'secret e'
        [IO.File]::ReadAllText((Join-Path $script:B 'b.txt')) | Should -BeExactly 'plain b'

        # the PC tree gained no directory (no encrypted name came down)
        Get-RelDirs $script:Pc | Should -Be $script:PcDirsBefore
        @(Get-ChildItem -LiteralPath $script:Pc -Recurse -Force | Where-Object { $_.Name -ceq $script:EncE -or $_.Name -ceq $script:EncB -or $_.Name -ceq $script:EncEtxt }) |
            Should -BeNullOrEmpty
    }

    It 'never downloads a stale encrypted folder copy left in the plain parent''s PikPak place (normal run and resync)' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        # An encrypted folder whose config entry is gone left its copy in Parent's place: an encrypted directory
        # holding its ID file under the ENCRYPTED name of .pikpak-encrypted.json, and an encrypted file.
        $encStale = Get-EncName 'Stale'
        $encMarker = Get-EncName '.pikpak-encrypted.json'
        $staleDir = Join-Path $script:ParentPlace $encStale
        New-Item -ItemType Directory -Path $staleDir -Force | Out-Null
        Write-TestFile (Join-Path $staleDir $encMarker) 'encrypted id file'
        Write-TestFile (Join-Path $staleDir (Get-EncName 'photo.jpg')) 'encrypted photo'
        $pcStale = Join-Path $script:Parent $encStale

        Assert-ThrowawayConfig
        $r1 = Invoke-MirrorRun -Config $script:Cfg -Now (Get-Date)
        @($r1.Errors) | Should -BeNullOrEmpty
        @($r1.Ran) | Should -Contain 'Parent'
        Test-Path -LiteralPath $pcStale | Should -BeFalse

        # a resync (path2 merged into path1) leaves it out too
        Assert-ThrowawayConfig
        $r2 = Invoke-MirrorRun -Config $script:Cfg -Now (Get-Date) -ForceResync @('Parent')
        @($r2.Errors) | Should -BeNullOrEmpty
        @($r2.Ran) | Should -Contain 'Parent'
        Test-Path -LiteralPath $pcStale | Should -BeFalse
        Get-RelDirs $script:Pc | Should -Be $script:PcDirsBefore
        # and it stays in PikPak untouched (nothing deletes it either)
        [IO.File]::ReadAllText((Join-Path $staleDir $encMarker)) | Should -BeExactly 'encrypted id file'
        (Get-MirrorState -StateDir $script:Cfg.StateDir).EncryptedMarkerName | Should -BeExactly $encMarker
    }

    It 'moves a folder renamed on the PC in PikPak too (server side, not uploaded again)' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $docs = Join-Path $script:Parent 'Docs'
        New-Item -ItemType Directory -Path $docs -Force | Out-Null
        Write-TestFile (Join-Path $docs 'd.txt') 'doc'
        Assert-ThrowawayConfig
        $r1 = Invoke-MirrorRun -Config $script:Cfg -Now (Get-Date)
        @($r1.Errors) | Should -BeNullOrEmpty
        $id = (Read-DirectoryId -Path $docs).Id
        $docsPlace = Join-Path $script:ParentPlace 'Docs'
        [IO.File]::ReadAllText((Join-Path $docsPlace 'd.txt')) | Should -BeExactly 'doc'
        # a file only PikPak has: it can only reach the new place by a move
        Write-TestFile (Join-Path $docsPlace 'cloud-only.txt') 'cloud'

        Rename-Item -LiteralPath $docs -NewName 'Papers'
        Assert-ThrowawayConfig
        $r2 = Invoke-MirrorRun -Config $script:Cfg -Now (Get-Date)
        @($r2.Errors) | Should -BeNullOrEmpty
        $r2.Moved | Should -Be 1
        @($r2.Ran) | Should -Contain 'Parent'
        $papersPlace = Join-Path $script:ParentPlace 'Papers'
        Test-Path -LiteralPath $docsPlace | Should -BeFalse
        [IO.File]::ReadAllText((Join-Path $papersPlace 'cloud-only.txt')) | Should -BeExactly 'cloud'
        [IO.File]::ReadAllText((Join-Path $papersPlace 'd.txt')) | Should -BeExactly 'doc'
        # the resync after the move brought the PikPak-only file down to the moved folder on the PC
        [IO.File]::ReadAllText((Join-Path $script:Parent 'Papers\cloud-only.txt')) | Should -BeExactly 'cloud'
        (Get-IdIndex -Config $script:Cfg)[$id].Path | Should -BeExactly (Join-Path $script:Parent 'Papers')
    }
}
