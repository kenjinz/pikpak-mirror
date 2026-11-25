# End-to-end: the one-time migration (Invoke-MirrorMigration) and the first tree sync after it (Invoke-MirrorRun) with
# REAL rclone, against local folders only. rclone reads a throwaway config in $TestDrive ($env:RCLONE_CONFIG, restored
# in AfterAll): 'pikpak' is an alias of a folder in $TestDrive and 'private' a crypt over pikpak:PC-Private (the old
# layout's crypt remote). The user's own rclone config is never read and nothing touches the network.

BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

Describe 'MigrationIntegration: old layout to mirror tree with real rclone' -Skip:$script:NoRclone {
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

        function Write-TestFile {
            param([string]$Path, [string]$Text)
            [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
        }

        function Get-RemoteFiles {
            # Relative file paths (sorted, unrolled) under a remote place; nothing when it does not exist.
            param([string]$Place)
            $r = Invoke-TestRclone @('lsf', '-R', '--files-only', $Place)
            if ($r.ExitCode -eq 3) { return $null }
            $r.ExitCode | Should -Be 0 -Because $Place
            @($r.Output | Where-Object { $_ }) | Sort-Object
        }

        function Get-CopiedObjects {
            # Every file a bisync of the run copied (either way): @{ Object; Size; Log } from the "Copied (...)" lines of
            # the bisync logs (JSON) under <StateDir>\logs. Emitted unrolled; callers wrap in @().
            param([string]$StateDir)
            $out = New-Object System.Collections.Generic.List[object]
            foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $StateDir 'logs') -Recurse -File -Filter '*bisync-*')) {
                foreach ($line in [IO.File]::ReadLines($f.FullName)) {
                    if ($line.IndexOf('"Copied (', [StringComparison]::Ordinal) -lt 0) { continue }
                    $o = $line | ConvertFrom-Json
                    $out.Add(@{ Object = [string]$o.object; Size = [long]$o.size; Log = $f.Name })
                }
            }
            $out.ToArray()
        }

        # No real Windows notifications.
        Mock Send-MirrorToast { }
        Mock Show-MirrorToastNative { }

        $script:TreeCryptCache = $null

        # Every folder lives under the 8.3 short spelling of $TestDrive (see TreeIntegration.Tests.ps1: bisync names its
        # listing files <path1>..<path2> as ONE file name, which passes Windows' 255-character limit with the long GUID
        # folder twice). Without 8.3 names the tests are skipped instead of failing opaquely inside bisync.
        $script:Root = (New-Object -ComObject Scripting.FileSystemObject).GetFolder([string]$TestDrive).ShortPath
        $script:SkipReason = $null
        if ([string]::IsNullOrEmpty($script:Root) -or $script:Root.Length -gt (([string]$TestDrive).Length - 20)) {
            $script:SkipReason = ("8.3 names are off on this volume (short path '{0}'); the bisync listing-name length limit would be hit" -f $script:Root)
        }
        else {
            # Here the config goes through Get-MirrorConfig, which spells the PC folders out in full (the long GUID
            # folder): path1 and the place in path2 are long, only the alias root is short. Docs gives the longest
            # listing name; on a machine where even that is too long the tests are skipped, not failed.
            $docsLong = Join-Path ([string]$TestDrive) 'pc\C\Users\K\Docs'
            $path2 = Join-Path $script:Root ('c\PC-Mirror\' + (Get-PlainPlace -Path $docsLong).Replace('/', '\'))
            $listing = ($docsLong + '..' + $path2).Replace(':', '_').Replace('\', '_') + '.path1.lst-new'
            if ($listing.Length -gt 255) {
                $script:SkipReason = ("the bisync listing name for Docs would be {0} characters (limit 255) under '{1}'" -f $listing.Length, $TestDrive)
            }
        }

        # 64 KB per data file: a re-upload of any of them would show in the transferred bytes.
        $script:Big = New-Object string ([char]'x'), 65536

        function New-OldLayout {
            # The old layout, as the app before the mirror tree left it, in a fresh throwaway cloud (<Root>\c; every
            # folder an earlier test left under <Root> is removed first; short names keep bisync's listing names short):
            #  - the plain pair Docs (PC ...\pc\C\Users\K\Docs, Remote 'C-Users/Docs') at PC-Mirror/C-Users/Docs, with
            #    a file only PikPak has (cloud-only.txt);
            #  - the encrypted folder Enc1, inside Docs on the PC, at private:Enc1 (PC-Private/enc(Enc1));
            #  - the encrypted folder Enc2, whose PC folder is named Vault (...\pc\D\Vault), at private:Enc2;
            #  - an unconnected encrypted folder Old in PC-Private (no configured folder owns it).
            # The PikPak copies are what an old sync left there: the PC files with their times, the RCLONE_TEST
            # sentinels and the folder markers; no ID files (they came with the mirror tree). The state has every
            # folder seeded with its old identity, and the encrypted folders confirmed.
            $t = @{}
            $t.Dir = $script:Root
            foreach ($n in @('c', 'pc', 'old-src', 'state', 'holding')) {
                $d = Join-Path $t.Dir $n
                if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force }
            }
            foreach ($n in @('mirror.config.psd1', 'mirror.config.psd1.bak', 'migration.log', 'migration-2.log')) {
                $f = Join-Path $t.Dir $n
                if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
            }
            $t.Cloud = Join-Path $t.Dir 'c'
            New-Item -ItemType Directory -Path $t.Cloud -Force | Out-Null
            if (Test-Path -LiteralPath $script:Conf) { Remove-Item -LiteralPath $script:Conf -Force }
            $script:TreeCryptCache = $null
            $r = Invoke-TestRclone @('config', 'create', 'pikpak', 'alias', ('remote=' + $t.Cloud), '--non-interactive')
            $r.ExitCode | Should -Be 0
            $r = Invoke-TestRclone @('config', 'create', 'private', 'crypt', 'remote=pikpak:PC-Private',
                'filename_encryption=standard', 'directory_name_encryption=true', 'password=testpw', 'password2=testsalt',
                '--obscure', '--non-interactive')
            $r.ExitCode | Should -Be 0

            $pc = Join-Path $t.Dir 'pc'
            $t.Docs = Join-Path $pc 'C\Users\K\Docs'
            $t.Sub = Join-Path $t.Docs 'Sub'
            $t.Enc1 = Join-Path $t.Docs 'Enc1'
            $t.Vault = Join-Path $pc 'D\Vault'
            $oldSrc = Join-Path $t.Dir 'old-src'
            foreach ($d in @($t.Sub, $t.Enc1, $t.Vault, $oldSrc)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
            Write-TestFile (Join-Path $t.Docs 'a.txt') ('docs a ' + $script:Big)
            Write-TestFile (Join-Path $t.Sub 'b.txt') ('docs sub b ' + $script:Big)
            Write-TestFile (Join-Path $t.Enc1 'e1.txt') ('secret one ' + $script:Big)
            Write-TestFile (Join-Path $t.Vault 'e2.txt') ('secret two ' + $script:Big)
            Write-TestFile (Join-Path $oldSrc 'o.txt') 'old secret'
            foreach ($d in @($t.Docs, $t.Enc1, $t.Vault)) { [IO.File]::WriteAllBytes((Join-Path $d 'RCLONE_TEST'), [byte[]]@()) }

            # Upper-case config Ids: the ID files must hold them lower-cased.
            $t.DocsId = 'AAAAAAAA-1111-4111-8111-000000000001'
            $t.Enc1Id = 'BBBBBBBB-2222-4222-8222-000000000002'
            $t.Enc2Id = 'CCCCCCCC-3333-4333-8333-000000000003'
            $global = Join-Path $t.Dir 'filters.txt'
            [IO.File]::WriteAllLines($global, [string[]]@('# global', '- Thumbs.db'), (New-Object Text.UTF8Encoding $false))
            $t.StateDir = Join-Path $t.Dir 'state'
            $t.CfgPath = Join-Path $t.Dir 'mirror.config.psd1'
            $cfg = @{
                Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
                LocalHolding = (Join-Path $t.Dir 'holding'); StateDir = $t.StateDir; GlobalFiltersFile = $global
                HoldingDays = 30; MaxDeletePercent = 50; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
                StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'
                Pairs = @(@{ Name = 'Docs'; Local = $t.Docs; Remote = 'C-Users/Docs'; Priority = 1; Id = $t.DocsId })
                PrivatePaths = @(
                    @{ Name = 'Enc1'; Path = $t.Enc1; Id = $t.Enc1Id },
                    @{ Name = 'Enc2'; Path = $t.Vault; Id = $t.Enc2Id }
                )
            }
            @(Test-MirrorConfig -Config $cfg) | Should -BeNullOrEmpty
            [IO.File]::WriteAllText($t.CfgPath, (ConvertTo-MirrorConfigText -Config $cfg), (New-Object Text.UTF8Encoding $true))
            $old = Get-MirrorConfig -Path $t.CfgPath
            $old.ContainsKey('Layout') | Should -BeFalse

            # The old markers, naming the old PikPak places.
            $now = Get-Date
            $null = Write-FolderMarker -Folder @{ Id = $t.DocsId; Kind = 'pair'; Name = 'Docs'; Local = $t.Docs; RemotePath = 'pikpak:PC-Mirror/C-Users/Docs' } -Now $now
            $null = Write-FolderMarker -Folder @{ Id = $t.Enc1Id; Kind = 'private'; Name = 'Enc1'; Local = $t.Enc1; RemotePath = 'private:Enc1' } -Now $now
            $null = Write-FolderMarker -Folder @{ Id = $t.Enc2Id; Kind = 'private'; Name = 'Enc2'; Local = $t.Vault; RemotePath = 'private:Enc2' } -Now $now

            # What the old syncs left in PikPak (copies keep the PC files' times, so a later bisync finds them equal).
            $r = Invoke-TestRclone @('copy', $t.Docs, 'pikpak:PC-Mirror/C-Users/Docs', '--exclude', '/Enc1/**')
            $r.ExitCode | Should -Be 0
            $r = Invoke-TestRclone @('copy', $t.Enc1, 'private:Enc1')
            $r.ExitCode | Should -Be 0
            $r = Invoke-TestRclone @('copy', $t.Vault, 'private:Enc2')
            $r.ExitCode | Should -Be 0
            $r = Invoke-TestRclone @('copy', $oldSrc, 'private:Old')
            $r.ExitCode | Should -Be 0
            Write-TestFile (Join-Path $t.Cloud 'PC-Mirror\C-Users\Docs\cloud-only.txt') 'cloud only'
            # The encrypted folder-list backup, as Backup.ps1 uploads it: private:.pikpak-sync-encrypted.json (the one file
            # PC-Private keeps after the migration, as the key's home).
            $t.BackupSrc = Join-Path $t.Dir 'backup-src.json'
            Write-TestFile $t.BackupSrc '{"folders":["Enc1","Enc2"]}'
            $r = Invoke-TestRclone @('copyto', $t.BackupSrc, ('private:' + $script:BackupEncryptedName))
            $r.ExitCode | Should -Be 0

            $st = New-MirrorState
            foreach ($k in @('Docs', 'private:Enc1', 'private:Enc2')) {
                $st.Pairs[$k] = @{ Seeded = $true; FilterHash = 'old-filter'; Identity = 'old-identity'; LastExit = 0; LastRun = $now.ToString('o') }
            }
            Save-MirrorState -StateDir $t.StateDir -State $st
            Save-PrivateConfirmation -Config $old | Should -BeTrue

            # The tree places (raw, relative to the alias root) and the override remotes the new layout reads them by.
            $t.DocsPlace = Get-PlainPlace -Path $t.Docs
            $t.DPlace = Get-PlainPlace -Path (Split-Path $t.Vault -Parent)
            $t.EncEnc1 = Get-EncName 'Enc1'
            $t.EncVault = Get-EncName 'Vault'
            $t.EncOld = Get-EncName 'Old'
            $t.EncBackup = Get-EncName $script:BackupEncryptedName
            $t.Enc1Over = "private,remote='pikpak:PC-Mirror/{0}':Enc1" -f $t.DocsPlace
            $t.Enc2Over = "private,remote='pikpak:PC-Mirror/{0}':Vault" -f $t.DPlace
            $t.OldOver = "private,remote='pikpak:PC-Mirror/_unconnected':Old"
            $t.Log = Join-Path $t.Dir 'migration.log'
            $t
        }
    }

    AfterAll {
        $script:TreeCryptCache = $null
        Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
        if ($script:SavedEnv) {
            foreach ($k in @($script:SavedEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedEnv[$k] }
        }
    }

    It 'rclone size --json: a missing place exits 3, an existing empty place is count 0 (plain and crypt override)' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        # What Get-PlaceSize relies on, against real rclone.
        $t = New-OldLayout
        New-Item -ItemType Directory -Path (Join-Path $t.Cloud 'PC-Mirror\Empty') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $t.Cloud ('PC-Mirror\Empty\' + $t.EncEnc1)) -Force | Out-Null
        Assert-ThrowawayConfig
        Get-PlaceSize -Place 'pikpak:PC-Mirror/Missing' | Should -BeNullOrEmpty
        Get-PlaceSize -Place "private,remote='pikpak:PC-Mirror/Missing':Enc1" | Should -BeNullOrEmpty
        Get-PlaceSize -Place "private,remote='pikpak:PC-Mirror/Empty':Nope" | Should -BeNullOrEmpty
        Get-PlaceSize -Place 'private:Nope' | Should -BeNullOrEmpty
        $e = Get-PlaceSize -Place 'pikpak:PC-Mirror/Empty/Sub-none'
        $e | Should -BeNullOrEmpty
        $plain = Get-PlaceSize -Place ('pikpak:PC-Mirror/Empty/' + $t.EncEnc1)
        $plain.Count | Should -Be 0
        $plain.Bytes | Should -Be 0
        $over = Get-PlaceSize -Place "private,remote='pikpak:PC-Mirror/Empty':Enc1"
        $over.Count | Should -Be 0
        $over.Bytes | Should -Be 0
        # and a place with files, both ways
        $docs = Get-PlaceSize -Place 'pikpak:PC-Mirror/C-Users/Docs'
        $docs.Count | Should -Be 5   # a.txt, Sub/b.txt, RCLONE_TEST, .pikpak-sync.json, cloud-only.txt
        (Get-PlaceSize -Place 'private:Enc1').Count | Should -Be 3   # e1.txt, RCLONE_TEST, .pikpak-encrypted.json
    }

    It 'rclone rmdirs --leave-root removes empty folders only (never a file, never the root); lsf -R --files-only sees files at any depth' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        # What step 8 relies on, against real rclone.
        $t = New-OldLayout
        $root = Join-Path $t.Cloud 'Keep'
        New-Item -ItemType Directory -Path (Join-Path $root 'empty\deeper') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $root 'full\sub') -Force | Out-Null
        Write-TestFile (Join-Path $root 'top.txt') 'top'
        Write-TestFile (Join-Path $root 'full\sub\deep.txt') 'deep'
        $r = Invoke-TestRclone @('lsf', '-R', '--files-only', 'pikpak:Keep')
        $r.ExitCode | Should -Be 0
        @($r.Output | Where-Object { $_ } | Sort-Object) | Should -Be @('full/sub/deep.txt', 'top.txt')
        (Invoke-TestRclone @('lsf', '-R', '--files-only', 'pikpak:Nope')).ExitCode | Should -Be 3
        $r = Invoke-TestRclone @('rmdirs', 'pikpak:Keep', '--leave-root')
        $r.ExitCode | Should -Be 0
        Test-Path -LiteralPath (Join-Path $root 'empty') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $root 'full\sub\deep.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $root 'top.txt') | Should -BeTrue
        # an all-empty tree: the root stays
        $only = Join-Path $t.Cloud 'OnlyEmpty'
        New-Item -ItemType Directory -Path (Join-Path $only 'a\b') -Force | Out-Null
        (Invoke-TestRclone @('rmdirs', 'pikpak:OnlyEmpty', '--leave-root')).ExitCode | Should -Be 0
        Test-Path -LiteralPath $only -PathType Container | Should -BeTrue
        @(Get-ChildItem -LiteralPath $only -Force) | Should -BeNullOrEmpty
    }

    It 'moves every folder to its tree place, verified, then the first sync resyncs without uploading again' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $t = New-OldLayout
        $docsBefore = @(Get-RemoteFiles 'pikpak:PC-Mirror/C-Users/Docs')
        $enc1Before = @(Get-RemoteFiles 'private:Enc1')
        $enc2Before = @(Get-RemoteFiles 'private:Enc2')
        $oldBefore = @(Get-RemoteFiles 'private:Old')
        $enc1Before | Should -Contain 'e1.txt'
        $enc2Before | Should -Contain 'e2.txt'

        Assert-ThrowawayConfig
        $m = Invoke-MirrorMigration -ConfigPath $t.CfgPath -Decisions @{ $t.EncOld = 'keep' } -Now (Get-Date) -LogFile $t.Log
        $m.Ok | Should -BeTrue -Because $m.Message
        @($m.Done | Sort-Object) | Should -Be @('Docs', 'private:Enc1', 'private:Enc2')
        @($m.Plan.Unconnected | ForEach-Object { $_.RawName }) | Should -Be @($t.EncOld)

        # Every folder at its tree place, with the same files.
        # (Docs' place now also holds Enc1, under its encrypted name: Enc1 is inside Docs on the PC)
        @(Get-RemoteFiles ('pikpak:PC-Mirror/' + $t.DocsPlace)) | Where-Object { -not $_.StartsWith($t.EncEnc1 + '/') } | Should -Be $docsBefore
        Test-Path -LiteralPath (Join-Path $t.Cloud ('PC-Mirror\' + $t.DocsPlace.Replace('/', '\') + '\' + $t.EncEnc1)) -PathType Container | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $t.Cloud ('PC-Mirror\' + $t.DPlace.Replace('/', '\') + '\' + $t.EncVault)) -PathType Container | Should -BeTrue
        # the encrypted ones readable through the new override remote (Enc2 renamed to its PC folder's name, Vault)
        Get-RemoteFiles $t.Enc1Over | Should -Be $enc1Before
        Get-RemoteFiles $t.Enc2Over | Should -Be $enc2Before
        $r = Invoke-TestRclone @('cat', ($t.Enc2Over + '/e2.txt'))
        ($r.Output -join '') | Should -BeExactly ('secret two ' + $script:Big)
        # the unconnected folder kept, under its encrypted name
        Test-Path -LiteralPath (Join-Path $t.Cloud ('PC-Mirror\_unconnected\' + $t.EncOld)) -PathType Container | Should -BeTrue
        Get-RemoteFiles $t.OldOver | Should -Be $oldBefore
        # nothing left at the old places; PC-Private stays as the key's home, holding only the folder-list backup
        Test-Path -LiteralPath (Join-Path $t.Cloud 'PC-Private') -PathType Container | Should -BeTrue
        $dirs = Invoke-TestRclone @('lsf', '--dirs-only', 'pikpak:PC-Private')
        $dirs.ExitCode | Should -Be 0
        @($dirs.Output | Where-Object { $_ }) | Should -BeNullOrEmpty
        $r = Invoke-TestRclone @('cat', ('private:' + $script:BackupEncryptedName))
        $r.ExitCode | Should -Be 0
        ($r.Output -join '') | Should -BeExactly '{"folders":["Enc1","Enc2"]}'
        $r = Invoke-TestRclone @('lsf', 'private:')
        $r.ExitCode | Should -Be 0
        @($r.Output | Where-Object { $_ }) | Should -Be @($script:BackupEncryptedName)
        # (under its encrypted name in the plain remote)
        @(Get-RemoteFiles 'pikpak:PC-Private') | Should -Be @($t.EncBackup)
        Get-RemoteFiles 'pikpak:PC-Mirror/C-Users' | Should -BeNullOrEmpty

        # The config: tree layout, the derived Remote, the old one kept in the .bak.
        $raw = Get-RawMirrorConfig -Path $t.CfgPath
        $raw.Layout | Should -BeExactly 'tree'
        @($raw.Pairs).Count | Should -Be 1
        $raw.Pairs[0].Remote | Should -BeExactly $t.DocsPlace
        $raw.Pairs[0].Id | Should -BeExactly $t.DocsId
        (Get-RawMirrorConfig -Path ($t.CfgPath + '.bak')).Pairs[0].Remote | Should -BeExactly 'C-Users/Docs'
        $state = Get-MirrorState -StateDir $t.StateDir
        $state.Migration | Should -BeNullOrEmpty
        foreach ($k in @('Docs', 'private:Enc1', 'private:Enc2')) { $state.Pairs[$k].ResyncPending | Should -BeTrue -Because $k }

        # The first sync on the tree layout.
        $cfg = Get-MirrorConfig -Path $t.CfgPath
        Assert-ThrowawayConfig
        $run = Invoke-MirrorRun -Config $cfg -Now (Get-Date)
        @($run.Errors) | Should -BeNullOrEmpty
        @($run.Skipped) | Should -BeNullOrEmpty
        @($run.Ran | Sort-Object) | Should -Be @('Docs', 'private:Enc1', 'private:Enc2')

        # Regions resynced: every bisync ran with --resync, and ResyncPending is cleared.
        $logs = @(Get-ChildItem -LiteralPath (Join-Path $t.StateDir 'logs') -Recurse -File -Filter '*bisync-*')
        $logs.Count | Should -Be 3
        foreach ($l in $logs) { [IO.File]::ReadAllText($l.FullName) | Should -Match 'Resync is copying files' -Because $l.Name }
        $state = Get-MirrorState -StateDir $t.StateDir
        foreach ($k in @('Docs', 'private:Enc1', 'private:Enc2')) {
            $state.Pairs[$k].ContainsKey('ResyncPending') | Should -BeFalse -Because $k
            $state.Pairs[$k].Seeded | Should -BeTrue -Because $k
        }

        # The file only PikPak had came down to the PC and is still in PikPak.
        [IO.File]::ReadAllText((Join-Path $t.Docs 'cloud-only.txt')) | Should -BeExactly 'cloud only'
        Get-RemoteFiles ('pikpak:PC-Mirror/' + $t.DocsPlace) | Should -Contain 'cloud-only.txt'

        # No re-upload: every file a bisync copied is an ID file, a folder marker, or the cloud-only download; the
        # bytes moved are far below one data file.
        $copied = @(Get-CopiedObjects -StateDir $t.StateDir)
        Write-Host ("copied by the first sync:`n  " + (@($copied | ForEach-Object { '{0} ({1} bytes, {2})' -f $_.Object, $_.Size, $_.Log }) -join "`n  "))
        $allowed = @('.pikpak-id', '.pikpak-sync.json', '.pikpak-encrypted.json', 'cloud-only.txt')
        foreach ($c in $copied) { (Split-Path $c.Object -Leaf) | Should -BeIn $allowed -Because $c.Object }
        @($copied | Where-Object { (Split-Path $_.Object -Leaf) -ceq 'cloud-only.txt' }).Count | Should -Be 1
        foreach ($n in @('a.txt', 'b.txt', 'e1.txt', 'e2.txt')) { @($copied | Where-Object { (Split-Path $_.Object -Leaf) -ceq $n }) | Should -BeNullOrEmpty }
        [long]$state.TransferredBytes | Should -BeGreaterThan 0
        [long]$state.TransferredBytes | Should -BeLessThan 65536

        # (Amendment D) every set-up folder's ID file holds its config Id, lower-cased, set up.
        foreach ($p in @(@($t.Docs, $t.DocsId, 'pair'), @($t.Enc1, $t.Enc1Id, 'private'), @($t.Vault, $t.Enc2Id, 'private'))) {
            $id = Read-DirectoryId -Path $p[0]
            $id | Should -Not -BeNullOrEmpty -Because $p[0]
            $id.Id | Should -BeExactly $p[1].ToLowerInvariant()
            $id.Set | Should -BeTrue -Because $p[0]
            $id.Kind | Should -BeExactly $p[2]
            [IO.File]::ReadAllText((Join-Path $p[0] '.pikpak-id')) | Should -BeExactly ('{"id":"' + $p[1].ToLowerInvariant() + '","kind":"' + $p[2] + '","set":true}')
        }
        # ... and went up with the folders (the encrypted ones under their encrypted names)
        (ConvertFrom-DirectoryIdText -Text ([IO.File]::ReadAllText((Join-Path $t.Cloud ('PC-Mirror\' + $t.DocsPlace.Replace('/', '\') + '\.pikpak-id'))))).Id |
            Should -BeExactly $t.DocsId.ToLowerInvariant()
        $r = Invoke-TestRclone @('cat', ($t.Enc2Over + '/.pikpak-id'))
        (ConvertFrom-DirectoryIdText -Text ($r.Output -join '')).Id | Should -BeExactly $t.Enc2Id.ToLowerInvariant()

        # the PC data files are untouched
        [IO.File]::ReadAllText((Join-Path $t.Docs 'a.txt')) | Should -BeExactly ('docs a ' + $script:Big)
        [IO.File]::ReadAllText((Join-Path $t.Enc1 'e1.txt')) | Should -BeExactly ('secret one ' + $script:Big)
        [IO.File]::ReadAllText((Join-Path $t.Vault 'e2.txt')) | Should -BeExactly ('secret two ' + $script:Big)
        # and the PC got no encrypted name, nor the kept unconnected folder
        @(Get-ChildItem -LiteralPath (Join-Path $t.Dir 'pc') -Recurse -Force |
            Where-Object { $_.Name -ceq $t.EncEnc1 -or $_.Name -ceq $t.EncVault -or $_.Name -ceq $t.EncOld -or $_.Name -ceq '_unconnected' }) | Should -BeNullOrEmpty
    }

    It 'an interrupted migration (the second move fails) continues on the next run without moving the first again' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $t = New-OldLayout
        $decisions = @{ $t.EncOld = 'keep' }
        Assert-ThrowawayConfig
        $pv = Invoke-MirrorMigration -ConfigPath $t.CfgPath -Decisions $decisions -Now (Get-Date) -LogFile $t.Log -Preview
        $pv.Ok | Should -BeTrue -Because $pv.Message
        $moves = @($pv.Plan.Moves)
        $moves.Count | Should -Be 3
        $first = $moves[0]
        $second = $moves[1]
        $enc1Before = @(Get-RemoteFiles 'private:Enc1')

        # Only the second moveto fails (as if PikPak broke off there); every other call is real rclone.
        $script:FailMove = $true
        $script:FailFrom = [string]$second.From
        Mock Invoke-RcloneOutput -ParameterFilter { $script:FailMove -and $Arguments[0] -ceq 'moveto' -and $Arguments[1] -ceq $script:FailFrom } -MockWith {
            [pscustomobject]@{ ExitCode = 1; Output = @() }
        }
        $r1 = Invoke-MirrorMigration -ConfigPath $t.CfgPath -Decisions $decisions -Now (Get-Date) -LogFile $t.Log
        $r1.Ok | Should -BeFalse
        $r1.Message | Should -BeLike ('Moving {0} *failed*' -f $second.Name)
        @($r1.Done) | Should -Be @([string]$first.StateKey)
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -ceq 'moveto' -and $Arguments[1] -ceq $script:FailFrom }
        # the first folder moved, the second where it was, nothing switched
        Get-RemoteFiles ([string]$first.ToMeasure) | Should -Not -BeNullOrEmpty
        Get-RemoteFiles ([string]$first.FromMeasure) | Should -BeNullOrEmpty
        Get-RemoteFiles ([string]$second.FromMeasure) | Should -Not -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $t.Cloud 'PC-Private') | Should -BeTrue
        (Get-RawMirrorConfig -Path $t.CfgPath).ContainsKey('Layout') | Should -BeFalse
        $st = Get-MirrorState -StateDir $t.StateDir
        @($st.Migration.Done) | Should -Be @([string]$first.StateKey)

        # The next run: the rest is moved; the first is not touched again.
        $script:FailMove = $false
        $log2 = Join-Path $t.Dir 'migration-2.log'
        Assert-ThrowawayConfig
        $r2 = Invoke-MirrorMigration -ConfigPath $t.CfgPath -Decisions $decisions -Now (Get-Date) -LogFile $log2
        $r2.Ok | Should -BeTrue -Because $r2.Message
        @($r2.Done | Sort-Object) | Should -Be @('Docs', 'private:Enc1', 'private:Enc2')
        $movetos = @([IO.File]::ReadAllLines($log2) | Where-Object { $_ -match ' migration: moveto ' })
        Write-Host ("moves of the second run:`n  " + ($movetos -join "`n  "))
        @($movetos | Where-Object { $_.Contains(' ' + [string]$first.From + ' -> ') }) | Should -BeNullOrEmpty
        @($movetos | Where-Object { $_.Contains(' ' + [string]$second.From + ' -> ') -and $_.EndsWith('exit code 0') }).Count | Should -Be 1
        $movetos.Count | Should -Be 3   # the second, the third and the kept unconnected folder

        # Everything at its tree place, with the same files.
        Get-RemoteFiles ('pikpak:PC-Mirror/' + $t.DocsPlace) | Should -Contain 'cloud-only.txt'
        Get-RemoteFiles $t.Enc1Over | Should -Be $enc1Before
        Get-RemoteFiles $t.Enc2Over | Should -Contain 'e2.txt'
        Get-RemoteFiles $t.OldOver | Should -Contain 'o.txt'
        Test-Path -LiteralPath (Join-Path $t.Cloud 'PC-Private') -PathType Container | Should -BeTrue
        (Invoke-TestRclone @('lsf', '--dirs-only', 'pikpak:PC-Private')).Output | Where-Object { $_ } | Should -BeNullOrEmpty
        $r = Invoke-TestRclone @('lsf', 'private:')
        @($r.Output | Where-Object { $_ }) | Should -Be @($script:BackupEncryptedName)
        (Get-RawMirrorConfig -Path $t.CfgPath).Layout | Should -BeExactly 'tree'
        (Get-MirrorState -StateDir $t.StateDir).Migration | Should -BeNullOrEmpty
    }
}
