BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
}

Describe 'Sync activity' {
    It 'shows interrupted folder removals after a no-change sync without a success row' {
        $dir = Join-Path $TestDrive 'purge-interrupted'
        $snapshot = New-RunStatus -Started (Get-Date) -Scope all
        $job = New-PurgeActivity -StateDir $dir -Name 'Photos' -Private $true
        $job.Data.ProcessStarted = '2000-01-01T00:00:00.0000000Z'
        Set-ActivityJob $job -Phase deleting
        $current = New-ActivityJournal -StateDir $dir -RunId $snapshot.RunId
        Complete-ActivityRun $current ok
        Complete-RunStatus -StateDir $dir -Snapshot $snapshot -Result ok
        $ctx = @{ Config = @{ StateDir = $dir }; Args = @{ filter = 'failed'; type = 'removal'; sort = 'newest'; limit = 1 } }
        $view = Invoke-GuiActionActivityGet -Ctx $ctx
        $view.events.Count | Should -Be 1
        $view.events[0].Outcome | Should -BeExactly 'interrupted'
        $view.events[0].Private | Should -BeTrue
        $ctx.Args.cursorRunId = $view.runId
        $ctx.Args.before = $view.nextBefore
        (Invoke-GuiActionActivityGet -Ctx $ctx).events.Count | Should -Be 0
        $ctx.Args.before = ''
        $ctx.Args.filter = 'synced'
        (Invoke-GuiActionActivityGet -Ctx $ctx).events.Count | Should -Be 0
        $ctx.Args.filter = 'all'
        $ctx.Args.type = 'transfer'
        (Invoke-GuiActionActivityGet -Ctx $ctx).events.Count | Should -Be 0
    }

    It 'keeps legacy uploads compatible and pages typed Synced rows newest first' {
        $dir = Join-Path $TestDrive 'typed-feed'
        $id = 'd' * 32
        $token = 'b' * 64
        $journal = New-ActivityJournal -StateDir $dir -RunId $id
        Add-ActivityEvent $journal @{ Tok = $token; Path = 'old'; Kind = 'ok'; Dir = 'up' }
        Add-ActivityEvent $journal @{ Tok = $token; Path = 'newer'; Kind = 'ok'; Dir = 'down'; Op = 'transfer' }
        Add-ActivityEvent $journal @{ Tok = $token; Path = 'removed'; Kind = 'ok'; Op = 'removal'; Side = 'pc'; Fate = 'holding' }
        $page = Get-ActivityView -StateDir $dir -RunId $id -Filter synced -Sort newest -Type transfer -Limit 1
        $page.events[0].Path | Should -BeExactly 'newer'
        $page.more | Should -BeTrue
        Add-ActivityEvent $journal @{ Tok = $token; Path = 'latest'; Kind = 'ok'; Dir = 'up'; Op = 'transfer' }
        (Get-ActivityView -StateDir $dir -RunId $id -Filter synced -Sort newest -Type transfer -Before $page.nextBefore).events[0].Path |
            Should -BeExactly 'old'
        (Get-ActivityView -StateDir $dir -RunId $id -Filter synced -Sort newest -Type removal).events[0].Path |
            Should -BeExactly 'removed'
        $oldReader = Get-ActivityView -StateDir $dir -RunId $id -Filter ok
        ($oldReader.events.Path -join ',') | Should -BeExactly 'old,latest'
        $quoted = 'file with, "Op":"removal" in its name'
        Add-ActivityEvent $journal @{ Tok = $token; Path = $quoted; Kind = 'ok'; Dir = 'down' }
        (Get-ActivityView -StateDir $dir -RunId $id -Filter synced -Sort newest -Type transfer -Limit 1).events[0].Path |
            Should -BeExactly $quoted
    }

    It 'reports a switched conversion with follow-up separately from its sync runs' {
        $dir = Join-Path $TestDrive 'conversion-activity'
        $job = New-ConversionActivity -StateDir $dir -Name 'Photos' -To encrypted
        Set-ConversionActivity $job -Phase 'first-sync' -Switched
        $active = @(Get-ConversionActivity $dir)[0]
        $active.Kind | Should -Be 'active'
        $active.Switched | Should -BeTrue
        $job.Data.ProcessStarted = '2000-01-01T00:00:00.0000000Z'
        Set-ConversionActivity $job -Phase 'first-sync'
        $interrupted = @(Get-ConversionActivity $dir)[0]
        $interrupted.Kind | Should -Be 'interrupted'
        $interrupted.Switched | Should -BeTrue
        Set-ConversionActivity $job -Phase 'done' -Outcome 'follow-up' -OldCopy 'pending'
        $view = Get-ActivityView -StateDir $dir -Filter failed -Sort newest -Type conversion -IncludeConversions
        $view.events.Count | Should -Be 1
        $view.events[0].Path | Should -BeExactly 'Photos'
        $view.events[0].Switched | Should -BeTrue
        $view.events[0].OldCopy | Should -Be 'pending'
    }

    It 'requires a matching queued target and pinned completion evidence for removals' {
        $dir = Join-Path $TestDrive 'deletions'
        $id = 'e' * 32
        $token = 'f' * 64
        $journal = New-ActivityJournal -StateDir $dir -RunId $id
        Start-ActivityFolder $journal $token 'Photos' $false
        # rclone 1.75.2 local alias capture, with timestamps omitted and paths replaced.
        $lines = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures\activity\rclone-1.75.2-removal.jsonl') | ForEach-Object { ConvertFrom-Json $_ })
        foreach ($entry in $lines[0..5]) { Update-ActivityFromLogObject $journal $token $entry }
        foreach ($line in @(
            '{"level":"notice","msg":"Skipped move into backup dir as --dry-run is set (size 4)","object":"gone.txt","source":"operations/operations.go:2672"}',
            '{"level":"info","msg":"Moved into backup dir","object":"overwritten.txt","source":"operations/operations.go:581"}',
            '{"level":"info","msg":"Moved (server-side) to: gone.txt.conflict1","object":"gone.txt","source":"operations/operations.go:493"}',
            '{"level":"error","msg":"Couldn''t delete: sharing violation","object":"gone.txt","objectType":"*local.Object","source":"operations/operations.go:578"}'
        )) { Update-ActivityFromLogObject $journal $token (ConvertFrom-Json $line) }
        (Get-ActivityView -StateDir $dir -RunId $id -Filter synced -Type removal).events.Count | Should -Be 0
        $failure = Get-ActivityView -StateDir $dir -RunId $id -Filter failed -Type removal
        $failure.events[0].Side | Should -Be 'pikpak'
        Update-ActivityFromLogObject $journal $token $lines[6]
        Complete-ActivityFolder $journal $token 'synced'
        $success = Get-ActivityView -StateDir $dir -RunId $id -Filter synced -Type removal
        $success.events.Count | Should -Be 1
        $success.events[0].Fate | Should -Be 'holding'
        (Get-ActivityView -StateDir $dir -RunId $id -Filter failed -Type removal).events.Count | Should -Be 0
    }

    It 'merges unresolved failures into All without repeating their attempt across pages' {
        $dir = Join-Path $TestDrive 'mixed-feed'
        $id = '5' * 32
        $token = 'f' * 64
        $journal = New-ActivityJournal -StateDir $dir -RunId $id
        Start-ActivityFolder $journal $token 'Photos' $false
        $errorRow = { param($path) [pscustomobject]@{ msg = 'Failed to copy: denied'; object = $path; level = 'error' } }
        Update-ActivityFromLogObject $journal $token (& $errorRow 'recovered')
        Update-ActivityFromLogObject $journal $token ([pscustomobject]@{ msg = 'Copied (new)'; object = 'recovered'; size = 1 })
        Update-ActivityFromLogObject $journal $token (& $errorRow 'unresolved')
        Complete-ActivityFolder $journal $token failed

        $page = Get-ActivityView -StateDir $dir -RunId $id -Filter all -Sort newest -Limit 1
        $page.events[0].Path | Should -BeExactly 'unresolved'
        $page.events[0].Kind | Should -BeExactly 'failed'
        $page.more | Should -BeTrue
        $older = Get-ActivityView -StateDir $dir -RunId $id -Filter all -Sort newest -Before $page.nextBefore
        ($older.events.Path -join ',') | Should -BeExactly 'recovered,recovered'
        ($older.events.Kind -join ',') | Should -BeExactly 'ok,attempt'
    }

    It 'advances its byte cursor only over complete UTF-8 log lines' {
        $path = Join-Path $TestDrive 'progress.jsonl'
        $encoding = [Text.UTF8Encoding]::new($false)
        $line = '{"object":"' + [char]0x00e9 + '"}'
        [IO.File]::WriteAllText($path, ("{}" + [char]10 + $line), $encoding)
        $lines = [Collections.Generic.List[string]]::new()
        $cursor = Read-ActivityLines -Path $path -Offset 0 -OnLine { param($text, $next) $lines.Add($text); $true }
        $lines.ToArray() | Should -Be '{}'
        $cursor | Should -Be 3
        [IO.File]::AppendAllText($path, [string][char]10, $encoding)
        $null = Read-ActivityLines -Path $path -Offset $cursor -OnLine { param($text, $next) $lines.Add($text); $true }
        $lines[1] | Should -BeExactly $line
    }

    It 'preserves the native exit code when an activity callback throws' {
        $path = Join-Path $TestDrive 'child output.jsonl'
        $script = Join-Path $TestDrive 'child process.ps1'
        [IO.File]::WriteAllText($script, 'param($Path, $Folder, $Remote); $line = @{ local = $Folder; remote = $Remote } | ConvertTo-Json -Compress; [IO.File]::WriteAllText($Path, $line + [char]10); exit 7')
        $folder = 'C:\Fixture folder\'
        $remote = "private,remote='alias:crypt base':region"
        $progress = @{ Called = 0 }
        $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, $path, $folder, $remote)
        $exit = Start-RcloneTracked -Executable (Join-Path $PSHOME 'powershell.exe') -Arguments $arguments -LogFile $path -OnProgress {
            param($record)
            $progress.Called++
            $progress.Local = $record.local
            $progress.Remote = $record.remote
            throw 'Simulated reporting error'
        }
        $exit | Should -Be 7
        $progress.Called | Should -Be 1
        $progress.Local | Should -BeExactly $folder
        $progress.Remote | Should -BeExactly $remote
    }

    It 'records a confirmed zero-byte upload without guessing direction for other copies' {
        $dir = Join-Path $TestDrive 'activity-case'
        $journal = New-ActivityJournal -StateDir $dir -RunId ('e' * 32)
        $token = 'b' * 64
        Start-ActivityFolder $journal $token 'Photos' $false
        Update-ActivityFromLogObject $journal $token ([pscustomobject]@{ msg = 'Copied (new)'; object = 'unknown.txt'; size = 0 })
        Update-ActivityFromLogObject $journal $token ([pscustomobject]@{ msg = '- Path1             Do queued copies to                         - Path2'; source = 'bisync/deltas.go:503' })
        Update-ActivityFromLogObject $journal $token ([pscustomobject]@{ msg = 'Copied (new)'; object = 'empty.txt'; size = 0 })
        $view = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'ok'
        @($view.events).Count | Should -Be 1
        $view.events[0].Path | Should -BeExactly 'empty.txt'
    }

    It 'shows the captured active file and confirms its upload when the copy finishes' {
        $dir = Join-Path $TestDrive 'captured-run'
        $journal = New-ActivityJournal -StateDir $dir -RunId ('c' * 32)
        $token = 'd' * 64
        Start-ActivityFolder $journal $token 'Photos' $true
        # Throttled local alias capture from rclone 1.75.2. Only srcFs and dstFs
        # were replaced with generic fixture paths.
        $log = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures\activity\rclone-1.75.2-upload.jsonl'))
        foreach ($line in $log[0..2]) { Update-ActivityFromLogObject $journal $token (ConvertFrom-Json $line) }
        $row = $journal.Data.Folders[$token]
        $row.Phase | Should -Be 'applying'
        $row.BytesDone | Should -Be 159744
        $row.Active[0].Bytes | Should -Be 159744
        $row.Active[0].Size | Should -Be 1048576
        $row.Active[0].Dir | Should -Be 'up'
        foreach ($line in $log[3..4]) { Update-ActivityFromLogObject $journal $token (ConvertFrom-Json $line) }
        $row.Phase | Should -Be 'validating'
        @($row.Active).Count | Should -Be 0
        $page = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'ok'
        $page.events[0].Path | Should -BeExactly 'upload-sample-64k.bin'
        @( (Get-ActivityView -StateDir $dir -RunId $journal.RunId -Since $page.nextSeq).events ).Count | Should -Be 0
    }

    It 'persists observed failures, resolves matching copies and keeps failures across a budget cut' {
        $dir = Join-Path $TestDrive 'attempts'
        $journal = New-ActivityJournal -StateDir $dir -RunId ('f' * 32)
        $token = 'a' * 64
        Start-ActivityFolder $journal $token 'Photos' $false
        $upload = [pscustomobject]@{ msg = '- Path1 Do queued copies to - Path2'; source = 'bisync/deltas.go:503' }
        $download = [pscustomobject]@{ msg = '- Path2 Do queued copies to - Path1'; source = 'bisync/deltas.go:487' }
        Update-ActivityFromLogObject $journal $token $upload
        foreach ($path in @('recovered.txt', 'locked.txt', 'budget.txt')) {
            $reason = if ($path -eq 'budget.txt') { 'max transfer limit reached' } else { 'Access is denied' }
            Update-ActivityFromLogObject $journal $token ([pscustomobject]@{ msg = "Failed to copy: $reason"; object = $path; level = 'error' })
        }
        Save-ActivityFailures $journal -Force
        $live = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'failed' -Limit 1
        $live.events[0].Path | Should -BeExactly 'recovered.txt'
        $live.failures.count | Should -Be 2
        $live.more | Should -BeTrue
        Update-ActivityFromLogObject $journal $token ([pscustomobject]@{ msg = 'Failed to copy: Access is denied'; object = 'locked.txt'; level = 'error' })
        $copy = [pscustomobject]@{ msg = 'Copied (new)'; object = 'recovered.txt'; size = 4 }
        Update-ActivityFromLogObject $journal $token $download
        Update-ActivityFromLogObject $journal $token $copy
        (Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'failed').failures.count | Should -Be 2
        Update-ActivityFromLogObject $journal $token $upload
        Update-ActivityFromLogObject $journal $token $copy
        Save-ActivityFailures $journal -Force
        $pending = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'failed' -Since $live.nextSeq
        $pending.events[0].Path | Should -BeExactly 'locked.txt'
        Complete-ActivityFolder $journal $token 'budget-cut'
        $all = Get-ActivityView -StateDir $dir -RunId $journal.RunId
        @($all.events | Where-Object Kind -eq attempt).Count | Should -Be 2
        $failures = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'failed'
        @($failures.events).Count | Should -Be 1
        $failures.events[0].Path | Should -BeExactly 'locked.txt'
        $failures.failures.count | Should -Be 1
    }

    It 'reports untracked observations at the failure cap and frees a slot when a copy resolves' {
        $dir = Join-Path $TestDrive 'failure-cap'
        $journal = New-ActivityJournal -StateDir $dir -RunId ('7' * 32)
        $token = '8' * 64
        Start-ActivityFolder $journal $token 'Photos' $false
        foreach ($number in 1..1001) {
            Update-ActivityFromLogObject $journal $token ([pscustomobject]@{
                msg = 'Failed to copy: denied'; object = "file$number"; level = 'error'
            })
        }
        Save-ActivityFailures $journal -Force
        $full = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'failed' -Limit 1
        $full.failures.count | Should -Be 1000
        $full.failures.omitted | Should -Be 1
        Update-ActivityFromLogObject $journal $token ([pscustomobject]@{ msg = 'Copied (new)'; object = 'file1'; size = 1 })
        Update-ActivityFromLogObject $journal $token ([pscustomobject]@{ msg = 'Failed to copy: denied'; object = 'new'; level = 'error' })
        Save-ActivityFailures $journal -Force
        $latest = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'failed' -Since 1000
        $latest.failures.count | Should -Be 1000
        $latest.failures.omitted | Should -Be 1
        $latest.events[0].Path | Should -BeExactly 'new'
    }

    It 'keeps a capped upload history while preserving the count and later failures' {
        $dir = Join-Path $TestDrive 'cap'
        $journal = New-ActivityJournal -StateDir $dir -RunId ('9' * 32)
        $token = 'e' * 64
        Start-ActivityFolder $journal $token 'Photos' $false
        Update-ActivityFromLogObject $journal $token ([pscustomobject]@{
            msg = '- Path1             Do queued copies to                         - Path2'
            source = 'bisync/deltas.go:503'
        })
        foreach ($i in 1..2001) {
            Update-ActivityFromLogObject $journal $token ([pscustomobject]@{ msg = 'Copied (new)'; object = "file$i"; size = 1 })
        }
        Update-ActivityFromLogObject $journal $token ([pscustomobject]@{ msg = 'Failed to copy: denied'; object = 'denied'; level = 'error' })
        Complete-ActivityFolder $journal $token 'failed' 'Sync failed'

        $page = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Limit 800 -Filter 'ok'
        $page.events.Count | Should -Be 200
        $page.more | Should -BeTrue
        $page.journal.Folders.$token.FilesDone | Should -Be 2001
        $page.journal.Totals.omitted | Should -Be 1
        $second = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Since $page.nextSeq -Filter 'ok'
        $second.events[0].Path | Should -BeExactly 'file201'
        $failed = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'failed'
        $failed.events[0].Path | Should -BeExactly 'denied'
    }

    It 'coalesces a 5000-error burst and publishes the final dirty snapshot once' {
        $dir = Join-Path $TestDrive 'failure-burst'
        $journal = New-ActivityJournal -StateDir $dir -RunId ('5' * 32)
        $token = '6' * 64
        Start-ActivityFolder $journal $token 'Photos' $false
        $fixed = [datetime]'2026-11-29T00:00:00Z'
        foreach ($number in 1..5000) {
            Update-ActivityFromLogObject $journal $token ([pscustomobject]@{
                msg = 'Failed to copy: denied'; object = "file$number"; level = 'error'
            }) -Now $fixed
            if ($number -eq 1) {
                $path = Join-Path $journal.Directory "failures-$($journal.RunId).json"
                $initial = [IO.File]::ReadAllText($path)
                $initial | Should -Match '"Path":"file1"'
                [IO.File]::SetLastWriteTimeUtc($path, $fixed)
                $initialWrite = [IO.File]::GetLastWriteTimeUtc($path)
            }
        }
        [IO.File]::GetLastWriteTimeUtc($path) | Should -Be $initialWrite
        [IO.File]::ReadAllText($path) | Should -BeExactly $initial
        Complete-ActivityFolder $journal $token 'budget-cut'
        $final = Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'failed' -Limit 1
        $final.failures.count | Should -Be 1000
        $final.failures.omitted | Should -Be 4000
        [IO.File]::SetLastWriteTimeUtc($path, $fixed)
        $folderWrite = [IO.File]::GetLastWriteTimeUtc($path)
        Complete-ActivityRun $journal 'budget-stopped'
        [IO.File]::GetLastWriteTimeUtc($path) | Should -Be $folderWrite
    }

    It 'flushes a dirty failure snapshot on a runner tick with no log lines' {
        $dir = Join-Path $TestDrive 'failure-quiet'
        $journal = New-ActivityJournal -StateDir $dir -RunId ('3' * 32)
        $token = '2' * 64
        Start-ActivityFolder $journal $token 'Photos' $false
        $fixed = [datetime]'2026-11-29T00:00:00Z'
        foreach ($file in @('first', 'second')) {
            Update-ActivityFromLogObject $journal $token ([pscustomobject]@{
                msg = 'Failed to copy: denied'; object = $file; level = 'error'
            }) -Now $fixed
        }
        $script = Join-Path $TestDrive 'quiet-child.ps1'
        $signal = Join-Path $dir 'snapshot-ready'
        [IO.File]::WriteAllText($script, 'param($Signal); $deadline = [datetime]::UtcNow.AddSeconds(20); while (![IO.File]::Exists($Signal)) { if ([datetime]::UtcNow -gt $deadline) { exit 8 }; Start-Sleep -Milliseconds 50 }; exit 7')
        $quiet = @{ Lines = 0; Ticks = 0 }
        $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, $signal)
        $exit = Start-RcloneTracked -Executable (Join-Path $PSHOME 'powershell.exe') -Arguments $arguments -LogFile (Join-Path $dir 'missing.jsonl') -OnProgress { $quiet.Lines++ } -OnProgressTick {
            $quiet.Ticks++
            Save-ActivityFailures $journal -Now ($fixed.AddSeconds(3))
            [IO.File]::WriteAllText($signal, '')
        }
        $exit | Should -Be 7
        $quiet.Lines | Should -Be 0
        $quiet.Ticks | Should -BeGreaterThan 0
        (Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'failed').failures.count | Should -Be 2
        Update-ActivityFromLogObject $journal $token ([pscustomobject]@{
            msg = 'Failed to copy: denied'; object = 'third'; level = 'error'
        }) -Now ($fixed.AddSeconds(3))
        Complete-ActivityRun $journal 'failed'
        (Get-ActivityView -StateDir $dir -RunId $journal.RunId -Filter 'failed').failures.count | Should -Be 3
    }

    It 'resets a latest-run cursor at rotation and leaves the prior run selectable' {
        $dir = Join-Path $TestDrive 'rotation'
        $token = '4' * 64
        $old = '2' * 32
        $snapshot = New-RunStatus -Started (Get-Date) -Scope all
        foreach ($id in @($old, $snapshot.RunId)) {
            $journal = New-ActivityJournal -StateDir $dir -RunId $id -Started $snapshot.Started
            Start-ActivityFolder $journal $token 'Photos' $false
            Add-ActivityEvent $journal @{ Tok = $token; Path = $id; Kind = 'ok'; Dir = 'up'; Size = 0 }
            Complete-ActivityFolder $journal $token 'synced'
            Complete-ActivityRun $journal 'ok'
        }
        Complete-RunStatus -StateDir $dir -Snapshot $snapshot -Result 'ok'
        $ctx = @{ Config = @{ StateDir = $dir }; Args = @{ cursorRunId = $old; since = 20000 } }
        $latest = Invoke-GuiActionActivityGet -Ctx $ctx
        $latest.events[0].Path | Should -BeExactly $snapshot.RunId
        $latest.currentRunId | Should -BeExactly $snapshot.RunId

        $ctx.Args = @{ runId = $old }
        $previous = Invoke-GuiActionActivityGet -Ctx $ctx
        $previous.events[0].Path | Should -BeExactly $old
        $previous.currentRunId | Should -BeExactly $snapshot.RunId
    }

    It 'shows the latest file changes across an empty run and keys pagination to the shown run' {
        $dir = Join-Path $TestDrive 'latest-file-changes'
        $old = '7' * 32
        $snapshot = New-RunStatus -Started (Get-Date) -Scope all
        $oldJournal = New-ActivityJournal -StateDir $dir -RunId $old -Started (Get-Date).AddMinutes(-10).ToString('o')
        Add-ActivityEvent $oldJournal @{ Tok = ('8' * 64); Path = 'gone.txt'; Kind = 'ok'; Op = 'removal'; Side = 'pc'; Fate = 'removed' }
        Complete-ActivityRun $oldJournal ok
        $current = New-ActivityJournal -StateDir $dir -RunId $snapshot.RunId -Started $snapshot.Started
        $null = Write-RunStatus -StateDir $dir -Snapshot $snapshot
        $ctx = @{ Config = @{ StateDir = $dir }; Args = @{ filter = 'synced'; type = 'removal'; sort = 'newest'; cursorRunId = $old } }
        $live = Invoke-GuiActionActivityGet -Ctx $ctx
        $live.runId | Should -BeExactly $snapshot.RunId
        $live.events.Count | Should -Be 0

        Complete-ActivityRun $current ok
        Complete-RunStatus -StateDir $dir -Snapshot $snapshot -Result 'ok'
        $ctx.Args.cursorRunId = $snapshot.RunId
        $ctx.Args.before = '2000-01-01T00:00:00.0000000Z:e0000000000001000'
        $latest = Invoke-GuiActionActivityGet -Ctx $ctx
        $latest.runId | Should -BeExactly $old
        $latest.currentRunId | Should -BeExactly $snapshot.RunId
        $latest.events[0].Path | Should -BeExactly 'gone.txt'
        $ctx.Args.cursorRunId = $old
        $ctx.Args.before = $latest.nextBefore
        (Invoke-GuiActionActivityGet -Ctx $ctx).events.Count | Should -Be 0
        $ctx.Args.filter = 'failed'
        (Invoke-GuiActionActivityGet -Ctx $ctx).runId | Should -BeExactly $old
    }
}
