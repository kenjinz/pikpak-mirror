# End-to-end: a change of kind (Invoke-MirrorFolderConversion) with REAL rclone, against local folders only (Part 4d).
# rclone reads a throwaway config in $TestDrive ($env:RCLONE_CONFIG, restored in AfterAll): 'pikpak' is an alias of
# <root>\cloud and 'private' a crypt over pikpak:PC-Private. The user's own rclone config is never read.
#
# The tree under <root>\pc: Top (pair) > Lock (encrypted), Kept (pair, same kind) and Plain (not set up); one file in
# each. Before the first change, the cloud files of Kept and Lock get CreationTimeUtc = 2001-01-01: a server-side move
# keeps it, an upload does not. The Its run in order and share the throwaway PikPak:
#   1 run 1 syncs everything; 2 Top to encrypted; 3 the next run moves nothing; 4 Top back to plain;
#   5 the folder-list backup; 6 a budget-cut first sync keeps the old copy, a later full run deletes it.
# The size check that decides when an old copy may be deleted (D4) measures the PC folder and its PikPak place with the
# region's filter file, --ignore-case and the --exclude-if-present flags: the Its prove both sides give equal numbers,
# plain and through the crypt override.

BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

Describe 'ConvertIntegration: a change of kind with real rclone' -Skip:$script:NoRclone {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')

        # Save every RCLONE_CONFIG* variable (RCLONE_CONFIG_<REMOTE>_<KEY> could redefine a remote; RCLONE_CONFIG_PASS is
        # one) and RCLONE_PASSWORD_COMMAND, then clear them. AfterAll puts them back.
        $script:SavedEnv = @{}
        foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_CONFIG*' -or $_.Name -eq 'RCLONE_PASSWORD_COMMAND' })) {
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

        function Write-TestFile {
            param([string]$Path, [string]$Text)
            [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
        }

        function Get-FileNames {
            param([string]$Dir)
            @(Get-ChildItem -LiteralPath $Dir -File -Force | ForEach-Object { $_.Name } | Sort-Object)
        }

        function Get-NewLogLines {
            # Every line of the bisync logs under <StateDir>\logs that were not there before (-Known: file names seen
            # earlier). Emitted unrolled; callers wrap in @().
            param([string]$StateDir, [string[]]$Known)
            $out = New-Object System.Collections.Generic.List[string]
            $dir = Join-Path $StateDir 'logs'
            if (-not (Test-Path -LiteralPath $dir)) { return }
            foreach ($f in @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*bisync-*')) {
                if ($Known -contains $f.FullName) { continue }
                foreach ($line in [IO.File]::ReadLines($f.FullName)) { $out.Add($line) }
            }
            $out.ToArray()
        }

        function Get-BisyncLogFiles {
            param([string]$StateDir)
            $dir = Join-Path $StateDir 'logs'
            if (-not (Test-Path -LiteralPath $dir)) { return @() }
            @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*bisync-*' | ForEach-Object { $_.FullName })
        }

        function Set-CloudCreationTime {
            param([string]$File)
            (Get-Item -LiteralPath $File).CreationTimeUtc = [datetime]::new(2001, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        }

        function Assert-RegionsMeasureEqual {
            # The plan's assumption (D4), as Test-RegionCopyComplete measures it (rclone size --json with the region's
            # filter file, --ignore-case and the --exclude-if-present flags): for each region of -Expect (state keys) the
            # PC folder and its PikPak place give equal count and bytes, and something is counted.
            param([hashtable]$Config, [string[]]$Expect)
            $regions = @(Get-SyncRegions -Config $Config)
            @($regions | ForEach-Object { [string]$_.StateKey } | Sort-Object) | Should -Be @($Expect | Sort-Object)
            foreach ($key in $Expect) {
                $region = @($regions | Where-Object { [string]$_.StateKey -ceq $key })[0]
                $filter = Get-FolderFilterPath -Config $Config -Folder $region
                Test-Path -LiteralPath $filter -PathType Leaf | Should -BeTrue -Because $filter
                $m = Test-RegionCopyComplete -Region $region -FilterFile $filter
                $m.Pc | Should -Not -BeNullOrEmpty -Because $key
                $m.PikPak | Should -Not -BeNullOrEmpty -Because $key
                $m.Pc.Count | Should -BeGreaterThan 0 -Because $key
                $because = '{0}: PC {1} files / {2} bytes, PikPak {3} files / {4} bytes ({5})' -f $key, $m.Pc.Count, $m.Pc.Bytes, $m.PikPak.Count, $m.PikPak.Bytes, $region.RemotePath
                $m.PikPak.Count | Should -Be $m.Pc.Count -Because $because
                $m.PikPak.Bytes | Should -Be $m.Pc.Bytes -Because $because
                $m.Ok | Should -BeTrue -Because $because
            }
        }

        function Assert-MovedUnder {
            # Lock (encrypted) and Kept (a pair) sit below -Place with the bytes and the creation time they had before:
            # a server-side move keeps both, an upload keeps neither.
            param([string]$Place)
            $lockFile = Join-Path (Join-Path $Place $script:EncLock) (Get-EncName 'l.txt')
            Test-Path -LiteralPath $lockFile -PathType Leaf | Should -BeTrue -Because $lockFile
            [Convert]::ToBase64String([IO.File]::ReadAllBytes($lockFile)) | Should -BeExactly ([Convert]::ToBase64String($script:LockBytes))
            (Get-Item -LiteralPath $lockFile).CreationTimeUtc.Year | Should -Be 2001
            $keptFile = Join-Path $Place 'Kept\k.txt'
            [IO.File]::ReadAllText($keptFile) | Should -BeExactly 'kept'
            (Get-Item -LiteralPath $keptFile).CreationTimeUtc.Year | Should -Be 2001
        }
        function Assert-MovedToEncryptedTop { Assert-MovedUnder $script:EncTopPlace }
        function Assert-MovedToPlainTop { Assert-MovedUnder $script:TopPlace }

        # No real Windows notifications.
        Mock Send-MirrorToast { }
        Mock Show-MirrorToastNative { }

        $script:TreeCryptCache = $null

        # bisync names its listing files <path1>..<path2> as ONE file name, and path2 holds the whole PC path again
        # (the tree place), plus the encrypted Top folder for Kept: under a long $TestDrive that passes Windows'
        # 255-character limit (StopStartIntegration.Tests.ps1 shortens it with 8.3 names, which is not enough here).
        # So the folders live on a free drive letter that is substituted for the 8.3 short spelling of $TestDrive
        # (subst, removed in AfterAll); without one, on the short spelling itself. When even that is too long for the
        # longest listing name the tests are skipped instead of failing opaquely inside bisync.
        $short = (New-Object -ComObject Scripting.FileSystemObject).GetFolder([string]$TestDrive).ShortPath
        $script:Subst = $null
        $inUse = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() })
        foreach ($l in @('Z', 'Y', 'X', 'W', 'V', 'U')) {
            if ($inUse -contains $l) { continue }   # never touch a letter that exists
            try {
                $null = & subst ($l + ':') $short 2>&1
                if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath ($l + ':\'))) { $script:Subst = $l + ':'; break }
            }
            catch { }   # this letter did not work: the next one, then the 8.3 spelling
        }
        $script:Root = $short
        if ($null -ne $script:Subst) { $script:Root = $script:Subst + '\' }
        $script:SkipReason = $null
        if ([string]::IsNullOrEmpty($script:Root)) {
            $script:SkipReason = 'no short root for the test folders'
        }
        else {
            # The longest listing name: Kept inside the encrypted Top (its place holds the 26-character encrypted name).
            $pcLong = (Join-Path $script:Root 'pc\Top\Kept')
            $placeLong = Join-Path $script:Root ('cloud\PC-Mirror\' + (Get-PlainPlace -Path (Join-Path $script:Root 'pc')).Replace('/', '\') + '\' + ('x' * 26) + '\Kept')
            $listing = ($pcLong + '..' + $placeLong).Replace(':', '_').Replace('\', '_') + '.path1.lst-new'
            if ($listing.Length -gt 250) {
                $script:SkipReason = ("the bisync listing name for Kept would be {0} characters (limit 255) under '{1}'" -f $listing.Length, $script:Root)
            }
        }

        if (-not $script:SkipReason) {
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

            # The tree: Top (pair) > Lock (encrypted), Kept (pair) and Plain (not set up).
            $script:Pc = Join-Path $script:Root 'pc'
            $script:Top = Join-Path $script:Pc 'Top'
            $script:Kept = Join-Path $script:Top 'Kept'
            $script:Lock = Join-Path $script:Top 'Lock'
            $script:Plain = Join-Path $script:Top 'Plain'
            foreach ($d in @($script:Kept, $script:Lock, $script:Plain)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
            Write-TestFile (Join-Path $script:Top 't.txt') 'top'
            Write-TestFile (Join-Path $script:Kept 'k.txt') 'kept'
            Write-TestFile (Join-Path $script:Lock 'l.txt') 'lock'
            Write-TestFile (Join-Path $script:Plain 'p.txt') 'plain'

            $script:Ids = @{
                Top = 'aaaaaaaa-1111-4111-8111-000000000001'
                Kept = 'bbbbbbbb-2222-4222-8222-000000000002'
                Lock = 'cccccccc-3333-4333-8333-000000000003'
            }
            $global = Join-Path $TestDrive 'filters.txt'
            [IO.File]::WriteAllLines($global, [string[]]@('# global', '- Thumbs.db'), (New-Object Text.UTF8Encoding $false))
            $script:StateDir = Join-Path $TestDrive 'state'
            $script:CfgPath = Join-Path $TestDrive 'mirror.config.psd1'
            $raw = @{
                Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
                LocalHolding = (Join-Path $TestDrive 'holding'); StateDir = $script:StateDir
                GlobalFiltersFile = $global
                HoldingDays = 30; MaxDeletePercent = 50; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
                StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'; Layout = 'tree'
                Pairs = @(
                    @{ Name = 'Top'; Local = $script:Top; Remote = (Get-PlainPlace -Path $script:Top); Priority = 1; Id = $script:Ids.Top },
                    @{ Name = 'Kept'; Local = $script:Kept; Remote = (Get-PlainPlace -Path $script:Kept); Priority = 2; Id = $script:Ids.Kept }
                )
                PrivatePaths = @(
                    @{ Path = $script:Lock; Name = 'Lock'; Id = $script:Ids.Lock }
                )
            }
            @(Test-MirrorConfig -Config $raw) | Should -BeNullOrEmpty
            [IO.File]::WriteAllText($script:CfgPath, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            # Confirm the encrypted folders the way the app does (Confirm-PrivatePaths -> Save-PrivateConfirmation).
            Save-PrivateConfirmation -Config (Get-MirrorConfig -Path $script:CfgPath) | Should -BeTrue

            # Where things land in PikPak (the alias root), before the change (plain Top) and after it (encrypted Top).
            $mirror = Join-Path $script:Cloud 'PC-Mirror'
            $script:PcPlace = Join-Path $mirror ((Get-PlainPlace -Path $script:Pc).Replace('/', '\'))
            $script:TopPlace = Join-Path $script:PcPlace 'Top'
            $script:EncTopPlace = Join-Path $script:PcPlace (Get-EncName 'Top')
            $script:EncLock = Get-EncName 'Lock'
            $script:EncPlain = Get-EncName 'Plain'
            $script:BackupFile = Join-Path $mirror '.pikpak-sync-backup.json'
            $script:TopOver = "private,remote='pikpak:PC-Mirror/{0}':Top" -f (Get-PlainPlace -Path $script:Pc)
            $script:Now = Get-Date
            $script:Big = New-Object string ([char]'x'), 20000
        }
    }

    AfterAll {
        $script:TreeCryptCache = $null
        # The environment first, so a failing cleanup below can never skip the restore.
        Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
        if ($script:SavedEnv) {
            foreach ($k in @($script:SavedEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedEnv[$k] }
        }
        if ($script:Subst) { try { $null = & subst $script:Subst /D 2>&1 } catch { } }
    }

    It 'run 1 syncs everything' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        Assert-ThrowawayConfig
        $cfg = Get-MirrorConfig -Path $script:CfgPath
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Errors) | Should -BeNullOrEmpty
        @($r.Ran) | Should -Contain 'Top'
        @($r.Ran) | Should -Contain 'private:Lock'

        [IO.File]::ReadAllText((Join-Path $script:TopPlace 't.txt')) | Should -BeExactly 'top'
        [IO.File]::ReadAllText((Join-Path $script:TopPlace 'Kept\k.txt')) | Should -BeExactly 'kept'
        [IO.File]::ReadAllText((Join-Path $script:TopPlace 'Plain\p.txt')) | Should -BeExactly 'plain'
        $lockFile = Join-Path (Join-Path $script:TopPlace $script:EncLock) (Get-EncName 'l.txt')
        Test-Path -LiteralPath $lockFile -PathType Leaf | Should -BeTrue

        # What a move keeps and an upload does not: the creation time (and the encrypted bytes) of the cloud files.
        Set-CloudCreationTime (Join-Path $script:TopPlace 'Kept\k.txt')
        Set-CloudCreationTime $lockFile
        $script:LockBytes = [IO.File]::ReadAllBytes($lockFile)

        # The plan's assumption (D4), plain and through the crypt override: both sides measure the same.
        Assert-RegionsMeasureEqual -Config $cfg -Expect @('Top', 'private:Lock')
    }

    It 'Top to encrypted: Lock and Kept are moved (same bytes, creation time kept), Plain is uploaded encrypted, the old Top place is gone' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        Assert-ThrowawayConfig
        $r = Invoke-MirrorFolderConversion -ConfigPath $script:CfgPath -Path $script:Top -To encrypted -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue -Because $r.Message
        $r.OldCopyDeleted | Should -BeTrue -Because $r.Message
        $r.OldCopyPending | Should -BeFalse
        $r.Message | Should -Not -BeLike '*reported a problem*'

        Assert-MovedToEncryptedTop
        # Plain and Top's own file: uploaded encrypted (names and content, read through the crypt override)
        $plainFile = Join-Path (Join-Path $script:EncTopPlace $script:EncPlain) (Get-EncName 'p.txt')
        Test-Path -LiteralPath $plainFile -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:EncTopPlace (Get-EncName 't.txt')) -PathType Leaf | Should -BeTrue
        $cat = Invoke-TestRclone @('cat', ($script:TopOver + '/Plain/p.txt'))
        $cat.ExitCode | Should -Be 0
        ($cat.Output -join '') | Should -BeExactly 'plain'

        # the old Top place is gone, and with it every plain copy of Top's files
        Test-Path -LiteralPath $script:TopPlace | Should -BeFalse
        # the PC folders are unchanged; Top holds the encrypted marker, no sync marker
        foreach ($f in @((Join-Path $script:Top 't.txt'), (Join-Path $script:Kept 'k.txt'), (Join-Path $script:Lock 'l.txt'), (Join-Path $script:Plain 'p.txt'))) {
            Test-Path -LiteralPath $f -PathType Leaf | Should -BeTrue -Because $f
        }
        Test-Path -LiteralPath (Join-Path $script:Top '.pikpak-encrypted.json') -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Top '.pikpak-sync.json') | Should -BeFalse
        # the config: Top is an encrypted folder now, Kept and Lock keep their kind
        $raw = Get-RawMirrorConfig -Path $script:CfgPath
        @($raw.PrivatePaths | ForEach-Object { $_.Path }) | Should -Contain $script:Top
        @($raw.PrivatePaths | ForEach-Object { $_.Path }) | Should -Contain $script:Lock
        @($raw.Pairs | ForEach-Object { $_.Name }) | Should -Be @('Kept')
        # nothing pending
        @((Get-MirrorState -StateDir $script:StateDir).PendingOldCopies.Keys) | Should -BeNullOrEmpty

        # The plan's assumption (D4) through the crypt override of the new region (and Kept inside it): equal numbers
        Assert-RegionsMeasureEqual -Config (Get-MirrorConfig -Path $script:CfgPath) -Expect @('private:Top', 'Kept')
    }

    It 'the measure tells a missing upload from a complete one (through the crypt override)' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        Assert-ThrowawayConfig
        $cfg = Get-MirrorConfig -Path $script:CfgPath
        $region = @(Get-SyncRegions -Config $cfg | Where-Object { $_.StateKey -ceq 'private:Top' })[0]
        $filter = Get-FolderFilterPath -Config $cfg -Folder $region
        # a new file on the PC that was never uploaded
        $extra = Join-Path $script:Top 'extra.txt'
        Write-TestFile $extra 'not uploaded yet'
        try {
            $m = Test-RegionCopyComplete -Region $region -FilterFile $filter
            $m.Ok | Should -BeFalse
            $m.Pc.Count | Should -Be ($m.PikPak.Count + 1)
        }
        finally { Remove-Item -LiteralPath $extra -Force }
        (Test-RegionCopyComplete -Region $region -FilterFile $filter).Ok | Should -BeTrue
    }

    It 'the next run uploads nothing and deletes nothing' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        Assert-ThrowawayConfig
        $known = @(Get-BisyncLogFiles -StateDir $script:StateDir)
        $cfg = Get-MirrorConfig -Path $script:CfgPath
        $r = Invoke-MirrorRun -Config $cfg -Now $script:Now
        @($r.Errors) | Should -BeNullOrEmpty
        @($r.Ran) | Should -Contain 'private:Top'
        @($r.Ran) | Should -Contain 'Kept'
        $lines = @(Get-NewLogLines -StateDir $script:StateDir -Known $known)
        $lines.Count | Should -BeGreaterThan 0
        @($lines | Where-Object { $_.IndexOf('"msg":"Copied (', [StringComparison]::Ordinal) -ge 0 }) | Should -BeNullOrEmpty
        @($lines | Where-Object { $_.IndexOf('"msg":"Deleted', [StringComparison]::Ordinal) -ge 0 }) | Should -BeNullOrEmpty
        @($lines | Where-Object { $_.IndexOf('"msg":"Queue ', [StringComparison]::Ordinal) -ge 0 }) | Should -BeNullOrEmpty
        # and the moved files are still the moved ones
        Assert-MovedToEncryptedTop
    }

    It 'Top back to plain: the same moves the other way, the encrypted Top place is gone' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        Assert-ThrowawayConfig
        $r = Invoke-MirrorFolderConversion -ConfigPath $script:CfgPath -Path $script:Top -To plain -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue -Because $r.Message
        $r.OldCopyDeleted | Should -BeTrue -Because $r.Message
        $r.Message | Should -Not -BeLike '*reported a problem*'

        Assert-MovedToPlainTop
        [IO.File]::ReadAllText((Join-Path $script:TopPlace 't.txt')) | Should -BeExactly 'top'
        [IO.File]::ReadAllText((Join-Path $script:TopPlace 'Plain\p.txt')) | Should -BeExactly 'plain'
        Test-Path -LiteralPath $script:EncTopPlace | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Top '.pikpak-sync.json') -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Top '.pikpak-encrypted.json') | Should -BeFalse
        foreach ($f in @((Join-Path $script:Top 't.txt'), (Join-Path $script:Kept 'k.txt'), (Join-Path $script:Lock 'l.txt'), (Join-Path $script:Plain 'p.txt'))) {
            Test-Path -LiteralPath $f -PathType Leaf | Should -BeTrue -Because $f
        }
        $raw = Get-RawMirrorConfig -Path $script:CfgPath
        @($raw.Pairs | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Kept', 'Top')
        @($raw.PrivatePaths | ForEach-Object { $_.Path }) | Should -Be @($script:Lock)
        @((Get-MirrorState -StateDir $script:StateDir).PendingOldCopies.Keys) | Should -BeNullOrEmpty
        Assert-RegionsMeasureEqual -Config (Get-MirrorConfig -Path $script:CfgPath) -Expect @('Top', 'private:Lock')
    }

    It 'the folder-list backup no longer names a folder that is now encrypted' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        Assert-ThrowawayConfig
        # Top is plain again: the readable backup names it (and Kept) ...
        $cfg = Get-MirrorConfig -Path $script:CfgPath
        $b = Publish-ConfigBackup -ConfigPath $script:CfgPath -Config $cfg -Now $script:Now -Force
        $b.Error | Should -BeNullOrEmpty
        $before = [IO.File]::ReadAllText($script:BackupFile)
        $before | Should -MatchExactly 'Top'
        $before | Should -MatchExactly 'Kept'
        @((ConvertFrom-Json $before).config.Pairs | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Kept', 'Top')

        # ... and after Top is encrypted (the job publishes it) it names neither Top, nor Kept (inside it), nor Lock.
        $r = Invoke-MirrorFolderConversion -ConfigPath $script:CfgPath -Path $script:Top -To encrypted -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue -Because $r.Message
        $after = [IO.File]::ReadAllText($script:BackupFile)
        $after | Should -Not -MatchExactly 'Top'
        $after | Should -Not -MatchExactly 'Kept'
        $after | Should -Not -MatchExactly 'Lock'
        @((ConvertFrom-Json $after).config.Pairs) | Should -BeNullOrEmpty
        # the encrypted list holds them (read through the crypt remote)
        $enc = Invoke-TestRclone @('cat', 'private:.pikpak-sync-encrypted.json')
        $enc.ExitCode | Should -Be 0
        $encText = ($enc.Output -join "`n")
        $encText | Should -MatchExactly 'Top'
        $encText | Should -MatchExactly 'Kept'
        $encText | Should -MatchExactly 'Lock'

        # back to plain for the next test
        $r = Invoke-MirrorFolderConversion -ConfigPath $script:CfgPath -Path $script:Top -To plain -DeleteOldCopy -Now $script:Now
        $r.Changed | Should -BeTrue -Because $r.Message
        $r.OldCopyDeleted | Should -BeTrue -Because $r.Message
        Test-Path -LiteralPath $script:EncTopPlace | Should -BeFalse
    }

    It 'a budget-cut first sync keeps the old copy; the next full run deletes it after verification' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        Assert-ThrowawayConfig
        # a file that needs far more than what is left of today's budget, synced plain first
        Write-TestFile (Join-Path $script:Plain 'big.txt') $script:Big
        $now = Get-Date
        $cfg = Get-MirrorConfig -Path $script:CfgPath
        $r0 = Invoke-MirrorRun -Config $cfg -Now $now
        @($r0.Errors) | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $script:TopPlace 'Plain\big.txt') -PathType Leaf | Should -BeTrue

        # 10 bytes left of today's budget
        $st = Get-MirrorState -StateDir $script:StateDir
        $used = [long]([double]$cfg.DailyBudgetGB * 1GB) - 10
        $st.Month = Get-MonthKey -Now $now
        $st.TransferredBytes = $used
        $st.Day = Get-DayKey -Now $now
        $st.DayBytes = $used
        Save-MirrorState -StateDir $script:StateDir -State $st

        $r = Invoke-MirrorFolderConversion -ConfigPath $script:CfgPath -Path $script:Top -To encrypted -DeleteOldCopy -Now $now
        $r.Changed | Should -BeTrue -Because $r.Message
        $r.OldCopyPending | Should -BeTrue -Because $r.Message
        $r.OldCopyDeleted | Should -BeFalse -Because $r.Message
        $r.Message | Should -BeLike '*the upload continues at the next syncs*'

        # the old copy is untouched (all of it), the new copy is not complete, the moved folders are at their new place
        Test-Path -LiteralPath (Join-Path $script:TopPlace 't.txt') -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:TopPlace 'Plain\p.txt') -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:TopPlace 'Plain\big.txt') -PathType Leaf | Should -BeTrue
        $bigNew = Join-Path (Join-Path $script:EncTopPlace $script:EncPlain) (Get-EncName 'big.txt')
        Test-Path -LiteralPath $bigNew | Should -BeFalse
        Assert-MovedToEncryptedTop
        @((Get-MirrorState -StateDir $script:StateDir).PendingOldCopies.Keys).Count | Should -Be 1

        # another run the same day (budget used up) keeps it too
        $r1 = Invoke-MirrorRun -Config (Get-MirrorConfig -Path $script:CfgPath) -Now $now
        @($r1.Skipped) | Should -Contain 'budget'
        Test-Path -LiteralPath (Join-Path $script:TopPlace 'Plain\big.txt') -PathType Leaf | Should -BeTrue
        @((Get-MirrorState -StateDir $script:StateDir).PendingOldCopies.Keys).Count | Should -Be 1

        # the next day: the upload completes, both sides measure the same, the old copy is deleted
        $r2 = Invoke-MirrorRun -Config (Get-MirrorConfig -Path $script:CfgPath) -Now $now.AddDays(1)
        @($r2.Errors) | Should -BeNullOrEmpty
        @($r2.Ran) | Should -Contain 'private:Top'
        Test-Path -LiteralPath $bigNew -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath $script:TopPlace | Should -BeFalse
        @((Get-MirrorState -StateDir $script:StateDir).PendingOldCopies.Keys) | Should -BeNullOrEmpty
        Assert-MovedToEncryptedTop
        Assert-RegionsMeasureEqual -Config (Get-MirrorConfig -Path $script:CfgPath) -Expect @('private:Top', 'Kept')
    }

    It 'a stopped and a never-synced set-up folder inside the converted folder: moved or skipped, never uploaded, never in the purged place' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        Assert-ThrowawayConfig
        # Top2 (pair) > Stopped (pair, synced, then stopped) and Fresh (pair, configured, never on the PC nor in PikPak).
        $top2 = Join-Path $script:Pc 'Top2'
        $stopped = Join-Path $top2 'Stopped'
        $fresh = Join-Path $top2 'Fresh'
        New-Item -ItemType Directory -Path $stopped -Force | Out-Null
        Write-TestFile (Join-Path $top2 't2.txt') 'top two'
        Write-TestFile (Join-Path $stopped 's.txt') 'stopped'
        $raw = Get-RawMirrorConfig -Path $script:CfgPath
        $raw.Pairs = @(@($raw.Pairs) + @(
                @{ Name = 'Top2'; Local = $top2; Remote = (Get-PlainPlace -Path $top2); Priority = 1; Id = 'dddddddd-4444-4444-8444-000000000004' },
                @{ Name = 'Stopped'; Local = $stopped; Remote = (Get-PlainPlace -Path $stopped); Priority = 2; Id = 'eeeeeeee-5555-4555-8555-000000000005' }))
        [IO.File]::WriteAllText($script:CfgPath, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        # two days on: the budget test left today's and tomorrow's budget used up
        $now = (Get-Date).AddDays(2)
        $r0 = Invoke-MirrorRun -Config (Get-MirrorConfig -Path $script:CfgPath) -Now $now
        @($r0.Errors) | Should -BeNullOrEmpty
        @($r0.Ran) | Should -Contain 'Top2'
        $place2 = Join-Path $script:PcPlace 'Top2'
        $encPlace2 = Join-Path $script:PcPlace (Get-EncName 'Top2')
        $cloudStopped = Join-Path $place2 'Stopped\s.txt'
        [IO.File]::ReadAllText($cloudStopped) | Should -BeExactly 'stopped'
        Set-CloudCreationTime $cloudStopped

        # Stop it (own flag, as folders.stop sets it), add Fresh, and change the PC folder of the stopped one.
        $raw = Get-RawMirrorConfig -Path $script:CfgPath
        @($raw.Pairs | Where-Object { $_.Name -eq 'Stopped' })[0]['Stopped'] = $true
        $raw.Pairs = @(@($raw.Pairs) + @(@{ Name = 'Fresh'; Local = $fresh; Remote = (Get-PlainPlace -Path $fresh); Priority = 3; Id = 'ffffffff-6666-4666-8666-000000000006' }))
        [IO.File]::WriteAllText($script:CfgPath, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        Write-TestFile (Join-Path $stopped 'pc-new.txt') 'only on the PC'
        Test-Path -LiteralPath $fresh | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $place2 'Fresh') | Should -BeFalse

        $r = Invoke-MirrorFolderConversion -ConfigPath $script:CfgPath -Path $top2 -To encrypted -DeleteOldCopy -Now $now
        $r.Changed | Should -BeTrue -Because $r.Message
        $r.OldCopyDeleted | Should -BeTrue -Because $r.Message
        # The only problem the first sync reports is Fresh's own: its PC folder is missing (a region of its own below the
        # encrypted Top2, skipped as in every run). It is not an error of the change, which went through.
        $r.Message | Should -BeLike '*reported a problem: the folder was not found on this PC*'

        # Stopped moved server-side below the encrypted Top2: same bytes, creation time kept, nothing new uploaded
        $movedStopped = Join-Path $encPlace2 'Stopped\s.txt'
        [IO.File]::ReadAllText($movedStopped) | Should -BeExactly 'stopped'
        (Get-Item -LiteralPath $movedStopped).CreationTimeUtc.Year | Should -Be 2001
        Test-Path -LiteralPath (Join-Path $encPlace2 'Stopped\pc-new.txt') | Should -BeFalse
        # the purged old place is gone and Stopped is not in it; Top2 itself was uploaded encrypted
        Test-Path -LiteralPath $place2 | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $encPlace2 (Get-EncName 't2.txt')) -PathType Leaf | Should -BeTrue
        # Fresh: no error, nothing of it in PikPak (old or new place), the PC has none either
        Test-Path -LiteralPath (Join-Path $encPlace2 'Fresh') | Should -BeFalse
        Test-Path -LiteralPath $fresh | Should -BeFalse
        # kinds and flags: Top2 encrypted; Stopped still a stopped pair; Fresh still a pair with its Id
        $after = Get-RawMirrorConfig -Path $script:CfgPath
        @($after.PrivatePaths | ForEach-Object { $_.Path }) | Should -Contain $top2
        $st = @($after.Pairs | Where-Object { $_.Name -eq 'Stopped' })
        $st.Count | Should -Be 1
        [bool]$st[0]['Stopped'] | Should -BeTrue
        $st[0]['Id'] | Should -BeExactly 'eeeeeeee-5555-4555-8555-000000000005'
        $fr = @($after.Pairs | Where-Object { $_.Name -eq 'Fresh' })
        $fr.Count | Should -Be 1
        $fr[0]['Id'] | Should -BeExactly 'ffffffff-6666-4666-8666-000000000006'
        [bool]$fr[0]['Stopped'] | Should -BeFalse
        @($after.Pairs | Where-Object { $_.Name -eq 'Top2' }) | Should -BeNullOrEmpty
        # the PC folders are unchanged
        [IO.File]::ReadAllText((Join-Path $stopped 'pc-new.txt')) | Should -BeExactly 'only on the PC'
        [IO.File]::ReadAllText((Join-Path $stopped 's.txt')) | Should -BeExactly 'stopped'
        @((Get-MirrorState -StateDir $script:StateDir).PendingOldCopies.Keys) | Should -BeNullOrEmpty
    }
}
