Describe 'Resolve-TargetRegion' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        $script:TargetRoot = Join-Path $TestDrive 'Top'
        $script:TargetConfig = @{
            Layout = 'tree'; Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            Pairs = @(
                @{ Name = 'Top'; Local = $script:TargetRoot; Priority = 1 }
                @{ Name = 'Kept'; Local = (Join-Path $script:TargetRoot 'Kept'); Priority = 2 }
                @{ Name = 'Open'; Local = (Join-Path $script:TargetRoot 'Lock\Open'); Priority = 3 }
                @{ Name = 'Stopped parent'; Local = (Join-Path $script:TargetRoot 'Off'); Priority = 4; Stopped = $true }
                @{ Name = 'Stopped child'; Local = (Join-Path $script:TargetRoot 'Off\Inner'); Priority = 5; Stopped = $true }
                @{ Name = 'Paused parent'; Local = (Join-Path $script:TargetRoot 'Lazy'); Priority = 6; Paused = $true }
                @{ Name = 'Paused descendant'; Local = (Join-Path $script:TargetRoot 'Lazy\Inner'); Priority = 7 }
            )
            PrivatePaths = @(@{ Name = 'Lock'; Path = (Join-Path $script:TargetRoot 'Lock') })
        }
        foreach ($entry in $script:TargetConfig.Pairs) { $entry.Remote = Get-PlainPlace -Path $entry.Local }
        foreach ($rel in 'Kept\sub', 'plain\deep', 'Lock\x', 'Lock\Open\x', 'Off\Inner\x', 'Lazy\Inner\x') {
            $null = New-Item -ItemType Directory -Path (Join-Path $script:TargetRoot $rel) -Force
        }
    }

    BeforeEach {
        $script:TreeCryptCache = @{}
        Mock Invoke-RcloneOutput {
            $i = [array]::IndexOf($Arguments, '--')
            $names = @($Arguments | Select-Object -Skip ($i + 1))
            [pscustomobject]@{ ExitCode = 0; Output = @($names | ForEach-Object { "$_ `t enc-$_" }) }
        }
    }
    AfterEach { $script:TreeCryptCache = $null }

    It 'resolves <Case> to <Key>' -TestCases @(
        @{ Case = 'a set-up region root'; Rel = ''; Key = 'Top'; Name = 'Top'; Private = $false; PartOf = $null }
        @{ Case = 'a same-kind nested entry'; Rel = 'Kept\sub'; Key = 'Top'; Name = 'Top'; Private = $false; PartOf = 'Kept' }
        @{ Case = 'a not-set-up child'; Rel = 'plain\deep'; Key = 'Top'; Name = 'Top'; Private = $false; PartOf = 'deep' }
        @{ Case = 'an encrypted entry in a plain region'; Rel = 'Lock\x'; Key = 'private:Lock'; Name = 'Lock'; Private = $true; PartOf = 'x' }
        @{ Case = 'a plain entry in an encrypted region'; Rel = 'Lock\Open\x'; Key = 'Open'; Name = 'Open'; Private = $false; PartOf = 'x' }
        @{ Case = 'a path with different case and a trailing slash'; Rel = 'kEpT\'; Key = 'Top'; Name = 'Top'; Private = $false; PartOf = 'Kept' }
    ) {
        param($Rel, $Key, $Name, $Private, $PartOf)
        $path = $script:TargetRoot
        if ($Rel) { $path = Join-Path $path $Rel }
        $target = Resolve-TargetRegion -Config $script:TargetConfig -Path $path
        $target.Refusal | Should -BeNullOrEmpty
        $target.StateKey | Should -BeExactly $Key
        $target.Region.StateKey | Should -BeExactly $Key
        $target.Name | Should -BeExactly $Name
        $target.Private | Should -Be $Private
        if ($null -eq $PartOf) {
            $target.PartOf | Should -BeNullOrEmpty
        } else {
            $target.PartOf | Should -BeExactly $PartOf
        }
    }

    It 'names the top-most stopped entry when refusing its descendant' {
        $target = Resolve-TargetRegion -Config $script:TargetConfig -Path (Join-Path $script:TargetRoot 'Off\Inner\x')
        $target.Refusal.Code | Should -Be 'refused'
        $target.Refusal.Message | Should -Match 'Stopped parent'
        $target.Region | Should -BeNullOrEmpty
    }

    It 'refuses a descendant of a paused entry with resume advice' {
        $target = Resolve-TargetRegion -Config $script:TargetConfig -Path (Join-Path $script:TargetRoot 'Lazy\Inner\x')
        $target.Refusal.Code | Should -Be 'refused'
        $target.Refusal.Message | Should -Match 'resume'
        $target.Region | Should -BeNullOrEmpty
    }

    It 'returns not-found when a sibling only shares a textual prefix' {
        $path = Join-Path $TestDrive 'TopElsewhere'
        $null = New-Item -ItemType Directory -Path $path -Force
        $target = Resolve-TargetRegion -Config $script:TargetConfig -Path $path
        $target.Refusal.Code | Should -Be 'not-found'
        $target.Region | Should -BeNullOrEmpty
    }
}
Describe 'TargetQueue' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        . (Join-Path $PSScriptRoot 'fixtures\targeted-fixtures.ps1')
    }

    BeforeEach {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $now = [datetime]'2026-12-03T10:00:00Z'
    }

    It 'completes only successfully covered items from before the run began' {
        $q = Get-TargetQueue -StateDir $dir
        foreach ($key in 'Alpha', 'Beta', 'Gamma') {
            $null = Add-TargetWork -Queue $q -StateKey $key -Source pc-change -Now $now.AddMinutes(-1)
        }
        $null = Add-TargetWork -Queue $q -StateKey Alpha -Source pc-change -Now $now.AddSeconds(1)
        $null = Complete-TargetWork -Queue $q -Ran @('Alpha', 'Beta') -RunStarted $now
        (($q.Items.Keys | Sort-Object) -join ',') | Should -BeExactly 'Alpha,Gamma'
        ([datetime]$q.Items.Alpha.LastAdded) | Should -Be $now.AddSeconds(1)
        $null = Complete-TargetWork -Queue $q -Ran @('Alpha') -RunStarted $now.AddMinutes(1)
        ($q.Items.Keys -join ',') | Should -BeExactly 'Gamma'
    }

    It 'clears a covered pending full request and preserves one made during that run' {
        $q = Get-TargetQueue -StateDir $dir
        $older = $now.AddMinutes(-1).ToString('o')
        $newer = $now.AddMinutes(1).ToString('o')
        $q.FullPendingSince = $older
        $null = Complete-TargetWork -Queue $q -Ran @('Alpha') -RunStarted $now
        $q.FullPendingSince | Should -Be $older
        $null = Complete-TargetWork -Queue $q -Ran @('Alpha') -RunStarted $now -Full
        $q.FullPendingSince | Should -BeNullOrEmpty
        $q.FullPendingSince = $newer
        $null = Complete-TargetWork -Queue $q -Ran @('Alpha') -RunStarted $now -Full
        $q.FullPendingSince | Should -Be $newer
    }

    It 'remaps an enclosed key, drops removed and stopped keys, and retains a paused key' {
        $cfg = New-ChangeFixture -Root $dir -Keys @('Top', 'Stopped', 'Paused')
        $cfg.Pairs[1].Stopped = $true
        $cfg.Pairs[2].Paused = $true
        $nested = Join-Path $cfg.Pairs[0].Local 'Nested'
        $null = New-Item -ItemType Directory -Path $nested
        $cfg.Pairs += @{ Name = 'Nested'; Local = $nested; Remote = (Get-PlainPlace -Path $nested); Priority = 4 }
        $q = Get-TargetQueue -StateDir $cfg.StateDir
        foreach ($key in 'Nested', 'Stopped', 'Gone', 'Paused') {
            $null = Add-TargetWork -Queue $q -StateKey $key -Source pc-change -Now $now
        }
        $null = Add-TargetWork -Queue $q -StateKey Top -Source manual -Now $now.AddSeconds(1) -Manual
        $null = Update-TargetQueueOwners -Queue $q -Config $cfg
        (($q.Items.Keys | Sort-Object) -join ',') | Should -BeExactly 'Paused,Top'
        $q.Items.Top.StateKey | Should -BeExactly 'Top'
        (($q.Items.Top.Sources | Sort-Object) -join ',') | Should -BeExactly 'manual,pc-change'
        ([datetime]$q.Items.Top.LastAdded) | Should -Be $now.AddSeconds(1)
    }

    It 'sets aside corrupt queue bytes and requests a conservative full run' {
        $changes = Join-Path $dir 'changes'
        $null = New-Item -ItemType Directory -Path $changes -Force
        [IO.File]::WriteAllText((Join-Path $changes 'queue.json'), '{broken')
        $q = Get-TargetQueue -StateDir $dir
        $q.FullPendingSince | Should -Not -BeNullOrEmpty
        $q.Detector.LastError | Should -BeExactly 'queue-corrupt'
        $q.Items.Count | Should -Be 0
        $bad = @(Get-ChildItem -LiteralPath $changes -Filter 'queue.bad-*.json')
        $bad.Count | Should -Be 1
        [IO.File]::ReadAllText($bad[0].FullName) | Should -BeExactly '{broken'
    }

    It 'merges stale events without moving LastAdded back and resets backoff on a manual add' {
        $q = Get-TargetQueue -StateDir $dir
        $null = Add-TargetWork -Queue $q -StateKey Alpha -Source pc-change -Now $now.AddMinutes(1)
        $null = Add-TargetWork -Queue $q -StateKey alpha -Source recheck -Now $now
        $q.Items.Count | Should -Be 1
        ([datetime]$q.Items.Alpha.LastAdded) | Should -Be $now.AddMinutes(1)
        $null = Complete-TargetWork -Queue $q -Ran @('Alpha') -RunStarted $now
        $q.Items.Count | Should -Be 1
        $null = Register-TargetAttempt -Queue $q -Keys @('Alpha') -Now $now.AddMinutes(2) -FullIntervalMinutes 30
        $null = Add-TargetWork -Queue $q -StateKey Alpha -Source manual -Now $now.AddMinutes(3) -Manual
        $q.Items.Alpha.Attempts | Should -Be 0
        ([datetime]$q.Items.Alpha.NextTry) | Should -Be $now.AddMinutes(3)
        (($q.Items.Alpha.Sources | Sort-Object) -join ',') | Should -BeExactly 'manual,pc-change,recheck'
    }

    It 'backs off 5, 10 and 20 minutes and caps the next retry at the full interval' {
        $q = Get-TargetQueue -StateDir $dir
        $null = Add-TargetWork -Queue $q -StateKey Alpha -Source pc-change -Now $now
        $attempt = 0
        foreach ($delay in 5, 10, 20, 30) {
            $null = Register-TargetAttempt -Queue $q -Keys @('Alpha') -Now $now -FullIntervalMinutes 30
            $q.Items.Alpha.Attempts | Should -Be (++$attempt)
            @(Get-DueTargets -Queue $q -Now $now.AddMinutes($delay).AddSeconds(-1)).Count | Should -Be 0
            (Get-DueTargets -Queue $q -Now $now.AddMinutes($delay)) | Should -BeExactly 'Alpha'
        }
        Save-TargetQueue -StateDir $dir -Queue $q
        (Get-TargetQueue -StateDir $dir).Items.Alpha.Attempts | Should -Be 4
    }

    It 'serializes separate writers and retains both adds on disk' {
        $null = Get-Command Invoke-QueueUpdate -ErrorAction Stop
        $loader = Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1'
        $ready = New-Object Threading.ManualResetEventSlim $false
        $ps = [powershell]::Create()
        try {
            $null = $ps.AddScript({
                param($Loader, $Dir, $Now, $Ready)
                $ErrorActionPreference = 'Stop'
                . $Loader
                Invoke-QueueUpdate -StateDir $Dir -Action {
                    param($queue)
                    $Ready.Set()
                    Start-Sleep -Milliseconds 300
                    $null = Add-TargetWork -Queue $queue -StateKey Alpha -Source pc-change -Now $Now
                }
            }).AddArgument($loader).AddArgument($dir).AddArgument($now).AddArgument($ready)
            $handle = $ps.BeginInvoke()
            $ready.Wait(5000) | Should -BeTrue
            $null = Invoke-QueueUpdate -StateDir $dir -Action {
                param($queue)
                $null = Add-TargetWork -Queue $queue -StateKey Beta -Source manual -Now $now -Manual
            }
            $null = $ps.EndInvoke($handle)
            $ps.HadErrors | Should -BeFalse
            (((Get-TargetQueue -StateDir $dir).Items.Keys | Sort-Object) -join ',') | Should -BeExactly 'Alpha,Beta'
        }
        finally {
            $ps.Dispose()
            $ready.Dispose()
        }
    }
}
