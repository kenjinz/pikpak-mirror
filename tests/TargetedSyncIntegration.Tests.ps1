BeforeDiscovery {
    $script:TargetedNoRclone = -not (Get-Command rclone -ErrorAction SilentlyContinue)
}

Describe 'TargetedSync: first-run scope and recovery' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        function New-TargetedPair {
            param([string]$Name, [string]$Path, [hashtable]$Flags = @{})
            @{ Name = $Name; Local = $Path; Remote = (Get-PlainPlace -Path $Path); Priority = 1 } + $Flags
        }
        function New-TargetedConfig {
            param([string]$Root, [hashtable[]]$Pairs)
            $rules = Join-Path $Root 'filters.txt'
            [IO.File]::WriteAllText($rules, '- *.tmp')
            @{
                Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
                LocalHolding = (Join-Path $Root 'holding'); StateDir = (Join-Path $Root 'state'); GlobalFiltersFile = $rules
                HoldingDays = 30; MaxDeletePercent = 50; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
                StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'; Layout = 'tree'; PrivatePaths = @(); Pairs = $Pairs
            }
        }
    }

    BeforeEach {
        $script:now = [datetime]'2026-12-02T13:45:00'
        # A short folder name: rclone's bisync session name repeats this whole path, and the lock file built from it
        # must stay under the 260-character Windows path limit on a runner whose temp folder is longer than usual.
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $script:parent = Join-Path $root 'Parent'
        $script:child = Join-Path $script:parent 'Child'
        $script:fresh = Join-Path $script:child 'Fresh'
        $script:other = Join-Path $root 'Other'
        New-Item -ItemType Directory -Path $script:fresh, $script:other -Force | Out-Null
        $script:cfg = New-TargetedConfig $root @(
            (New-TargetedPair 'Parent' $script:parent)
            (New-TargetedPair 'Child' $script:child @{ OwnRegion = $true })
            (New-TargetedPair 'Other' $script:other)
        )
        $script:remote = (Get-SyncRegions -Config $script:cfg | Where-Object StateKey -eq 'Child').RemotePath
        $script:state = New-MirrorState
        $script:state.PrivateConfirmedHash = Get-PrivatePathsHash -Config $script:cfg
        $script:state.LastSuccess = $script:now.AddDays(-3).ToString('o')
        $script:state.Pairs['Parent'] = @{ Seeded = $true; LastExit = 0; FilterHash = 'parent-original' }
        $script:state.Pairs['Child'] = @{ Seeded = $true; ResyncPending = $true; GuardedResync = $true }
        $script:state.Pairs['Other'] = @{ Seeded = $true; LastExit = 7; FilterHash = 'other-original' }
        $script:state.LastRunInfo = @{ Result = 'failed'; Issues = @(
            @{ Pair = 'Other'; Kind = 'other'; Message = 'unrelated issue'; Private = $false }
            @{ Pair = 'Child'; Kind = 'first-sync-deferred'; Message = 'previous defer'; Private = $false }
        ) }
        Add-PendingOldCopy -State $script:state -Raw 'old-copy' -Id (New-FolderId) -Name 'Other' -Kind pair -Now $script:now
        Save-MirrorState -StateDir $script:cfg.StateDir -State $script:state
        $script:outsideId = New-FolderId
        $script:index = New-OrdinalTable
        $script:index[$script:outsideId] = @{ Path = $script:other; Flags = (Get-PlaceFlags -Config $script:cfg -Path $script:other); Kind = 'pair' }
        Save-IdIndex -Config $script:cfg -Index $script:index
        $searched = Get-IdSearched -Config $script:cfg
        $null = $searched.Add($script:outsideId)
        Save-IdSearched -Config $script:cfg -Searched $searched
        $script:calls = New-Object System.Collections.Generic.List[object]
        $script:outputCalls = New-Object System.Collections.Generic.List[object]
        $script:listing = [string[]]@('Fresh/')
        $script:bisyncExit = 0
        $script:moveFrom = $null
        $script:moveTo = $null
        $script:moveLockHeld = $false
        Mock Invoke-Rclone {
            $script:calls.Add([string[]]$Arguments)
            $exit = 0
            if ($Arguments[0] -eq 'bisync') { $exit = $script:bisyncExit }
            [pscustomobject]@{ ExitCode = $exit; Bytes = [long]0; BudgetHit = ($exit -eq 8) }
        }
        Mock Invoke-RcloneOutput {
            $script:outputCalls.Add([string[]]$Arguments)
            if ($Arguments[0] -eq 'lsjson') { return @{ ExitCode = 0; Output = [string[]]@('[]') } }
            if ($Arguments[0] -eq 'lsf' -and $Arguments -contains '--dirs-only') {
                $listed = if ($Arguments -contains $script:child) { $script:listing } else { [string[]]@() }
                return @{ ExitCode = 0; Output = [string[]]$listed }
            }
            if ($Arguments[0] -eq 'lsf' -and $Arguments[1] -eq $script:moveFrom) {
                return @{ ExitCode = 0; Output = [string[]]@('old-file.txt') }
            }
            if ($Arguments[0] -eq 'moveto') {
                $probe = Enter-MirrorLock -StateDir $script:cfg.StateDir
                $script:moveLockHeld = $null -eq $probe
                if ($null -ne $probe) { Exit-MirrorLock -Handle $probe }
                return @{ ExitCode = 0; Output = [string[]]@() }
            }
            @{ ExitCode = 3; Output = [string[]]@() }
        }
        Mock Find-RemoteDirectoryIds { @{} }
        Mock Invoke-PendingOldCopyDeletes { @{ Deleted = @(); Waiting = @(); Dropped = @() } }
        Mock Send-MirrorToast { }
        Mock Remove-OldLogs { }
    }

    It 'rejects <Label> first-mode scope before changing run state' -ForEach @(
        @{ Label = 'omitted'; Keys = $null }
        @{ Label = 'empty'; Keys = [string[]]@() }
        @{ Label = 'whitespace'; Keys = [string[]]@(' ') }
    ) {
        $runArgs = @{ Mode = 'first' }
        if ($null -ne $Keys) { $runArgs.OnlyFolders = $Keys }
        $before = (Get-FileHash -LiteralPath (Join-Path $script:cfg.StateDir 'state.json')).Hash
        $caught = $null
        try { Invoke-MirrorRun -Config $script:cfg -Now $script:now @runArgs -ErrorAction Stop | Out-Null }
        catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty
        $caught.FullyQualifiedErrorId | Should -Not -Match 'NamedParameterNotFound'
        $script:calls.Count | Should -Be 0
        $script:outputCalls.Count | Should -Be 0
        (Get-FileHash -LiteralPath (Join-Path $script:cfg.StateDir 'state.json')).Hash | Should -BeExactly $before
    }

    It 'lists and syncs one explicit target, preserving unrelated index and health records' {
        $work = Join-Path $script:cfg.StateDir 'bisync'
        New-Item -ItemType Directory -Path $work | Out-Null
        $regions = @(Get-SyncRegions -Config $script:cfg)
        $parentSession = Get-FolderSessionName -Config $script:cfg -Folder ($regions | Where-Object StateKey -eq 'Parent')
        $childSession = Get-FolderSessionName -Config $script:cfg -Folder ($regions | Where-Object StateKey -eq 'Child')
        $parentLock = Join-Path $work ($parentSession + '.lck')
        $childLock = Join-Path $work ($childSession + '.lck')
        [IO.File]::WriteAllText($parentLock, 'untouched parent lock')
        [IO.File]::WriteAllText($childLock, 'interrupted target lock')
        $r = Invoke-MirrorRun -Config $script:cfg -Now $script:now -Mode first -OnlyFolders @('child', 'CHILD')
        $r.Ran -join ',' | Should -Be 'Child'
        $r.Errors | Should -BeNullOrEmpty
        $dirs = @($script:outputCalls | Where-Object { $_[0] -eq 'lsf' -and $_ -contains '--dirs-only' })
        $dirs.Count | Should -Be 1
        $dirs[0] | Should -Contain $script:child
        $both = @($script:outputCalls | Where-Object { $_[0] -eq 'lsjson' })
        $both.Count | Should -Be 2
        $both[0] | Should -Contain $script:child
        $both[1] | Should -Contain $script:remote
        $bisync = @($script:calls | Where-Object { $_[0] -eq 'bisync' })
        $bisync.Count | Should -Be 1
        $bisync[0][1] | Should -BeExactly $script:child
        $bisync[0][2] | Should -BeExactly $script:remote
        $bisync[0] | Should -Contain '--resync'
        Test-Path -LiteralPath $childLock | Should -BeFalse
        [IO.File]::ReadAllText($parentLock) | Should -BeExactly 'untouched parent lock'
        @($script:calls | Where-Object { $_[0] -in @('delete', 'purge') }).Count | Should -Be 0
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
        Should -Invoke Invoke-PendingOldCopyDeletes -Times 0 -Exactly
        Should -Invoke Remove-OldLogs -Times 0 -Exactly

        $saved = Get-MirrorState -StateDir $script:cfg.StateDir
        $saved.LastSuccess | Should -BeExactly $script:state.LastSuccess
        $saved.Pairs['Parent'].FilterHash | Should -Be 'parent-original'
        $saved.Pairs['Other'].FilterHash | Should -Be 'other-original'
        $saved.Pairs['Other'].LastExit | Should -Be 7
        $saved.Pairs['Child'].Seeded | Should -BeTrue
        $saved.Pairs['Child'].FilterHash | Should -Not -BeNullOrEmpty
        $saved.Pairs['Child'].Identity | Should -Not -BeNullOrEmpty
        $saved.Pairs['Child'].ContainsKey('ResyncPending') | Should -BeFalse
        $saved.Pairs['Child'].ContainsKey('GuardedResync') | Should -BeFalse
        ($saved.LastRunInfo.Issues | ForEach-Object Message) -join ',' | Should -Be 'unrelated issue'
        $saved.PendingOldCopies.Count | Should -Be 1
        $index = Get-IdIndex -Config $script:cfg
        $index[$script:outsideId].Path | Should -BeExactly $script:other
        (Get-IdSearched -Config $script:cfg).Contains($script:outsideId) | Should -BeTrue
        $index[(Read-DirectoryId -Path $script:fresh).Id].Path | Should -BeExactly $script:fresh
        $snapshot = Get-RunStatus -StateDir $script:cfg.StateDir
        $snapshot.Scope | Should -BeExactly 'first'
        $snapshot.Order -join ',' | Should -Be (Get-RunFolderToken -Kind pair -Name Child)
    }

    It 'skips stale, paused, stopped and inherited keys without widening the selected scope' {
        foreach ($name in 'Paused', 'Stopped', 'Inherited') {
            $path = Join-Path $script:parent $name
            New-Item -ItemType Directory -Path $path | Out-Null
            $flags = @{}
            if ($name -ne 'Inherited') {
                $flags[$name] = $true
                $flags.OwnRegion = $true
            }
            $script:cfg.Pairs += New-TargetedPair $name $path $flags
        }
        $r = Invoke-MirrorRun -Config $script:cfg -Now $script:now -Mode first -OnlyFolders @('Missing', 'Paused', 'Stopped', 'Inherited')
        $r.Ran | Should -BeNullOrEmpty
        foreach ($name in 'Missing', 'Paused', 'Stopped', 'Inherited') { $r.Skipped | Should -Contain $name }
        $script:calls.Count | Should -Be 0
        $script:outputCalls.Count | Should -Be 0
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
    }

    It 'defers an unknown ID without writing markers, then a scheduled full run settles it with the guard' {
        $unknown = Join-Path $script:child 'Unknown'
        New-Item -ItemType Directory -Path $unknown | Out-Null
        $id = New-FolderId
        $null = Write-DirectoryId -Path $unknown -Id $id -Kind pair -Set $false
        $script:listing += 'Unknown/'
        $before = (Get-FileHash -LiteralPath (Get-IdIndexPath -Config $script:cfg)).Hash
        $searchedBefore = (Get-FileHash -LiteralPath (Get-IdSearchedPath -Config $script:cfg)).Hash
        $first = Invoke-MirrorRun -Config $script:cfg -Now $script:now -Mode first -OnlyFolders Child
        $first.Ran | Should -BeNullOrEmpty
        $script:calls.Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:fresh '.pikpak-id') | Should -BeFalse
        (Get-FileHash -LiteralPath (Get-IdIndexPath -Config $script:cfg)).Hash | Should -BeExactly $before
        (Get-FileHash -LiteralPath (Get-IdSearchedPath -Config $script:cfg)).Hash | Should -BeExactly $searchedBefore
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
        $waiting = Get-MirrorState -StateDir $script:cfg.StateDir
        $waiting.Pairs['Child'].GuardedResync | Should -BeTrue
        @($waiting.LastRunInfo.Issues | Where-Object Pair -eq 'Child').Kind | Should -Contain 'first-sync-deferred'

        $full = Invoke-MirrorRun -Config $script:cfg -Now $script:now.AddHours(1)
        $full.Ran | Should -Contain 'Child'
        Should -Invoke Find-RemoteDirectoryIds -Times 1 -Exactly -ParameterFilter { $Ids -contains $id }
        @($script:outputCalls | Where-Object { $_[0] -eq 'lsjson' -and $_ -contains $script:remote }).Count | Should -Be 1
        $saved = Get-MirrorState -StateDir $script:cfg.StateDir
        $saved.Pairs['Child'].ContainsKey('GuardedResync') | Should -BeFalse
        @($saved.LastRunInfo.Issues | Where-Object Pair -eq 'Child').Count | Should -Be 0
    }

    It 'persists minted IDs through a budget cut without publishing them in the index' {
        $pin = New-FolderId
        $script:cfg.Pairs[1].Id = $pin
        $script:bisyncExit = 8
        $first = Invoke-MirrorRun -Config $script:cfg -Now $script:now -Mode first -OnlyFolders Child
        $first.Ran | Should -BeNullOrEmpty
        $id = (Read-DirectoryId -Path $script:fresh).Id
        Test-FolderId $id | Should -BeTrue
        (Get-IdSearched -Config $script:cfg).Contains($id) | Should -BeTrue
        (Get-IdSearched -Config $script:cfg).Contains($pin) | Should -BeTrue
        (Get-IdIndex -Config $script:cfg).ContainsKey($id) | Should -BeFalse
        $waiting = Get-MirrorState -StateDir $script:cfg.StateDir
        $waiting.Pairs['Child'].ResyncPending | Should -BeTrue
        $waiting.Pairs['Child'].GuardedResync | Should -BeTrue

        $script:bisyncExit = 0
        $retry = Invoke-MirrorRun -Config $script:cfg -Now $script:now.AddDays(1) -Mode first -OnlyFolders Child
        $retry.Ran | Should -Contain 'Child'
        (Read-DirectoryId -Path $script:fresh).Id | Should -BeExactly $id
        (Get-IdIndex -Config $script:cfg)[$id].Path | Should -BeExactly $script:fresh
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
    }

    It 'executes scoped moves under lock and removes only a confirmed-gone parked index record' {
        $moveId = New-FolderId
        $parkedId = New-FolderId
        $old = Join-Path $script:child 'Old'
        $parked = Join-Path $script:child '.pikpak-move-fixture'
        foreach ($item in @(@{ Id = $moveId; Path = $old }, @{ Id = $parkedId; Path = $parked })) {
            $script:index[$item.Id] = @{ Path = $item.Path; Flags = (Get-PlaceFlags -Config $script:cfg -Path $item.Path); Kind = 'pair' }
        }
        $script:moveFrom = Join-RemoteChild -Base $script:remote -Parts @('Old')
        $script:moveTo = Join-RemoteChild -Base $script:remote -Parts @('Fresh')
        $null = Write-DirectoryId -Path $script:fresh -Id $moveId -Kind pair -Set $false
        Save-IdIndex -Config $script:cfg -Index $script:index
        $r = Invoke-MirrorRun -Config $script:cfg -Now $script:now -Mode first -OnlyFolders Child
        $r.Ran | Should -Contain 'Child'
        $moves = @($script:outputCalls | Where-Object { $_[0] -eq 'moveto' })
        $moves.Count | Should -Be 1
        $moves[0][1] | Should -BeExactly $script:moveFrom
        $moves[0][2] | Should -BeExactly $script:moveTo
        $script:moveLockHeld | Should -BeTrue
        $saved = Get-IdIndex -Config $script:cfg
        $saved[$moveId].Path | Should -BeExactly $script:fresh
        $saved.ContainsKey($parkedId) | Should -BeFalse
        $saved[$script:outsideId].Path | Should -BeExactly $script:other
    }

    It 'does not open a UNC path from an outside index record' {
        $id = New-FolderId
        $script:index[$id] = @{ Path = '\\stage5-unc.invalid\share'; Flags = '00'; Kind = 'pair' }
        $null = Write-DirectoryId -Path $script:fresh -Id $id -Kind pair -Set $false
        Save-IdIndex -Config $script:cfg -Index $script:index
        Mock Read-TargetIdSnapshot { throw 'The test must never open the UNC marker.' } -ParameterFilter { $Path.StartsWith('\\') }
        $r = Invoke-MirrorRun -Config $script:cfg -Now $script:now -Mode first -OnlyFolders Child
        $r.Ran | Should -BeNullOrEmpty
        Should -Invoke Read-TargetIdSnapshot -Times 0 -Exactly -ParameterFilter { $Path.StartsWith('\\') }
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
        (Read-DirectoryId -Path $script:fresh).Id | Should -BeExactly $id
    }
}

Describe 'TargetedSync: Invoke-Sync entrypoint' {
    BeforeAll {
        function ConvertTo-TestFirstKeys {
            param([string]$Text)
            [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text))
        }
        function Invoke-TestFirstEntry {
            param([string[]]$ExtraArgs)
            $ErrorActionPreference = 'Continue'
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:entry -ConfigPath $script:entryConfig @ExtraArgs 2>$null | Out-Null
            $LASTEXITCODE
        }
    }
    BeforeEach {
        $script:entryRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $lib = Join-Path $script:entryRoot 'lib'
        New-Item -ItemType Directory -Path $lib -Force | Out-Null
        $script:entry = Join-Path $script:entryRoot 'Invoke-Sync.ps1'
        $script:entryConfig = Join-Path $script:entryRoot 'config.json'
        $script:invoked = $script:entryConfig + '.invoked'
        $script:hostileKey = '-A & 100% "quote" ' + [char]0x1EA1
        [IO.File]::WriteAllText($script:entryConfig, (ConvertTo-Json @{ Name = $script:hostileKey }))
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\scripts\Invoke-Sync.ps1') -Destination $script:entry
        [IO.File]::WriteAllText((Join-Path $lib '_load.ps1'), @'
function Get-MirrorConfig {
    param([string]$Path)
    $item = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
    @{ Name = $item.Name; Record = $Path + '.invoked' }
}
function Get-UnknownPairNames {
    param($Config, [string[]]$Names, [switch]$ConfigOnly)
    $Names | Where-Object { $_ -ine $Config.Name }
}
function Invoke-MirrorRun {
    param($Config, $Now, [string[]]$OnlyFolders, [string[]]$ForceResync, [string]$Mode, [string]$FirstConfigPath)
    [IO.File]::WriteAllText($Config.Record, (ConvertTo-Json @{ Mode = $Mode; Keys = @($OnlyFolders); Reload = $FirstConfigPath }))
    @{ Ran = @(); Skipped = @(); Errors = @(); Moved = 0 }
}
function Write-MirrorLog {}
function Publish-ConfigBackup {}
function Send-CrashToastOnce {}
'@)
    }

    It 'rejects <Case> without calling the run entrypoint' -ForEach @(
        @{ Case = 'malformed Base64'; Raw = 'not!base64' }
        @{ Case = 'invalid UTF-8'; Raw = 'wyg=' }
        @{ Case = 'an empty array'; Json = '[]' }
        @{ Case = 'a string instead of an array'; Json = '"Child"' }
        @{ Case = 'a non-string member'; Json = '["Child",23]' }
        @{ Case = 'a whitespace member'; Json = '[" "]' }
        @{ Case = 'a trailing comma'; Json = '["Child",]' }
        @{ Case = 'an unknown key'; Json = '["Unknown"]' }
    ) {
        $payload = if ($Raw) { $Raw } else { ConvertTo-TestFirstKeys $Json }
        (Invoke-TestFirstEntry @('-FirstSyncKeys', $payload)) | Should -Be 1
        Test-Path -LiteralPath $script:invoked | Should -BeFalse
    }

    It 'rejects using first sync and repair together' {
        $payload = ConvertTo-TestFirstKeys (ConvertTo-Json -InputObject @($script:hostileKey))
        (Invoke-TestFirstEntry @('-FirstSyncKeys', $payload, '-Resync', 'Child')) | Should -Be 1
        Test-Path -LiteralPath $script:invoked | Should -BeFalse
    }

    It 'round-trips an exact hostile key into only first mode' {
        $payload = ConvertTo-TestFirstKeys (ConvertTo-Json -InputObject @($script:hostileKey))
        (Invoke-TestFirstEntry @('-FirstSyncKeys', $payload)) | Should -Be 0
        $record = [IO.File]::ReadAllText($script:invoked) | ConvertFrom-Json
        $record.Mode | Should -Be 'first'
        $record.Reload | Should -BeExactly $script:entryConfig
        $record.Keys.Count | Should -Be 1
        $record.Keys[0] | Should -BeExactly $script:hostileKey
    }
}

Describe 'TargetedSync: local rclone sibling isolation' -Skip:$script:TargetedNoRclone {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
        $script:targetedSavedEnv = @{}
        foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_CONFIG*' -or $_.Name -eq 'RCLONE_MODIFY_WINDOW' })) {
            $script:targetedSavedEnv[$v.Name] = $v.Value
            Remove-Item -LiteralPath ('Env:' + $v.Name)
        }
        $script:aliasConfig = Join-Path $TestDrive 'targeted-rclone.conf'
        $env:RCLONE_CONFIG = $script:aliasConfig
        $env:RCLONE_MODIFY_WINDOW = '1s'
        $script:shortRoot = (New-Object -ComObject Scripting.FileSystemObject).GetFolder([string]$TestDrive).ShortPath
        $script:realCapture = (Get-Command Invoke-RcloneOutput).ScriptBlock
        $script:realRclone = (Get-Command Invoke-Rclone).ScriptBlock
    }

    AfterAll {
        Remove-Item Env:RCLONE_CONFIG, Env:RCLONE_MODIFY_WINDOW -ErrorAction SilentlyContinue
        foreach ($key in $script:targetedSavedEnv.Keys) { Set-Item -LiteralPath ('Env:' + $key) -Value $script:targetedSavedEnv[$key] }
    }

    It 'syncs only a restarted child with ten inherited sibling folders' {
        if ([string]::IsNullOrEmpty($script:shortRoot) -or $script:shortRoot.Length -gt ([string]$TestDrive).Length - 20) {
            Set-ItResult -Skipped -Because 'A short TestDrive spelling is required for the local alias bisync filenames.'
            return
        }
        $cloud = Join-Path $script:shortRoot 'cloud'
        $parent = Join-Path $script:shortRoot 'pc\Parent'
        $child = Join-Path $parent 'Child'
        New-Item -ItemType Directory -Path $cloud, $child -Force | Out-Null
        $created = & $script:realCapture -Arguments @('--config', $script:aliasConfig, 'config', 'create', 'pikpak', 'alias', ('remote=' + $cloud), '--non-interactive')
        $created.ExitCode | Should -Be 0
        $remotes = & $script:realCapture -Arguments @('--config', $script:aliasConfig, 'listremotes')
        $remotes.ExitCode | Should -Be 0
        $remotes.Output -join ',' | Should -Be 'pikpak:'
        Mock Send-MirrorToast { }
        Mock Show-MirrorToastNative { }

        $pairs = @(
            @{ Name = 'Parent'; Local = $parent; Remote = (Get-PlainPlace -Path $parent); Priority = 1 }
            @{ Name = 'Child'; Local = $child; Remote = (Get-PlainPlace -Path $child); Priority = 1; Stopped = $true }
        )
        foreach ($sibling in 1..10) {
            $name = "Sibling$sibling"
            $path = Join-Path $parent $name
            foreach ($dir in 1..3) {
                $sub = Join-Path $path "dir$dir"
                New-Item -ItemType Directory -Path $sub -Force | Out-Null
                foreach ($file in 1..2) { [IO.File]::WriteAllText((Join-Path $sub "file$file.txt"), "$name $dir $file") }
            }
            $pairs += @{ Name = $name; Local = $path; Remote = (Get-PlainPlace -Path $path); Priority = 2 }
        }
        $rules = Join-Path $script:shortRoot 'filters.txt'
        [IO.File]::WriteAllText($rules, '- *.tmp')
        $cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            LocalHolding = (Join-Path $script:shortRoot 'holding'); StateDir = (Join-Path $script:shortRoot 'state'); GlobalFiltersFile = $rules
            HoldingDays = 30; MaxDeletePercent = 50; DailyBudgetGB = 8; MonthlyBudgetGB = 250; QuotaWarnPercent = 90
            StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'; Layout = 'tree'; PrivatePaths = @(); Pairs = $pairs
        }
        $now = Get-Date
        Save-PrivateConfirmation -Config $cfg | Should -BeTrue
        $seed = Invoke-MirrorRun -Config $cfg -Now $now
        $seed.Errors | Should -BeNullOrEmpty
        $seed.Ran -join ',' | Should -Be 'Parent'

        $listings = @{}
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $cfg.StateDir 'bisync') -Filter '*.lst' -File) {
            $listings[$file.FullName] = (Get-FileHash -LiteralPath $file.FullName).Hash
        }
        $listings.Count | Should -BeGreaterOrEqual 2
        $before = Get-MirrorState -StateDir $cfg.StateDir
        $before.Pairs['Child'] = @{ Seeded = $true; ResyncPending = $true; GuardedResync = $true }
        $pairs[1].Remove('Stopped')
        $pairs[1].OwnRegion = $true
        Save-MirrorState -StateDir $cfg.StateDir -State $before

        $targetRegion = Get-SyncRegions -Config $cfg | Where-Object StateKey -eq 'Child'
        $cloudChild = Join-Path (Join-Path $cloud 'PC-Mirror') ($pairs[1].Remote.Replace('/', '\'))
        $cloudParent = Split-Path -Parent $cloudChild
        New-Item -ItemType Directory -Path $cloudChild -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $cloudChild 'remote-only.txt'), 'remote')
        [IO.File]::WriteAllText((Join-Path $child 'pc-only.txt'), 'local')
        [IO.File]::WriteAllText((Join-Path $parent 'Sibling1\wait.txt'), 'leave for full sync')
        $script:localCalls = New-Object System.Collections.Generic.List[object]
        Mock Invoke-RcloneOutput {
            $script:localCalls.Add([string[]]$Arguments)
            & $script:realCapture -Arguments $Arguments
        }
        Mock Invoke-Rclone {
            $script:localCalls.Add([string[]]$Arguments)
            & $script:realRclone -Arguments $Arguments -OnProgress $OnProgress -OnProgressTick $OnProgressTick
        }
        Mock Find-RemoteDirectoryIds { throw 'First mode must not search the remote tree.' }

        $r = Invoke-MirrorRun -Config $cfg -Now $now.AddMinutes(1) -Mode first -OnlyFolders Child
        $r.Errors | Should -BeNullOrEmpty
        $r.Ran -join ',' | Should -Be 'Child'
        $enumeration = @($script:localCalls | Where-Object { $_[0] -in @('lsf', 'lsjson', 'bisync') })
        @($enumeration | Where-Object { $_[0] -eq 'bisync' }).Count | Should -Be 1
        @($enumeration | Where-Object { $_[0] -eq 'lsf' -and $_ -contains '--dirs-only' }).Count | Should -Be 1
        foreach ($args1 in $enumeration) {
            @($args1 | Where-Object { $_ -ceq $child -or $_ -ceq $targetRegion.RemotePath }).Count | Should -BeGreaterThan 0
            $args1 | Should -Not -Contain $parent
        }
        Should -Invoke Find-RemoteDirectoryIds -Times 0 -Exactly
        [IO.File]::ReadAllText((Join-Path $child 'remote-only.txt')) | Should -Be 'remote'
        [IO.File]::ReadAllText((Join-Path $cloudChild 'pc-only.txt')) | Should -Be 'local'
        Test-Path -LiteralPath (Join-Path $cloudParent 'Sibling1\wait.txt') | Should -BeFalse
        foreach ($file in $listings.Keys) { (Get-FileHash -LiteralPath $file).Hash | Should -BeExactly $listings[$file] }
        $after = Get-MirrorState -StateDir $cfg.StateDir
        $after.Pairs['Parent'].LastRun | Should -BeExactly $before.Pairs['Parent'].LastRun
        foreach ($sibling in 1..10) { $after.Pairs.ContainsKey("Sibling$sibling") | Should -BeFalse }
    }
}
