BeforeDiscovery {
    $script:InventoryNoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
    . (Join-Path $PSScriptRoot 'fixtures\targeted-fixtures.ps1')
    $script:InventoryEnv = @{}
    foreach ($v in @(Get-ChildItem Env: | Where-Object Name -like 'RCLONE_CONFIG*')) {
        $script:InventoryEnv[$v.Name] = $v.Value
        Remove-Item -LiteralPath ('Env:' + $v.Name)
    }
    $env:RCLONE_CONFIG = Join-Path $TestDrive 'inventory-rclone.conf'
    [IO.File]::WriteAllText($env:RCLONE_CONFIG, '')

    function Get-TestInventory {
        param($Config, $Region)
        $filter = Update-FolderFilterFile -Config $Config -Folder $Region
        Get-RegionInventory -Config $Config -Region $Region -FilterPath $filter.Path -TimeoutSeconds 10
    }
}

AfterAll {
    Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
    foreach ($key in $script:InventoryEnv.Keys) { Set-Item -LiteralPath ('Env:' + $key) -Value $script:InventoryEnv[$key] }
}

Describe 'Inventory local rclone' -Skip:$script:InventoryNoRclone {
    BeforeEach {
        $cfg = New-ChangeFixture -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        $regions = @(Get-SyncRegions -Config $cfg)
        $file = Join-Path $regions[0].Local "1, two's [report];final.txt"
        [IO.File]::WriteAllText($file, 'abcd')
        $mt = [datetime]'2026-12-03T10:00:00Z'
        [IO.File]::SetLastWriteTimeUtc($file, $mt.AddMilliseconds(120))
    }

    It 'keeps punctuation and detects a subsecond mtime edit in only the changed region' {
        $oldA = Get-TestInventory $cfg $regions[0]
        $oldB = Get-TestInventory $cfg $regions[1]
        $oldA.Complete | Should -BeTrue
        $oldA.Files | Should -Be 1
        $oldB.Complete | Should -BeTrue
        (Compare-RegionInventory -Old $oldA -New (Get-TestInventory $cfg $regions[0])).Changed | Should -BeFalse
        [IO.File]::SetLastWriteTimeUtc($file, $mt.AddMilliseconds(620))
        (Compare-RegionInventory -Old $oldA -New (Get-TestInventory $cfg $regions[0])).Changed | Should -BeTrue
        (Compare-RegionInventory -Old $oldB -New (Get-TestInventory $cfg $regions[1])).Changed | Should -BeFalse
    }

    It 'reflects size changes and ignores edits that retain size and exact mtime' {
        $old = Get-TestInventory $cfg $regions[0]
        $stamp = [IO.File]::GetLastWriteTimeUtc($file)
        [IO.File]::WriteAllText($file, 'WXYZ')
        [IO.File]::SetLastWriteTimeUtc($file, $stamp)
        (Compare-RegionInventory -Old $old -New (Get-TestInventory $cfg $regions[0])).Changed | Should -BeFalse
        [IO.File]::WriteAllText($file, 'different length')
        [IO.File]::SetLastWriteTimeUtc($file, $stamp)
        (Compare-RegionInventory -Old $old -New (Get-TestInventory $cfg $regions[0])).Changed | Should -BeTrue
    }

    It 'detects both changed regions when a directory moves between them' {
        $src = Join-Path $regions[0].Local 'Moving'
        $dst = Join-Path $regions[1].Local 'Moving'
        $null = New-Item -ItemType Directory -Path $src
        [IO.File]::WriteAllText((Join-Path $src 'payload.txt'), 'payload')
        $first = @($regions | ForEach-Object { Get-TestInventory $cfg $_ })
        Move-Item -LiteralPath $src -Destination $dst
        for ($i = 0; $i -lt $regions.Count; $i++) {
            (Compare-RegionInventory -Old $first[$i] -New (Get-TestInventory $cfg $regions[$i])).Changed | Should -BeTrue
        }
    }

    It 'ignores check files in subfolders and lists the one at the top' {
        $sub = Join-Path $regions[0].Local 'Sub'
        $null = New-Item -ItemType Directory -Path $sub
        $old = Get-TestInventory $cfg $regions[0]
        [IO.File]::WriteAllBytes((Join-Path $sub 'RCLONE_TEST'), [byte[]]@())
        $nested = Get-TestInventory $cfg $regions[0]
        $nested.Complete | Should -BeTrue
        $nested.Files | Should -Be $old.Files
        (Compare-RegionInventory -Old $old -New $nested).Changed | Should -BeFalse
        [IO.File]::WriteAllBytes((Join-Path $regions[0].Local 'RCLONE_TEST'), [byte[]]@())
        $top = Get-TestInventory $cfg $regions[0]
        $top.Files | Should -Be ($old.Files + 1)
        (Compare-RegionInventory -Old $nested -New $top).Changed | Should -BeTrue
    }

    It 'does not walk junction targets, marker folders, or paused configured subtrees' {
        $outside = Join-Path $TestDrive ('outside-' + [guid]::NewGuid().ToString('N'))
        $excluded = Join-Path $regions[0].Local 'Excluded'
        $marked = Join-Path $regions[0].Local 'Marked'
        $null = New-Item -ItemType Directory -Path $outside,$excluded,$marked
        $link = Join-Path $regions[0].Local 'linked'
        $null = New-Item -ItemType Junction -Path $link -Target $outside
        try {
            $cfg.Pairs += @{ Name = 'Excluded'; Local = $excluded; Remote = (Get-PlainPlace -Path $excluded); Paused = $true }
            [IO.File]::WriteAllText((Join-Path $marked '.pikpak-encrypted.json'), '{}')
            $region = Get-SyncRegions -Config $cfg | Where-Object StateKey -eq 'Alpha'
            $old = Get-TestInventory $cfg $region
            $old.Complete | Should -BeTrue
            $old.Files | Should -Be 1
            foreach ($dir in $outside, $excluded, $marked) {
                [IO.File]::WriteAllText((Join-Path $dir 'ignored.txt'), 'ignored')
            }
            (Compare-RegionInventory -Old $old -New (Get-TestInventory $cfg $region)).Changed | Should -BeFalse
        }
        finally { [IO.Directory]::Delete($link) }
    }
}

Describe 'Inventory durability and trust' {
    BeforeEach {
        $cfg = New-ChangeFixture -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
        $now = [datetime]'2026-12-03T10:00:00Z'
    }

    It 'canonicalizes CSV order and does not confuse quoted fields with delimiters' {
        $region = Get-SyncRegions -Config $cfg | Where-Object StateKey -eq 'Alpha'
        $filter = Update-FolderFilterFile -Config $cfg -Folder $region
        $script:InventoryRows = @('"a,""quoted"".txt",4,1796292000123456789', 'b.txt,7,1796292000999999999')
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = $script:InventoryRows } }
        $old = Get-RegionInventory -Config $cfg -Region $region -FilterPath $filter.Path -TimeoutSeconds 10
        [array]::Reverse($script:InventoryRows)
        $new = Get-RegionInventory -Config $cfg -Region $region -FilterPath $filter.Path -TimeoutSeconds 10
        $old.Complete | Should -BeTrue
        $new.Complete | Should -BeTrue
        $new.Files | Should -Be 2
        (Compare-RegionInventory -Old $old -New $new).Changed | Should -BeFalse
    }

    It 'confirms only the successfully compared generation that was captured before the run' {
        $old = New-InventoryGeneration Alpha $now.AddMinutes(-2)
        $failed = New-InventoryGeneration Beta $now.AddMinutes(-1)
        $new = New-InventoryGeneration Alpha $now.AddSeconds(1)
        Save-InventoryBaseline -StateDir $cfg.StateDir -Baseline $old
        Save-InventoryBaseline -StateDir $cfg.StateDir -Baseline $failed
        $generations = @{
            Alpha = @{ Generation = $old.Generation; Signature = $old.Signature }
            Beta = @{ Generation = $failed.Generation; Signature = $failed.Signature }
        }
        Save-InventoryBaseline -StateDir $cfg.StateDir -Baseline $new
        Confirm-InventoryBaselines -StateDir $cfg.StateDir -Ran @('Alpha') -BaselineGenerations $generations
        $saved = Get-InventoryBaseline -StateDir $cfg.StateDir -StateKey Alpha
        $saved.Generation | Should -Be $new.Generation
        $saved.Trusted | Should -BeFalse
        (Get-InventoryBaseline -StateDir $cfg.StateDir -StateKey Beta).Trusted | Should -BeFalse
        $generations.Alpha.Generation = $new.Generation
        Confirm-InventoryBaselines -StateDir $cfg.StateDir -Ran @('Alpha') -BaselineGenerations $generations
        (Get-InventoryBaseline -StateDir $cfg.StateDir -StateKey Alpha).Trusted | Should -BeTrue
    }

    It 'queues fresh, re-signed and corrupt baselines for recheck without trusting them' {
        $cfg = New-ChangeFixture -Root (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -Keys @('Alpha','Beta','Gamma')
        Save-InventoryBaseline -StateDir $cfg.StateDir -Baseline (New-InventoryGeneration Beta $now.AddHours(-1) -Signature 'obsolete' -Trusted)
        Save-InventoryBaseline -StateDir $cfg.StateDir -Baseline (New-InventoryGeneration Gamma $now.AddHours(-1))
        $inventory = Join-Path $cfg.StateDir 'changes\inv'
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $stem = ([BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes('gamma')))).Replace('-', '').Substring(0,16).ToLowerInvariant() }
        finally { $hash.Dispose() }
        [IO.File]::WriteAllText((Join-Path $inventory ($stem + '.json')), '{broken')
        Mock Get-RegionInventory { @{ Complete = $true; Dirs = @{ '' = (Get-FixtureDigest 'fresh') }; Files = 1; Ms = 1 } }
        $q = Get-TargetQueue -StateDir $cfg.StateDir
        $null = Invoke-InventoryScan -Config $cfg -Queue $q -Now $now -BudgetSeconds 60 -MinAgeMinutes 15 -RegionCapSeconds 300
        foreach ($key in 'Alpha','Beta','Gamma') {
            $q.Items[$key].Sources | Should -Contain 'recheck'
            $baseline = Get-InventoryBaseline -StateDir $cfg.StateDir -StateKey $key
            $baseline.Trusted | Should -BeFalse
            $baseline.Dirs[''] | Should -BeExactly (Get-FixtureDigest 'fresh')
        }
        @(Get-ChildItem -LiteralPath $inventory -File).Count | Should -BeGreaterThan 3
    }

    It 'keeps a complete baseline and exposes <Reason> when a scan is incomplete' -TestCases @(
        @{ Reason = 'too-large' }
        @{ Reason = 'list-failed' }
    ) {
        param($Reason)
        $region = Get-SyncRegions -Config $cfg | Where-Object StateKey -eq 'Alpha'
        $filter = Update-FolderFilterFile -Config $cfg -Folder $region
        $sig = Get-InventorySignature -Region $region -FilterHash $filter.Hash
        $old = New-InventoryGeneration Alpha $now.AddHours(-1) -Signature $sig -Trusted
        Save-InventoryBaseline -StateDir $cfg.StateDir -Baseline $old
        $script:InventoryFailure = $Reason
        Mock Get-RegionInventory { @{ Complete = $false; Reason = $script:InventoryFailure; Dirs = @{ '' = 'partial' }; Files = 1; Ms = 1 } }
        $q = Get-TargetQueue -StateDir $cfg.StateDir
        $scan = Invoke-InventoryScan -Config $cfg -Queue $q -Now $now -BudgetSeconds 60 -MinAgeMinutes 15 -RegionCapSeconds 300
        $scan.Untrusted.Alpha | Should -BeExactly $Reason
        $saved = Get-InventoryBaseline -StateDir $cfg.StateDir -StateKey Alpha
        $saved.Generation | Should -BeExactly $old.Generation
        $saved.Dirs[''] | Should -BeExactly $old.Dirs['']
        $q.Items.ContainsKey('Alpha') | Should -BeFalse
    }

    It 'uses a hashed filename for an encrypted inventory baseline' {
        $key = 'private:Secret fixture title'
        Save-InventoryBaseline -StateDir $cfg.StateDir -Baseline (New-InventoryGeneration $key $now)
        $files = @(Get-ChildItem -LiteralPath (Join-Path $cfg.StateDir 'changes\inv') -File)
        $files.Count | Should -Be 1
        $files[0].Name | Should -Match '^[a-f0-9]{16}\.json$'
        (Get-InventoryBaseline -StateDir $cfg.StateDir -StateKey $key).StateKey | Should -BeExactly $key
    }

    It 'stops starting listings at the tick budget and resumes with the oldest next time' {
        $regions = @(Get-SyncRegions -Config $cfg)
        for ($i = 0; $i -lt $regions.Count; $i++) {
            $r = $regions[$i]
            $filter = Update-FolderFilterFile -Config $cfg -Folder $r
            $sig = Get-InventorySignature -Region $r -FilterHash $filter.Hash
            Save-InventoryBaseline -StateDir $cfg.StateDir -Baseline (
                New-InventoryGeneration $r.StateKey $now.AddMinutes(-60 + $i) -Signature $sig -Trusted)
        }
        $script:InventoryVisited = New-Object 'System.Collections.Generic.List[string]'
        Mock Get-RegionInventory {
            $script:InventoryVisited.Add($Region.StateKey)
            Start-Sleep -Milliseconds 1100
            @{ Complete = $true; Dirs = @{ '' = (Get-FixtureDigest 'existing') }; Files = 1; Ms = 1100 }
        }
        $q = Get-TargetQueue -StateDir $cfg.StateDir
        $first = Invoke-InventoryScan -Config $cfg -Queue $q -Now $now -BudgetSeconds 1 -MinAgeMinutes 15 -RegionCapSeconds 300
        $first.Scanned | Should -Be 1
        ($script:InventoryVisited -join ',') | Should -BeExactly 'Alpha'
        $second = Invoke-InventoryScan -Config $cfg -Queue $q -Now $now.AddMinutes(5) -BudgetSeconds 1 -MinAgeMinutes 15 -RegionCapSeconds 300
        $second.Scanned | Should -Be 1
        ($script:InventoryVisited -join ',') | Should -BeExactly 'Alpha,Beta'
    }
}

Describe 'Inventory timed listing subprocess' {
    It 'discards partial stdout and stops the fixture process on <Reason>' -TestCases @(
        @{ Reason = 'too-large' }
        @{ Reason = 'list-failed' }
    ) {
        param($Reason)
        $root = Join-Path $TestDrive ('timeout-' + [guid]::NewGuid().ToString('N'))
        $cfg = New-ChangeFixture -Root $root -Keys @('Alpha')
        $region = Get-SyncRegions -Config $cfg | Select-Object -First 1
        $filter = Update-FolderFilterFile -Config $cfg -Folder $region
        $exe = Join-Path $root 'rclone.exe'
        $pidFile = Join-Path $root 'child.pid'
        $source = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Threading;
public class InventoryRcloneFixture {
    public static int Main() {
        File.WriteAllText(Environment.GetEnvironmentVariable("PIKPAK_TEST_INVENTORY_PID"), Process.GetCurrentProcess().Id.ToString());
        Console.WriteLine("partial.txt,7,1796292000123456789");
        Console.Out.Flush();
        if (Environment.GetEnvironmentVariable("PIKPAK_TEST_INVENTORY_MODE") == "list-failed") { return 1; }
        Thread.Sleep(10000);
        return 0;
    }
}
'@
        $source = $source.Replace('InventoryRcloneFixture', ('InventoryRcloneFixture' + [guid]::NewGuid().ToString('N')))
        Add-Type -OutputAssembly $exe -OutputType ConsoleApplication -TypeDefinition $source
        $oldPath = $env:PATH
        $oldPidFile = $env:PIKPAK_TEST_INVENTORY_PID
        $oldMode = $env:PIKPAK_TEST_INVENTORY_MODE
        try {
            $env:PATH = $root + [IO.Path]::PathSeparator + $oldPath
            $env:PIKPAK_TEST_INVENTORY_PID = $pidFile
            $env:PIKPAK_TEST_INVENTORY_MODE = $Reason
            (Get-Command rclone -CommandType Application | Select-Object -First 1).Source | Should -BeExactly $exe
            $inventory = Get-RegionInventory -Config $cfg -Region $region -FilterPath $filter.Path -TimeoutSeconds 2
            $inventory.Complete | Should -BeFalse
            $inventory.Reason | Should -BeExactly $Reason
            $inventory.Files | Should -Be 0
            @($inventory.Dirs.Keys).Count | Should -Be 0
            $child = [int][IO.File]::ReadAllText($pidFile)
            Get-Process -Id $child -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        }
        finally {
            $env:PATH = $oldPath
            $env:PIKPAK_TEST_INVENTORY_PID = $oldPidFile
            $env:PIKPAK_TEST_INVENTORY_MODE = $oldMode
            if ([IO.File]::Exists($pidFile)) {
                $child = Get-Process -Id ([int][IO.File]::ReadAllText($pidFile)) -ErrorAction SilentlyContinue
                if ($child -and $child.Path -ieq $exe) { Stop-Process -InputObject $child -Force }
            }
        }
    }
}
