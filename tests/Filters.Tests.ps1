BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
}

Describe 'ConvertTo-RcloneFilterPath' {
    It 'escapes glob metacharacters' {
        ConvertTo-RcloneFilterPath -RelativePath '[2024] trip\a*b' | Should -Be '/\[2024\] trip/a\*b'
    }

    It 'escapes braces and question marks' {
        ConvertTo-RcloneFilterPath -RelativePath 'x{1}\y?' | Should -Be '/x\{1\}/y\?'
    }

    It 'keeps unicode and parentheses' {
        $rel = "Nh$([char]0x1EA1)c\New folder (3)"
        ConvertTo-RcloneFilterPath -RelativePath $rel | Should -Be "/Nh$([char]0x1EA1)c/New folder (3)"
    }
}

Describe 'New-RegionFilterRules' {
    BeforeEach {
        $script:globalFile = Join-Path $TestDrive 'filters.txt'
        Set-Content -LiteralPath $script:globalFile -Value @('# comment', '', '- *.tmp', '   ', '- Thumbs.db') -Encoding UTF8
    }

    It 'is just the global rules for a region without excludes' {
        $region = @{ Kind = 'pair'; Excludes = @() }
        @(New-RegionFilterRules -Region $region -GlobalRulesPath $script:globalFile) | Should -Be @('- *.tmp', '- Thumbs.db')
    }

    It 'plain region excludes an encrypted child on both sides, before global rules' {
        $region = @{ Kind = 'pair'; Excludes = @(@{ PcRel = 'x\[E]'; EncLeaf = 'enc-E' }) }
        @(New-RegionFilterRules -Region $region -GlobalRulesPath $script:globalFile) |
            Should -Be @('- /x/\[E\]/**', '- /x/enc-E/**', '- *.tmp', '- Thumbs.db')
    }

    It 'encrypted region excludes a plain child by its PC path only' {
        $region = @{ Kind = 'private'; Excludes = @(@{ PcRel = 'B'; EncLeaf = $null }) }
        @(New-RegionFilterRules -Region $region -GlobalRulesPath $script:globalFile)[0..1] | Should -Be @('- /B/**', '- *.tmp')
    }

    It 'excludes a top-level encrypted child by its encrypted leaf at the region root' {
        $region = @{ Kind = 'pair'; Excludes = @(@{ PcRel = 'Vault'; EncLeaf = 'encV' }) }
        @(New-RegionFilterRules -Region $region -GlobalRulesPath $script:globalFile) |
            Should -Be @('- /Vault/**', '- /encV/**', '- *.tmp', '- Thumbs.db')
    }

    It 'puts every exclude, in order, before the global rules, even before a global include' {
        Set-Content -LiteralPath $script:globalFile -Value @('+ *.jpg', '- *.tmp') -Encoding UTF8
        $region = @{ Kind = 'pair'; Excludes = @(@{ PcRel = 'A'; EncLeaf = $null }, @{ PcRel = 'B\C'; EncLeaf = 'encC' }) }
        @(New-RegionFilterRules -Region $region -GlobalRulesPath $script:globalFile) |
            Should -Be @('- /A/**', '- /B/C/**', '- /B/encC/**', '+ *.jpg', '- *.tmp')
    }

    It 'escapes glob characters in the PC path (and in the path of the encrypted leaf)' {
        $region = @{ Kind = 'pair'; Excludes = @(@{ PcRel = '[Vault]\a*b'; EncLeaf = 'enc' }) }
        $rules = @(New-RegionFilterRules -Region $region -GlobalRulesPath $script:globalFile)
        $rules[0] | Should -Be '- /\[Vault\]/a\*b/**'
        $rules[1] | Should -Be '- /\[Vault\]/enc/**'
    }

    It 'throws crypt-names-failed (never a partial rule set) when the region has a CryptError' {
        $region = @{ Kind = 'pair'; CryptError = 'crypt-names-failed: boom'; Excludes = @(@{ PcRel = 'x'; EncLeaf = $null; Encrypted = $false }) }
        { New-RegionFilterRules -Region $region -GlobalRulesPath $script:globalFile } | Should -Throw 'crypt-names-failed: boom'
    }

    It 'throws crypt-names-failed when a plain region excludes an encrypted entry with no encrypted name' {
        $region = @{ Kind = 'pair'; CryptError = $null; Excludes = @(@{ PcRel = 'Secret'; EncLeaf = $null; Encrypted = $true }) }
        { New-RegionFilterRules -Region $region -GlobalRulesPath $script:globalFile } | Should -Throw 'crypt-names-failed*Secret*'
    }

    It 'an encrypted region needs no encrypted name for an excluded encrypted entry' {
        $region = @{ Kind = 'private'; CryptError = $null; Excludes = @(@{ PcRel = 'In'; EncLeaf = $null; Encrypted = $true }) }
        @(New-RegionFilterRules -Region $region -GlobalRulesPath $script:globalFile)[0] | Should -Be '- /In/**'
    }

    It 'keeps the <Layout> parent filter identical when a stopped child starts as owned' -ForEach @(
        @{ Layout = 'plain'; ParentEncrypted = $false; ChildEncrypted = $false; Excludes = @('- /Child/**') }
        @{ Layout = 'encrypted'; ParentEncrypted = $true; ChildEncrypted = $true; Excludes = @('- /Child/**') }
        @{ Layout = 'EncLeaf'; ParentEncrypted = $false; ChildEncrypted = $true; Excludes = @('- /Child/**', '- /enc-Child/**') }
    ) {
        $script:TreeCryptCache = @{}
        Mock Invoke-RcloneOutput {
            $separator = [array]::IndexOf($Arguments, '--')
            $names = @($Arguments | Select-Object -Skip ($separator + 1))
            [pscustomobject]@{ ExitCode = 0; Output = @($names | ForEach-Object { "$_ `t enc-$_" }) }
        }
        $cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            Pairs = @(); PrivatePaths = @()
        }
        if ($ParentEncrypted) {
            $cfg.PrivatePaths += @{ Name = 'Parent'; Path = 'D:\Parent' }
        } else {
            $cfg.Pairs += @{ Name = 'Parent'; Local = 'D:\Parent'; Priority = 1 }
        }
        if ($ChildEncrypted) {
            $child = @{ Name = 'Child'; Path = 'D:\Parent\Child'; Stopped = $true }
            $cfg.PrivatePaths += $child
        } else {
            $child = @{ Name = 'Child'; Local = 'D:\Parent\Child'; Priority = 1; Stopped = $true }
            $cfg.Pairs += $child
        }

        $before = Get-SyncRegions -Config $cfg | Where-Object Name -eq 'Parent'
        $beforeRules = @(New-RegionFilterRules -Region $before -GlobalRulesPath $script:globalFile)
        ($beforeRules -join "`n") | Should -BeExactly (($Excludes + @('- *.tmp', '- Thumbs.db')) -join "`n")

        $child.Stopped = $false
        $child.OwnRegion = $true
        $after = Get-SyncRegions -Config $cfg | Where-Object Name -eq 'Parent'
        $afterRules = @(New-RegionFilterRules -Region $after -GlobalRulesPath $script:globalFile)
        ($afterRules -join "`n") | Should -BeExactly ($beforeRules -join "`n")
    }

    It 'no longer has New-PairFilterRules' {
        Get-Command New-PairFilterRules -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
}

Describe 'Get-TextHash' {
    It 'is deterministic and matches SHA256 of the lines joined with LF' {
        $sha = [Security.Cryptography.SHA256]::Create()
        $expected = (($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("a`nb")) | ForEach-Object { $_.ToString('x2') }) -join '')
        Get-TextHash -Lines @('a', 'b') | Should -Be $expected
        Get-TextHash -Lines @('a', 'b') | Should -Be (Get-TextHash -Lines @('a', 'b'))
    }

    It 'differs when lines differ' {
        Get-TextHash -Lines @('a', 'b') | Should -Not -Be (Get-TextHash -Lines @('a', 'c'))
    }
}

Describe 'M2: the global filter rules never exclude the ID files' {
    BeforeAll {
        function ConvertTo-TestGlobRegex {
            # An rclone filter glob as a regex over a slash path (case-insensitive, as bisync runs with --ignore-case):
            # a leading / anchors at the folder root, else the pattern matches the end of the path at any depth.
            param([string]$Glob)
            $anchored = $Glob.StartsWith('/')
            $g = $Glob.TrimStart('/')
            $sb = New-Object System.Text.StringBuilder
            $i = 0
            while ($i -lt $g.Length) {
                $c = $g[$i]
                if ($c -eq '\' -and $i + 1 -lt $g.Length) { [void]$sb.Append([regex]::Escape([string]$g[$i + 1])); $i += 2; continue }
                if ($c -eq '*') {
                    if ($i + 1 -lt $g.Length -and $g[$i + 1] -eq '*') { [void]$sb.Append('.*'); $i += 2; continue }
                    [void]$sb.Append('[^/]*'); $i++; continue
                }
                if ($c -eq '?') { [void]$sb.Append('[^/]'); $i++; continue }
                if ($c -eq '{') { [void]$sb.Append('(?:'); $i++; continue }
                if ($c -eq '}') { [void]$sb.Append(')'); $i++; continue }
                if ($c -eq ',') { [void]$sb.Append('|'); $i++; continue }
                if ($c -eq '[') { $j = $g.IndexOf(']', $i); [void]$sb.Append($g.Substring($i, $j - $i + 1)); $i = $j + 1; continue }
                [void]$sb.Append([regex]::Escape([string]$c)); $i++
            }
            $head = '(^|/)'
            if ($anchored) { $head = '^' }
            '(?i)' + $head + $sb.ToString() + '$'
        }
        $script:shipped = (Resolve-Path (Join-Path $PSScriptRoot '..\config\filters.txt')).ProviderPath
    }

    It 'the converter itself catches an exclude that would hit an ID file' {
        '.pikpak-sync.json' | Should -Match (ConvertTo-TestGlobRegex '.pikpak-*')
        'a/b/.pikpak-encrypted.json' | Should -Match (ConvertTo-TestGlobRegex '*.json')
        '.pikpak-sync.json' | Should -Not -Match (ConvertTo-TestGlobRegex '*.tmp')
    }

    It 'no exclude rule of config\filters.txt matches .pikpak-sync.json or .pikpak-encrypted.json' {
        $rules = @(Get-GlobalFilterRules -GlobalRulesPath $script:shipped)
        $rules.Count | Should -BeGreaterThan 0
        foreach ($rule in $rules) {
            if (-not $rule.StartsWith('- ')) { continue }
            $rx = ConvertTo-TestGlobRegex $rule.Substring(2).Trim()
            foreach ($name in '.pikpak-sync.json', '.pikpak-encrypted.json') {
                foreach ($path in $name, ('Sub/' + $name), ('a/b/' + $name)) {
                    $path | Should -Not -Match $rx -Because ("rule '{0}' must not exclude {1}" -f $rule, $path)
                }
            }
        }
    }

    It 'no exclude rule of config\filters.txt matches the folder list backup files' {
        $rules = @(Get-GlobalFilterRules -GlobalRulesPath $script:shipped)
        foreach ($rule in $rules) {
            if (-not $rule.StartsWith('- ')) { continue }
            $rx = ConvertTo-TestGlobRegex $rule.Substring(2).Trim()
            foreach ($name in '.pikpak-sync-backup.json', '.pikpak-sync-encrypted.json') {
                foreach ($path in $name, ('Sub/' + $name)) {
                    $path | Should -Not -Match $rx -Because ("rule '{0}' must not exclude {1}" -f $rule, $path)
                }
            }
        }
    }
}
