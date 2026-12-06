BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')

    function New-SnapshotFixture {
        @{
            V = 1; RunId = ('a' * 32); Pid = $PID
            ProcStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
            Started = '2026-10-25T13:40:00.0000000Z'; Updated = '2026-10-25T13:41:00.0000000Z'
            Scope = 'all'; Phase = 'syncing'; Order = @(('b' * 64))
            Current = ('b' * 64); Done = @{}; Result = $null; Finished = $null; Budget = $null
        }
    }
}

Describe 'Resolve-RunActivity' {
    It 'Watch changes scope survives the saved run-status read' {
        $snapshot = New-SnapshotFixture
        $snapshot.Scope = 'changes'
        $stateDir = Join-Path $TestDrive 'changes-snapshot'
        $null = New-Item -ItemType Directory -Path $stateDir
        [IO.File]::WriteAllText((Join-Path $stateDir 'run-status.json'), ($snapshot | ConvertTo-Json -Depth 5))
        $run = Get-RunStatus -StateDir $stateDir
        $run.Scope | Should -BeExactly 'changes'
        (Resolve-RunActivity -Snapshot $run).Kind | Should -BeExactly 'active'
    }

    It 'recognizes the actual process and rejects a reused PID' {
        $run = New-SnapshotFixture
        (Resolve-RunActivity -Snapshot $run).Kind | Should -Be 'active'
        $run.ProcStart = '2001-01-01T00:00:00.0000000Z'
        (Resolve-RunActivity -Snapshot $run).Kind | Should -Be 'interrupted'
    }

    It 'keeps a completed result finished when its process is still running' {
        $run = New-SnapshotFixture
        $run.Phase = 'done'; $run.Result = 'failed'; $run.Finished = $run.Updated
        $run.Current = $null; $run.Done[('b' * 64)] = 'failed'
        (Resolve-RunActivity -Snapshot $run).Kind | Should -Be 'finished'
    }

    It 'falls back for unreadable data, structurally invalid data, or a newer legacy run' {
        $dir = Join-Path $TestDrive 'activity'
        $null = New-Item -ItemType Directory -Path $dir
        $file = Join-Path $dir 'run-status.json'
        foreach ($bad in @('{broken', '{"V":1,"Phase":"done","Result":"ok"}')) {
            [IO.File]::WriteAllText($file, $bad)
            Resolve-RunActivity -Snapshot (Get-RunStatus -StateDir $dir) | Should -BeNullOrEmpty
        }
        $run = New-SnapshotFixture
        $run.Phase = 'done'; $run.Result = 'ok'; $run.Finished = $run.Updated
        $run.Current = $null; $run.Done[('b' * 64)] = 'synced'
        [IO.File]::WriteAllText($file, ($run | ConvertTo-Json -Depth 5))
        (Resolve-RunActivity -Snapshot (Get-RunStatus -StateDir $dir)).Kind | Should -Be 'finished'
        Resolve-RunActivity -Snapshot (Get-RunStatus -StateDir $dir) -LastRunInfo @{ Started = '2026-10-25T14:00:00Z' } | Should -BeNullOrEmpty
        $run.Done = @{}
        [IO.File]::WriteAllText($file, ($run | ConvertTo-Json -Depth 5))
        Get-RunStatus -StateDir $dir | Should -BeNullOrEmpty
    }

    It 'uses the saved legacy result when the state finished after the last activity write' {
        $run = New-SnapshotFixture
        Resolve-RunActivity -Snapshot $run -LastRunInfo @{ Started = $run.Started; Finished = '2026-10-25T13:42:00Z' } | Should -BeNullOrEmpty
    }
}
