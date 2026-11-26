# End-to-end: Stop and Start with REAL rclone, against local folders only (Part 4b).
# rclone reads a throwaway config in $TestDrive ($env:RCLONE_CONFIG, restored in AfterAll): 'pikpak' is an alias of
# <root>\cloud and 'private' a crypt over pikpak:PC-Private. The user's own rclone config is never read.
#
# The tree under <root>\pc: Top (pair) > Kept (pair, nested same kind) and Top > Lock (encrypted);
# Safe (encrypted) > Open (pair). Run 1 syncs all; run 2 has Kept, Lock and Open stopped (own flags, as folders.stop
# sets them): nothing of theirs moves either way; run 3 after Start merges (resync), deleting nothing.

BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

Describe 'StopStartIntegration: stopped folders with real rclone' -Skip:$script:NoRclone {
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

        function Get-FileNames {
            param([string]$Dir)
            @(Get-ChildItem -LiteralPath $Dir -File -Force | ForEach-Object { $_.Name } | Sort-Object)
        }

        function Set-TestStopped {
            # Sets (or clears) the entry's own Stopped flag, as folders.stop / folders.start do (D1).
            param([string]$Name, [bool]$Private, [bool]$Stopped)
            $list = if ($Private) { $script:Cfg.PrivatePaths } else { $script:Cfg.Pairs }
            $e = @($list | Where-Object { $_.Name -eq $Name })[0]
            if ($Stopped) { $e['Stopped'] = $true } elseif ($e.ContainsKey('Stopped')) { $e.Remove('Stopped') }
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
        # Without 8.3 names ShortPath is the long path itself: the suite is skipped (see the Its) instead of failing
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

        # The tree: Top (plain) > Kept (plain) and Top > Lock (encrypted); Safe (encrypted) > Open (plain).
        $script:Pc = Join-Path $script:Root 'pc'
        $script:Top = Join-Path $script:Pc 'Top'
        $script:Kept = Join-Path $script:Top 'Kept'
        $script:Lock = Join-Path $script:Top 'Lock'
        $script:Safe = Join-Path $script:Pc 'Safe'
        $script:Open = Join-Path $script:Safe 'Open'
        foreach ($d in @($script:Kept, $script:Lock, $script:Open)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        Write-TestFile (Join-Path $script:Top 't.txt') 'top'
        Write-TestFile (Join-Path $script:Kept 'k-old.txt') 'kept old'
        Write-TestFile (Join-Path $script:Lock 'l.txt') 'lock'
        Write-TestFile (Join-Path $script:Safe 's.txt') 'safe'
        Write-TestFile (Join-Path $script:Open 'o-old.txt') 'open old'

        $global = Join-Path $TestDrive 'filters.txt'
        [IO.File]::WriteAllLines($global, [string[]]@('# global', '- Thumbs.db'), (New-Object Text.UTF8Encoding $false))
        $script:Cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            LocalHolding = (Join-Path $TestDrive 'holding'); StateDir = (Join-Path $TestDrive 'state')
            GlobalFiltersFile = $global
            HoldingDays = 30; MaxDeletePercent = 50; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
            StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'; Layout = 'tree'
            Pairs = @(
                @{ Name = 'Top'; Local = $script:Top; Remote = (Get-PlainPlace -Path $script:Top); Priority = 1 },
                @{ Name = 'Kept'; Local = $script:Kept; Remote = (Get-PlainPlace -Path $script:Kept); Priority = 2 },
                @{ Name = 'Open'; Local = $script:Open; Remote = (Get-PlainPlace -Path $script:Open); Priority = 3 }
            )
            PrivatePaths = @(
                @{ Path = $script:Lock; Name = 'Lock' },
                @{ Path = $script:Safe; Name = 'Safe' }
            )
        }
        @(Test-MirrorConfig -Config $script:Cfg) | Should -BeNullOrEmpty
        # Confirm the encrypted folders the way the app does (Confirm-PrivatePaths -> Save-PrivateConfirmation).
        Save-PrivateConfirmation -Config $script:Cfg | Should -BeTrue

        # Where things land in PikPak (the alias root).
        $mirror = Join-Path $script:Cloud 'PC-Mirror'
        $script:TopPlace = Join-Path $mirror ((Get-PlainPlace -Path $script:Top).Replace('/', '\'))
        $script:KeptPlace = Join-Path $script:TopPlace 'Kept'
        $script:EncLock = Get-EncName 'Lock'
        $script:LockPlace = Join-Path $script:TopPlace $script:EncLock
        $script:SafePlace = Join-Path (Join-Path $mirror ((Get-PlainPlace -Path $script:Pc).Replace('/', '\'))) (Get-EncName 'Safe')
        $script:OpenPlace = Join-Path $script:SafePlace 'Open'
        $script:Now = Get-Date
    }

    AfterAll {
        $script:TreeCryptCache = $null
        Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
        if ($script:SavedEnv) {
            foreach ($k in @($script:SavedEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedEnv[$k] }
        }
    }

    It 'run 1 syncs everything' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        Assert-ThrowawayConfig
        $r = Invoke-MirrorRun -Config $script:Cfg -Now $script:Now
        @($r.Errors) | Should -BeNullOrEmpty
        @($r.Ran | Sort-Object) | Should -Be @('Open', 'private:Lock', 'private:Safe', 'Top')

        [IO.File]::ReadAllText((Join-Path $script:TopPlace 't.txt')) | Should -BeExactly 'top'
        [IO.File]::ReadAllText((Join-Path $script:KeptPlace 'k-old.txt')) | Should -BeExactly 'kept old'
        [IO.File]::ReadAllText((Join-Path $script:OpenPlace 'o-old.txt')) | Should -BeExactly 'open old'
        Test-Path -LiteralPath (Join-Path $script:LockPlace (Get-EncName 'l.txt')) -PathType Leaf | Should -BeTrue
        $script:LockNamesAfterRun1 = Get-FileNames $script:LockPlace
    }

    It 'run 2: stopped folders are neither uploaded, downloaded nor deleted on either side; the parent still syncs' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        # Stop as folders.stop does (D1): own flags on Kept, Lock and Open.
        Set-TestStopped -Name 'Kept' -Private $false -Stopped $true
        Set-TestStopped -Name 'Lock' -Private $true -Stopped $true
        Set-TestStopped -Name 'Open' -Private $false -Stopped $true
        @(Test-MirrorConfig -Config $script:Cfg) | Should -BeNullOrEmpty

        # PC: new files everywhere, two deletions in stopped folders.
        Write-TestFile (Join-Path $script:Kept 'k-new.txt') 'kept new'
        Write-TestFile (Join-Path $script:Lock 'l-new.txt') 'lock new'
        Write-TestFile (Join-Path $script:Open 'o-new.txt') 'open new'
        Write-TestFile (Join-Path $script:Top 't2.txt') 'top two'
        Remove-Item -LiteralPath (Join-Path $script:Kept 'k-old.txt') -Force
        Remove-Item -LiteralPath (Join-Path $script:Open 'o-old.txt') -Force
        # Cloud: new files in the stopped folders' places.
        Write-TestFile (Join-Path $script:KeptPlace 'k-cloud.txt') 'kept cloud'
        Write-TestFile (Join-Path $script:OpenPlace 'o-cloud.txt') 'open cloud'

        Assert-ThrowawayConfig
        $r = Invoke-MirrorRun -Config $script:Cfg -Now $script:Now
        @($r.Errors) | Should -BeNullOrEmpty
        @($r.Ran) | Should -Contain 'Top'
        @($r.Ran) | Should -Not -Contain 'Open'
        @($r.Ran) | Should -Not -Contain 'private:Lock'
        @($r.Ran) | Should -Not -Contain 'Kept'

        # cloud: the parent synced, the stopped folders did not move
        [IO.File]::ReadAllText((Join-Path $script:TopPlace 't2.txt')) | Should -BeExactly 'top two'
        $kept = Get-FileNames $script:KeptPlace
        $kept | Should -Contain 'k-old.txt'
        $kept | Should -Not -Contain 'k-new.txt'
        $open = Get-FileNames $script:OpenPlace
        $open | Should -Contain 'o-old.txt'
        $open | Should -Not -Contain 'o-new.txt'
        Get-FileNames $script:LockPlace | Should -Be $script:LockNamesAfterRun1
        # PC: nothing came down, nothing was deleted
        Test-Path -LiteralPath (Join-Path $script:Kept 'k-cloud.txt') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Open 'o-cloud.txt') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Kept 'k-new.txt') -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Lock 'l-new.txt') -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Open 'o-new.txt') -PathType Leaf | Should -BeTrue
    }

    It 'run 3 after Start: the first sync merges and deletes nothing' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        # Start as folders.start does (D2): ResyncPending for the started region roots, then the flags go.
        $state = Get-MirrorState -StateDir $script:Cfg.StateDir
        foreach ($k in 'private:Lock', 'Open') {
            $state.Pairs[$k] | Should -Not -BeNullOrEmpty
            $state.Pairs[$k]['ResyncPending'] = $true
        }
        Save-MirrorState -StateDir $script:Cfg.StateDir -State $state
        Set-TestStopped -Name 'Kept' -Private $false -Stopped $false
        Set-TestStopped -Name 'Lock' -Private $true -Stopped $false
        Set-TestStopped -Name 'Open' -Private $false -Stopped $false

        Assert-ThrowawayConfig
        $r = Invoke-MirrorRun -Config $script:Cfg -Now $script:Now
        @($r.Errors) | Should -BeNullOrEmpty
        @($r.Ran | Sort-Object) | Should -Be @('Open', 'private:Lock', 'private:Safe', 'Top')

        # cloud: both sides' files
        $kept = Get-FileNames $script:KeptPlace
        $kept | Should -Contain 'k-new.txt'
        $kept | Should -Contain 'k-old.txt'
        $open = Get-FileNames $script:OpenPlace
        $open | Should -Contain 'o-new.txt'
        $open | Should -Contain 'o-old.txt'
        Get-FileNames $script:LockPlace | Should -Contain (Get-EncName 'l-new.txt')
        # PC: the files deleted while stopped came back, the cloud-only ones came down
        [IO.File]::ReadAllText((Join-Path $script:Kept 'k-old.txt')) | Should -BeExactly 'kept old'
        [IO.File]::ReadAllText((Join-Path $script:Kept 'k-cloud.txt')) | Should -BeExactly 'kept cloud'
        [IO.File]::ReadAllText((Join-Path $script:Open 'o-old.txt')) | Should -BeExactly 'open old'
        [IO.File]::ReadAllText((Join-Path $script:Open 'o-cloud.txt')) | Should -BeExactly 'open cloud'
        # and ResyncPending was cleared by the successful bisync
        $after = Get-MirrorState -StateDir $script:Cfg.StateDir
        foreach ($k in 'private:Lock', 'Open') { [bool]$after.Pairs[$k]['ResyncPending'] | Should -BeFalse }
    }

    It 'the encrypted sessions are named as Get-FolderSessionName says, and no listing file suffix is longer than 14' {
        if ($script:SkipReason) { Set-ItResult -Skipped -Because $script:SkipReason; return }
        $wd = Join-Path $script:Cfg.StateDir 'bisync'
        $names = @(Get-ChildItem -LiteralPath $wd -File -Force | ForEach-Object { $_.Name })
        foreach ($n in 'Lock', 'Safe') {
            $f = @(Get-SyncFolders -Config $script:Cfg | Where-Object { $_.Kind -eq 'private' -and $_.Name -eq $n })[0]
            $names | Should -Contain ((Get-FolderSessionName -Config $script:Cfg -Folder $f) + '.path1.lst')
        }
        foreach ($n in $names) {
            $m = [regex]::Match($n, '\.(path[12]\.lst(-[a-z]+)*|lck|[a-z0-9]+\.que)$')
            $m.Success | Should -BeTrue -Because $n
            $m.Value.Length | Should -BeLessOrEqual 14 -Because $n
        }
    }
}
