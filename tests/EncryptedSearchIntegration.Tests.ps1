# Real rclone: Find-RemoteEncryptedFolders finds encrypted folders at their tree places in PikPak (here a local
# alias), decrypted, and Get-RawTreePath spells a configured folder's place the way the search finds it.
# rclone reads a throwaway config in $TestDrive ($env:RCLONE_CONFIG, restored in AfterAll): 'pikpak' is an alias of
# $TestDrive\cloud and 'private' a crypt over pikpak:PC-Private. The user's own rclone config is never read.

BeforeDiscovery {
    $script:NoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

Describe 'EncryptedSearchIntegration: encrypted folders at tree places with real rclone' -Skip:$script:NoRclone {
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
            $dir = Split-Path -Parent $Path
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
        }

        function New-MarkerText {
            param([string]$Id, [string]$Name, [string]$LastPath)
            (@{ app = 'pikpak-mirror'; version = 1; id = $Id; kind = 'encrypted'; name = $Name; lastPath = $LastPath } | ConvertTo-Json -Compress)
        }

        $script:TreeCryptCache = $null

        # The throwaway remotes.
        $script:Cloud = Join-Path $TestDrive 'cloud'
        New-Item -ItemType Directory -Path $script:Cloud -Force | Out-Null
        $r = Invoke-TestRclone @('config', 'create', 'pikpak', 'alias', ('remote=' + $script:Cloud), '--non-interactive')
        $r.ExitCode | Should -Be 0
        $r = Invoke-TestRclone @('config', 'create', 'private', 'crypt', 'remote=pikpak:PC-Private',
            'filename_encryption=standard', 'directory_name_encryption=true', 'password=testpw', 'password2=testsalt',
            '--obscure', '--non-interactive')
        $r.ExitCode | Should -Be 0
        $r = Invoke-TestRclone @('listremotes')
        @($r.Output | Where-Object { $_ } | Sort-Object) | Should -Be @('pikpak:', 'private:')

        # The local sources.
        $script:LockedId = '0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d'
        $script:VnId = '1b2c3d4e-5f6a-4b7c-8d9e-0f1a2b3c4d5e'
        $script:Vn = 'Nh' + [char]0x1EA1 + 'c'
        $src = Join-Path $TestDrive 'src'
        $locked = Join-Path $src 'Locked'
        Write-TestFile (Join-Path $locked '.pikpak-encrypted.json') (New-MarkerText $script:LockedId 'Label1' 'D:\Parent\Locked')
        Write-TestFile (Join-Path $locked 'a.txt') 'secret a'
        Write-TestFile (Join-Path $locked 'Inner\.pikpak-encrypted.json') (New-MarkerText '2c3d4e5f-6a7b-4c8d-9e0f-1a2b3c4d5e6f' 'Label3' 'D:\Parent\Locked\Inner')
        $kept = Join-Path $src 'Kept'
        Write-TestFile (Join-Path $kept 'k.txt') 'kept'
        $vn = Join-Path $src $script:Vn
        Write-TestFile (Join-Path $vn '.pikpak-encrypted.json') (New-MarkerText $script:VnId 'Label2' ('D:\Parent\' + $script:Vn))
        Write-TestFile (Join-Path $vn 'v.txt') 'vn'
        $plain = Join-Path $src 'Plain'
        Write-TestFile (Join-Path $plain '.pikpak-sync.json') '{"app":"pikpak-mirror","version":1,"id":"3d4e5f6a-7b8c-4d9e-8f0a-1b2c3d4e5f6a","kind":"synced"}'

        # Into the cloud, at their tree places.
        $parentCrypt = "private,remote='pikpak:PC-Mirror/D/Parent':"
        $r = Invoke-TestRclone @('copy', $locked, ($parentCrypt + 'Locked'))
        $r.ExitCode | Should -Be 0
        $r = Invoke-TestRclone @('copy', $kept, "private,remote='pikpak:PC-Mirror/_unconnected':Kept")
        $r.ExitCode | Should -Be 0
        $r = Invoke-TestRclone @('copy', $vn, ($parentCrypt + $script:Vn))
        $r.ExitCode | Should -Be 0
        $r = Invoke-TestRclone @('copy', $plain, 'pikpak:PC-Mirror/D/Plain')
        $r.ExitCode | Should -Be 0

        $script:Cfg = @{ Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; StateDir = (Join-Path $TestDrive 'state') }
        Assert-ThrowawayConfig
        $script:Found = @(Find-RemoteEncryptedFolders -Config $script:Cfg)
    }

    AfterAll {
        $script:TreeCryptCache = $null
        Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
        if ($script:SavedEnv) {
            foreach ($k in @($script:SavedEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedEnv[$k] }
        }
    }

    It 'finds the encrypted folders at tree places and in _unconnected, decrypted, with their IDs' {
        @($script:Found | ForEach-Object { $_.Leaf } | Sort-Object) | Should -Be (@('Kept', 'Locked', $script:Vn) | Sort-Object)
        $script:Found[-1].Leaf | Should -Be 'Kept'      # '_unconnected/...' sorts after 'D/...' (ordinal)
        ($script:Found | Where-Object Leaf -eq 'Locked').Id | Should -BeExactly $script:LockedId
        ($script:Found | Where-Object Leaf -eq 'Kept').Unconnected | Should -BeTrue
    }

    It 'keeps a non-ASCII folder name intact, with its tree place and flags' {
        $v = @($script:Found | Where-Object { $_.Leaf -ceq $script:Vn })
        $v.Count | Should -Be 1
        $v[0].Id | Should -BeExactly $script:VnId
        ($v[0].Parts -join '/') | Should -BeExactly ('D/Parent/' + $script:Vn)
        $v[0].Flags | Should -BeExactly '01'
        $v[0].RawPath | Should -Not -Match ([regex]::Escape($script:Vn))
        $v[0].Unconnected | Should -BeFalse
    }

    It 'reports the marker name and last path, and no ID for a folder without a marker' {
        $l = $script:Found | Where-Object Leaf -eq 'Locked'
        $l.Label | Should -BeExactly 'Label1'
        $l.LastPath | Should -BeExactly 'D:\Parent\Locked'
        $k = $script:Found | Where-Object Leaf -eq 'Kept'
        $k.Id | Should -BeNullOrEmpty
        $k.RawPath | Should -BeLike '_unconnected/*'
        $script:Found.Count | Should -Be 3      # Inner (nested) and the plain folder are not listed
    }

    It 'Get-RawTreePath of the configured folder equals the raw path the search found' {
        $cfg = @{} + $script:Cfg; $cfg.Pairs = @(); $cfg.PrivatePaths = @(@{ Name = 'L'; Path = 'D:\Parent\Locked' })
        Assert-ThrowawayConfig
        Get-RawTreePath -Config $cfg -Path 'D:\Parent\Locked' |
            Should -BeExactly (($script:Found | Where-Object Leaf -eq 'Locked').RawPath)
    }

    It 'never logs a decrypted name' {
        $logDir = Join-Path $script:Cfg.StateDir 'logs'
        $text = ''
        if (Test-Path -LiteralPath $logDir) {
            $text = (Get-ChildItem -LiteralPath $logDir -File | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join ''
        }
        $text | Should -Not -Match 'Locked|Kept|Inner|Label'
        $text.Contains($script:Vn) | Should -BeFalse
    }
}
