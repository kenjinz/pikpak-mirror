BeforeAll {
    # Direct Pester runs bypass run.ps1, so isolate expanded default state and log paths here too.
    $script:SavedLocalAppData = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = Join-Path $TestDrive 'LocalAppData'
    $null = New-Item -ItemType Directory -Path $env:LOCALAPPDATA -Force
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
    # No test of this file may read the user's rclone config (it holds a live account): an rclone call that is not
    # mocked (cryptdecode for encrypted names, say) reads an empty throwaway config in $TestDrive instead. Every
    # RCLONE_CONFIG* variable is saved here and put back in AfterAll.
    $script:SavedRcloneEnv = @{}
    foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'RCLONE_CONFIG*' })) {
        $script:SavedRcloneEnv[$v.Name] = $v.Value
        Remove-Item -LiteralPath ('Env:' + $v.Name)
    }
    $script:ThrowawayRcloneConf = Join-Path $TestDrive 'isolated-rclone.conf'
    [IO.File]::WriteAllText($script:ThrowawayRcloneConf, '')
    $env:RCLONE_CONFIG = $script:ThrowawayRcloneConf
    $script:BridgeScript = (Resolve-Path (Join-Path $PSScriptRoot '..\scripts\Invoke-GuiAction.ps1')).ProviderPath
    $script:Now = [datetime]'2026-10-25T13:45:10'

    function Get-ShortTestRoot {
        # Bisync includes the local path and its tree spelling in each listing name.
        # Give path-sensitive fixtures a short alias to Pester's isolated TestDrive.
        if ($script:ShortTestDrive) { return ($script:ShortTestDrive + '\') }
        $inUse = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 2) })
        foreach ($drive in 'Z:', 'Y:', 'X:', 'W:', 'V:', 'U:') {
            if ($inUse -contains $drive -or (Get-PSDrive -Name $drive[0] -ErrorAction SilentlyContinue)) { continue }
            & subst.exe $drive $TestDrive | Out-Null
            if ($LASTEXITCODE -ne 0) { continue }
            $script:ShortTestDrive = $drive
            return ($drive + '\')
        }
        throw 'Could not map a short drive path for the bisync test fixtures.'
    }

    function New-TestSetup {
        # A valid config file with one pair (Docs) in a fresh folder under TestDrive.
        # -Private adds one encrypted folder, Photos.
        # -Tree: the config is already on the tree layout (Layout 'tree', each pair's Remote follows its path).
        param([switch]$Private, [switch]$Tree, [switch]$ShortRoot)
        $base = if ($ShortRoot) { Get-ShortTestRoot } else { $TestDrive }
        $root = Join-Path $base ([guid]::NewGuid().ToString('N'))
        $docs = Join-Path $root 'Docs'; $pics = Join-Path $root 'Pics'; $other = Join-Path $root 'Other'
        New-Item -ItemType Directory -Path $docs, $pics, $other, (Join-Path $docs 'Sub') -Force | Out-Null
        $cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            LocalHolding = (Join-Path $root 'holding'); StateDir = (Join-Path $root 'state')
            HoldingDays = 30; MaxDeletePercent = 10; DailyBudgetGB = 1; MonthlyBudgetGB = 30; QuotaWarnPercent = 90
            StaleRunDays = 3; LogKeepDays = 60; SyncTime = '20:00'; SyncAtLogon = $true
            PrivatePaths = @()
            Pairs = @(@{ Name = 'Docs'; Local = $docs; Remote = 'T/Docs'; Priority = 1 })
        }
        if ($Tree) { $cfg.Layout = 'tree'; $cfg.Pairs[0].Remote = (Get-PlainPlace -Path $docs) }
        $photos = Join-Path $root 'Photos'
        if ($Private) {
            New-Item -ItemType Directory -Path $photos -Force | Out-Null
            $cfg.PrivatePaths = @(@{ Path = $photos; Name = 'Photos' })
        }
        $path = Join-Path $root 'mirror.config.psd1'
        [IO.File]::WriteAllText($path, (ConvertTo-MirrorConfigText -Config $cfg), (New-Object Text.UTF8Encoding $true))
        [pscustomobject]@{ Root = $root; Path = $path; Photos = $photos; Docs = $docs; Pics = $pics; Other = $other; StateDir = (Join-Path $root 'state'); Holding = (Join-Path $root 'holding') }
    }
    function Use-LegacyBudgetKey {
        # Rewrites the file the way the live install has it: the per-run RunBudgetGB, no DailyBudgetGB.
        param([string]$Path)
        $t = [IO.File]::ReadAllText($Path).Replace('DailyBudgetGB', 'RunBudgetGB')
        [IO.File]::WriteAllText($Path, $t, (New-Object Text.UTF8Encoding $true))
    }
    function New-Req {
        # Built through JSON, exactly as the app's request arrives.
        param([string]$Action, [hashtable]$A = @{}, [switch]$Preview)
        (@{ action = $Action; args = $A; preview = [bool]$Preview } | ConvertTo-Json -Depth 10) | ConvertFrom-Json
    }
    function Invoke-Req {
        param($Req, [string]$ConfigPath)
        Invoke-GuiRequest -Request $Req -ConfigPath $ConfigPath -RepoRoot (Join-Path $TestDrive 'repo') -Now $script:Now
    }
    function New-RcloneResult { param([int]$ExitCode = 0, [string[]]$Output = @(), [string[]]$Errors = @()) [pscustomobject]@{ ExitCode = $ExitCode; Output = $Output; Errors = $Errors } }
    function New-StepResult { param([string]$Message) [pscustomobject]@{ Name = 'x'; Done = $false; Skipped = $false; Message = $Message; Warning = ''; Output = @() } }
}

AfterAll {
    if ($script:ShortTestDrive) {
        & subst.exe $script:ShortTestDrive /D | Out-Null
        $script:ShortTestDrive = $null
    }
    $env:LOCALAPPDATA = $script:SavedLocalAppData
    Remove-Item -LiteralPath Env:RCLONE_CONFIG -ErrorAction SilentlyContinue
    if ($script:SavedRcloneEnv) {
        foreach ($k in @($script:SavedRcloneEnv.Keys)) { Set-Item -LiteralPath ('Env:' + $k) -Value $script:SavedRcloneEnv[$k] }
    }
}

Describe 'Invoke-GuiRequest' {
    BeforeEach {
        # Nothing in these tests may reach rclone, Task Scheduler, the registry or start a process.
        Mock Invoke-GuiRclone { throw 'rclone must not run in unit tests' }
        Mock Test-RcloneInstalled { $true }
        Mock Test-SyncRunning { $false }
        Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready'; NextRun = '2026-10-25T20:00:00' } }
        Mock Set-GuiTaskEnabled { throw 'task change in unit test' }
        Mock Start-GuiTask { throw 'task start in unit test' }
        Mock Start-GuiDetached { throw 'process start in unit test' }
        Mock Register-MirrorTasks { throw 'tasks in unit test' }
        Mock New-MirrorPikPakRemote { throw 'remote in unit test' }
        Mock New-MirrorPrivateRemote { throw 'remote in unit test' }
        Mock Install-MirrorRclone { throw 'install in unit test' }
        Mock Invoke-RcloneCaptured { throw 'rclone must not run in unit tests' }
    }

    Context 'envelope' {
        It 'unknown action -> bad-request envelope' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'nope') $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'bad-request'
            $r.error.message | Should -Match 'nope'
        }
        It 'missing config -> config-missing envelope with a plain message' {
            $r = Invoke-Req (New-Req 'status') (Join-Path $TestDrive 'none\mirror.config.psd1')
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'config-missing'
            $r.error.message | Should -Match 'set up'
            $r.error.message | Should -Not -Match 'Exception|Cannot find path'
        }
        It 'an unhandled error -> internal with the generic message; the log has the text without the secret' {
            $s = New-TestSetup
            Mock Get-RawMirrorConfig { throw 'boom with hunter2inside' }
            $r = Invoke-Req (New-Req 'config.get' @{ password = 'hunter2inside' }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'internal'
            $r.error.message | Should -Be 'Something went wrong in PikPak Sync. Details are in the log.'
            $log = Get-ChildItem -LiteralPath (Join-Path $s.StateDir 'logs') -File | Get-Content -Raw
            $log | Should -Match 'boom'
            $log | Should -Not -Match 'hunter2inside'
        }
        It 'script writes exactly one JSON object to stdout' {
            $cfg = Join-Path $TestDrive 'nowhere\mirror.config.psd1'
            $out = @('{"action":"nope"}' | & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:BridgeScript -ConfigPath $cfg)
            $LASTEXITCODE | Should -Be 0
            $lines = @($out | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $lines.Count | Should -Be 1
            $j = $lines[0] | ConvertFrom-Json
            $j.ok | Should -BeFalse
            $j.error.code | Should -Be 'bad-request'
        }
        It 'script reads UTF-8 stdin and writes UTF-8 stdout (non-ASCII folder names survive)' {
            $dir = Join-Path $TestDrive ('Nh' + [char]0x1EA1 + 'c')
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            [IO.File]::WriteAllBytes((Join-Path $dir 'a.bin'), (New-Object byte[] 7))
            $bytes = (New-Object Text.UTF8Encoding $false).GetBytes((@{ action = 'folders.size'; args = @{ path = $dir } } | ConvertTo-Json -Compress))
            $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -ConfigPath "{1}"' -f $script:BridgeScript, (Join-Path $TestDrive 'nowhere.psd1'))
            $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
            $psi.StandardOutputEncoding = New-Object Text.UTF8Encoding $false
            $p = [Diagnostics.Process]::Start($psi)
            $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $p.StandardInput.Close()
            $out = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
            $j = $out | ConvertFrom-Json
            $j.ok | Should -BeTrue
            $j.data.bytes | Should -Be 7
        }
        It 'script rebuilds PATH (Update-SessionPath) right after loading the libs, before handling the request' {
            $tokens = $null; $errs = $null
            $ast = [Management.Automation.Language.Parser]::ParseFile($script:BridgeScript, [ref]$tokens, [ref]$errs)
            $cmds = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true))
            $load = @($cmds | Where-Object { $_.InvocationOperator -eq 'Dot' -and $_.Extent.Text -match '_load\.ps1' })[0]
            $upd = @($cmds | Where-Object { $_.GetCommandName() -eq 'Update-SessionPath' })
            $req = @($cmds | Where-Object { $_.GetCommandName() -eq 'Invoke-GuiRequest' })[0]
            $upd.Count | Should -Be 1
            $upd[0].Extent.StartOffset | Should -BeGreaterThan $load.Extent.StartOffset
            $upd[0].Extent.StartOffset | Should -BeLessThan $req.Extent.StartOffset
            (Get-Command Update-SessionPath -CommandType Function) | Should -Not -BeNullOrEmpty
        }
        It 'script answers bad-request to input that is not JSON' {
            $cfg = Join-Path $TestDrive 'nowhere\mirror.config.psd1'
            $out = @('this is not json' | & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:BridgeScript -ConfigPath $cfg)
            $lines = @($out | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $lines.Count | Should -Be 1
            ($lines[0] | ConvertFrom-Json).error.code | Should -Be 'bad-request'
        }
    }

    Context 'status and about' {
        It 'status returns Get-GuiStatus output in data' {
            $s = New-TestSetup
            Mock Get-GuiAboutInfo { @{ UsedBytes = [long]1GB; TotalBytes = [long]6GB; Email = 'a@b.c'; CheckedAt = 'x'; Error = $null } }
            Mock Get-GuiStatus { @{ Situation = 'ok'; Title = 'marker' } }
            $r = Invoke-Req (New-Req 'status') $s.Path
            $r.ok | Should -BeTrue
            $r.data.Situation | Should -Be 'ok'
            $r.data.Title | Should -Be 'marker'
            Should -Invoke Get-GuiStatus -Times 1 -Exactly -ParameterFilter {
                $Facts.TaskEnabled -eq $true -and $Facts.SyncRunning -eq $false -and $Facts.NextRun -eq '2026-10-25T20:00:00' -and
                $Facts.About.TotalBytes -eq [long]6GB -and @($Facts.ConfigErrors).Count -eq 0
            }
        }
        It 'status works end to end with no state file (never ran)' {
            $s = New-TestSetup
            Mock Get-GuiAboutInfo { @{ UsedBytes = $null; TotalBytes = $null; Email = $null; CheckedAt = $null; Error = 'network' } }
            $r = Invoke-Req (New-Req 'status') $s.Path
            $r.ok | Should -BeTrue
            $r.data.Situation | Should -Be 'never'
        }
        It 'status reports a missing sync task as paused' {
            $s = New-TestSetup
            Mock Get-GuiTaskInfo { @{ Exists = $false; Enabled = $false; State = $null; NextRun = $null } }
            Mock Get-GuiAboutInfo { @{ Error = $null } }
            (Invoke-Req (New-Req 'status') $s.Path).data.Situation | Should -Be 'paused'
        }
        It 'about maps a 401 to auth' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('Failed to about: HTTP error 401 (401 Unauthorized)') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{}') } -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            $r = Invoke-Req (New-Req 'about' @{ refresh = $true }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'auth'
            $r.error.message | Should -Not -Match '401'
        }
        It 'about maps other failures to network' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('dial tcp: no such host') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{}') } -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            (Invoke-Req (New-Req 'about' @{ refresh = $true }) $s.Path).error.code | Should -Be 'network'
        }
        It 'about follows an alias for the email and caches for 10 minutes' {
            $s = New-TestSetup
            $dump = '{"Pikpak remote":{"type":"pikpak","user":"me@x.y","pass":"zzz"},"pikpak":{"type":"alias","remote":"Pikpak remote:"}}'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{"total":6442450944,"used":1073741824,"free":5368709120}') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($dump) } -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            $r = Invoke-Req (New-Req 'about') $s.Path
            $r.ok | Should -BeTrue
            $r.data.email | Should -Be 'me@x.y'
            $r.data.totalBytes | Should -Be 6442450944
            $r.data.usedBytes | Should -Be 1073741824
            Test-Path -LiteralPath (Join-Path $s.StateDir 'gui-about.json') | Should -BeTrue
            Get-Content -LiteralPath (Join-Path $s.StateDir 'gui-about.json') -Raw | Should -Not -Match 'zzz'
            $r2 = Invoke-Req (New-Req 'about') $s.Path
            $r2.data.email | Should -Be 'me@x.y'
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            $null = Invoke-Req (New-Req 'about' @{ refresh = $true }) $s.Path
            Should -Invoke Invoke-GuiRclone -Times 2 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Should -Invoke Invoke-GuiRclone -Times 2 -Exactly -ParameterFilter {
                ($RcloneArgs -join ' ') -eq 'about --json --contimeout 10s --timeout 30s pikpak:'
            }
        }
        It 'about without rclone -> rclone-missing' {
            $s = New-TestSetup
            Mock Test-RcloneInstalled { $false }
            (Invoke-Req (New-Req 'about' @{ refresh = $true }) $s.Path).error.code | Should -Be 'rclone-missing'
        }
    }

    Context 'config' {
        It 'config.get returns the raw config with paths unexpanded' {
            $s = New-TestSetup
            $text = [IO.File]::ReadAllText($s.Path).Replace(("StateDir = '{0}'" -f $s.StateDir), "StateDir = '%LOCALAPPDATA%\PikPakMirror'")
            [IO.File]::WriteAllText($s.Path, $text)
            $r = Invoke-Req (New-Req 'config.get') $s.Path
            $r.ok | Should -BeTrue
            $r.data.StateDir | Should -Be '%LOCALAPPDATA%\PikPakMirror'
            $r.data.Pairs[0].Name | Should -Be 'Docs'
        }
        It 'config.get shows the old RunBudgetGB as the daily limit' {
            $s = New-TestSetup
            Use-LegacyBudgetKey $s.Path
            (Get-RawMirrorConfig -Path $s.Path).ContainsKey('DailyBudgetGB') | Should -BeFalse
            $r = Invoke-Req (New-Req 'config.get') $s.Path
            $r.data.DailyBudgetGB | Should -Be 1
        }
        It 'config.save of what config.get gave writes DailyBudgetGB and no RunBudgetGB' {
            $s = New-TestSetup
            Use-LegacyBudgetKey $s.Path
            $got = (Invoke-Req (New-Req 'config.get') $s.Path).data
            $r = Invoke-Req (New-Req 'config.save' @{ config = $got }) $s.Path
            $r.ok | Should -BeTrue
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.DailyBudgetGB | Should -Be 1
            $raw.ContainsKey('RunBudgetGB') | Should -BeFalse
        }
        It 'config.get then config.save of a config with an old BwLimit (<Desc>) succeeds and drops the key' -TestCases @(
            @{ Desc = 'empty'; Value = '' }
            @{ Desc = 'off'; Value = 'off' }
            @{ Desc = 'evening hours'; Value = '18:00,2M:off 23:00,off' }
            @{ Desc = 'custom'; Value = '1M' }
        ) {
            $s = New-TestSetup
            # the app's writer drops the key, so the old file is written by hand
            $text = [regex]::Replace([IO.File]::ReadAllText($s.Path), '(?m)^@\{', ('@{' + "`r`n    BwLimit = '$Value'"), 1)
            [IO.File]::WriteAllText($s.Path, $text, (New-Object Text.UTF8Encoding $true))
            (Get-RawMirrorConfig -Path $s.Path)['BwLimit'] | Should -BeExactly $Value
            $got = Invoke-Req (New-Req 'config.get') $s.Path
            $got.ok | Should -BeTrue
            $r = Invoke-Req (New-Req 'config.save' @{ config = $got.data }) $s.Path
            $r.ok | Should -BeTrue -Because ([string]$r.error.message)
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.ContainsKey('BwLimit') | Should -BeFalse
            $raw.HoldingDays | Should -Be 30
            $raw.SyncTime | Should -Be '20:00'
            @($raw.Pairs)[0].Name | Should -Be 'Docs'
        }
        It 'config.save returns config-invalid with the validator messages' {
            $s = New-TestSetup
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.DailyBudgetGB = -1
            $raw.SyncTime = '25:99'
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'config.save' @{ config = $raw }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'config-invalid'
            $r.error.message | Should -Match 'DailyBudgetGB must be a whole number'
            $r.error.message | Should -Match 'SyncTime must be'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'config.save keeps 0 as no transfer limit' {
            $s = New-TestSetup
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.DailyBudgetGB = [double]0; $raw.MonthlyBudgetGB = [double]0
            (Invoke-Req (New-Req 'config.save' @{ config = $raw }) $s.Path).ok | Should -BeTrue
            $loaded = Get-MirrorConfig -Path $s.Path
            $loaded.DailyBudgetGB | Should -Be 0
            $loaded.MonthlyBudgetGB | Should -Be 0
        }
        It 'config.save writes JSON numbers as whole numbers and keeps every pair' {
            $s = New-TestSetup
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Pics'; Local = $s.Pics; Remote = 'T/Pics'; Priority = 2 })
            $req = New-Req 'config.save' @{ config = $raw }
            $req.args.config.DailyBudgetGB = [double]2
            $r = Invoke-Req $req $s.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            $loaded = Get-MirrorConfig -Path $s.Path
            $loaded.DailyBudgetGB | Should -Be 2
            $loaded.DailyBudgetGB | Should -BeOfType [int]
            (Get-RawMirrorConfig -Path $s.Path).ContainsKey('RunBudgetGB') | Should -BeFalse
            $loaded.SyncAtLogon | Should -BeOfType [bool]
            @($loaded.Pairs).Count | Should -Be 2
            Test-Path -LiteralPath ($s.Path + '.bak') | Should -BeTrue
        }
        It 'config.save with preview validates but writes nothing' {
            $s = New-TestSetup
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.DailyBudgetGB = 5
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'config.save' @{ config = $raw } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview).Count | Should -BeGreaterThan 0
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            Test-Path -LiteralPath ($s.Path + '.bak') | Should -BeFalse
        }
    }

    Context 'folders' {
        It 'folders.suggest lists the five known folders' {
            Mock Get-GuiKnownFolderPath { 'C:\Users\Me\' + $Which }
            $r = Invoke-Req (New-Req 'folders.suggest') (Join-Path $TestDrive 'none.psd1')
            $r.ok | Should -BeTrue
            @($r.data).Count | Should -Be 5
            (@($r.data) | ForEach-Object { $_.name }) -join ',' | Should -Be 'Pictures,Documents,Desktop,Music,Videos'
            @($r.data)[0].path | Should -Be 'C:\Users\Me\MyPictures'
            @($r.data)[0].exists | Should -BeFalse
        }
        It 'folders.size counts bytes and reports complete' {
            $s = New-TestSetup
            [IO.File]::WriteAllBytes((Join-Path $s.Docs 'a.bin'), (New-Object byte[] 100))
            [IO.File]::WriteAllBytes((Join-Path $s.Docs 'Sub\b.bin'), (New-Object byte[] 50))
            $r = Invoke-Req (New-Req 'folders.size' @{ path = $s.Docs }) (Join-Path $TestDrive 'none.psd1')
            $r.ok | Should -BeTrue
            $r.data.bytes | Should -Be 150
            $r.data.complete | Should -BeTrue
        }
        It 'folders.size reports the newest file day, leaving the ID files out' {
            $s = New-TestSetup
            $a = Join-Path $s.Docs 'a.bin'; $b = Join-Path $s.Docs 'Sub\b.bin'; $m = Join-Path $s.Docs '.pikpak-sync.json'
            foreach ($f in $a, $b, $m) { [IO.File]::WriteAllBytes($f, (New-Object byte[] 10)) }
            [IO.File]::SetLastWriteTime($a, [datetime]'2026-03-04 10:00')
            [IO.File]::SetLastWriteTime($b, [datetime]'2026-05-06 10:00')
            [IO.File]::SetLastWriteTime($m, [datetime]'2026-11-01 10:00')
            $r = Invoke-Req (New-Req 'folders.size' @{ path = $s.Docs }) (Join-Path $TestDrive 'none.psd1')
            $r.data.changed | Should -Be '2026-05-06'
        }
        It 'folders.size on a missing folder -> not-found' {
            (Invoke-Req (New-Req 'folders.size' @{ path = (Join-Path $TestDrive 'gone') }) (Join-Path $TestDrive 'none.psd1')).error.code | Should -Be 'not-found'
        }
        It 'folders.add refuses a folder that is synced already (any spelling) with code refused' {
            $s = New-TestSetup
            $before = [IO.File]::ReadAllText($s.Path)
            foreach ($p in @($s.Docs, $s.Docs.ToUpperInvariant(), ($s.Docs + '\'))) {
                $r = Invoke-Req (New-Req 'folders.add' @{ path = $p }) $s.Path
                $r.ok | Should -BeFalse -Because $p
                $r.error.code | Should -Be 'refused' -Because $p
                $r.error.message | Should -Match "already synced \(as 'Docs'\)" -Because $p
            }
            # a folder that holds the holding folder
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Root }) $s.Path
            $r.error.code | Should -Be 'refused'
            # a folder inside a synced one is added now; one that is not there is not found
            (Invoke-Req (New-Req 'folders.add' @{ path = (Join-Path $s.Docs 'NotThere') }) $s.Path).error.code | Should -Be 'not-found'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'folders.add refuses a folder that is (inside) an encrypted folder' {
            $s = New-TestSetup
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.PrivatePaths = @(@{ Path = $s.Other; Name = 'Other' })
            Save-MirrorConfig -Path $s.Path -Config $raw | Should -BeNullOrEmpty
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match 'encrypted'
        }
        It 'folders.add adds a pair and returns the updated list' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics }) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.pairs).Count | Should -Be 2
            $r.data.pairs[1].Name | Should -Be 'Pics'
            $r.data.pairs[1].Priority | Should -Be 3
            $names = @((Get-MirrorConfig -Path $s.Path).Pairs | ForEach-Object { $_.Name })
            $names -join ',' | Should -Be 'Docs,Pics'
        }
        It 'folders.add with preview changes nothing' {
            $s = New-TestSetup
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview)[0] | Should -Match 'Pics'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
    }

    Context 'private folders' {
        BeforeEach {
            # This PC has a recovery key (the private remote) unless a test says otherwise.
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
        }
        It 'private.review reports size, the pair it is and the plain copy check' {
            $s = New-TestSetup
            [IO.File]::WriteAllBytes((Join-Path $s.Docs 'a.bin'), (New-Object byte[] 10))
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('a.bin') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'private.review' @{ path = $s.Docs }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.exists | Should -BeTrue
            $r.data.alsoPair | Should -Be 'Docs'
            $r.data.plainCopy.verified | Should -BeTrue
            $r.data.plainCopy.found | Should -BeTrue
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Mirror/T/Docs' }
        }
        It 'private.review of a folder outside every pair needs no check' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'private.review' @{ path = $s.Other }) $s.Path
            $r.data.alsoPair | Should -BeNullOrEmpty
            $r.data.plainCopy.verified | Should -BeTrue
            $r.data.plainCopy.found | Should -BeFalse
        }
        It 'M3: the encrypted add refuses a folder that is a synced folder and changes nothing' {
            $s = New-TestSetup
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Docs; encrypted = $true }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly ('{0} is synced now. Use Make encrypted on its row on Home, so it is synced one last time first.' -f $s.Docs)
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            (Get-MirrorConfig -Path $s.Path).PrivatePaths.Count | Should -Be 0
        }
        It 'the encrypted add of a new folder saves it and the confirmation' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            $cfg = Get-MirrorConfig -Path $s.Path
            (@($cfg.Pairs) | ForEach-Object { $_.Name }) -join ',' | Should -Be 'Docs'
            @($cfg.PrivatePaths).Count | Should -Be 1
            $cfg.PrivatePaths[0].Path | Should -Be $s.Other
            (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config $cfg)
        }
        It 'the encrypted add refuses while a sync is running and changes nothing' {
            $s = New-TestSetup
            Mock Test-SyncRunning { $true }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true }) $s.Path
            $r.error.code | Should -Be 'locked'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'the encrypted add refuses with a plain message when this PC has no private remote, and changes nothing' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly "Encrypted folders need a recovery key, and this PC doesn't have one yet. Set it up with the setup steps in docs\README.md."
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -BeNullOrEmpty
        }
        It 'the encrypted add: when rclone listremotes fails, an error and nothing changes' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('config file locked') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.message | Should -BeExactly "Couldn't read this PC's rclone settings. Try again."
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'the encrypted add refuses a folder that holds the holding folder' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Root; encrypted = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
        }
    }

    Context 'folder kind: add encrypted from Home, change a folder between synced and encrypted' {
        BeforeEach {
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
        }
        It 'folders.add with encrypted adds an encrypted folder, not a pair' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.encrypted | Should -BeTrue
            $r.data.saved | Should -BeTrue
            $cfg = Get-MirrorConfig -Path $s.Path
            (@($cfg.Pairs) | ForEach-Object { $_.Name }) -join ',' | Should -Be 'Docs'
            @($cfg.PrivatePaths).Count | Should -Be 1
            $cfg.PrivatePaths[0].Path | Should -Be $s.Other
            $cfg.PrivatePaths[0].Name | Should -Be 'Other'
            (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config $cfg)
            @($r.data.pairs).Count | Should -Be 1
        }
        It 'folders.add with encrypted applies private.add refusals (no key, running sync, overlaps) and changes nothing' {
            $s = New-TestSetup
            $before = [IO.File]::ReadAllText($s.Path)
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly "Encrypted folders need a recovery key, and this PC doesn't have one yet. Set it up with the setup steps in docs\README.md."
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            (Invoke-Req (New-Req 'folders.add' @{ path = $s.Root; encrypted = $true }) $s.Path).error.code | Should -Be 'refused'
            # a folder that is already synced is not silently converted from the add box
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Docs; encrypted = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match 'is synced now\. Use Make encrypted'
            Mock Test-SyncRunning { $true }
            (Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true }) $s.Path).error.code | Should -Be 'locked'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'I1: folders.add with encrypted refuses a folder inside a synced folder and changes nothing' {
            $s = New-TestSetup
            $before = [IO.File]::ReadAllText($s.Path)
            $sub = Join-Path $s.Docs 'Sub'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $sub; encrypted = $true }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly ('{0} is inside the synced folder Docs, so it is already in PikPak readable. Use Settings, Add encrypted folder: it shows that copy and what to do with it.' -f $sub)
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'folders.add without the flag still adds a pair' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.pairs).Count | Should -Be 2
            (Get-MirrorConfig -Path $s.Path).PrivatePaths.Count | Should -Be 0
        }
        It 'folders.add with encrypted in preview changes nothing and says so' {
            $s = New-TestSetup
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true } -Preview) $s.Path
            $r.ok | Should -BeTrue
            $r.data.encrypted | Should -BeTrue
            @($r.data.preview)[0] | Should -Match 'encrypted'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'the encrypted add names a new folder with the conversion naming rule (and (2) for a taken name)' {
            $s = New-TestSetup
            $a = Join-Path $s.Root 'x\Pics'; New-Item -ItemType Directory -Path $a -Force | Out-Null
            $null = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; encrypted = $true }) $s.Path
            $null = Invoke-Req (New-Req 'folders.add' @{ path = $a; encrypted = $true }) $s.Path
            (@((Get-MirrorConfig -Path $s.Path).PrivatePaths) | ForEach-Object { $_.Name }) -join ',' | Should -Be 'Pics,Pics (2)'
        }
    }

    Context 'sync and schedule' {
        It 'sync.start starts the scheduled task' {
            $s = New-TestSetup
            Mock Start-GuiTask { }
            $r = Invoke-Req (New-Req 'sync.start') $s.Path
            $r.data.started | Should -BeTrue
            Should -Invoke Start-GuiTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'PikPakMirror-Sync' }
        }
        It 'sync.start refuses while syncing is paused' {
            $s = New-TestSetup
            Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $false; State = 'Disabled'; NextRun = $null } }
            (Invoke-Req (New-Req 'sync.start') $s.Path).error.code | Should -Be 'refused'
        }
        It 'sync.start is refused while the sync lock is held (a migration holds it), and nothing starts' {
            $s = New-TestSetup
            Mock Start-GuiTask { }
            $h = Enter-MirrorLock -StateDir $s.StateDir
            try { $r = Invoke-Req (New-Req 'sync.start') $s.Path }
            finally { Exit-MirrorLock -Handle $h }
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'locked'
            Should -Invoke Start-GuiTask -Times 0 -Exactly
            # the lock is free again afterwards: the probe left nothing behind
            (Invoke-Req (New-Req 'sync.start') $s.Path).data.started | Should -BeTrue
        }
        It 'sync.repair starts a detached headless resync of that folder' {
            $s = New-TestSetup
            Mock Start-GuiDetached { }
            $r = Invoke-Req (New-Req 'sync.repair' @{ name = 'Docs' }) $s.Path
            $r.data.started | Should -BeTrue
            Should -Invoke Start-GuiDetached -Times 1 -Exactly -ParameterFilter {
                $FilePath -eq 'conhost.exe' -and $Arguments -match '^--headless powershell\.exe' -and $Arguments -match 'Invoke-Sync\.ps1' -and $Arguments -match '-Resync Docs$'
            }
            (Invoke-Req (New-Req 'sync.repair' @{ name = 'Nope' }) $s.Path).error.code | Should -Be 'not-found'
        }
        It 'watch.roots lists the region roots that sync, not paused, stopped or nested ones' {
            $s = New-TestSetup -Tree -Private
            $cfg = Get-MirrorConfig -Path $s.Path
            $other = Join-Path $s.Root 'Other'
            New-Item -ItemType Directory -Path $other, (Join-Path $s.Docs 'Inner') -Force | Out-Null
            $cfg.Pairs += @{ Name = 'Other'; Local = $other; Remote = (Get-PlainPlace -Path $other); Priority = 2; Paused = $true }
            $cfg.Pairs += @{ Name = 'Inner'; Local = (Join-Path $s.Docs 'Inner'); Remote = (Get-PlainPlace -Path (Join-Path $s.Docs 'Inner')); Priority = 3 }
            [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $cfg), (New-Object Text.UTF8Encoding $true))
            $r = Invoke-Req (New-Req 'watch.roots') $s.Path
            $r.error.message | Should -BeNullOrEmpty
            $r.ok | Should -BeTrue
            $r.data.enabled | Should -BeTrue
            @($r.data.roots) | Should -Contain $s.Docs
            @($r.data.roots) | Should -Contain $s.Photos
            @($r.data.roots) | Should -Not -Contain $other
            @($r.data.roots) | Should -Not -Contain (Join-Path $s.Docs 'Inner')
            $r.data.config | Should -Be ([IO.Path]::GetFullPath($s.Path))
        }
        It 'watch.roots is off before the tree layout' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'watch.roots') $s.Path
            $r.ok | Should -BeTrue
            $r.data.enabled | Should -BeFalse
            @($r.data.roots).Count | Should -Be 0
        }
        It 'watch.changed mark queues a PC change for the owning region and starts nothing' {
            $s = New-TestSetup -Tree
            Mock Start-GuiDetached { }
            $r = Invoke-Req (New-Req 'watch.changed' @{ path = (Join-Path $s.Docs 'Sub'); phase = 'mark' }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.done | Should -BeTrue
            $q = Get-TargetQueue -StateDir $s.StateDir
            $q.Items['Docs'].Sources | Should -Contain 'pc-change'
            Should -Invoke Start-GuiDetached -Times 0 -Exactly
        }
        It 'watch.changed sync queues the change and starts a sync of that region' {
            $s = New-TestSetup -Tree
            Mock Start-GuiDetached { }
            $r = Invoke-Req (New-Req 'watch.changed' @{ path = $s.Docs; phase = 'sync' }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.done | Should -BeTrue
            (Get-TargetQueue -StateDir $s.StateDir).Items['Docs'].Sources | Should -Contain 'pc-change'
            Should -Invoke Start-GuiDetached -Times 1 -Exactly -ParameterFilter {
                $FilePath -eq 'conhost.exe' -and $Arguments -match 'Invoke-Sync\.ps1' -and $Arguments -match '-Targets "?Docs"?$'
            }
        }
        It 'watch.changed answers busy and changes nothing while a sync holds the lock' {
            $s = New-TestSetup -Tree
            Mock Start-GuiDetached { }
            $lock = Enter-MirrorLock -StateDir $s.StateDir
            try {
                foreach ($phase in 'mark', 'sync') {
                    $r = Invoke-Req (New-Req 'watch.changed' @{ path = $s.Docs; phase = $phase }) $s.Path
                    $r.ok | Should -BeTrue
                    $r.data.done | Should -BeFalse
                    $r.data.reason | Should -BeExactly 'busy'
                }
            }
            finally { Exit-MirrorLock -Handle $lock }
            (Get-TargetQueue -StateDir $s.StateDir).Items.psbase.Count | Should -Be 0
            Should -Invoke Start-GuiDetached -Times 0 -Exactly
        }
        It 'watch.changed keeps the change queued but starts nothing when today''s limit is used up' {
            $s = New-TestSetup -Tree
            Mock Start-GuiDetached { }
            $st = New-MirrorState
            $st.DayStopped = '2026-10-25'
            Save-MirrorState -StateDir $s.StateDir -State $st
            $r = Invoke-Req (New-Req 'watch.changed' @{ path = $s.Docs; phase = 'sync' }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.reason | Should -BeExactly 'limit'
            (Get-TargetQueue -StateDir $s.StateDir).Items['Docs'].Sources | Should -Contain 'pc-change'
            Should -Invoke Start-GuiDetached -Times 0 -Exactly
        }
        It 'watch.changed ignores <Case>' -TestCases @(
            @{ Case = 'a paused folder' }
            @{ Case = 'a path that is not synced' }
            @{ Case = 'syncing turned off' }
        ) {
            param($Case)
            $s = New-TestSetup -Tree
            Mock Start-GuiDetached { }
            $path = $s.Docs
            if ($Case -eq 'a paused folder') {
                $cfg = Get-MirrorConfig -Path $s.Path
                $cfg.Pairs[0].Paused = $true
                [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $cfg), (New-Object Text.UTF8Encoding $true))
            }
            if ($Case -eq 'a path that is not synced') { $path = $s.Other }
            if ($Case -eq 'syncing turned off') { Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $false; State = 'Disabled' } } }
            $r = Invoke-Req (New-Req 'watch.changed' @{ path = $path; phase = 'sync' }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.done | Should -BeFalse
            (Get-TargetQueue -StateDir $s.StateDir).Items.psbase.Count | Should -Be 0
            Should -Invoke Start-GuiDetached -Times 0 -Exactly
        }
        It 'sync.folder starts the detached engine with the owning region key as Targets' {
            $s = New-TestSetup -Tree
            $cfg = Get-MirrorConfig -Path $s.Path
            $cfg.Pairs[0].Name = 'Top Folder'
            [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $cfg), (New-Object Text.UTF8Encoding $true))
            Mock Start-GuiDetached { }
            $r = Invoke-Req (New-Req 'sync.folder' @{ path = $s.Docs }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.started | Should -BeTrue
            Should -Invoke Start-GuiDetached -Times 1 -Exactly -ParameterFilter {
                $FilePath -eq 'conhost.exe' -and $Arguments -match '^--headless powershell\.exe' -and
                $Arguments -match 'Invoke-Sync\.ps1' -and $Arguments -match '-Targets "Top Folder"$' -and
                $Arguments -notmatch '-Resync'
            }
            Should -Invoke Start-GuiTask -Times 0 -Exactly
        }
        It 'sync.folder on a nested child answers with its owning region and partOf' {
            $s = New-TestSetup -Tree
            Mock Start-GuiDetached { }
            $r = Invoke-Req (New-Req 'sync.folder' @{ path = (Join-Path $s.Docs 'Sub') }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.started | Should -BeTrue
            $r.data.scope.name | Should -BeExactly 'Docs'
            $r.data.scope.private | Should -BeFalse
            $r.data.scope.partOf | Should -BeExactly 'Sub'
        }
        It 'sync.folder refuses <Case> before starting anything' -TestCases @(
            @{ Case = 'a paused folder'; Flag = 'Paused'; MessagePattern = 'resume' }
            @{ Case = 'a stopped folder'; Flag = 'Stopped'; MessagePattern = 'stopped' }
            @{ Case = 'Sync off'; Flag = $null; MessagePattern = 'Settings' }
            @{ Case = 'a used-up budget'; Flag = $null; MessagePattern = 'transfer limit' }
        ) {
            param($Case, $Flag, $MessagePattern)
            $s = New-TestSetup -Tree
            if ($Flag) {
                $cfg = Get-MirrorConfig -Path $s.Path
                $cfg.Pairs[0][$Flag] = $true
                [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $cfg), (New-Object Text.UTF8Encoding $true))
            }
            if ($Case -eq 'Sync off') {
                Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $false; State = 'Disabled' } }
            }
            if ($Case -eq 'a used-up budget') {
                $st = New-MirrorState
                $st.DayStopped = '2026-10-25'
                Save-MirrorState -StateDir $s.StateDir -State $st
            }
            $r = Invoke-Req (New-Req 'sync.folder' @{ path = $s.Docs }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -BeExactly 'refused'
            $r.error.message | Should -Match $MessagePattern
            Should -Invoke Start-GuiDetached -Times 0 -Exactly
        }
        It 'sync.folder returns locked while another run holds the lock' {
            $s = New-TestSetup -Tree
            Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $false; State = 'Disabled' } } -ParameterFilter {
                $TaskName -eq 'PikPakMirror-Watch'
            }
            $lock = Enter-MirrorLock -StateDir $s.StateDir
            $lock | Should -Not -BeNullOrEmpty
            try {
                $r = Invoke-Req (New-Req 'sync.folder' @{ path = $s.Docs }) $s.Path
                $r.ok | Should -BeFalse
                $r.error.code | Should -BeExactly 'locked'
                Should -Invoke Start-GuiDetached -Times 0 -Exactly
            }
            finally { Exit-MirrorLock -Handle $lock }
        }
        It 'sync.folder M0M1 review queues while busy with Watch on and retains the immediate owning scope' {
            $s = New-TestSetup -Tree
            $path = Join-Path $s.Docs 'Sub'
            Mock Start-GuiDetached { }
            Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready' } }
            $lock = Enter-MirrorLock -StateDir $s.StateDir
            $lock | Should -Not -BeNullOrEmpty
            try {
                $r = Invoke-Req (New-Req 'sync.folder' @{ path = $path }) $s.Path
                $r.ok | Should -BeTrue
                $r.data.started | Should -BeFalse
                $r.data.queued | Should -BeTrue
                $r.data.scope.name | Should -BeExactly 'Docs'
                $r.data.scope.private | Should -BeFalse
                $r.data.scope.partOf | Should -BeExactly 'Sub'
                (Get-TargetQueue -StateDir $s.StateDir).Items.Docs.Sources | Should -Contain 'manual'
                Should -Invoke Start-GuiDetached -Times 0 -Exactly
            }
            finally { Exit-MirrorLock -Handle $lock }
        }
        It 'sync.folder saves manual work before starting the detached process' {
            $s = New-TestSetup -Tree
            $script:TargetQueueAtLaunch = $null
            Mock Start-GuiDetached { $script:TargetQueueAtLaunch = Get-TargetQueue -StateDir $s.StateDir }
            $r = Invoke-Req (New-Req 'sync.folder' @{ path = $s.Docs }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.started | Should -BeTrue
            $script:TargetQueueAtLaunch.Items.Docs.Sources | Should -Contain 'manual'
        }
        It 'Watch is toggled with Sync when Settings sets paused to <Paused>' -TestCases @(
            @{ Paused = $true }
            @{ Paused = $false }
        ) {
            param($Paused)
            $s = New-TestSetup -Tree
            Mock Set-GuiTaskEnabled { }
            $r = Invoke-Req (New-Req 'schedule.set' @{ paused = $Paused }) $s.Path
            $r.ok | Should -BeTrue
            Should -Invoke Set-GuiTaskEnabled -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'PikPakMirror-Sync' -and $Enabled -eq (-not $Paused) }
            Should -Invoke Set-GuiTaskEnabled -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'PikPakMirror-Watch' -and $Enabled -eq (-not $Paused) }
        }
        It 'ChangeDetection reports pending and fallback reasons without leaking an encrypted path' {
            $s = New-TestSetup -Tree -Private
            Mock Get-GuiAboutInfo { @{ UsedBytes = 100; TotalBytes = 1000; Error = $null } }
            Mock Get-GuiBackupInfo { @{} }
            Mock Invoke-RcloneOutput {
                $i = [array]::IndexOf($Arguments, '--')
                [pscustomobject]@{ ExitCode = 0; Output = @($Arguments | Select-Object -Skip ($i + 1) | ForEach-Object { "$_ `t enc-$_" }) }
            }
            $queue = Get-TargetQueue -StateDir $s.StateDir
            $null = Add-TargetWork -Queue $queue -StateKey Docs -Source pc-change -Now $script:Now
            $null = Add-TargetWork -Queue $queue -StateKey 'private:Photos' -Source recheck -Now $script:Now
            $queue.Detector.Mode = 'inventory'
            $queue.Detector.LastScan = $script:Now.ToString('o')
            $queue.Detector.Untrusted = @{ 'private:Photos' = 'too-large' }
            Save-TargetQueue -StateDir $s.StateDir -Queue $queue
            $r = Invoke-Req (New-Req 'status') $s.Path
            $r.ok | Should -BeTrue
            $cd = $r.data.ChangeDetection
            $cd.Mode | Should -BeExactly 'inventory'
            $cd.Pending | Should -Be 2
            $cd.Waiting | Should -Be 1
            $cd.Checking | Should -Be 1
            $cd.WaitingSince | Should -Not -BeNullOrEmpty
            ($cd | ConvertTo-Json -Depth 5 -Compress) | Should -Not -Match 'private:Photos'
            @($cd.Untrusted).Count | Should -Be 1
            $cd.Untrusted[0].Private | Should -BeTrue
            $cd.Untrusted[0].Reason | Should -BeExactly 'too-large'
            ($cd | ConvertTo-Json -Depth 5 -Compress) | Should -Not -Match ([regex]::Escape($s.Photos.Replace('\','\\')))
        }
        It 'sync.folder preview names the region and the targeted command' {
            $s = New-TestSetup -Tree
            $r = Invoke-Req (New-Req 'sync.folder' @{ path = (Join-Path $s.Docs 'Sub') } -Preview) $s.Path
            $r.ok | Should -BeTrue
            $r.data.started | Should -BeFalse
            $preview = $r.data.preview -join "`n"
            $preview | Should -Match 'Docs'
            $preview | Should -Match 'Invoke-Sync\.ps1'
            $preview | Should -Match '-Targets "?Docs"?'
            $preview | Should -Not -Match '-Resync'
            Should -Invoke Start-GuiDetached -Times 0 -Exactly
        }
        It 'F6: holding.list does not call the encrypted remote when the config has no PrivatePaths key' {
            $ctx = @{ Config = @{ LocalHolding = (Join-Path $TestDrive 'nohold'); Remote = 'pikpak'; HoldingRoot = 'PC-Holding'; PrivateRemote = 'private'; Pairs = @() }; Now = $script:Now }
            $script:listed = New-Object System.Collections.Generic.List[string]
            Mock Invoke-GuiRclone { $script:listed.Add([string]$RcloneArgs[-1]); New-RcloneResult -ExitCode 3 }
            $null = Invoke-GuiActionHoldingList -Ctx $ctx
            @($script:listed) | Should -Be @('pikpak:PC-Holding')
        }
        It 'F2: sync.start and sync.repair are refused while the day is paused, and nothing starts' {
            $s = New-TestSetup
            Mock Start-GuiTask { }
            Mock Start-GuiDetached { }
            $st = New-MirrorState; $st.DayStopped = '2026-10-25'
            Save-MirrorState -StateDir $s.StateDir -State $st
            $r = Invoke-Req (New-Req 'sync.start') $s.Path
            $r.ok | Should -BeFalse; $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly "Today's transfer limit is reached. Try again to sync after the limit resets tomorrow."
            $r = Invoke-Req (New-Req 'sync.repair' @{ name = 'Docs' }) $s.Path
            $r.ok | Should -BeFalse; $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match 'repair after the limit resets tomorrow\.$'
            Should -Invoke Start-GuiTask -Times 0 -Exactly
            Should -Invoke Start-GuiDetached -Times 0 -Exactly
        }
        It 'F2: sync.start is refused while the month is paused, naming the 1st' {
            $s = New-TestSetup
            Mock Start-GuiTask { }
            $st = New-MirrorState; $st.MonthStopped = '2026-10'
            Save-MirrorState -StateDir $s.StateDir -State $st
            $r = Invoke-Req (New-Req 'sync.start') $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match '1 November'
            Should -Invoke Start-GuiTask -Times 0 -Exactly
        }
        It 'F2: a pause from yesterday does not refuse' {
            $s = New-TestSetup
            Mock Start-GuiTask { }
            $st = New-MirrorState; $st.DayStopped = '2026-10-24'
            Save-MirrorState -StateDir $s.StateDir -State $st
            (Invoke-Req (New-Req 'sync.start') $s.Path).data.started | Should -BeTrue
        }
        It 'repairs an encrypted folder whose name has spaces' {
            $s = New-TestSetup
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.PrivatePaths = @(@{ Path = $s.Other; Name = 'My Photos' })
            Save-MirrorConfig -Path $s.Path -Config $raw | Should -BeNullOrEmpty
            $r = Invoke-Req (New-Req 'sync.repair' @{ name = 'My Photos'; private = $true } -Preview) $s.Path
            $r.ok | Should -BeTrue
            $r.data.started | Should -BeFalse
            @($r.data.preview)[0] | Should -Match ([regex]::Escape('-Resync "private:My Photos"') + '$')
            # without private it is a synced folder name, and there is none of that name
            (Invoke-Req (New-Req 'sync.repair' @{ name = 'My Photos' } -Preview) $s.Path).error.code | Should -Be 'not-found'
            # a synced folder is still repaired by its plain name, even with private = $false
            @((Invoke-Req (New-Req 'sync.repair' @{ name = 'Docs'; private = $false } -Preview) $s.Path).data.preview)[0] | Should -Match '-Resync Docs$'
            # an encrypted folder that does not exist
            (Invoke-Req (New-Req 'sync.repair' @{ name = 'Docs'; private = $true } -Preview) $s.Path).error.code | Should -Be 'not-found'
        }
        It 'schedule.set re-registers the sync task when the time changes and pauses' {
            $s = New-TestSetup
            Mock Register-MirrorTasks { New-StepResult 'registered' }
            Mock Set-GuiTaskEnabled { }
            $r = Invoke-Req (New-Req 'schedule.set' @{ syncTime = '22:30'; paused = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.syncTime | Should -Be '22:30'
            (Get-MirrorConfig -Path $s.Path).SyncTime | Should -Be '22:30'
            Should -Invoke Register-MirrorTasks -Times 1 -Exactly -ParameterFilter { $Kind -eq 'Sync' -and $Config.SyncTime -eq '22:30' -and -not $EnableSchedule }
            Should -Invoke Set-GuiTaskEnabled -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'PikPakMirror-Sync' -and $Enabled -eq $false }
        }
        It 'schedule.set with preview passes -WhatIf and saves nothing' {
            $s = New-TestSetup
            Mock Register-MirrorTasks { New-StepResult 'Would register' }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'schedule.set' @{ syncTime = '22:30'; paused = $true } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview).Count | Should -BeGreaterThan 0
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            Should -Invoke Register-MirrorTasks -Times 1 -Exactly -ParameterFilter { $WhatIf -eq $true }
            Should -Invoke Set-GuiTaskEnabled -Times 0
        }
        It 'schedule.get reports intervalMinutes, 60 when the config has none' {
            $s = New-TestSetup
            Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; NextRun = $null } }
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.Remove('SyncIntervalMinutes')
            Save-MirrorConfig -Path $s.Path -Config $raw | Should -BeNullOrEmpty
            (Invoke-Req (New-Req 'schedule.get') $s.Path).data.intervalMinutes | Should -Be 60
        }
        It 'schedule.set saves intervalMinutes and re-registers the task' {
            $s = New-TestSetup
            Mock Register-MirrorTasks { New-StepResult 'registered' }
            $r = Invoke-Req (New-Req 'schedule.set' @{ intervalMinutes = 180 }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.intervalMinutes | Should -Be 180
            (Get-MirrorConfig -Path $s.Path).SyncIntervalMinutes | Should -Be 180
            Should -Invoke Register-MirrorTasks -Times 1 -Exactly -ParameterFilter { $Kind -eq 'Sync' -and $Config.SyncIntervalMinutes -eq 180 }
        }
        It 'schedule.set with preview names the new interval and changes nothing' {
            $s = New-TestSetup
            Mock Register-MirrorTasks { New-StepResult 'Would register: every 30 minutes' }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'schedule.set' @{ intervalMinutes = 30 } -Preview) $s.Path
            $r.ok | Should -BeTrue
            (@($r.data.preview) -join '|') | Should -Match '30'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            Should -Invoke Register-MirrorTasks -Times 1 -Exactly -ParameterFilter { $WhatIf -eq $true -and $Config.SyncIntervalMinutes -eq 30 }
        }
        It 'schedule.set refuses an interval that is not offered' {
            $s = New-TestSetup
            Mock Register-MirrorTasks { New-StepResult 'registered' }
            foreach ($bad in 45, -5, 'x') {
                (Invoke-Req (New-Req 'schedule.set' @{ intervalMinutes = $bad }) $s.Path).error.code | Should -Be 'bad-request'
            }
            Should -Invoke Register-MirrorTasks -Times 0
        }
        It 'the removed drive and offload actions are unknown' {
            $s = New-TestSetup
            foreach ($a in 'mount.get', 'mount.set', 'mount.start', 'offload') {
                (Invoke-Req (New-Req $a) $s.Path).error.code | Should -Be 'bad-request'
            }
        }
    }

    Context 'holding and keys' {
        It 'holding.list merges PC and PikPak items' {
            $s = New-TestSetup
            $f = Join-Path $s.Holding '2026-10-20\Docs\Sub\old.txt'
            New-Item -ItemType Directory -Path (Split-Path $f) -Force | Out-Null
            [IO.File]::WriteAllText($f, 'x')
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('[{"Path":"2026-10-22/Docs/c.txt","Name":"c.txt","Size":5,"IsDir":false}]') } -ParameterFilter { $RcloneArgs[0] -eq 'lsjson' }
            $r = Invoke-Req (New-Req 'holding.list') $s.Path
            $r.ok | Should -BeTrue
            @($r.data).Count | Should -Be 2
            @($r.data)[0].Source | Should -Be 'cloud'
            @($r.data)[1].Source | Should -Be 'pc'
            @($r.data)[1].RelPath | Should -Be 'Sub\old.txt'
        }
        It 'holding.list never reads private:_holding; without encrypted folders it adds no note' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsjson' }
            $r = Invoke-Req (New-Req 'holding.list') $s.Path
            $r.ok | Should -BeTrue
            $r.warning | Should -BeNullOrEmpty
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { ($RcloneArgs -join ' ') -like '*_holding*' }
            Should -Invoke Invoke-GuiRclone -Times 1 -ParameterFilter { ($RcloneArgs -join ' ') -like '*pikpak:PC-Holding*' }
        }
        It 'holding.list never reads private:_holding and, with encrypted folders, adds the trash note' {
            $s = New-TestSetup -Private
            $f = Join-Path $s.Holding '2026-11-14\_private\Photos\a.jpg'
            New-Item -ItemType Directory -Path (Split-Path $f) -Force | Out-Null
            [IO.File]::WriteAllText($f, 'x')
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('[{"Path":"2026-11-15/Docs/c.txt","Name":"c.txt","Size":5,"IsDir":false}]') } -ParameterFilter { $RcloneArgs[0] -eq 'lsjson' }
            $r = Invoke-Req (New-Req 'holding.list') $s.Path
            $r.ok | Should -BeTrue
            $r.warning | Should -BeExactly "Files deleted on this PC from an encrypted folder aren't listed here: they are in PikPak's trash, under scrambled names. Restore them from the trash in the PikPak app; the next sync brings them back to this PC."
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { ($RcloneArgs -join ' ') -like '*_holding*' }
            Should -Invoke Invoke-GuiRclone -Times 1 -ParameterFilter { $RcloneArgs[0] -eq 'lsjson' }
            # the encrypted files kept on this PC and the plain files in PikPak are still listed
            @($r.data).Count | Should -Be 2
            @($r.data | Where-Object { $_.Source -eq 'pc' })[0].Private | Should -BeTrue
            @($r.data | Where-Object { $_.Source -eq 'pc' })[0].Pair | Should -Be 'Photos'
            @($r.data | Where-Object { $_.Source -eq 'cloud' }).Count | Should -Be 1
            @($r.data | Where-Object { $_.Source -eq 'private' }).Count | Should -Be 0
        }
        It 'a failed PikPak listing keeps its warning and the trash note follows it' {
            $s = New-TestSetup -Private
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('boom') } -ParameterFilter { $RcloneArgs[0] -eq 'lsjson' }
            $r = Invoke-Req (New-Req 'holding.list') $s.Path
            $r.ok | Should -BeTrue
            $r.warning | Should -BeExactly ("Couldn't list the deleted files in PikPak; only the ones on this PC are shown. Files deleted on this PC from an encrypted folder aren't listed here: they are in PikPak's trash, under scrambled names. Restore them from the trash in the PikPak app; the next sync brings them back to this PC.")
        }
        It 'without rclone the warning is the missing-rclone one and the trash note follows it' {
            $s = New-TestSetup -Private
            Mock Test-RcloneInstalled { $false }
            $r = Invoke-Req (New-Req 'holding.list') $s.Path
            $r.ok | Should -BeTrue
            $r.warning | Should -Match "^rclone isn't installed, so deleted files in PikPak can't be listed\. Files deleted on this PC from an encrypted folder"
        }
        It 'holding.restore refuses source private' {
            $s = New-TestSetup -Private
            $item = @{ Source = 'private'; Date = '2026-11-14'; Pair = 'Photos'; RelPath = 'b.jpg'; Name = 'b.jpg'; Size = 5; Private = $true }
            $r = Invoke-Req (New-Req 'holding.restore' @{ item = $item } -Preview) $s.Path
            $r.error.code | Should -Be 'bad-request'
            $r.error.message | Should -BeExactly "That file can't be restored."
            $r = Invoke-Req (New-Req 'holding.restore' @{ item = $item }) $s.Path
            $r.error.code | Should -Be 'bad-request'
            Should -Invoke Invoke-GuiRclone -Times 0
        }
        It 'holding.restore of a pc entry for an encrypted folder lands inside that folder' {
            $s = New-TestSetup -Private
            $f = Join-Path $s.Holding '2026-11-14\_private\Photos\a.jpg'
            New-Item -ItemType Directory -Path (Split-Path $f) -Force | Out-Null
            [IO.File]::WriteAllText($f, 'old')
            $item = @{ Source = 'pc'; Date = '2026-11-14'; Pair = 'Photos'; RelPath = 'a.jpg'; Name = 'a.jpg'; Size = 3; Private = $true }
            $r = Invoke-Req (New-Req 'holding.restore' @{ item = $item }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.restoredTo | Should -Be (Join-Path $s.Photos 'a.jpg')
        }
        It 'holding.restore never downloads an encrypted folder item from PikPak' {
            $s = New-TestSetup -Private
            $item = @{ Source = 'cloud'; Date = '2026-11-14'; Pair = 'Photos'; RelPath = 'b.jpg'; Size = 3; Private = $true }
            (Invoke-Req (New-Req 'holding.restore' @{ item = $item }) $s.Path).error.code | Should -Be 'bad-request'
            Should -Invoke Invoke-GuiRclone -Times 0
        }
        It 'holding.restore never sends a private item to a pair of the same name' {
            $s = New-TestSetup -Private
            $item = @{ Source = 'pc'; Date = '2026-11-14'; Pair = 'Docs'; RelPath = 'a.txt'; Size = 3; Private = $true }
            (Invoke-Req (New-Req 'holding.restore' @{ item = $item }) $s.Path).error.code | Should -Be 'bad-request'
            $item2 = @{ Source = 'private'; Date = '2026-11-14'; Pair = 'Docs'; RelPath = 'a.txt'; Size = 3 }
            (Invoke-Req (New-Req 'holding.restore' @{ item = $item2 }) $s.Path).error.code | Should -Be 'bad-request'
        }
        It 'holding.restore rejects a private item that climbs out of its folder' {
            $s = New-TestSetup -Private
            $item = @{ Source = 'pc'; Private = $true; Date = '2026-11-14'; Pair = 'Photos'; RelPath = '..\..\evil.txt' }
            (Invoke-Req (New-Req 'holding.restore' @{ item = $item }) $s.Path).error.code | Should -Be 'bad-request'
        }
        It 'holding.restore never overwrites: an existing file makes it restore as (restored)' {
            $s = New-TestSetup
            $f = Join-Path $s.Holding '2026-10-20\Docs\a.txt'
            New-Item -ItemType Directory -Path (Split-Path $f) -Force | Out-Null
            [IO.File]::WriteAllText($f, 'old')
            [IO.File]::WriteAllText((Join-Path $s.Docs 'a.txt'), 'current')
            $item = @{ Source = 'pc'; Date = '2026-10-20'; Pair = 'Docs'; RelPath = 'a.txt'; Name = 'a.txt'; Size = 3 }
            $r = Invoke-Req (New-Req 'holding.restore' @{ item = $item }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.restoredTo | Should -Be (Join-Path $s.Docs 'a (restored).txt')
            [IO.File]::ReadAllText((Join-Path $s.Docs 'a.txt')) | Should -Be 'current'
            [IO.File]::ReadAllText((Join-Path $s.Docs 'a (restored).txt')) | Should -Be 'old'
        }
        It 'holding.restore rejects an item that climbs out of its folder' {
            $s = New-TestSetup
            $item = @{ Source = 'pc'; Date = '2026-10-20'; Pair = 'Docs'; RelPath = '..\..\evil.txt' }
            (Invoke-Req (New-Req 'holding.restore' @{ item = $item }) $s.Path).error.code | Should -Be 'bad-request'
        }
        It 'key.show returns single when password2 is empty' {
            $s = New-TestSetup
            $dump = '{"private":{"type":"crypt","remote":"pikpak:PC-Private","password":"OBSCURED1","password2":""}}'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($dump) } -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('ABCDEFGHJKMNPQRSTUVWXYZ2345678') } -ParameterFilter { $RcloneArgs[0] -eq 'reveal' -and $RcloneArgs[1] -eq 'OBSCURED1' }
            $r = Invoke-Req (New-Req 'key.show') $s.Path
            $r.ok | Should -BeTrue
            $r.data.kind | Should -Be 'single'
            $r.data.key | Should -Be 'ABCDE FGHJK MNPQR STUVW XYZ23 45678'
            $r.data.ContainsKey('salt') | Should -BeFalse
        }
        It 'key.show returns the password and salt as a pair' {
            $s = New-TestSetup
            $dump = '{"private":{"type":"crypt","password":"OB1","password2":"OB2"}}'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($dump) } -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pw-' + $RcloneArgs[1]) } -ParameterFilter { $RcloneArgs[0] -eq 'reveal' }
            $r = Invoke-Req (New-Req 'key.show') $s.Path
            $r.data.kind | Should -Be 'pair'
            $r.data.password | Should -Be 'pw-OB1'
            $r.data.salt | Should -Be 'pw-OB2'
        }
        It 'key.show without a private remote -> not-found' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{}') } -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            (Invoke-Req (New-Req 'key.show') $s.Path).error.code | Should -Be 'not-found'
        }
    }

    Context 'setup' {
        It 'setup.newkey returns a 30-character key' {
            $r = Invoke-Req (New-Req 'setup.newkey') (Join-Path $TestDrive 'none.psd1')
            $r.data.key | Should -Match '^[ABCDEFGHJKMNPQRSTUVWXYZ2-9]{30}$'
        }
        It 'setup.signin with preview touches no rclone and returns the free preset' {
            $r = Invoke-Req (New-Req 'setup.signin' @{ email = 'a@b.c'; password = 'pw' } -Preview) (Join-Path $TestDrive 'none.psd1')
            $r.ok | Should -BeTrue
            $r.data.preset | Should -Be 'free'
            $r.data.totalBytes | Should -Be ([long]6GB)
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match '"pw"'
            Should -Invoke New-MirrorPikPakRemote -Times 0
            Should -Invoke Invoke-GuiRclone -Times 0
        }
        It 'setup.signin creates the remote and picks the preset from the account size' {
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{"total":6442450944,"used":0}') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock New-MirrorPikPakRemote { New-StepResult 'created' }
            $r = Invoke-Req (New-Req 'setup.signin' @{ email = 'a@b.c'; password = 'pw' }) (Join-Path $TestDrive 'none.psd1')
            $r.ok | Should -BeTrue
            $r.data.preset | Should -Be 'free'
            $r.data.email | Should -Be 'a@b.c'
            Should -Invoke New-MirrorPikPakRemote -Times 1 -Exactly -ParameterFilter { $Name -eq 'pikpak' -and $Email -eq 'a@b.c' -and $Password -eq 'pw' }
        }
        It 'setup.signin maps a refused login to auth with a plain message' {
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            Mock New-MirrorPikPakRemote { throw "PikPak didn't accept that email and password (rclone about exit 1): 401 raw. The remote was removed; check them and try again." }
            $r = Invoke-Req (New-Req 'setup.signin' @{ email = 'a@b.c'; password = 'pw' }) (Join-Path $TestDrive 'none.psd1')
            $r.error.code | Should -Be 'auth'
            $r.error.message | Should -Not -Match 'raw'
        }
        It 'setup.finish with preview writes nothing' {
            $root = Join-Path $TestDrive 'fresh'
            $pics = Join-Path $root 'Pics'; $secret = Join-Path $root 'Secret'
            New-Item -ItemType Directory -Path $pics, $secret -Force | Out-Null
            $cfgPath = Join-Path $root 'config\mirror.config.psd1'
            Mock Get-GuiBestDrive { 'D:\' }
            Mock Save-MirrorConfig { throw 'must not save' }
            Mock Save-PrivateConfirmation { throw 'must not confirm' }
            Mock Register-MirrorTasks { New-StepResult 'Would register tasks' }
            Mock New-MirrorPrivateRemote { New-StepResult 'Would create private' }
            Mock New-MirrorLocalFolders { New-StepResult 'Would create folders' }
            $key = New-RecoveryKey
            $req = New-Req 'setup.finish' @{ folders = @(@{ path = $pics; private = $false }, @{ path = $secret; private = $true }); recoveryKey = $key } -Preview
            $r = Invoke-Req $req $cfgPath
            $r.ok | Should -BeTrue
            Test-Path -LiteralPath $cfgPath | Should -BeFalse
            Should -Invoke Save-MirrorConfig -Times 0
            Should -Invoke Save-PrivateConfirmation -Times 0
            Should -Invoke Register-MirrorTasks -Times 1 -Exactly -ParameterFilter { $WhatIf -eq $true -and $EnableSchedule }
            Should -Invoke New-MirrorPrivateRemote -Times 1 -Exactly -ParameterFilter { $WhatIf -eq $true -and $Mode -eq 'New' }
            Should -Invoke New-MirrorLocalFolders -Times 1 -Exactly -ParameterFilter { $WhatIf -eq $true }
            @($r.data.preview).Count | Should -BeGreaterThan 3
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match $key
        }
        It 'setup.finish builds the config and runs every step, stopping at the first failure' {
            $root = Join-Path $TestDrive 'fresh2'
            $pics = Join-Path $root 'Pics'
            New-Item -ItemType Directory -Path $pics, (Join-Path $root 'config') -Force | Out-Null
            $cfgPath = Join-Path $root 'config\mirror.config.psd1'
            Mock Get-GuiBestDrive { $root + '\' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{"total":6442450944,"used":0}') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Register-MirrorTasks { throw 'registry says no' }
            Mock New-MirrorLocalFolders { New-StepResult 'must not run' }
            $req = New-Req 'setup.finish' @{ folders = @(@{ path = $pics; private = $false }); holding = (Join-Path $root 'h') }
            $r = Invoke-Req $req $cfgPath
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeFalse
            $steps = @($r.data.steps)
            $steps[0].done | Should -BeTrue
            $steps[-1].done | Should -BeFalse
            $steps[-1].message | Should -Match 'registry says no'
            Should -Invoke New-MirrorPrivateRemote -Times 0
            Should -Invoke Register-MirrorTasks -Times 1 -Exactly -ParameterFilter { $EnableSchedule -and $WhatIf -ne $true }
            $cfg = Get-MirrorConfig -Path $cfgPath
            $cfg.DailyBudgetGB | Should -Be 1
            $cfg.MonthlyBudgetGB | Should -Be 30
            $cfg.LocalHolding | Should -Be (Join-Path $root 'h')
            $raw = Get-RawMirrorConfig -Path $cfgPath
            foreach ($k in 'ArchiveRoot', 'CacheDir', 'WatchRoots', 'IgnoredFolders') { $raw.ContainsKey($k) | Should -BeFalse -Because $k }
            @($cfg.Pairs)[0].Local | Should -Be $pics
            (Get-RawMirrorConfig -Path $cfgPath).StateDir | Should -Be '%LOCALAPPDATA%\PikPakMirror'
            $cfg.StateDir | Should -Be (Join-Path $TestDrive 'LocalAppData\PikPakMirror')
        }
        It 'setup.finish without a restore writes Layout tree and derives every pair Remote from its path' {
            $root = Join-Path $TestDrive 'fresh-tree'
            $pics = Join-Path $root 'Pics'
            $docs = Join-Path $env:USERPROFILE 'Documents'
            New-Item -ItemType Directory -Path $pics, (Join-Path $root 'config') -Force | Out-Null
            $cfgPath = Join-Path $root 'config\mirror.config.psd1'
            Mock Get-GuiBestDrive { $root + '\' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{"total":6442450944,"used":0}') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Register-MirrorTasks { throw 'registry says no' }
            $req = New-Req 'setup.finish' @{ folders = @(@{ path = $pics; private = $false }, @{ path = $docs; private = $false }); holding = (Join-Path $root 'h') }
            $null = Invoke-Req $req $cfgPath
            $raw = Get-RawMirrorConfig -Path $cfgPath
            $raw.Layout | Should -BeExactly 'tree'
            @($raw.Pairs).Count | Should -Be 2
            foreach ($p in @($raw.Pairs)) { $p.Remote | Should -BeExactly (Get-PlainPlace -Path $p.Local) }
            @(Test-MirrorConfig -Config (Get-MirrorConfig -Path $cfgPath)) | Should -BeNullOrEmpty
            (Get-MirrorStatus -Config (Get-MirrorConfig -Path $cfgPath) -State (New-MirrorState) -Now (Get-Date)).LayoutMigrationNeeded | Should -BeFalse
        }
        It 'New-GuiSetupConfig starts on the tree layout' {
            $cfg = New-GuiSetupConfig -Folders @([pscustomobject]@{ Path = 'D:\Music'; Private = $false }) -Preset (Get-BudgetPreset -TotalBytes ([long]6GB)) -DriveRoot 'D:\'
            $cfg['Layout'] | Should -BeExactly 'tree'
            @($cfg['Pairs'])[0].Remote | Should -BeExactly 'D/Music'
        }
        It 'New-GuiSetupConfig has no BwLimit' {
            $cfg = New-GuiSetupConfig -Folders @([pscustomobject]@{ Path = 'D:\Music'; Private = $false }) -Preset (Get-BudgetPreset -TotalBytes ([long]6GB)) -DriveRoot 'D:\'
            $cfg.ContainsKey('BwLimit') | Should -BeFalse
        }
        It 'setup.finish refuses an existing config without resume, with a plain message about trying again' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'setup.finish' @{ folders = @(@{ path = $s.Pics; private = $false }) }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match 'try again'
        }
        It 'setup.finish: an account pre-check failure writes no config' {
            $root = Join-Path $TestDrive 'fresh4'
            $pics = Join-Path $root 'Pics'
            New-Item -ItemType Directory -Path $pics -Force | Out-Null
            $cfgPath = Join-Path $root 'mirror.config.psd1'
            Mock Get-GuiBestDrive { $root + '\' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('HTTP error 401 Unauthorized') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            $r = Invoke-Req (New-Req 'setup.finish' @{ folders = @(@{ path = $pics; private = $false }) }) $cfgPath
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeFalse
            @($r.data.steps).Count | Should -Be 1
            @($r.data.steps)[0].name | Should -Be 'PikPak account'
            @($r.data.steps)[0].message | Should -Match 'signed you out'
            Test-Path -LiteralPath $cfgPath | Should -BeFalse
            Should -Invoke Register-MirrorTasks -Times 0
        }
        It 'setup.finish: a refused private key (PC-Private holds data) writes no config' {
            $root = Join-Path $TestDrive 'fresh5'
            $secret = Join-Path $root 'Secret'
            New-Item -ItemType Directory -Path $secret -Force | Out-Null
            $cfgPath = Join-Path $root 'mirror.config.psd1'
            Mock Get-GuiBestDrive { $root + '\' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{"total":6442450944,"used":0}') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            Mock New-MirrorPrivateRemote { throw 'pikpak:PC-Private already holds encrypted data; a new key would make it unreadable.' }
            $key = New-RecoveryKey
            $r = Invoke-Req (New-Req 'setup.finish' @{ folders = @(@{ path = $secret; private = $true }); recoveryKey = $key }) $cfgPath
            $r.data.complete | Should -BeFalse
            (@($r.data.steps) | ForEach-Object { $_.name }) -join ',' | Should -Be 'PikPak account,Settings check,Recovery key'
            @($r.data.steps)[-1].message | Should -Match 'already holds'
            Test-Path -LiteralPath $cfgPath | Should -BeFalse
            Should -Invoke New-MirrorPrivateRemote -Times 1 -Exactly -ParameterFilter { $Mode -eq 'New' -and $Password -eq $key -and $WhatIf -ne $true }
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match $key
        }
        It 'setup.finish with resume skips the config write and runs the remaining steps' {
            $s = New-TestSetup
            $before = [IO.File]::ReadAllText($s.Path)
            Mock Save-MirrorConfig { throw 'must not save' }
            Mock Register-MirrorTasks { New-StepResult 'registered' }
            Mock New-MirrorLocalFolders { New-StepResult 'folders' }
            $r = Invoke-Req (New-Req 'setup.finish' @{ resume = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeTrue
            (@($r.data.steps) | ForEach-Object { $_.name }) -join ',' | Should -Be 'Restored folders,Scheduled syncing,Local folders,Encrypted folders confirmed'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            Should -Invoke Save-MirrorConfig -Times 0
            Should -Invoke Register-MirrorTasks -Times 1 -Exactly -ParameterFilter { $EnableSchedule -and $Config.StateDir -eq $s.StateDir -and $WhatIf -ne $true }
            (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -Not -BeNullOrEmpty
        }
        It 'setup.signin with an existing (alias) remote updates the real remote with the new password, then checks it' {
            $s = New-TestSetup
            New-Item -ItemType Directory -Path $s.StateDir -Force | Out-Null
            $cache = Join-Path $s.StateDir 'gui-about.json'
            [IO.File]::WriteAllText($cache, '{"Error":"auth","CheckedAt":"2026-10-25T13:44:00"}')
            $script:order = @()
            $dump = '{"Pikpak remote":{"type":"pikpak","user":"me@x.y","pass":"old"},"pikpak":{"type":"alias","remote":"Pikpak remote:"}}'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('Pikpak remote:', 'pikpak:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($dump) } -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            Mock Invoke-GuiRclone { $script:order += 'about'; New-RcloneResult -Output @('{"total":6442450944,"used":5}') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Invoke-RcloneCaptured { $script:order += 'update'; [pscustomobject]@{ ExitCode = 0; Output = @('pass = n3wSecretPw') } }
            $r = Invoke-Req (New-Req 'setup.signin' @{ email = 'me@x.y'; password = 'n3wSecretPw' }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.preset | Should -Be 'free'
            Should -Invoke Invoke-RcloneCaptured -Times 1 -Exactly -ParameterFilter {
                ($RcloneArgs[0..2] -join '|') -eq 'config|update|Pikpak remote' -and ($RcloneArgs -join ' ') -match 'user me@x\.y pass n3wSecretPw --obscure --non-interactive'
            }
            Should -Invoke New-MirrorPikPakRemote -Times 0
            $script:order -join ',' | Should -Be 'update,about'
            Test-Path -LiteralPath $cache | Should -BeFalse
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match 'n3wSecretPw'
            $logDir = Join-Path $s.StateDir 'logs'
            if (Test-Path -LiteralPath $logDir) { (Get-ChildItem -LiteralPath $logDir -File | Get-Content -Raw) -join '' | Should -Not -Match 'n3wSecretPw' }
        }
        It 'setup.signin: a new password PikPak rejects -> auth, and the password is in no envelope or log' {
            $s = New-TestSetup
            $dump = '{"pikpak":{"type":"pikpak","user":"me@x.y","pass":"old"}}'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($dump) } -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('401 Unauthorized') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Invoke-RcloneCaptured { [pscustomobject]@{ ExitCode = 0; Output = @() } }
            $r = Invoke-Req (New-Req 'setup.signin' @{ email = 'me@x.y'; password = 'wr0ngSecretPw' }) $s.Path
            $r.error.code | Should -Be 'auth'
            $r.error.message | Should -Match "didn't accept"
            Should -Invoke Invoke-RcloneCaptured -Times 1 -Exactly -ParameterFilter { $RcloneArgs[2] -eq 'pikpak' }
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match 'wr0ngSecretPw'
            $logDir = Join-Path $s.StateDir 'logs'
            if (Test-Path -LiteralPath $logDir) { (Get-ChildItem -LiteralPath $logDir -File | Get-Content -Raw) -join '' | Should -Not -Match 'wr0ngSecretPw' }
        }
        It 'setup.signin: when rclone listremotes fails, an error and no remote is created, updated or deleted' {
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('Failed to load config file') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            Mock Invoke-GuiRclone { throw 'must not run' } -ParameterFilter { $RcloneArgs[0] -ne 'listremotes' }
            $r = Invoke-Req (New-Req 'setup.signin' @{ email = 'me@x.y'; password = 's3cretPw' }) (Join-Path $TestDrive 'none.psd1')
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'internal'
            $r.error.message | Should -BeExactly "Couldn't read this PC's rclone settings. Try again."
            Should -Invoke New-MirrorPikPakRemote -Times 0
            Should -Invoke Invoke-RcloneCaptured -Times 0
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -ne 'listremotes' }
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match 's3cretPw'
        }
        It 'setup.finish: when rclone listremotes fails, the recovery key step stops and no key or config is made' {
            $root = Join-Path $TestDrive 'fresh6'
            $secret = Join-Path $root 'Secret'
            New-Item -ItemType Directory -Path $secret -Force | Out-Null
            $cfgPath = Join-Path $root 'mirror.config.psd1'
            Mock Get-GuiBestDrive { $root + '\' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{"total":6442450944,"used":0}') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('Failed to load config file') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            $key = New-RecoveryKey
            $r = Invoke-Req (New-Req 'setup.finish' @{ folders = @(@{ path = $secret; private = $true }); recoveryKey = $key }) $cfgPath
            $r.data.complete | Should -BeFalse
            (@($r.data.steps) | ForEach-Object { $_.name }) -join ',' | Should -Be 'PikPak account,Settings check,Recovery key'
            @($r.data.steps)[-1].message | Should -BeExactly "Couldn't read this PC's rclone settings. Try again."
            Should -Invoke New-MirrorPrivateRemote -Times 0
            Test-Path -LiteralPath $cfgPath | Should -BeFalse
        }
        It 'setup.signin refuses an existing remote of another account' {
            $dump = '{"pikpak":{"type":"pikpak","user":"other@x.y"}}'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($dump) } -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            $r = Invoke-Req (New-Req 'setup.signin' @{ email = 'me@x.y'; password = 'pw' }) (Join-Path $TestDrive 'none.psd1')
            $r.error.code | Should -Be 'refused'
            Should -Invoke Invoke-RcloneCaptured -Times 0
        }
        It 'setup.finish needs a valid recovery key for a private folder' {
            $root = Join-Path $TestDrive 'fresh3'
            New-Item -ItemType Directory -Path (Join-Path $root 'S') -Force | Out-Null
            $req = New-Req 'setup.finish' @{ folders = @(@{ path = (Join-Path $root 'S'); private = $true }); recoveryKey = 'short' }
            (Invoke-Req $req (Join-Path $root 'mirror.config.psd1')).error.code | Should -Be 'bad-request'
        }
    }
}

Describe 'Stage6Launcher: sync.startTargets' {
    BeforeAll {
        function Save-LauncherConfig {
            param($Setup, [hashtable]$Raw)
            [IO.File]::WriteAllText($Setup.Path, (ConvertTo-MirrorConfigText -Config $Raw), (New-Object Text.UTF8Encoding $true))
        }
    }

    BeforeEach {
        $script:targetSetup = New-TestSetup -Tree
        $script:detached = New-Object System.Collections.Generic.List[object]
        Mock Invoke-GuiRclone { throw 'rclone must not run in this launcher fixture' }
        Mock Invoke-RcloneOutput { throw 'rclone must not run in this launcher fixture' }
        Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready'; NextRun = $null } }
        Mock Test-SyncRunning { $false }
        Mock Start-GuiTask { throw 'A targeted action must never start the scheduled task.' }
        Mock Start-GuiDetached { $script:detached.Add(@{ File = $FilePath; Line = $Arguments }) }
    }

    AfterEach {
        Should -Invoke Start-GuiTask -Times 0 -Exactly
    }

    It 'rejects <Case> without launching anything' -ForEach @(
        @{ Case = 'missing keys'; InputArgs = @{} }
        @{ Case = 'a string'; InputArgs = @{ keys = 'Docs' } }
        @{ Case = 'an empty array'; InputArgs = @{ keys = @() } }
        @{ Case = 'a null member'; InputArgs = @{ keys = @('Docs', $null) } }
        @{ Case = 'a non-string member'; InputArgs = @{ keys = @('Docs', 4) } }
        @{ Case = 'a blank key'; InputArgs = @{ keys = @(' ') } }
    ) {
        $r = Invoke-Req (New-Req 'sync.startTargets' $InputArgs) $script:targetSetup.Path
        $r.ok | Should -BeFalse
        $r.error.code | Should -Be 'bad-request'
        $r.error.message | Should -Match 'key|array|folder'
        $script:detached.Count | Should -Be 0
    }

    It 'defers more than 100 distinct keys before attempting any launch' {
        $keys = [string[]]@('Docs') + [string[]]@(1..100 | ForEach-Object { "Folder$_" })
        $r = Invoke-Req (New-Req 'sync.startTargets' @{ keys = $keys }) $script:targetSetup.Path
        $r.ok | Should -BeTrue
        $r.data.started | Should -BeFalse
        $r.data.syncDeferred.Count | Should -Be 101
        $r.data.syncDeferred[0].reason | Should -Match 'too many|next run|next sync'
        $script:detached.Count | Should -Be 0
    }

    It 'starts only the eligible keys, once, with canonical UTF-8 Base64 argument encoding' {
        $s = $script:targetSetup
        $raw = Get-RawMirrorConfig -Path $s.Path
        $hostile = "-Docs & 100% 'quoted' Nh$([char]0x1EA1)c"
        $raw.Pairs[0].Name = $hostile
        $raw.Pairs += @{ Name = 'Ready'; Local = $s.Pics; Remote = (Get-PlainPlace -Path $s.Pics); Priority = 2 }
        Save-LauncherConfig $s $raw
        $state = New-MirrorState
        $state.Pairs[$hostile] = @{ Seeded = $true; ResyncPending = $true; GuardedResync = $true }
        Save-MirrorState -StateDir $s.StateDir -State $state
        $stateFile = Join-Path $s.StateDir 'state.json'
        $before = (Get-FileHash -LiteralPath $stateFile).Hash
        $r = Invoke-Req (New-Req 'sync.startTargets' @{ keys = @($hostile.ToUpperInvariant(), 'Removed', $hostile, 'Ready') }) $s.Path
        $r.ok | Should -BeTrue
        $r.data.started | Should -BeTrue
        $r.data.dropped.Count | Should -Be 1
        $r.data.dropped[0].key | Should -Be 'Removed'
        $r.data.dropped[0].reason | Should -Not -BeNullOrEmpty
        $script:detached.Count | Should -Be 1
        $script:detached[0].File | Should -Be 'conhost.exe'
        $line = $script:detached[0].Line
        $line | Should -Match '^--headless powershell\.exe .*Invoke-Sync\.ps1'
        $line | Should -Not -Match ' -Resync '
        $match = [regex]::Match($line, ' -FirstSyncKeys "?([A-Za-z0-9+/=]+)"?$')
        $match.Success | Should -BeTrue
        $json = [Text.UTF8Encoding]::new($false, $true).GetString([Convert]::FromBase64String($match.Groups[1].Value))
        $json | Should -Match '^\['
        $keys = ConvertFrom-Json -InputObject $json
        @($keys).Count | Should -Be 2
        (@($keys | Sort-Object) -join '|') | Should -BeExactly (@($hostile, 'Ready' | Sort-Object) -join '|')
        (Get-FileHash -LiteralPath $stateFile).Hash | Should -BeExactly $before
    }

    It 'drops stale, paused, stopped, inherited and already seeded idle keys without widening' {
        $s = $script:targetSetup
        $raw = Get-RawMirrorConfig -Path $s.Path
        $sub = Join-Path $s.Docs 'Sub'
        $raw.Pairs += @(
            @{ Name = 'Paused'; Local = $s.Pics; Remote = (Get-PlainPlace -Path $s.Pics); Priority = 2; Paused = $true }
            @{ Name = 'Stopped'; Local = $s.Other; Remote = (Get-PlainPlace -Path $s.Other); Priority = 2; Stopped = $true }
            @{ Name = 'Inherited'; Local = $sub; Remote = (Get-PlainPlace -Path $sub); Priority = 2 }
        )
        Save-LauncherConfig $s $raw
        $state = New-MirrorState
        $state.Pairs['Docs'] = @{ Seeded = $true }
        Save-MirrorState -StateDir $s.StateDir -State $state
        $keys = @('Removed', 'Paused', 'Stopped', 'Inherited', 'Docs')
        $r = Invoke-Req (New-Req 'sync.startTargets' @{ keys = $keys }) $s.Path
        $r.ok | Should -BeTrue
        $r.data.started | Should -BeFalse
        ($r.data.dropped.key | Sort-Object) -join ',' | Should -Be (($keys | Sort-Object) -join ',')
        @($r.data.dropped | Where-Object { -not $_.reason }).Count | Should -Be 0
        $script:detached.Count | Should -Be 0
    }

    It 'revalidates a formerly eligible key against the saved config before launching' {
        $s = $script:targetSetup
        $ctx = @{ Config = (Get-MirrorConfig -Path $s.Path); ConfigPath = $s.Path; RepoRoot = $s.Root; Now = $script:Now; Args = @{ keys = @('Docs') } }
        $raw = Get-RawMirrorConfig -Path $s.Path
        $raw.Pairs[0].Name = 'Replacement'
        Save-LauncherConfig $s $raw
        $r = Invoke-GuiActionSyncStartTargets -Ctx $ctx
        $r.started | Should -BeFalse
        $r.dropped[0].key | Should -Be 'Docs'
        $script:detached.Count | Should -Be 0
    }

    It 'refuses targeted launch while <Gate> and preserves saved pending state' -ForEach @(
        @{ Gate = 'the scheduled task is missing'; Expected = 'not-found'; Match = 'scheduled task|set up' }
        @{ Gate = 'the schedule is paused'; Expected = 'refused'; Match = 'paused|Settings' }
        @{ Gate = 'the daily budget is paused'; Expected = 'refused'; Match = 'transfer limit.*tomorrow' }
        @{ Gate = 'the monthly budget is paused'; Expected = 'refused'; Match = 'transfer limit.*1 November' }
        @{ Gate = 'the mirror lock is held'; Expected = 'locked'; Match = 'busy|running' }
    ) {
        $s = $script:targetSetup
        $state = New-MirrorState
        $state.Pairs['Docs'] = @{ Seeded = $true; ResyncPending = $true; GuardedResync = $true }
        if ($Gate -like '*daily*') { $state.DayStopped = '2026-10-25' }
        if ($Gate -like '*monthly*') { $state.MonthStopped = '2026-10' }
        Save-MirrorState -StateDir $s.StateDir -State $state
        $file = Join-Path $s.StateDir 'state.json'
        $before = (Get-FileHash -LiteralPath $file).Hash
        if ($Gate -like '*missing') { Mock Get-GuiTaskInfo { @{ Exists = $false; Enabled = $false } } }
        if ($Gate -eq 'the schedule is paused') { Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $false } } }
        $lock = $null
        if ($Gate -like '*lock*') { $lock = Enter-MirrorLock -StateDir $s.StateDir }
        try { $r = Invoke-Req (New-Req 'sync.startTargets' @{ keys = @('Docs') }) $s.Path }
        finally { if ($null -ne $lock) { Exit-MirrorLock -Handle $lock } }
        $r.ok | Should -BeFalse
        $r.error.code | Should -Be $Expected
        $r.error.message | Should -Match $Match
        $script:detached.Count | Should -Be 0
        (Get-FileHash -LiteralPath $file).Hash | Should -BeExactly $before
    }

    It 'previews an eligible scope without starting a process' {
        $r = Invoke-Req (New-Req 'sync.startTargets' @{ keys = @('Docs') } -Preview) $script:targetSetup.Path
        $r.ok | Should -BeTrue
        $r.data.started | Should -BeFalse
        @($r.data.preview).Count | Should -BeGreaterThan 0
        $r.data.preview -join ' ' | Should -Match 'Docs|FirstSyncKeys'
        $script:detached.Count | Should -Be 0
    }
}

Describe 'Invoke-GuiRequest: cleanup' {
    It 'cleanup reports what it did' {
        $s = New-TestSetup
        Mock Invoke-MirrorCleanup {
            $a = New-InstallStepResult -Name 'Mount task' -Done $true -Message 'removed the scheduled task PikPakMirror-Mount'
            $b = New-InstallStepResult -Name 'Menu' -Skipped $true -Message 'no Offload menu entries'
            Join-InstallStepResults -Name 'Cleanup' -Parts @($a, $b)
        }
        $r = Invoke-Req (New-Req 'cleanup') $s.Path
        $r.ok | Should -BeTrue
        $r.data.done | Should -BeTrue
        @($r.data.messages) | Should -Be @('removed the scheduled task PikPakMirror-Mount')
        Should -Invoke Invoke-MirrorCleanup -Times 1 -Exactly -ParameterFilter { $WhatIf -ne $true }
    }
    It 'cleanup with nothing to do reports done = false and no messages' {
        $s = New-TestSetup
        Mock Invoke-MirrorCleanup { Join-InstallStepResults -Name 'Cleanup' -Parts @((New-InstallStepResult -Name 'x' -Skipped $true -Message 'nothing')) }
        $r = Invoke-Req (New-Req 'cleanup') $s.Path
        $r.data.done | Should -BeFalse
        @($r.data.messages).Count | Should -Be 0
    }
    It 'cleanup action returns the would-lines in preview' {
        $s = New-TestSetup
        Mock Invoke-MirrorCleanup {
            $a = New-InstallStepResult -Name 'Mount task' -Message 'Would remove the scheduled task PikPakMirror-Mount'
            Join-InstallStepResults -Name 'Cleanup' -Parts @($a)
        }
        $r = Invoke-Req (New-Req 'cleanup' @{} -Preview) $s.Path
        $r.ok | Should -BeTrue
        $r.data.done | Should -BeFalse
        @($r.data.messages)[0] | Should -Match '^Would '
        @($r.data.preview)[0] | Should -Match '^Would '
        Should -Invoke Invoke-MirrorCleanup -Times 1 -Exactly -ParameterFilter { $WhatIf -eq $true }
    }
    It 'cleanup needs a config' {
        (Invoke-Req (New-Req 'cleanup') (Join-Path $TestDrive 'none.psd1')).error.code | Should -Be 'config-missing'
    }
    It 'cleanup includes warnings among the messages' {
        $s = New-TestSetup
        Mock Invoke-MirrorCleanup {
            $a = New-InstallStepResult -Name 'Drives' -Message 'x' -Warning 'A sync is running; the drives are stopped next time.'
            Join-InstallStepResults -Name 'Cleanup' -Parts @($a)
        }
        $r = Invoke-Req (New-Req 'cleanup') $s.Path
        (@($r.data.messages) -join '|') | Should -Match 'A sync is running'
    }
}

Describe 'Invoke-GuiRequest: cleanup logging' {
    It 'logs one line per done part' {
        $s = New-TestSetup
        Mock Write-GuiLog { }
        Mock Invoke-MirrorCleanup {
            $a = New-InstallStepResult -Name 'a' -Done $true -Message 'removed the scheduled task PikPakMirror-Mount'
            $b = New-InstallStepResult -Name 'b' -Done $true -Message 'removed the Explorer menu entry X'
            $c = New-InstallStepResult -Name 'c' -Skipped $true -Message 'not there'
            Join-InstallStepResults -Name 'Cleanup' -Parts @($a, $b, $c)
        }
        $null = Invoke-Req (New-Req 'cleanup') $s.Path
        Should -Invoke Write-GuiLog -Times 2 -Exactly -ParameterFilter { $Message -match '^cleanup: (removed the scheduled task|removed the Explorer)' }
    }
    It 'logs a failed part warning' {
        $s = New-TestSetup
        Mock Write-GuiLog { }
        Mock Invoke-MirrorCleanup {
            $a = New-InstallStepResult -Name 'a' -Message 'could not remove X' -Warning 'Could not remove X: access denied'
            Join-InstallStepResults -Name 'Cleanup' -Parts @($a)
        }
        $null = Invoke-Req (New-Req 'cleanup') $s.Path
        Should -Invoke Write-GuiLog -Times 1 -Exactly -ParameterFilter { $Message -match 'access denied' }
    }
    It 'writes nothing when every part was skipped' {
        $s = New-TestSetup
        Mock Write-GuiLog { }
        Mock Invoke-MirrorCleanup { Join-InstallStepResults -Name 'Cleanup' -Parts @((New-InstallStepResult -Name 'x' -Skipped $true -Message 'nothing')) }
        $null = Invoke-Req (New-Req 'cleanup') $s.Path
        Should -Invoke Write-GuiLog -Times 0
    }
    It 'writes nothing in preview' {
        $s = New-TestSetup
        Mock Write-GuiLog { }
        Mock Invoke-MirrorCleanup {
            $a = New-InstallStepResult -Name 'a' -Done $true -Message 'x' -Warning 'w'
            Join-InstallStepResults -Name 'Cleanup' -Parts @($a)
        }
        $null = Invoke-Req (New-Req 'cleanup' @{} -Preview) $s.Path
        Should -Invoke Write-GuiLog -Times 0
    }
}

Describe 'Invoke-GuiRequest: pause, resume, ensureIds' {
    BeforeEach {
        Mock Invoke-GuiRclone { throw 'rclone must not run in unit tests' }
        # ensureIds reads the ID file at the PikPak place of an entry without one: none there.
        Mock Invoke-GuiRclone { [pscustomobject]@{ ExitCode = 3; Output = @(); Errors = @() } } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
        Mock Test-SyncRunning { $false }
        Mock Start-GuiDetached { throw 'process start in unit test' }
    }

    It 'folders.pause then folders.resume round-trips and keeps the other fields' {
        $s = New-TestSetup
        $r = Invoke-Req (New-Req 'folders.pause' @{ name = 'Docs'; private = $false }) $s.Path
        $r.ok | Should -BeTrue; $r.data.saved | Should -BeTrue
        $p = @((Get-RawMirrorConfig -Path $s.Path).Pairs)[0]
        $p.Paused | Should -BeTrue; $p.Name | Should -Be 'Docs'; $p.Local | Should -Be $s.Docs; $p.Remote | Should -Be 'T/Docs'; $p.Priority | Should -Be 1
        $r = Invoke-Req (New-Req 'folders.resume' @{ name = 'Docs'; private = $false }) $s.Path
        $r.ok | Should -BeTrue; $r.data.saved | Should -BeTrue
        $p = @((Get-RawMirrorConfig -Path $s.Path).Pairs)[0]
        $p.ContainsKey('Paused') | Should -BeFalse
        $p.Name | Should -Be 'Docs'; $p.Local | Should -Be $s.Docs; $p.Remote | Should -Be 'T/Docs'; $p.Priority | Should -Be 1
    }
    It 'pausing an encrypted folder does not change the private paths hash' {
        $s = New-TestSetup -Private
        $before = Get-PrivatePathsHash -Config (Get-MirrorConfig -Path $s.Path)
        $r = Invoke-Req (New-Req 'folders.pause' @{ name = 'Photos'; private = $true }) $s.Path
        $r.ok | Should -BeTrue
        $raw = Get-RawMirrorConfig -Path $s.Path
        @($raw.PrivatePaths)[0].Paused | Should -BeTrue
        @($raw.PrivatePaths)[0].Path | Should -Be $s.Photos
        @($raw.Pairs)[0].ContainsKey('Paused') | Should -BeFalse
        Get-PrivatePathsHash -Config (Get-MirrorConfig -Path $s.Path) | Should -Be $before
    }
    It 'folders.pause picks the entry by name and private flag' {
        $s = New-TestSetup -Private
        $r = Invoke-Req (New-Req 'folders.pause' @{ name = 'Docs'; private = $true }) $s.Path
        $r.error.code | Should -Be 'not-found'
        (@((Get-RawMirrorConfig -Path $s.Path).Pairs)[0]).ContainsKey('Paused') | Should -BeFalse
    }
    It 'folders.pause and folders.resume refuse while a sync is running and change nothing' {
        $s = New-TestSetup
        Mock Test-SyncRunning { $true }
        $before = [IO.File]::ReadAllText($s.Path)
        foreach ($a in 'folders.pause', 'folders.resume') {
            $r = Invoke-Req (New-Req $a @{ name = 'Docs'; private = $false }) $s.Path
            $r.error.code | Should -Be 'locked'
        }
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'folders.pause in preview changes nothing and says what it would do' {
        $s = New-TestSetup
        $before = [IO.File]::ReadAllText($s.Path)
        $r = Invoke-Req (New-Req 'folders.pause' @{ name = 'Docs'; private = $false } -Preview) $s.Path
        $r.ok | Should -BeTrue
        @($r.data.preview).Count | Should -BeGreaterThan 0
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'folders.resume in preview changes nothing' {
        $s = New-TestSetup
        $null = Invoke-Req (New-Req 'folders.pause' @{ name = 'Docs'; private = $false }) $s.Path
        $before = [IO.File]::ReadAllText($s.Path)
        $r = Invoke-Req (New-Req 'folders.resume' @{ name = 'Docs'; private = $false } -Preview) $s.Path
        @($r.data.preview).Count | Should -BeGreaterThan 0
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'pause and ensure-ids: a failed ID-file write logs the Id and the exception type, never the path' {
        $s = New-TestSetup -Private -Tree
        $id = New-FolderId
        $raw = Get-RawMirrorConfig -Path $s.Path
        @($raw.Pairs)[0]['Id'] = (New-FolderId)
        @($raw.PrivatePaths)[0]['Id'] = $id
        [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        $script:Logged = New-Object System.Collections.Generic.List[string]
        Mock Write-GuiLog { $script:Logged.Add([string]$Message) }
        Mock Write-FolderMarker { throw ('x ' + $Folder.Local) } -ParameterFilter { $Folder.Kind -eq 'private' }
        $expected = 'Writing the ID file of the encrypted folder with Id {0} failed (RuntimeException)' -f $id
        (Invoke-Req (New-Req 'folders.pause' @{ name = 'Photos'; private = $true }) $s.Path).ok | Should -BeTrue
        $script:Logged | Should -Contain $expected
        $script:Logged.Clear()
        (Invoke-Req (New-Req 'folders.ensureIds') $s.Path).ok | Should -BeTrue
        $script:Logged | Should -Contain $expected
        # the whole step failing logs the exception type only
        $script:Logged.Clear()
        Mock Get-MirrorState { throw ('x ' + $StateDir) }
        (Invoke-Req (New-Req 'folders.ensureIds') $s.Path).ok | Should -BeTrue
        $script:Logged | Should -Contain 'Writing the encrypted ID files failed (RuntimeException)'
        foreach ($line in $script:Logged) {
            $line | Should -Not -Match ([regex]::Escape($s.Photos))
            $line | Should -Not -Match ([regex]::Escape($s.Root))
        }
    }
    It 'folders.ensureIds gives every entry without an Id a new one' {
        $s = New-TestSetup -Private -Tree
        $r = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
        $r.ok | Should -BeTrue; $r.data.assigned | Should -Be 2
        $raw = Get-RawMirrorConfig -Path $s.Path
        $a = [string]@($raw.Pairs)[0].Id; $b = [string]@($raw.PrivatePaths)[0].Id
        (Test-FolderId $a) | Should -BeTrue; (Test-FolderId $b) | Should -BeTrue; $a | Should -Not -Be $b
        (Invoke-Req (New-Req 'folders.ensureIds') $s.Path).data.assigned | Should -Be 0
        [string]@((Get-RawMirrorConfig -Path $s.Path).Pairs)[0].Id | Should -Be $a
    }
    It 'folders.ensureIds adopts a valid PC marker id' {
        $s = New-TestSetup
        $id = New-FolderId
        $f = @(Get-SyncFolders -Config (Get-MirrorConfig -Path $s.Path))[0]
        $f.Id = $id
        $null = Write-FolderMarker -Folder $f -Now $script:Now
        $r = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
        $r.data.assigned | Should -Be 1
        [string]@((Get-RawMirrorConfig -Path $s.Path).Pairs)[0].Id | Should -Be $id
    }
    It 'folders.ensureIds makes a new id when the marker id is already taken by another entry' {
        $s = New-TestSetup
        $id = New-FolderId
        $raw = Get-RawMirrorConfig -Path $s.Path
        $raw.Pairs = @(@{ Name = 'Docs'; Local = $s.Docs; Remote = 'T/Docs'; Priority = 1 }, @{ Name = 'Pics'; Local = $s.Pics; Remote = 'T/Pics'; Priority = 2; Id = $id })
        [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        $f = @(Get-SyncFolders -Config (Get-MirrorConfig -Path $s.Path) | Where-Object { $_.Name -eq 'Docs' })[0]
        $f.Id = $id
        $null = Write-FolderMarker -Folder $f -Now $script:Now
        $r = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
        $r.data.assigned | Should -Be 1
        $pairs = @((Get-RawMirrorConfig -Path $s.Path).Pairs)
        $docs = @($pairs | Where-Object { $_.Name -eq 'Docs' })[0]
        (Test-FolderId ([string]$docs.Id)) | Should -BeTrue
        [string]$docs.Id | Should -Not -Be $id
        [string]@($pairs | Where-Object { $_.Name -eq 'Pics' })[0].Id | Should -Be $id
    }
    It 'folders.ensureIds saves the config once' {
        $s = New-TestSetup -Private -Tree
        Mock Save-GuiConfig { }
        $r = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
        $r.data.assigned | Should -Be 2
        Should -Invoke Save-GuiConfig -Times 1 -Exactly
    }
    It 'folders.ensureIds defers while a sync is running instead of refusing' {
        $s = New-TestSetup
        Mock Test-SyncRunning { $true }
        $before = [IO.File]::ReadAllText($s.Path)
        $r = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
        $r.ok | Should -BeTrue; $r.data.assigned | Should -Be 0; $r.data.later | Should -BeTrue
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'folders.ensureIds in preview changes nothing and says what it would do' {
        $s = New-TestSetup -Private -Tree
        $before = [IO.File]::ReadAllText($s.Path)
        $r = Invoke-Req (New-Req 'folders.ensureIds' @{} -Preview) $s.Path
        $r.ok | Should -BeTrue; $r.data.assigned | Should -Be 2
        @($r.data.preview).Count | Should -BeGreaterThan 0
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'status lists a drive letter that does not exist in MissingDrives' {
        $s = New-TestSetup
        $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() })
        $free = @('Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z') | Where-Object { $used -notcontains $_ } | Select-Object -First 1
        $raw = Get-RawMirrorConfig -Path $s.Path
        $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Gone'; Local = ($free + ':\Gone'); Remote = 'T/Gone'; Priority = 2 })
        [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready'; NextRun = $null } }
        Mock Get-GuiAboutInfo { @{ UsedBytes = 1; TotalBytes = 2; Error = $null } }
        Mock Get-GuiStatus { @{ Situation = 'ok' } }
        $null = Invoke-Req (New-Req 'status') $s.Path
        $f = $free
        Should -Invoke Get-GuiStatus -Times 1 -Exactly -ParameterFilter { @($Facts['MissingDrives']) -contains $f -and @($Facts['MissingDrives']).Count -eq 1 }
    }
    It 'status passes MissingDrives to Get-GuiStatus' {
        $s = New-TestSetup
        Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready'; NextRun = $null } }
        Mock Get-GuiAboutInfo { @{ UsedBytes = 1; TotalBytes = 2; Error = $null } }
        Mock Get-GuiStatus { @{ Situation = 'ok' } }
        $null = Invoke-Req (New-Req 'status') $s.Path
        Should -Invoke Get-GuiStatus -Times 1 -Exactly -ParameterFilter { $Facts.ContainsKey('MissingDrives') -and @($Facts['MissingDrives']).Count -eq 0 }
    }
}

Describe 'Invoke-GuiRequest: identify, add, locate, adopt, newId' {
    BeforeAll {
        function Set-TestRaw {
            # Changes the config file directly (no validation through the app).
            param($S, [scriptblock]$Change)
            $raw = Get-RawMirrorConfig -Path $S.Path
            & $Change $raw
            [IO.File]::WriteAllText($S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        }
        function Write-TestMarker {
            param([string]$Path, [string]$Id, [string]$Kind = 'pair', [string]$Name = 'X', [string]$RemotePath = 'pikpak:PC-Mirror/T/X')
            New-Item -ItemType Directory -Path $Path -Force | Out-Null
            $null = Write-FolderMarker -Folder @{ Kind = $Kind; Name = $Name; Local = $Path; RemotePath = $RemotePath; Id = $Id } -Now $script:Now -Force
        }
        function New-MarkerJson {
            param([string]$Id, [string]$Kind = 'synced')
            '{"app":"pikpak-mirror","version":1,"id":"' + $Id + '","kind":"' + $Kind + '","name":"X"}'
        }
        function Get-TestPair { param($S, [string]$Name) @(@((Get-RawMirrorConfig -Path $S.Path).Pairs) | Where-Object { $_ -and $_.Name -eq $Name })[0] }
        function Get-TestPriv { param($S, [string]$Name) @(@((Get-RawMirrorConfig -Path $S.Path).PrivatePaths) | Where-Object { $_ -and $_.Name -eq $Name })[0] }
        function Get-DerivedRemote { param([string]$Path) (New-MirrorPair -Path $Path -Config @{ Pairs = @() }).Remote }
    }
    BeforeEach {
        Mock Invoke-GuiRclone { throw 'rclone must not run in unit tests' }
        Mock Invoke-RcloneOutput { throw 'rclone must not run in unit tests' }
        Mock Test-RcloneInstalled { $true }
        Mock Test-SyncRunning { $false }
        Mock Start-GuiDetached { throw 'process start in unit test' }
        Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready'; NextRun = $null } }
    }

    Context 'folders.identify' {
        BeforeEach {
            # Rule 3 reads the ID file at the place it found: none there unless a test says so.
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
        }
        It 'new: no marker and nothing at the PikPak place' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.case | Should -Be 'new'
            $r.data.path | Should -Be $s.Pics
            $r.data.marker | Should -BeNullOrEmpty
            $r.data.kind | Should -Be 'synced'
            $r.data.kindNote | Should -BeNullOrEmpty
            $r.data.pikpak | Should -BeNullOrEmpty
            $r.data.configured | Should -BeNullOrEmpty
            @($r.data.nested).Count | Should -Be 0
            $r.data.nestedComplete | Should -BeTrue
            $place = 'pikpak:PC-Mirror/' + (Get-DerivedRemote $s.Pics)
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq $place -and ($RcloneArgs -join ' ') -match '--max-depth 1' }
        }
        It 'moved: the marker id is a configured folder whose path is missing' {
            $s = New-TestSetup
            $id = New-FolderId
            $gone = Join-Path $s.Root 'Gone'
            Set-TestRaw $s { param($raw) $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Gone'; Local = $gone; Remote = 'T/Gone'; Priority = 2; Id = $id }) }
            Write-TestMarker -Path $s.Pics -Id $id -Name 'Gone'
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.data.case | Should -Be 'moved'
            $r.data.marker.id | Should -Be $id
            $r.data.marker.kind | Should -Be 'synced'
            $r.data.marker.name | Should -Be 'Gone'
            $r.data.configured.name | Should -Be 'Gone'
            $r.data.configured.private | Should -BeFalse
            $r.data.configured.path | Should -Be $gone
            $r.data.configured.exists | Should -BeFalse
            Should -Invoke Invoke-GuiRclone -Times 0
        }
        It 'copy: the marker id is a configured folder whose path exists' {
            $s = New-TestSetup
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id }
            Write-TestMarker -Path $s.Pics -Id $id -Name 'Docs'
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.data.case | Should -Be 'copy'
            $r.data.configured.name | Should -Be 'Docs'
            $r.data.configured.path | Should -Be $s.Docs
            $r.data.configured.exists | Should -BeTrue
        }
        It 'reconnect (matches): an unknown marker id whose PikPak copy has the same id' {
            $s = New-TestSetup
            $id = New-FolderId
            Write-TestMarker -Path $s.Pics -Id $id -Name 'OldPics' -RemotePath 'pikpak:PC-Mirror/Old/Pics'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @((New-MarkerJson $id)) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'pikpak:PC-Mirror/Old/Pics/.pikpak-sync.json' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.data.case | Should -Be 'reconnect'
            $r.data.pikpak.matches | Should -BeTrue
            $r.data.pikpak.remote | Should -Be 'pikpak:PC-Mirror/Old/Pics'
            $r.data.pikpak.name | Should -Be 'Old/Pics'
        }
        It 'reconnect (matches) for an encrypted folder: name is the part after private:' {
            $s = New-TestSetup
            $id = New-FolderId
            Write-TestMarker -Path $s.Pics -Id $id -Kind 'private' -Name 'Secret' -RemotePath 'private:Secret'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @((New-MarkerJson $id 'encrypted')) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:Secret/.pikpak-encrypted.json' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $true }) $s.Path
            $r.data.case | Should -Be 'reconnect'
            $r.data.kind | Should -Be 'encrypted'
            $r.data.pikpak.matches | Should -BeTrue
            $r.data.pikpak.remote | Should -Be 'private:Secret'
            $r.data.pikpak.name | Should -Be 'Secret'
        }
        It 'reconnect (no match): no marker, but a folder is at the synced place it would get' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('a.txt') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.data.case | Should -Be 'reconnect'
            $r.data.pikpak.matches | Should -BeFalse
            $r.data.pikpak.remote | Should -Be ('pikpak:PC-Mirror/' + (Get-DerivedRemote $s.Pics))
            $r.data.pikpak.name | Should -Be (Get-DerivedRemote $s.Pics)
        }
        It 'reconnect (no match): no marker, but private: lists a folder with the leaf name' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('_holding/', 'pics/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' -and $RcloneArgs -contains '--dirs-only' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $true }) $s.Path
            $r.data.case | Should -Be 'reconnect'
            $r.data.kind | Should -Be 'encrypted'
            $r.data.pikpak.matches | Should -BeFalse
            $r.data.pikpak.name | Should -Be 'pics'
            $r.data.pikpak.remote | Should -Be 'private:pics'
        }
        It 'new: the PikPak folder with that name is used by a configured encrypted folder' {
            $s = New-TestSetup
            $other = Join-Path $s.Root 'x\Pics'
            New-Item -ItemType Directory -Path $other -Force | Out-Null
            Set-TestRaw $s { param($raw) $raw.PrivatePaths = @(@{ Path = $other; Name = 'Pics' }) }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('Pics/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $true }) $s.Path
            $r.data.case | Should -Be 'new'
        }
        It 'the marker kind wins and kindNote says so' {
            $s = New-TestSetup
            $id = New-FolderId
            Write-TestMarker -Path $s.Pics -Id $id -Kind 'private' -Name 'Secret' -RemotePath 'private:Secret'
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @() } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.data.case | Should -Be 'new'
            $r.data.kind | Should -Be 'encrypted'
            $r.data.kindNote | Should -Be 'This folder was encrypted before; it will be reconnected encrypted.'
            Write-TestMarker -Path $s.Other -Id (New-FolderId) -Name 'Plain'
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Other; encrypted = $true }) $s.Path
            $r.data.kind | Should -Be 'synced'
            $r.data.kindNote | Should -Be 'This folder was synced normally before; it will be reconnected that way.'
        }
        It 'lists nested markers with their configured folder' {
            $s = New-TestSetup -Private
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.PrivatePaths)[0]['Id'] = $id }
            $inner = Join-Path $s.Pics 'Inner'
            Write-TestMarker -Path $inner -Id $id -Kind 'private' -Name 'Photos' -RemotePath 'private:Photos'
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            @($r.data.nested).Count | Should -Be 1
            $n = @($r.data.nested)[0]
            $n.path | Should -Be $inner
            $n.kind | Should -Be 'encrypted'
            $n.name | Should -Be 'Photos'
            $n.configured.name | Should -Be 'Photos'
            $n.configured.private | Should -BeTrue
            $n.configured.path | Should -Be $s.Photos
            $n.configured.exists | Should -BeTrue
            $r.data.nestedComplete | Should -BeTrue
        }
        It 'an rclone failure falls through to new with a warning' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('dial tcp') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.case | Should -Be 'new'
            $r.warning | Should -Be "PikPak couldn't be checked for an earlier copy of this folder."
        }
    }

    Context 'folders.add with identity' {
        It 'targeted add owns a new child under an active same-kind parent and marks both regions' {
            $s = New-TestSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'
            $state = New-MirrorState
            $state.Pairs['Docs'] = @{ Seeded = $true; FilterHash = 'prior-filter' }
            Save-MirrorState -StateDir $s.StateDir -State $state
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $sub }) $s.Path
            $r.ok | Should -BeTrue
            (Get-TestPair $s 'Sub').OwnRegion | Should -BeTrue
            $data = $r.data | ConvertTo-Json -Depth 10 | ConvertFrom-Json
            ($data.syncTargets -is [array]) | Should -BeTrue
            $data.syncTargets -join ',' | Should -Be 'Sub'
            ($data.syncDeferred -is [array]) | Should -BeTrue
            $data.syncDeferred.Count | Should -Be 0
            $saved = Get-MirrorState -StateDir $s.StateDir
            foreach ($key in 'Docs', 'Sub') {
                $saved.Pairs[$key].ResyncPending | Should -BeTrue
                $saved.Pairs[$key].GuardedResync | Should -BeTrue
            }
            $saved.Pairs['Docs'].FilterHash | Should -Be 'prior-filter'
        }

        It 'targeted add persists the pending state under lock before writing the config' {
            $s = New-TestSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'
            $before = [IO.File]::ReadAllText($s.Path)
            $script:addStateAtSave = $null
            $script:addHeldLockAtSave = $false
            Mock Save-GuiConfig {
                $script:addStateAtSave = Get-MirrorState -StateDir $Ctx.Config.StateDir
                $lockProbe = Enter-MirrorLock -StateDir $Ctx.Config.StateDir
                $script:addHeldLockAtSave = $null -eq $lockProbe
                if ($null -ne $lockProbe) { Exit-MirrorLock -Handle $lockProbe }
                throw 'fixture config write failed'
            }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $sub }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'internal'
            [IO.File]::ReadAllText($s.Path) | Should -BeExactly $before
            $script:addHeldLockAtSave | Should -BeTrue
            $script:addStateAtSave.Pairs['Docs'].GuardedResync | Should -BeTrue
            $script:addStateAtSave.Pairs['Sub'].GuardedResync | Should -BeTrue
        }

        It 'targeted add leaves state and config untouched when the mirror lock is held' {
            $s = New-TestSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'
            Save-MirrorState -StateDir $s.StateDir -State (New-MirrorState)
            $stateFile = Join-Path $s.StateDir 'state.json'
            $stateBefore = [IO.File]::ReadAllText($stateFile)
            $configBefore = [IO.File]::ReadAllText($s.Path)
            $lock = Enter-MirrorLock -StateDir $s.StateDir
            try {
                $r = Invoke-Req (New-Req 'folders.add' @{ path = $sub }) $s.Path
            }
            finally { Exit-MirrorLock -Handle $lock }
            $r.error.code | Should -Be 'locked'
            [IO.File]::ReadAllText($s.Path) | Should -BeExactly $configBefore
            [IO.File]::ReadAllText($stateFile) | Should -BeExactly $stateBefore
        }

        It 'targeted add saves a child under a paused parent and defers it' {
            $s = New-TestSetup -Tree
            Set-TestRaw $s { param($raw) $raw.Pairs[0].Paused = $true }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = (Join-Path $s.Docs 'Sub') }) $s.Path
            $r.ok | Should -BeTrue
            (Get-TestPair $s 'Sub') | Should -Not -BeNullOrEmpty
            $data = $r.data | ConvertTo-Json -Depth 10 | ConvertFrom-Json
            ($data.syncTargets -is [array]) | Should -BeTrue
            $data.syncTargets.Count | Should -Be 0
            ($data.syncDeferred -is [array]) | Should -BeTrue
            $data.syncDeferred.Count | Should -Be 1
            $data.syncDeferred[0].name | Should -Be 'Sub'
            $data.syncDeferred[0].reason | Should -Match 'paus|resum'
        }

        It 'Stage2Review keeps a previously inherited descendant inside the new target' {
            $s = New-TestSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'
            $leaf = Join-Path $sub 'Leaf'
            New-Item -ItemType Directory -Path $leaf | Out-Null
            Set-TestRaw $s {
                param($raw)
                $raw.Pairs += @{ Name = 'Leaf'; Local = $leaf; Remote = (Get-PlainPlace -Path $leaf); Priority = 2 }
            }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $sub }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.syncTargets -join ',' | Should -Be 'Sub'
            (Get-TestPair $s 'Leaf').ContainsKey('OwnRegion') | Should -BeFalse
            $tree = Get-TreeEntries -Config (Get-MirrorConfig -Path $s.Path) | Where-Object { $_.Entry.Name -eq 'Leaf' }
            (Get-TreeRegionRoot -TreeEntry $tree).Entry.Name | Should -Be 'Sub'
            (Get-MirrorState -StateDir $s.StateDir).Pairs.ContainsKey('Leaf') | Should -BeFalse
        }

        It 'Stage2Review guards the future parent sync for an inherited Add under a paused parent' {
            $s = New-TestSetup -Tree
            Set-TestRaw $s { param($raw) $raw.Pairs[0].Paused = $true }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = (Join-Path $s.Docs 'Sub') }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.syncTargets.Count | Should -Be 0
            $r.data.syncDeferred[0].name | Should -Be 'Sub'
            (Get-TestPair $s 'Sub').ContainsKey('OwnRegion') | Should -BeFalse
            $saved = Get-MirrorState -StateDir $s.StateDir
            $saved.Pairs['Docs'].ResyncPending | Should -BeTrue
            $saved.Pairs['Docs'].GuardedResync | Should -BeTrue
            $saved.Pairs.ContainsKey('Sub') | Should -BeFalse
        }

        It 'Stage2Review guards an independent Add deferred under a paused other-kind parent' {
            $s = New-TestSetup -Tree -Private
            $child = Join-Path $s.Photos 'Child'
            New-Item -ItemType Directory -Path $child | Out-Null
            Set-TestRaw $s { param($raw) $raw.PrivatePaths[0].Paused = $true }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $child }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.syncTargets.Count | Should -Be 0
            $r.data.syncDeferred[0].name | Should -Be 'Child'
            $saved = Get-MirrorState -StateDir $s.StateDir
            $saved.Pairs['Child'].ResyncPending | Should -BeTrue
            $saved.Pairs['Child'].GuardedResync | Should -BeTrue
        }

        It 'Stage2Review keeps an Add guard on the deferred subtree when its owner can still run' {
            $s = New-TestSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'
            $leaf = Join-Path $sub 'Leaf'
            New-Item -ItemType Directory -Path $leaf | Out-Null
            Set-TestRaw $s {
                param($raw)
                $raw.Pairs += @{ Name = 'Sub'; Local = $sub; Remote = (Get-PlainPlace -Path $sub); Priority = 2; Paused = $true }
            }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $leaf }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.syncTargets.Count | Should -Be 0
            $r.data.syncDeferred[0].name | Should -Be 'Leaf'
            (Get-TestPair $s 'Leaf').OwnRegion | Should -BeTrue
            $saved = Get-MirrorState -StateDir $s.StateDir
            $saved.Pairs['Leaf'].ResyncPending | Should -BeTrue
            $saved.Pairs['Leaf'].GuardedResync | Should -BeTrue
            $saved.Pairs.ContainsKey('Docs') | Should -BeFalse
        }

        It 'targeted add over a <Status> configured descendant preserves its previous boundary and state' -ForEach @(
            @{ Status = 'syncing'; Paused = $false; Stopped = $false; Owned = $true }
            @{ Status = 'paused'; Paused = $true; Stopped = $false; Owned = $true }
            @{ Status = 'stopped'; Paused = $false; Stopped = $true; Owned = $false }
        ) {
            $s = New-TestSetup -Tree
            $leaf = Join-Path $s.Pics 'Leaf'
            New-Item -ItemType Directory -Path $leaf | Out-Null
            Set-TestRaw $s {
                param($raw)
                $raw.Pairs += @{
                    Name = 'Leaf'; Local = $leaf; Remote = (Get-PlainPlace -Path $leaf); Priority = 2
                    Paused = $Paused; Stopped = $Stopped
                }
            }
            $state = New-MirrorState
            $state.Pairs['Leaf'] = @{ Seeded = $false; FilterHash = 'existing-filter' }
            Save-MirrorState -StateDir $s.StateDir -State $state
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.syncTargets -join ',' | Should -Be 'Pics'
            $savedLeaf = Get-TestPair $s 'Leaf'
            ([bool]$savedLeaf.OwnRegion) | Should -Be $Owned
            $savedLeaf.Paused | Should -Be $Paused
            $savedLeaf.Stopped | Should -Be $Stopped
            $saved = Get-MirrorState -StateDir $s.StateDir
            $saved.Pairs['Leaf'].FilterHash | Should -Be 'existing-filter'
            $saved.Pairs['Leaf'].ContainsKey('ResyncPending') | Should -BeFalse
            $saved.Pairs['Pics'].ResyncPending | Should -BeTrue
            $saved.Pairs['Pics'].GuardedResync | Should -BeTrue
        }

        It 'targeted add with a new ID targets only the newly added copy' {
            $s = New-TestSetup -Tree
            $id = New-FolderId
            Set-TestRaw $s { param($raw) $raw.Pairs[0].Id = $id }
            Write-TestMarker -Path $s.Pics -Id $id -Name 'Docs'
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; newId = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.syncTargets -join ',' | Should -Be 'Pics'
            (Get-TestPair $s 'Docs').Id | Should -Be $id
            (Get-TestPair $s 'Pics').Id | Should -Not -Be $id
            (Get-MirrorState -StateDir $s.StateDir).Pairs.ContainsKey('Docs') | Should -BeFalse
        }

        It 'targeted add with a reconnect ID marks only the reconnect for a guarded merge' {
            $s = New-TestSetup -Tree
            $id = New-FolderId
            Write-TestMarker -Path $s.Pics -Id $id -Name 'Pics'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; id = $id }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.syncTargets -join ',' | Should -Be 'Pics'
            (Get-TestPair $s 'Pics').Id | Should -Be $id
            $saved = Get-MirrorState -StateDir $s.StateDir
            $saved.Pairs['Pics'].ResyncPending | Should -BeTrue
            $saved.Pairs['Pics'].GuardedResync | Should -BeTrue
        }

        It 'targeted add preview describes the new region without saving it' {
            $s = New-TestSetup -Tree
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = (Join-Path $s.Docs 'Sub') } -Preview) $s.Path
            $r.ok | Should -BeTrue
            [IO.File]::ReadAllText($s.Path) | Should -BeExactly $before
            (Get-MirrorState -StateDir $s.StateDir).Pairs.Count | Should -Be 0
            $r.data.preview -join "`n" | Should -Match 'Would sync .+ now \(only this folder\)'
            Should -Invoke Start-GuiDetached -Times 0 -Exactly
        }

        It 'uses a valid unknown marker id as the new entry Id, else a new one' {
            $s = New-TestSetup
            $id = New-FolderId
            Write-TestMarker -Path $s.Pics -Id $id -Name 'Pics'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics }) $s.Path
            $r.ok | Should -BeTrue
            [string](Get-TestPair $s 'Pics').Id | Should -Be $id
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other }) $s.Path
            $r.ok | Should -BeTrue
            (Test-FolderId ([string](Get-TestPair $s 'Other').Id)) | Should -BeTrue
        }
        It 'with id: uses that id; refuses an invalid or used one' {
            $s = New-TestSetup
            $id = New-FolderId
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; id = $id }) $s.Path
            $r.ok | Should -BeTrue
            [string](Get-TestPair $s 'Pics').Id | Should -Be $id
            (Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; id = 'nope' }) $s.Path).error.code | Should -Be 'bad-request'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; id = $id }) $s.Path
            $r.error.code | Should -Be 'refused'
            (Get-TestPair $s 'Other') | Should -BeNullOrEmpty
        }
        It 'with remote: uses that exact Remote; refuses one used by another pair or not relative' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; remote = 'Old/Pics' }) $s.Path
            $r.ok | Should -BeTrue
            (Get-TestPair $s 'Pics').Remote | Should -Be 'Old/Pics'
            foreach ($bad in @('T/Docs', 't/docs/', 'T/Docs/Sub')) {
                $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; remote = $bad }) $s.Path
                $r.error.code | Should -Be 'refused' -Because $bad
            }
            foreach ($bad in @('/abs', '..\x', 'pikpak:x', 'a/../b')) {
                $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; remote = $bad }) $s.Path
                $r.ok | Should -BeFalse -Because $bad
            }
            (Get-TestPair $s 'Other') | Should -BeNullOrEmpty
        }
        It 'encrypted with name: uses that exact Name; refuses a used name' {
            $s = New-TestSetup -Private
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true; name = 'Photos' }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; encrypted = $true; name = 'OldPics' }) $s.Path
            $r.ok | Should -BeTrue
            $e = Get-TestPriv $s 'OldPics'
            $e.Path | Should -Be $s.Pics
            (Test-FolderId ([string]$e.Id)) | Should -BeTrue
            (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config (Get-MirrorConfig -Path $s.Path))
        }
        It 'refuses when the marker kind differs from the requested kind' {
            $s = New-TestSetup
            Write-TestMarker -Path $s.Pics -Id (New-FolderId) -Kind 'private' -Name 'Secret' -RemotePath 'private:Secret'
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be 'This folder was encrypted before; it will be reconnected encrypted.'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'refuses a folder with the same ID as a configured folder' {
            $s = New-TestSetup
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id }
            Write-TestMarker -Path $s.Pics -Id $id -Name 'Docs'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be "This folder has the same ID as 'Docs'. Choose what to do in the box."
        }
        It 'with newId: a new Id, the marker rewritten now, the path-derived place made free' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $id = New-FolderId
            $derived = Get-DerivedRemote $s.Pics
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id; @($raw.Pairs)[0]['Remote'] = $derived }
            Write-TestMarker -Path $s.Pics -Id $id -Name 'Docs'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; newId = $true }) $s.Path
            $r.ok | Should -BeTrue
            $e = Get-TestPair $s 'Pics'
            [string]$e.Id | Should -Not -Be $id
            (Test-FolderId ([string]$e.Id)) | Should -BeTrue
            $e.Remote | Should -Be ($derived + ' (2)')
            $m = Read-FolderMarker -Path $s.Pics
            $m.Id | Should -Be ([string]$e.Id)
            $m.Name | Should -Be 'Pics'
            $m.PikPak | Should -Be ('pikpak:PC-Mirror/' + $derived + ' (2)')
            [string](Get-TestPair $s 'Docs').Id | Should -Be $id
        }
        It 'with newId in preview: nothing saved, the marker unchanged' {
            $s = New-TestSetup
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id }
            Write-TestMarker -Path $s.Pics -Id $id -Name 'Docs'
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; newId = $true } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview).Count | Should -BeGreaterThan 0
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            (Read-FolderMarker -Path $s.Pics).Id | Should -Be $id
        }
        It 'encrypted with newId: a new Id and the marker rewritten as encrypted' {
            $s = New-TestSetup -Private
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.PrivatePaths)[0]['Id'] = $id }
            $copy = Join-Path $s.Root 'Copy\Photos'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('_holding/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' }
            Write-TestMarker -Path $copy -Id $id -Kind 'private' -Name 'Photos' -RemotePath 'private:Photos'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $copy; encrypted = $true; newId = $true }) $s.Path
            $r.ok | Should -BeTrue
            $e = Get-TestPriv $s 'Photos (2)'
            $e.Path | Should -Be $copy
            [string]$e.Id | Should -Not -Be $id
            $m = Read-FolderMarker -Path $copy
            $m.Id | Should -Be ([string]$e.Id)
            $m.PikPak | Should -Be 'private:Photos (2)'
        }
    }

    Context 'add anywhere' {
        BeforeEach {
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
        }
        It 'folders.add takes a folder around, inside and between synced and encrypted folders' {
            $s = New-TestSetup -Tree -Private
            $area = Join-Path $s.Root 'Area'; $inner = Join-Path $area 'Inner'
            $mid = Join-Path $s.Docs 'Mid'; $lock = Join-Path $mid 'Lock'
            $open = Join-Path $s.Photos 'Open'
            New-Item -ItemType Directory -Path $inner, $lock, $open -Force | Out-Null
            Set-TestRaw $s {
                param($raw)
                $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Inner'; Local = $inner; Remote = (Get-PlainPlace -Path $inner); Priority = 2 })
                $raw.PrivatePaths = @($raw.PrivatePaths) + @(@{ Path = $lock; Name = 'Lock' })
            }
            # inside a synced folder
            $sub = Join-Path $s.Docs 'Sub'
            (Invoke-Req (New-Req 'folders.add' @{ path = $sub }) $s.Path).ok | Should -BeTrue
            # around a synced folder
            (Invoke-Req (New-Req 'folders.add' @{ path = $area }) $s.Path).ok | Should -BeTrue
            # inside an encrypted folder
            (Invoke-Req (New-Req 'folders.add' @{ path = $open }) $s.Path).ok | Should -BeTrue
            # between a synced folder and an encrypted folder inside it
            (Invoke-Req (New-Req 'folders.add' @{ path = $mid }) $s.Path).ok | Should -BeTrue
            $locals = @(@((Get-RawMirrorConfig -Path $s.Path).Pairs) | ForEach-Object { [string]$_.Local })
            foreach ($p in @($sub, $area, $open, $mid)) { $locals -contains $p | Should -BeTrue -Because $p }
        }
        It 'folders.add refuses a drive root, holding, the state folder and the app folder, around or inside' {
            $s = New-TestSetup -Tree
            $before = [IO.File]::ReadAllText($s.Path)
            foreach ($enc in @($false, $true)) {
                $r = Invoke-Req (New-Req 'folders.add' @{ path = 'C:\'; encrypted = $enc }) $s.Path
                $r.error.code | Should -Be 'refused'
                $r.error.message | Should -BeExactly 'C:\ is a whole drive. Choose a folder on it.'
            }
            foreach ($p in @($s.Holding, (Join-Path $s.Holding 'x'), $s.Root)) {
                foreach ($enc in @($false, $true)) {
                    $r = Invoke-Req (New-Req 'folders.add' @{ path = $p; encrypted = $enc }) $s.Path
                    $r.error.code | Should -Be 'refused' -Because $p
                    $r.error.message | Should -BeExactly ('{0} overlaps {1}, where PikPak Sync keeps deleted files. Choose another folder.' -f $p, $s.Holding) -Because $p
                }
            }
            foreach ($p in @($s.StateDir, (Join-Path $s.StateDir 'bisync'))) {
                $r = Invoke-Req (New-Req 'folders.add' @{ path = $p }) $s.Path
                $r.error.message | Should -BeExactly ('{0} overlaps {1}, where PikPak Sync keeps its own files. Choose another folder.' -f $p, $s.StateDir) -Because $p
            }
            $repo = Join-Path $TestDrive 'repo'
            foreach ($p in @($repo, (Join-Path $repo 'scripts'))) {
                $r = Invoke-Req (New-Req 'folders.add' @{ path = $p }) $s.Path
                $r.error.message | Should -BeExactly ('{0} overlaps {1}, where PikPak Sync keeps its own files. Choose another folder.' -f $p, $repo) -Because $p
            }
            # around the app folder
            $app = Join-Path $s.Other 'app'
            $r = Invoke-GuiRequest -Request (New-Req 'folders.add' @{ path = $s.Other }) -ConfigPath $s.Path -RepoRoot $app -Now $script:Now
            $r.error.message | Should -BeExactly ('{0} overlaps {1}, where PikPak Sync keeps its own files. Choose another folder.' -f $s.Other, $app)
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'folders.add refuses a folder inside a stopped one and names it; the same path as a stopped one says Start sync' {
            $s = New-TestSetup -Tree
            $area = Join-Path $s.Root 'Area'; $inner = Join-Path $area 'Inner'
            New-Item -ItemType Directory -Path $inner -Force | Out-Null
            Set-TestRaw $s { param($raw) $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Area'; Local = $area; Remote = (Get-PlainPlace -Path $area); Priority = 2; Stopped = $true }) }
            $before = [IO.File]::ReadAllText($s.Path)
            foreach ($enc in @($false, $true)) {
                $r = Invoke-Req (New-Req 'folders.add' @{ path = $inner; encrypted = $enc }) $s.Path
                $r.error.code | Should -Be 'refused'
                $r.error.message | Should -BeExactly ('{0} is inside {1}, which is stopped. Use Start sync on {1} first.' -f $inner, $area)
                $r = Invoke-Req (New-Req 'folders.add' @{ path = $area; encrypted = $enc }) $s.Path
                $r.error.code | Should -Be 'refused'
                $r.error.message | Should -BeExactly ("{0} is set up already (as 'Area') and stopped. Use Start sync on its row on Home." -f $area)
            }
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'targeted add of a parent records and targets its new encrypted subfolder in one save' {
            $s = New-TestSetup -Tree
            $parent = Join-Path $s.Root 'Parent'; $lock = Join-Path $parent 'Lock'
            New-Item -ItemType Directory -Path $lock -Force | Out-Null
            $idL = New-FolderId
            Write-DirectoryId -Path $lock -Id $idL -Kind 'private' -Set $true | Out-Null
            $idBytes = [IO.File]::ReadAllBytes((Join-Path $lock '.pikpak-id'))
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $parent }) $s.Path
            $r.ok | Should -BeTrue
            $raw = Get-RawMirrorConfig -Path $s.Path
            @(@($raw.Pairs) | Where-Object { $_.Local -eq $parent }).Count | Should -Be 1
            $priv = @(@($raw.PrivatePaths) | Where-Object { $_ })
            $priv.Count | Should -Be 1
            $priv[0].Path | Should -Be $lock
            $priv[0].Name | Should -Be 'Lock'
            [string]$priv[0].Id | Should -Be $idL
            $priv[0].ContainsKey('Stopped') | Should -BeFalse
            (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config (Get-MirrorConfig -Path $s.Path))
            [IO.File]::ReadAllBytes((Join-Path $lock '.pikpak-id')) | Should -Be $idBytes
            ($r.data.syncTargets | Sort-Object) -join ',' | Should -Be 'Parent,private:Lock'
        }
        It 'folders.add saves the folder and its records in one save' {
            $s = New-TestSetup -Tree
            $parent = Join-Path $s.Root 'Parent'; $lock = Join-Path $parent 'Lock'
            New-Item -ItemType Directory -Path $lock -Force | Out-Null
            Write-DirectoryId -Path $lock -Id (New-FolderId) -Kind 'private' -Set $true | Out-Null
            Mock Save-GuiConfig { }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $parent }) $s.Path
            Should -Invoke Save-GuiConfig -Times 1 -Exactly -ParameterFilter {
                @(@($Config.Pairs) | Where-Object { $_.Local -eq $parent }).Count -eq 1 -and @(@($Config.PrivatePaths) | Where-Object { $_ -and $_.Path -eq $lock }).Count -eq 1
            }
        }
        It 'folders.add of a parent with an encrypted subfolder to record and no recovery key is refused, nothing saved' {
            $s = New-TestSetup -Tree
            $parent = Join-Path $s.Root 'Parent'; $lock = Join-Path $parent 'Lock'
            New-Item -ItemType Directory -Path $lock -Force | Out-Null
            Write-DirectoryId -Path $lock -Id (New-FolderId) -Kind 'private' -Set $true | Out-Null
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $parent }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly "Encrypted folders need a recovery key, and this PC doesn't have one yet. Set it up with the setup steps in docs\README.md."
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'folders.add refuses when a subfolder has the ID of a configured folder elsewhere, nothing saved' {
            $s = New-TestSetup -Tree -Private
            $idP = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.PrivatePaths)[0]['Id'] = $idP }
            $parent = Join-Path $s.Root 'Parent'; $copy = Join-Path $parent 'Copy'
            New-Item -ItemType Directory -Path $copy -Force | Out-Null
            Write-DirectoryId -Path $copy -Id $idP -Kind 'private' -Set $true | Out-Null
            $before = [IO.File]::ReadAllText($s.Path)
            foreach ($enc in @($false, $true)) {
                $r = Invoke-Req (New-Req 'folders.add' @{ path = $parent; encrypted = $enc }) $s.Path
                $r.error.code | Should -Be 'refused'
                $r.error.message | Should -BeExactly ("{0} has the same ID as 'Photos'. Add {0} on its own first to choose what to do." -f $copy)
            }
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            # a subfolder with the same ID as the folder being added (a copy of it inside itself)
            $p2 = Join-Path $s.Root 'P2'; $dup = Join-Path $p2 'Dup'
            $idX = New-FolderId
            Write-TestMarker -Path $p2 -Id $idX -Name 'P2'
            Write-TestMarker -Path $dup -Id $idX -Name 'P2'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $p2 }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly ('{0} has the same ID as {1}. Add {0} on its own first to choose what to do.' -f $dup, $p2)
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'folders.add in preview lists the records and saves nothing' {
            $s = New-TestSetup -Tree
            $parent = Join-Path $s.Root 'Parent'; $lock = Join-Path $parent 'Lock'; $open = Join-Path $lock 'Open'
            New-Item -ItemType Directory -Path $open -Force | Out-Null
            Write-DirectoryId -Path $lock -Id (New-FolderId) -Kind 'private' -Set $true | Out-Null
            Write-DirectoryId -Path $open -Id (New-FolderId) -Kind 'pair' -Set $true | Out-Null
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $parent } -Preview) $s.Path
            $r.ok | Should -BeTrue
            $lines = @($r.data.preview)
            $lines -contains ('Would also set up {0} as an encrypted folder: its ID file says it was set up that way.' -f $lock) | Should -BeTrue
            $lines -contains ('Would also set up {0} as a synced folder: its ID file says it was set up that way.' -f $open) | Should -BeTrue
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -BeNullOrEmpty
            # the encrypted add lists them too
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $lock; encrypted = $true } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview) -contains ('Would also set up {0} as a synced folder: its ID file says it was set up that way.' -f $open) | Should -BeTrue
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'folders.add with encrypted records a plain subfolder with the folder and never logs its path' {
            $s = New-TestSetup -Tree
            $safe = Join-Path $s.Root 'Safe'; $name = 'Nh' + [char]0x1EA1 + 'c'; $open = Join-Path $safe $name
            New-Item -ItemType Directory -Path $open -Force | Out-Null
            $idO = New-FolderId
            Write-DirectoryId -Path $open -Id $idO -Kind 'pair' -Set $true | Out-Null
            Mock Write-GuiLog { }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $safe; encrypted = $true }) $s.Path
            $r.ok | Should -BeTrue
            $raw = Get-RawMirrorConfig -Path $s.Path
            @(@($raw.PrivatePaths) | Where-Object { $_.Path -eq $safe }).Count | Should -Be 1
            $e = @(@($raw.Pairs) | Where-Object { $_.Local -eq $open })
            $e.Count | Should -Be 1
            [string]$e[0].Id | Should -Be $idO
            $e[0].Name | Should -BeExactly $name
            (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config (Get-MirrorConfig -Path $s.Path))
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message.Contains($name) -or $Message.Contains('Safe') }
            Should -Invoke Write-GuiLog -Times 1 -Exactly -ParameterFilter { $Message -like 'Recorded *' }
        }
        It 'folders.add logs each record without the path of an encrypted folder or a folder inside one' {
            $s = New-TestSetup -Tree
            $parent = Join-Path $s.Root 'Parent'; $lock = Join-Path $parent 'Lock'; $open = Join-Path $lock 'Open'
            New-Item -ItemType Directory -Path $open -Force | Out-Null
            Write-DirectoryId -Path $lock -Id (New-FolderId) -Kind 'private' -Set $true | Out-Null
            Write-DirectoryId -Path $open -Id (New-FolderId) -Kind 'pair' -Set $true | Out-Null
            Mock Write-GuiLog { }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $parent }) $s.Path
            $r.ok | Should -BeTrue
            @(@((Get-RawMirrorConfig -Path $s.Path).Pairs) | Where-Object { $_.Local -eq $open }).Count | Should -Be 1
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message.Contains('Lock') -or $Message.Contains('Open') }
            Should -Invoke Write-GuiLog -Times 1 -Exactly -ParameterFilter { $Message -eq 'Recorded an encrypted folder found inside the added folder.' }
            Should -Invoke Write-GuiLog -Times 2 -Exactly -ParameterFilter { $Message -like 'Recorded *' }
        }
        It 'folders.identify returns insideByKind, insideComplete, insideProblem and longPaths for both kinds' {
            $s = New-TestSetup -Tree -ShortRoot
            $parent = Join-Path $s.Root ('Parent' + ('L' * 110)); $lock = Join-Path $parent 'Lock'; $open = Join-Path $parent 'Open'; $kept = Join-Path $parent 'Kept'
            New-Item -ItemType Directory -Path $lock, $open, $kept -Force | Out-Null
            Write-DirectoryId -Path $lock -Id (New-FolderId) -Kind 'private' -Set $true | Out-Null
            Write-DirectoryId -Path $open -Id (New-FolderId) -Kind 'pair' -Set $true | Out-Null
            Set-TestRaw $s { param($raw) $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Kept'; Local = $kept; Remote = (Get-PlainPlace -Path $kept); Priority = 2; Stopped = $true }) }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $parent; encrypted = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.insideComplete | Should -BeTrue
            $r.data.insideProblem.synced | Should -BeNullOrEmpty
            $r.data.insideProblem.encrypted | Should -BeNullOrEmpty
            $syn = @($r.data.insideByKind.synced)
            @($syn | ForEach-Object { $_.path }) | Should -Be @($kept, $lock)
            @($syn | ForEach-Object { $_.kind }) | Should -Be @('synced', 'encrypted')
            @($syn | ForEach-Object { $_.name }) | Should -Be @('Kept', 'Lock')
            @($syn | ForEach-Object { $_.state }) | Should -Be @('stopped', 'added')
            $enc = @($r.data.insideByKind.encrypted)
            @($enc | ForEach-Object { $_.path }) | Should -Be @($kept, $open)
            @($enc | ForEach-Object { $_.kind }) | Should -Be @('synced', 'synced')
            @($enc | ForEach-Object { $_.name }) | Should -Be @('Kept', 'Open')
            @($enc | ForEach-Object { $_.state }) | Should -Be @('stopped', 'added')
            # the long chosen folder: its plain session + 14 is over 255
            $cfg = Get-MirrorConfig -Path $s.Path
            $f = New-SyncFolder -Config $cfg -Pair (New-MirrorPair -Path $parent -Config $cfg)
            $len = Get-FolderListingNameLength -Config $cfg -Folder $f
            $len | Should -BeGreaterThan 255
            $ls = @($r.data.longPaths.synced | Where-Object { $_.path -eq $parent })
            $ls.Count | Should -Be 1
            $ls[0].length | Should -Be $len
            @($r.data.longPaths.encrypted | Where-Object { $_.path -eq $parent }).Count | Should -Be 1
            # a short folder is not listed
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            @($r.data.longPaths.synced).Count | Should -Be 0
            @($r.data.longPaths.encrypted).Count | Should -Be 0
            @($r.data.insideByKind.synced).Count | Should -Be 0
            # configured gains stopped
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[1]['Id'] = $id }
            Write-TestMarker -Path $s.Pics -Id $id -Name 'Kept'
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.data.case | Should -Be 'copy'
            $r.data.configured.stopped | Should -BeTrue
        }
        It 'folders.identify reports a subfolder with the same ID as the folder in insideProblem' {
            $s = New-TestSetup -Tree
            $p2 = Join-Path $s.Root 'P2'; $dup = Join-Path $p2 'Dup'
            $idX = New-FolderId
            Write-TestMarker -Path $p2 -Id $idX -Name 'P2'
            Write-TestMarker -Path $dup -Id $idX -Name 'P2'
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $p2; encrypted = $false }) $s.Path
            $want = '{0} has the same ID as {1}. Add {0} on its own first to choose what to do.' -f $dup, $p2
            $r.data.insideProblem.synced | Should -BeExactly $want
            $r.data.insideProblem.encrypted | Should -BeExactly $want
        }
        It 'an incomplete scan warns in folders.add, the folder is still saved, and identify says insideComplete false' {
            $s = New-TestSetup -Tree
            Mock Find-SetUpFolders { @{ Items = @(); Complete = $false } }
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics }) $s.Path
            $r.ok | Should -BeTrue
            $r.warning | Should -BeExactly 'Not every folder inside this folder could be checked for folders that were set up before.'
            @(@((Get-RawMirrorConfig -Path $s.Path).Pairs) | Where-Object { $_.Local -eq $s.Pics }).Count | Should -Be 1
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.warning | Should -BeExactly 'Not every folder inside this folder could be checked for folders that were set up before.'
            @(@((Get-RawMirrorConfig -Path $s.Path).PrivatePaths) | Where-Object { $_.Path -eq $s.Other }).Count | Should -Be 1
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = (Join-Path $s.Docs 'Sub'); encrypted = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.insideComplete | Should -BeFalse
            Should -Invoke Find-SetUpFolders -Times 3 -Exactly
        }
        It 'folders.identify leaves out of longPaths a folder whose entry cannot be made, and still answers' {
            $s = New-TestSetup -Tree
            $parent = Join-Path $s.Root ('Parent' + ('L' * 125)); $lock = Join-Path $parent 'Lock'; $lock2 = Join-Path $parent 'Lock2'
            New-Item -ItemType Directory -Path $lock, $lock2 -Force | Out-Null
            Write-DirectoryId -Path $lock -Id (New-FolderId) -Kind 'private' -Set $true | Out-Null
            Write-DirectoryId -Path $lock2 -Id (New-FolderId) -Kind 'private' -Set $true | Out-Null
            $script:badRecord = $lock; $script:badChosen = $parent
            Mock Add-GuiRecordEntries { throw 'no entry' } -ParameterFilter { @($Records)[0].Path -eq $script:badRecord }
            Mock New-ConversionPrivateName { throw 'no name' } -ParameterFilter { $Path -eq $script:badChosen }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $parent; encrypted = $false }) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.longPaths.synced | ForEach-Object { $_.path }) | Should -Be @($parent, $lock2)
            @($r.data.longPaths.encrypted).Count | Should -Be 0
            @($r.data.insideByKind.synced | ForEach-Object { $_.path }) | Should -Be @($lock, $lock2)
        }
        It 'folders.identify: a plain place without .pikpak-sync.json on the tree is case new, not reconnect' {
            $s = New-TestSetup -Tree
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('a.txt') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.case | Should -Be 'new'
            $place = 'pikpak:PC-Mirror/' + (Get-PlainPlace -Path $s.Pics)
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq ($place + '/.pikpak-sync.json') }
            # with an ID file there it is an earlier copy
            $script:catId = New-FolderId
            Mock Invoke-GuiRclone { New-RcloneResult -Output @((New-MarkerJson $script:catId)) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.data.case | Should -Be 'reconnect'
            $r.data.pikpak.id | Should -Be $script:catId
            # a place inside a synced folder's place is not 'used' on the tree: only the same place is
            $sub = Join-Path $s.Docs 'Sub'
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $sub; encrypted = $false }) $s.Path
            $r.data.case | Should -Be 'reconnect'
        }
        It 'folders.identify: the encrypted earlier-copy check makes no PC-Private listing on the tree' {
            $s = New-TestSetup -Tree
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pics/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.case | Should -Be 'new'
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
        }
        It 'locate and private.restore allow nesting now and still refuse a drive root' {
            $s = New-TestSetup
            $g = New-FolderId
            $gone = Join-Path $s.Root 'Gone'
            Set-TestRaw $s { param($raw) $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Gone'; Local = $gone; Remote = 'T/Gone'; Priority = 2; Id = $g }) }
            $sub = Join-Path $s.Docs 'Sub'
            Write-TestMarker -Path $sub -Id $g -Name 'Gone'
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $sub }) $s.Path
            $r.ok | Should -BeTrue
            (Get-TestPair $s 'Gone').Local | Should -Be $sub
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = 'C:\'; force = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly 'C:\ is a whole drive. Choose a folder on it.'
            # private.restore: an encrypted folder inside an encrypted one, inside a synced one
            $vault = Join-Path $s.Pics 'Vault'; $deep = Join-Path $vault 'Deep'
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = $vault; Name = 'Vault' }, @{ Path = $deep; Name = 'Deep' }) }) $s.Path
            $r.ok | Should -BeTrue
            (@($r.data.added) -join ',') | Should -Be 'Vault,Deep'
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = 'D:\'; Name = 'D' }) }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly 'D:\ is a whole drive. Choose a folder on it.'
        }
    }

    Context 'folders.locateReview and folders.locate' {
        BeforeAll {
            function New-MovedSetup {
                # Docs plus 'Gone' (synced, Id G, missing path) and, with -Inner, 'Inner' (encrypted, Id I, missing path).
                param([switch]$Inner, [switch]$Tree)
                $s = New-TestSetup -Tree:$Tree
                $g = New-FolderId; $i = New-FolderId
                $gone = Join-Path $s.Root 'Gone'
                $oldInner = Join-Path $gone 'Inner'
                Set-TestRaw $s {
                    param($raw)
                    $remote = if ($Tree) { Get-PlainPlace -Path $gone } else { 'T/Gone' }
                    $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Gone'; Local = $gone; Remote = $remote; Priority = 2; Id = $g })
                    if ($Inner) { $raw.PrivatePaths = @(@{ Path = $oldInner; Name = 'Inner'; Id = $i }) }
                }
                $s | Add-Member -NotePropertyName G -NotePropertyValue $g
                $s | Add-Member -NotePropertyName I -NotePropertyValue $i
                $s | Add-Member -NotePropertyName Gone -NotePropertyValue $gone
                $s
            }
        }
        It 'locateReview: same, none, other; newRemote is the free path-derived remote' {
            $s = New-MovedSetup
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            $r = Invoke-Req (New-Req 'folders.locateReview' @{ name = 'Gone'; private = $false; path = $s.Pics }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.match | Should -Be 'same'
            $r.data.oldPath | Should -Be $s.Gone
            $r.data.newRemote | Should -Be (Get-DerivedRemote $s.Pics)
            @($r.data.nested).Count | Should -Be 0
            $r = Invoke-Req (New-Req 'folders.locateReview' @{ name = 'Gone'; private = $false; path = $s.Other }) $s.Path
            $r.data.match | Should -Be 'none'
            $docsId = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $docsId }
            Write-TestMarker -Path (Join-Path $s.Root 'D2') -Id $docsId -Name 'Docs'
            $r = Invoke-Req (New-Req 'folders.locateReview' @{ name = 'Gone'; private = $false; path = (Join-Path $s.Root 'D2') }) $s.Path
            $r.data.match | Should -Be 'other'
            $r.data.otherName | Should -Be 'Docs'
        }
        It 'locateReview: newRemote is null when the derived remote is the current one' {
            $s = New-MovedSetup
            # the current place follows the folder's old path: the new path's derived remote is made to match it
            $script:goneRemote = Get-PlainPlace -Path $s.Gone
            Mock Get-GuiFreePairRemote { $script:goneRemote }
            $r = Invoke-Req (New-Req 'folders.locateReview' @{ name = 'Gone'; private = $false; path = $s.Pics }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.newRemote | Should -BeNullOrEmpty
        }
        It 'locate (same): the path changes, Remote stays without movePikpak' {
            $s = New-MovedSetup
            Mock Start-GuiTask { throw 'task start in unit test' }
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; movePikpak = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            $e = Get-TestPair $s 'Gone'
            $e.Local | Should -Be $s.Pics
            $e.Remote | Should -Be 'T/Gone'
            [string]$e.Id | Should -Be $s.G
            $data = $r.data | ConvertTo-Json -Depth 10 | ConvertFrom-Json
            ($data.syncTargets -is [array]) | Should -BeTrue
            $data.syncTargets -join ',' | Should -BeExactly 'Gone'
            ($data.syncDeferred -is [array]) | Should -BeTrue
            $data.syncDeferred.Count | Should -Be 0
            $saved = Get-MirrorState -StateDir $s.StateDir
            $saved.Pairs['Gone'].ResyncPending | Should -BeTrue
            $saved.Pairs['Gone'].GuardedResync | Should -BeTrue
            Should -Invoke Invoke-GuiRclone -Times 0
            Should -Invoke Start-GuiDetached -Times 0 -Exactly
            Should -Invoke Start-GuiTask -Times 0 -Exactly
        }
        It 'locate inside an active same-kind parent targets only the located child' {
            $s = New-MovedSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'
            $sibling = Join-Path $s.Docs 'Sibling'
            New-Item -ItemType Directory -Path $sibling | Out-Null
            Set-TestRaw $s {
                param($raw)
                $raw.Pairs += @{ Name = 'Sibling'; Local = $sibling; Remote = (Get-PlainPlace -Path $sibling); Priority = 3 }
            }
            $state = New-MirrorState
            $state.Pairs['Docs'] = @{ Seeded = $true; FilterHash = 'prior-filter' }
            Save-MirrorState -StateDir $s.StateDir -State $state
            Write-TestMarker -Path $sub -Id $s.G -Name 'Gone'
            # Locate's free-place lookup rejects nesting under a configured plain remote.
            Mock Get-GuiFreePairRemote { Get-PlainPlace -Path $Path }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Mock Invoke-GuiRclone { New-RcloneResult } -ParameterFilter { $RcloneArgs[0] -eq 'moveto' }

            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $sub; movePikpak = $true }) $s.Path
            $r.ok | Should -BeTrue -Because ([string]$r.error.message)
            $r.data.syncTargets -join ',' | Should -BeExactly 'Gone'
            $r.data.syncDeferred.Count | Should -Be 0
            (Get-TestPair $s 'Gone').OwnRegion | Should -BeTrue
            $saved = Get-MirrorState -StateDir $s.StateDir
            foreach ($key in 'Docs', 'Gone') {
                $saved.Pairs[$key].ResyncPending | Should -BeTrue
                $saved.Pairs[$key].GuardedResync | Should -BeTrue
            }
        }
        It 'locate preserves an independent same-kind region under its destination' {
            $s = New-MovedSetup -Tree
            $child = Join-Path $s.Pics 'Y'
            New-Item -ItemType Directory -Path $child | Out-Null
            Set-TestRaw $s {
                param($raw)
                $raw.Pairs += @{ Name = 'Y'; Local = $child; Remote = (Get-PlainPlace -Path $child); Priority = 3 }
            }
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            # The free-place lookup treats the pre-existing child remote as an overlap.
            Mock Get-GuiFreePairRemote { Get-PlainPlace -Path $Path }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Mock Invoke-GuiRclone { New-RcloneResult } -ParameterFilter { $RcloneArgs[0] -eq 'moveto' }

            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; movePikpak = $true }) $s.Path
            $r.ok | Should -BeTrue -Because ([string]$r.error.message)
            $r.data.syncTargets -join ',' | Should -BeExactly 'Gone'
            (Get-TestPair $s 'Y').OwnRegion | Should -BeTrue
            $regions = @(Get-SyncRegions -Config (Get-MirrorConfig -Path $s.Path))
            $regions.StateKey | Should -Contain 'Y'
            ($regions | Where-Object StateKey -eq 'Gone').Excludes.PcRel | Should -Contain 'Y'
        }
        It 'locate defers a paused folder and retains its guarded merge' {
            $s = New-MovedSetup
            Set-TestRaw $s { param($raw) $raw.Pairs[1]['Paused'] = $true }
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            $data = $r.data | ConvertTo-Json -Depth 10 | ConvertFrom-Json
            ($data.syncTargets -is [array]) | Should -BeTrue
            $data.syncTargets.Count | Should -Be 0
            ($data.syncDeferred -is [array]) | Should -BeTrue
            $data.syncDeferred.Count | Should -Be 1
            $data.syncDeferred[0].name | Should -BeExactly 'Gone'
            $data.syncDeferred[0].reason | Should -BeExactly "Syncs when 'Gone' is resumed."
            $saved = Get-MirrorState -StateDir $s.StateDir
            $saved.Pairs['Gone'].ResyncPending | Should -BeTrue
            $saved.Pairs['Gone'].GuardedResync | Should -BeTrue
        }
        It 'locate refuses a stopped folder before any change' {
            $s = New-MovedSetup
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            Set-TestRaw $s { param($raw) @($raw.Pairs | Where-Object { $_.Name -eq 'Gone' })[0]['Stopped'] = $true }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; movePikpak = $false }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly "'Gone' is stopped. Start sync first."
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            Should -Invoke Invoke-GuiRclone -Times 0
        }
        It 'locate (none): refused without force; with force saved and the marker written with the ID' {
            $s = New-MovedSetup
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be 'This folder has no ID. Confirm to use it anyway.'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; force = $true }) $s.Path
            $r.ok | Should -BeTrue
            (Get-TestPair $s 'Gone').Local | Should -Be $s.Pics
            (Read-FolderMarker -Path $s.Pics).Id | Should -Be $s.G
        }
        It 'locate (other): refused with both names' {
            $s = New-MovedSetup
            Write-TestMarker -Path $s.Pics -Id (New-FolderId) -Name 'Holiday'
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; force = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be "This is 'Holiday', not 'Gone'."
        }
        It 'locate: the add refusals apply to the new path, and a drive root is refused' {
            $s = New-MovedSetup
            Write-TestMarker -Path $s.Holding -Id $s.G -Name 'Gone'
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Docs }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match "already synced \(as 'Docs'\)"
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Holding; force = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match 'keeps deleted files'
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = 'C:\'; force = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'locate with movePikpak: checks the new place is free, moves inside PikPak, updates Remote' {
            $s = New-MovedSetup
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            $newRemote = Get-DerivedRemote $s.Pics
            $newPlace = 'pikpak:PC-Mirror/' + $newRemote
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Mock Invoke-GuiRclone { New-RcloneResult } -ParameterFilter { $RcloneArgs[0] -eq 'moveto' }
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; movePikpak = $true }) $s.Path
            $r.ok | Should -BeTrue
            $e = Get-TestPair $s 'Gone'
            $e.Local | Should -Be $s.Pics
            $e.Remote | Should -Be $newRemote
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq $newPlace }
            $oldPlace = 'pikpak:PC-Mirror/' + (Get-PlainPlace -Path $s.Gone)   # the place follows the old path
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'moveto' -and $RcloneArgs[1] -eq $oldPlace -and $RcloneArgs[2] -eq $newPlace }
        }
        It 'locate with movePikpak: a taken target or a failed move saves nothing' {
            $s = New-MovedSetup
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            $before = [IO.File]::ReadAllText($s.Path)
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('a.txt') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Mock Invoke-GuiRclone { New-RcloneResult } -ParameterFilter { $RcloneArgs[0] -eq 'moveto' }
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; movePikpak = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -eq 'moveto' }
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('boom') } -ParameterFilter { $RcloneArgs[0] -eq 'moveto' }
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; movePikpak = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'locate with alsoLocate: the encrypted folder inside moves and is confirmed when Stopped is <Stopped>' -ForEach @(
            @{ Stopped = $false }
            @{ Stopped = $true }
        ) {
            $s = New-MovedSetup -Inner
            $alreadyThere = Join-Path $s.Pics 'AlreadyThere'
            New-Item -ItemType Directory -Path $alreadyThere | Out-Null
            Set-TestRaw $s {
                param($raw)
                $raw.PrivatePaths[0]['Stopped'] = $Stopped
                $raw.PrivatePaths += @{ Path = $alreadyThere; Name = 'AlreadyThere' }
            }
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            $newInner = Join-Path $s.Pics 'Inner'
            Write-TestMarker -Path $newInner -Id $s.I -Kind 'private' -Name 'Inner' -RemotePath 'private:Inner'
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; alsoLocate = @(@{ name = 'Inner'; path = $newInner }) }) $s.Path
            $r.ok | Should -BeTrue
            (Get-TestPair $s 'Gone').Local | Should -Be $s.Pics
            $e = Get-TestPriv $s 'Inner'
            $e.Path | Should -Be $newInner
            $e.Name | Should -Be 'Inner'
            [bool]$e.Stopped | Should -Be $Stopped
            $data = $r.data | ConvertTo-Json -Depth 10 | ConvertFrom-Json
            $expectedKeys = if ($Stopped) { 'Gone' } else { 'Gone,private:Inner' }
            ($data.syncTargets -is [array]) | Should -BeTrue
            ($data.syncTargets | Sort-Object) -join ',' | Should -BeExactly $expectedKeys
            $data.syncDeferred.Count | Should -Be 0
            $saved = Get-MirrorState -StateDir $s.StateDir
            $saved.Pairs['Gone'].GuardedResync | Should -BeTrue
            $saved.Pairs.ContainsKey('private:Inner') | Should -Be (-not $Stopped)
            if (-not $Stopped) {
                $saved.Pairs['private:Inner'].ResyncPending | Should -BeTrue
                $saved.Pairs['private:Inner'].GuardedResync | Should -BeTrue
            }
            $saved.PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config (Get-MirrorConfig -Path $s.Path))
        }
        It 'locate with alsoLocate: refused when the inner marker id does not match' {
            $s = New-MovedSetup -Inner
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            $newInner = Join-Path $s.Pics 'Inner'
            Write-TestMarker -Path $newInner -Id (New-FolderId) -Kind 'private' -Name 'Other' -RemotePath 'private:Other'
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; alsoLocate = @(@{ name = 'Inner'; path = $newInner }) }) $s.Path
            $r.error.code | Should -Be 'refused'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
        }
        It 'locate an encrypted folder: only Path changes and the confirmation hash is updated' {
            $s = New-MovedSetup -Inner
            $newInner = Join-Path $s.Other 'Inner'
            Write-TestMarker -Path $newInner -Id $s.I -Kind 'private' -Name 'Inner' -RemotePath 'private:Inner'
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Inner'; private = $true; path = $newInner }) $s.Path
            $r.ok | Should -BeTrue
            $e = Get-TestPriv $s 'Inner'
            $e.Path | Should -Be $newInner
            $e.Name | Should -Be 'Inner'
            [string]$e.Id | Should -Be $s.I
            (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config (Get-MirrorConfig -Path $s.Path))
        }
        It 'locate at the same encrypted path replaces the stale missing status with a guarded merge' {
            $s = New-MovedSetup -Inner
            $path = Join-Path $s.Gone 'Inner'
            $null = New-Item -ItemType Directory -Path $path -Force
            $state = Get-MirrorState -StateDir $s.StateDir
            $state.Pairs['private:Inner'] = @{ Seeded = $true; AcceptRemoteId = $true }
            $missing = @{ Pair = 'Inner'; Private = $true; Kind = 'folder-missing'; Message = 'Missing encrypted folder' }
            $other = @{ Pair = 'Gone'; Private = $false; Kind = 'folder-missing'; Message = 'Another missing folder' }
            $state.LastRunInfo = @{ Result = 'ok'; Issues = @($missing, $other) }
            Save-MirrorState -StateDir $s.StateDir -State $state

            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Inner'; private = $true; path = $path; force = $true }) $s.Path
            $r.ok | Should -BeTrue
            $saved = Get-MirrorState -StateDir $s.StateDir
            $saved.Pairs['private:Inner'].ResyncPending | Should -BeTrue
            $saved.Pairs['private:Inner'].GuardedResync | Should -BeTrue
            $saved.Pairs['private:Inner'].AcceptRemoteId | Should -BeNullOrEmpty
            $saved.LastRunInfo.Issues.Pair | Should -Be 'Gone'
            (Read-FolderMarker -Path $path).Id | Should -Be $s.I

            $token = Get-RunFolderToken -Kind 'private' -Name 'Inner'
            $facts = @{ TaskEnabled = $true; About = @{}; Activity = @{ Kind = 'finished'; Run = @{
                Order = @($token); Scope = 'some'; Done = @{ $token = 'skipped' }; Result = 'partial'
            } } }
            $cfg = Get-MirrorConfig -Path $s.Path
            $status = Get-GuiStatus -Config $cfg -State $saved -Now $Now -Facts $facts
            ($status.Folders | Where-Object Name -eq 'Inner').Pill | Should -Be 'Waiting to sync'
            ($status.Folders | Where-Object Name -eq 'Gone').Pill | Should -Be 'Folder not found'

            $saved.LastRunInfo.Issues = @()
            (Get-GuiStatus -Config $cfg -State $saved -Now $Now -Facts $facts).Title | Should -Be 'Waiting to sync'
            $facts.MissingLocal = @{ $path = $true }
            $status = Get-GuiStatus -Config $cfg -State $saved -Now $Now -Facts $facts
            ($status.Folders | Where-Object Name -eq 'Inner').Pill | Should -Be 'Folder not found'
        }
        It 'locate in preview changes nothing and runs no rclone' {
            $s = New-MovedSetup
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics; force = $true; movePikpak = $true } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview).Count | Should -BeGreaterThan 1
            $r.data.saved | Should -BeFalse
            ($r.data.syncTargets -is [array]) | Should -BeTrue
            $r.data.syncTargets.Count | Should -Be 0
            $r.data.preview | Should -Contain "Would sync 'Gone' now (only this folder)."
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            Read-FolderMarker -Path $s.Pics | Should -BeNullOrEmpty
            (Get-MirrorState -StateDir $s.StateDir).Pairs.ContainsKey('Gone') | Should -BeFalse
            Should -Invoke Invoke-GuiRclone -Times 0
        }
        It 'locate with deferSync omits immediate sync and saves a guarded merge' {
            $s = New-MovedSetup
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            $locateArgs = @{ name = 'Gone'; private = $false; path = $s.Pics; deferSync = $true }
            $preview = Invoke-Req (New-Req 'folders.locate' $locateArgs -Preview) $s.Path
            $preview.ok | Should -BeTrue
            $preview.data.saved | Should -BeFalse
            ($preview.data.syncTargets -is [array]) | Should -BeTrue
            $preview.data.syncTargets.Count | Should -Be 0
            ($preview.data.preview -join "`n") | Should -Not -Match 'Would sync .+ now'

            $r = Invoke-Req (New-Req 'folders.locate' $locateArgs) $s.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            ($r.data.syncTargets -is [array]) | Should -BeTrue
            $r.data.syncTargets.Count | Should -Be 0
            $saved = Get-MirrorState -StateDir $s.StateDir
            $saved.Pairs['Gone'].ResyncPending | Should -BeTrue
            $saved.Pairs['Gone'].GuardedResync | Should -BeTrue
        }
        It 'locate refuses while a sync is running' {
            $s = New-MovedSetup
            Write-TestMarker -Path $s.Pics -Id $s.G -Name 'Gone'
            Mock Test-SyncRunning { $true }
            (Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics }) $s.Path).error.code | Should -Be 'locked'
        }
    }

    Context 'folders.adopt and folders.newId' {
        It 'adopt writes the entry Id into the marker and starts the repair' {
            $s = New-TestSetup
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id }
            Write-TestMarker -Path $s.Docs -Id (New-FolderId) -Name 'Someone'
            Mock Start-GuiDetached { }
            $r = Invoke-Req (New-Req 'folders.adopt' @{ name = 'Docs'; private = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.started | Should -BeTrue
            (Read-FolderMarker -Path $s.Docs).Id | Should -Be $id
            Should -Invoke Start-GuiDetached -Times 1 -Exactly -ParameterFilter { $Arguments -match '-Resync Docs$' }
        }
        It 'adopt refuses a stopped folder before any change' {
            $s = New-TestSetup
            $id = New-FolderId
            $other = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id; @($raw.Pairs)[0]['Stopped'] = $true }
            Write-TestMarker -Path $s.Docs -Id $other -Name 'Someone'
            $before = [IO.File]::ReadAllText($s.Path)
            Mock Start-GuiDetached { }
            $r = Invoke-Req (New-Req 'folders.adopt' @{ name = 'Docs'; private = $false }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly "'Docs' is stopped. Start sync first."
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            (Read-FolderMarker -Path $s.Docs).Id | Should -Be $other
            Should -Invoke Start-GuiDetached -Times 0
        }
        It 'adopt refuses a missing folder and changes nothing in preview' {
            $s = New-TestSetup
            $id = New-FolderId
            $other = New-FolderId
            $gone = Join-Path $s.Root 'Gone'
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id; $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Gone'; Local = $gone; Remote = 'T/Gone'; Priority = 2; Id = (New-FolderId) }) }
            (Invoke-Req (New-Req 'folders.adopt' @{ name = 'Gone'; private = $false }) $s.Path).error.code | Should -Be 'not-found'
            Write-TestMarker -Path $s.Docs -Id $other -Name 'Someone'
            $r = Invoke-Req (New-Req 'folders.adopt' @{ name = 'Docs'; private = $false } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview).Count | Should -BeGreaterThan 0
            (Read-FolderMarker -Path $s.Docs).Id | Should -Be $other
        }
        It 'newId for a synced folder: a new Id, the path-derived Remote with a suffix when it is the current one' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $id = New-FolderId
            $derived = Get-DerivedRemote $s.Docs
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id; @($raw.Pairs)[0]['Remote'] = $derived }
            Write-TestMarker -Path $s.Docs -Id $id -Name 'Docs'
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Docs'; private = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            $r.data.remote | Should -Be ($derived + ' (2)')
            $e = Get-TestPair $s 'Docs'
            $e.Remote | Should -Be ($derived + ' (2)')
            [string]$e.Id | Should -Not -Be $id
            (Test-FolderId ([string]$e.Id)) | Should -BeTrue
            (Read-FolderMarker -Path $s.Docs).Id | Should -Be ([string]$e.Id)
        }
        It 'newId for a synced folder: the path-derived Remote when it is free' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Docs'; private = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.remote | Should -Be (Get-DerivedRemote $s.Docs)
        }
        It 'Give a new ID on the tree keeps the path place and accepts the PC ID at the next sync' {
            $s = New-TestSetup -Tree
            $id = New-FolderId
            $place = Get-PlainPlace -Path $s.Docs
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id }
            Write-TestMarker -Path $s.Docs -Id $id -Name 'Docs' -RemotePath ('pikpak:PC-Mirror/' + $place)
            # no rclone: the place is the folder's own, nothing is looked up in PikPak
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Docs'; private = $false } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview) | Should -Contain "Would give 'Docs' a new ID. Its copy in PikPak stays at its place and takes the new ID at the next sync (a merge: nothing is deleted)."
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Docs'; private = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            $e = Get-TestPair $s 'Docs'
            $e.Remote | Should -BeExactly $place
            [string]$e.Id | Should -Not -Be $id
            (Test-FolderId ([string]$e.Id)) | Should -BeTrue
            (Read-FolderMarker -Path $s.Docs).Id | Should -Be ([string]$e.Id)
            # the saved config is valid and the next resync skips the PikPak ID check once
            @(Test-MirrorConfig -Config (Get-MirrorConfig -Path $s.Path)).Count | Should -Be 0
            (Get-MirrorState -StateDir $s.StateDir).Pairs['Docs']['AcceptRemoteId'] | Should -BeTrue
        }
        It 'Give a new ID on the tree for an encrypted folder only renames the label: same merge text, flag under the new key' {
            $s = New-TestSetup -Private -Tree
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('_holding/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' }
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.PrivatePaths)[0]['Id'] = $id }
            Write-TestMarker -Path $s.Photos -Id $id -Kind 'private' -Name 'Photos' -RemotePath 'private:Photos'
            $merge = "Would give 'Photos' a new ID. Its copy in PikPak stays at its place and takes the new ID at the next sync (a merge: nothing is deleted)."
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Photos'; private = $true } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview) | Should -Be @($merge)
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Photos'; private = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.name | Should -Be 'Photos (2)'
            $e = Get-TestPriv $s 'Photos (2)'
            $e.Path | Should -Be $s.Photos
            [string]$e.Id | Should -Not -Be $id
            (Read-FolderMarker -Path $s.Photos).Id | Should -Be ([string]$e.Id)
            @(Test-MirrorConfig -Config (Get-MirrorConfig -Path $s.Path)).Count | Should -Be 0
            $st = (Get-MirrorState -StateDir $s.StateDir).Pairs
            $st['private:Photos (2)']['AcceptRemoteId'] | Should -BeTrue
        }
        It 'newId for an encrypted folder: the next free name' {
            $s = New-TestSetup -Private
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('_holding/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' }
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.PrivatePaths)[0]['Id'] = $id }
            Write-TestMarker -Path $s.Photos -Id $id -Kind 'private' -Name 'Photos' -RemotePath 'private:Photos'
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Photos'; private = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.name | Should -Be 'Photos (2)'
            $e = Get-TestPriv $s 'Photos (2)'
            $e.Path | Should -Be $s.Photos
            [string]$e.Id | Should -Not -Be $id
            $m = Read-FolderMarker -Path $s.Photos
            $m.Id | Should -Be ([string]$e.Id)
            $m.PikPak | Should -Be 'private:Photos (2)'
        }
        It 'newId for a synced folder: a place that exists in PikPak is taken, the next suffix is used' {
            $s = New-TestSetup
            $derived = Get-DerivedRemote $s.Docs
            $first = 'pikpak:PC-Mirror/' + $derived
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('a.txt') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq $first }
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Docs'; private = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.remote | Should -Be ($derived + ' (2)')
            (Get-TestPair $s 'Docs').Remote | Should -Be ($derived + ' (2)')
        }
        It 'newId for an encrypted folder: names in PikPak count as taken' {
            $s = New-TestSetup -Private
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('_holding/', 'Photos/', 'photos (2)/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' -and $RcloneArgs -contains '--dirs-only' }
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Photos'; private = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.name | Should -Be 'Photos (3)'
        }
        It 'newId and add with newId: a failed PikPak check is refused and saves nothing' {
            $s = New-TestSetup -Private
            $before = [IO.File]::ReadAllText($s.Path)
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('dial tcp') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            $msg = "PikPak couldn't be checked, so a new place for this folder couldn't be chosen. Try again."
            foreach ($req in @(
                    (New-Req 'folders.newId' @{ name = 'Docs'; private = $false }),
                    (New-Req 'folders.newId' @{ name = 'Photos'; private = $true }),
                    (New-Req 'folders.add' @{ path = $s.Pics; newId = $true }),
                    (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true; newId = $true }))) {
                $r = Invoke-Req $req $s.Path
                $r.error.code | Should -Be 'refused'
                $r.error.message | Should -Be $msg
            }
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            Read-FolderMarker -Path $s.Pics | Should -BeNullOrEmpty
        }
        It 'the encrypted add gives the new encrypted folder an Id: an unused marker id, else a new one' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            $id = New-FolderId
            Write-TestMarker -Path $s.Pics -Id $id -Kind 'private' -Name 'Pics' -RemotePath 'private:Pics'
            (Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; encrypted = $true }) $s.Path).ok | Should -BeTrue
            [string](Get-TestPriv $s 'Pics').Id | Should -Be $id
            (Invoke-Req (New-Req 'folders.add' @{ path = $s.Other; encrypted = $true }) $s.Path).ok | Should -BeTrue
            $o = [string](Get-TestPriv $s 'Other').Id
            (Test-FolderId $o) | Should -BeTrue
            $o | Should -Not -Be $id
        }
        It 'newId in preview and while syncing changes nothing' {
            $s = New-TestSetup
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Docs'; private = $false } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview).Count | Should -BeGreaterThan 0
            Mock Test-SyncRunning { $true }
            (Invoke-Req (New-Req 'folders.newId' @{ name = 'Docs'; private = $false }) $s.Path).error.code | Should -Be 'locked'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            Read-FolderMarker -Path $s.Docs | Should -BeNullOrEmpty
        }
    }

    Context 'private.pikpakNames' {
        BeforeEach {
            Mock Write-GuiLog { }
            $script:TreeCryptCache = $null
            $script:cryptCode = 0
            # rclone prints "<input> \t <output>" per name, in the order given: 'Photos' -> 'encP'.
            Mock Invoke-RcloneOutput {
                if ($Arguments[0] -ne 'cryptdecode') { throw ('unexpected rclone call: ' + ($Arguments -join ' ')) }
                if ($script:cryptCode -ne 0) { return (New-RcloneResult -ExitCode $script:cryptCode -Errors @('Photos: no remote')) }
                $i = [array]::IndexOf([string[]]$Arguments, '--')
                New-RcloneResult -Output @($Arguments | Select-Object -Skip ($i + 1) | ForEach-Object { $_ + " `t " + 'enc' + $_.Substring(0, 1) })
            }
        }
        AfterEach { $script:TreeCryptCache = $null }
        It 'gives each configured encrypted folder its tree path in PikPak, from one local rclone call, and logs nothing' {
            $s = New-TestSetup -Private -Tree
            $videos = Join-Path $s.Root 'Videos'
            New-Item -ItemType Directory -Path $videos -Force | Out-Null
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.PrivatePaths = @($raw.PrivatePaths) + @(@{ Path = $videos; Name = 'Videos' })
            [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            $r = Invoke-Req (New-Req 'private.pikpakNames' @{ names = @('Photos', 'Videos') }) $s.Path
            $r.ok | Should -BeTrue
            $f = @($r.data.folders)
            @($f.name) | Should -Be @('Photos', 'Videos')
            $place = Get-PlainPlace -Path $s.Root
            @($f.pikpak) | Should -Be @(('PC-Mirror/' + $place + '/encP'), ('PC-Mirror/' + $place + '/encV'))
            @($f.pikpak) | Should -Not -Match 'PC-Private'
            Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { ($Arguments[0..2] -join ' ') -eq 'cryptdecode --reverse private:' -and $Arguments -contains 'Photos' -and $Arguments -contains 'Videos' }
            Should -Invoke Invoke-GuiRclone -Times 0
            Should -Invoke Write-GuiLog -Times 0
        }
        It 'a folder inside an encrypted folder is placed under the outer folder' {
            $s = New-TestSetup -Private -Tree
            $inner = Join-Path $s.Photos 'Albums'
            New-Item -ItemType Directory -Path $inner -Force | Out-Null
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.PrivatePaths = @($raw.PrivatePaths) + @(@{ Path = $inner; Name = 'Albums' })
            [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            $r = Invoke-Req (New-Req 'private.pikpakNames' @{ names = @('Albums') }) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.folders.pikpak) | Should -Be @('PC-Mirror/' + (Get-PlainPlace -Path $s.Root) + '/encP/encA')
        }
        It 'leaves out a name no encrypted folder has, one that differs in case, and one at a drive root' {
            $s = New-TestSetup -Private -Tree
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.PrivatePaths = @($raw.PrivatePaths) + @(@{ Path = 'Z:\'; Name = 'Rooted' })
            [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            $r = Invoke-Req (New-Req 'private.pikpakNames' @{ names = @('Photos', 'photos', 'Nothing', 'Rooted', 'a:b', '_holding') }) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.folders.name) | Should -Be @('Photos')
            @($r.data.folders.pikpak) | Should -Be @('PC-Mirror/' + (Get-PlainPlace -Path $s.Root) + '/encP')
        }
        It 'answers nothing, and runs no rclone, for no names, for a plain-only config and on the old layout' {
            $s = New-TestSetup -Private -Tree
            @((Invoke-Req (New-Req 'private.pikpakNames' @{ names = @() }) $s.Path).data.folders).Count | Should -Be 0
            $old = New-TestSetup -Private
            $r = Invoke-Req (New-Req 'private.pikpakNames' @{ names = @('Photos') }) $old.Path
            $r.ok | Should -BeTrue
            @($r.data.folders).Count | Should -Be 0
            Should -Invoke Invoke-RcloneOutput -Times 0
            Should -Invoke Invoke-GuiRclone -Times 0
        }
        It 'a failed rclone call is remote-failed, and the log names no folder' {
            $s = New-TestSetup -Private -Tree
            $script:cryptCode = 1
            $r = Invoke-Req (New-Req 'private.pikpakNames' @{ names = @('Photos') }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -BeExactly "The PikPak names of your encrypted folders couldn't be worked out."
            Should -Invoke Write-GuiLog -Times 1 -ParameterFilter { $Message -match 'cryptdecode exited with code 1' }
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Photos' }
        }
        It 'a name rclone did not answer is remote-failed too, and the log names no folder' {
            $s = New-TestSetup -Private -Tree
            Mock Invoke-RcloneOutput { New-RcloneResult -Output @() }
            $r = Invoke-Req (New-Req 'private.pikpakNames' @{ names = @('Photos') }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -BeExactly "The PikPak names of your encrypted folders couldn't be worked out."
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Photos' }
        }
    }

    Context 'private.remoteList, private.download and private.deleteRemote' {
        BeforeAll {
            function New-EncFound {
                # A Find-RemoteEncryptedFolders item. -Place: the plain parent place ('C/Users/x'); the raw leaf is
                # -Raw, else 'enc-<Leaf>'. -Unconnected puts it in _unconnected.
                param([string]$Place, [string]$Leaf, [string]$Raw, [string]$Id, [string]$Label, [switch]$Unconnected)
                if ([string]::IsNullOrEmpty($Raw)) { $Raw = 'enc-' + $Leaf }
                if ($Unconnected) { $first = @('_unconnected') } else { $first = @($Place.Split('/')) }
                $parts = @($first) + @($Leaf)
                $flags = ('0' * ($first.Count - 1)) + '1'
                @{
                    RawPath = ((@($first) + @($Raw)) -join '/'); Parts = [string[]]$parts; Flags = $flags; Leaf = $Leaf
                    Unconnected = [bool]$Unconnected; Id = $(if ($Id) { $Id } else { $null }); Label = $(if ($Label) { $Label } else { $null }); LastPath = $null
                }
            }
        }
        BeforeEach {
            $script:sizes = @{}
            $script:lsfCode = 0
            $script:lsfOut = @()
            $script:cats = @{}
            $script:found = @()
            $script:names = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
            Mock Write-GuiLog { }
            Mock Find-RemoteEncryptedFolders { $script:found }
            Mock ConvertTo-EncryptedNames {
                $t = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
                foreach ($n in $Names) { $t[$n] = 'enc-' + $n }
                $t
            }
            Mock Invoke-GuiRclone {
                $a = $RcloneArgs
                if ($a[0] -eq 'listremotes') { return (New-RcloneResult -Output @('pikpak:', 'private:')) }
                if ($a[0] -eq 'size') {
                    $raw = $a[1] -replace '^pikpak:PC-Mirror/', ''
                    if (-not $script:sizes.ContainsKey($raw)) { return (New-RcloneResult -ExitCode 1 -Errors @('boom')) }
                    return (New-RcloneResult -Output @(('{"count":2,"bytes":' + [long]$script:sizes[$raw] + '}')))
                }
                if ($a[0] -eq 'lsf') {
                    if ($script:lsfCode -ne 0) { return (New-RcloneResult -ExitCode $script:lsfCode -Errors @('boom')) }
                    return (New-RcloneResult -Output $script:lsfOut)
                }
                if ($a[0] -eq 'cat') {
                    if (-not $script:cats.ContainsKey($a[1])) { return (New-RcloneResult -ExitCode 3) }
                    $v = $script:cats[$a[1]]
                    if ($v -is [int]) { return (New-RcloneResult -ExitCode $v -Errors @('boom')) }
                    return (New-RcloneResult -Output @($v))
                }
                throw ('unexpected rclone call: ' + ($a -join ' '))
            }
        }
        It 'remoteList lists encrypted folders at their tree places: name, place, PikPak path, size, connection' {
            $s = New-TestSetup -Private -Tree
            $parentPlace = Get-PlainPlace -Path $s.Root
            $script:found = @(
                (New-EncFound -Place $parentPlace -Leaf 'Photos'),
                (New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected -Id (New-FolderId) -Label 'Kept label')
            )
            $script:sizes[$script:found[0].RawPath] = 100
            $script:sizes[$script:found[1].RawPath] = 5
            $r = Invoke-Req (New-Req 'private.remoteList') $s.Path
            $r.ok | Should -BeTrue
            $f = @($r.data.folders)
            $f.Count | Should -Be 2
            $f[0].name | Should -Be 'Photos'
            $f[0].label | Should -Be 'Photos'
            $f[0].connectedTo | Should -Be $s.Photos
            $f[0].paused | Should -BeFalse
            $f[0].unconnected | Should -BeFalse
            $f[0].rawPath | Should -BeExactly ($parentPlace + '/enc-Photos')
            $f[0].place | Should -BeExactly ('PC-Mirror/' + $parentPlace + '/<encrypted: Photos>')
            $f[0].pikpak | Should -BeExactly ('PC-Mirror/' + $parentPlace + '/enc-Photos')
            $f[0].bytes | Should -Be 100
            $f[1].name | Should -Be 'Kept'
            $f[1].label | Should -Be 'Kept label'
            $f[1].unconnected | Should -BeTrue
            $f[1].connectedTo | Should -BeNullOrEmpty
            $f[1].id | Should -Be $script:found[1].Id
            $f[1].place | Should -BeExactly 'PC-Mirror/_unconnected/<encrypted: Kept>'
            $f[1].pikpak | Should -BeExactly 'PC-Mirror/_unconnected/zq9k2'
            $f[1].bytes | Should -Be 5
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'size' -and $RcloneArgs[1] -eq 'pikpak:PC-Mirror/_unconnected/zq9k2' -and $RcloneArgs -contains '--json' }
            Should -Invoke Find-RemoteEncryptedFolders -Times 1 -Exactly
        }
        It 'remoteList compares the place without case over the whole path' {
            $s = New-TestSetup -Private -Tree
            $parentPlace = Get-PlainPlace -Path $s.Root
            $lowerDrive = $parentPlace.Substring(0, 1).ToLowerInvariant() + $parentPlace.Substring(1)
            $script:found = @((New-EncFound -Place $lowerDrive -Leaf 'Photos'))
            $r = Invoke-Req (New-Req 'private.remoteList') $s.Path
            @($r.data.folders)[0].connectedTo | Should -Be $s.Photos
            # a purge guard: a false 'connected' only refuses, so a different case after the drive letter matches too
            $script:found = @((New-EncFound -Place $parentPlace -Leaf 'Photos' -Raw 'ENC-PHOTOS'))
            $r = Invoke-Req (New-Req 'private.remoteList') $s.Path
            @($r.data.folders)[0].connectedTo | Should -Be $s.Photos
        }
        It 'remoteList connects a folder by its ID when it sits at another place; bytes is null when the size is unknown' {
            $s = New-TestSetup -Private -Tree
            $id = New-FolderId
            $photos = $s.Photos
            Set-TestRaw $s { param($raw) $raw.PrivatePaths = @(@{ Path = $photos; Name = 'Photos'; Id = $id; Paused = $true }) }
            $script:found = @((New-EncFound -Leaf 'Moved' -Raw 'mv3x9' -Unconnected -Id $id))
            $r = Invoke-Req (New-Req 'private.remoteList') $s.Path
            $f = @($r.data.folders)
            $f[0].connectedTo | Should -Be $s.Photos
            $f[0].paused | Should -BeTrue
            $f[0].bytes | Should -BeNullOrEmpty
            $f[0].label | Should -Be 'Moved'
        }
        It 'remoteList on the old layout is refused and searches nothing' {
            $s = New-TestSetup -Private
            $r = Invoke-Req (New-Req 'private.remoteList') $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be 'Your PikPak folders still have the old layout. Reorganise them first (the box on Home), then try again.'
            Should -Invoke Find-RemoteEncryptedFolders -Times 0
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -ne 'listremotes' }
        }
        It 'remoteList needs a recovery key' {
            $s = New-TestSetup -Private -Tree
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
            (Invoke-Req (New-Req 'private.remoteList') $s.Path).error.code | Should -Be 'refused'
            Should -Invoke Find-RemoteEncryptedFolders -Times 0
        }
        It 'remoteList: a failed search is remote-failed and no log line names a decrypted folder' {
            $s = New-TestSetup -Private -Tree
            Mock Find-RemoteEncryptedFolders { throw 'encrypted-search-failed: rclone lsf exit code 1 for pikpak:PC-Mirror' }
            $r = Invoke-Req (New-Req 'private.remoteList') $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -Be "Your encrypted folders in PikPak couldn't be listed. Try again."
            Should -Invoke Write-GuiLog -Times 1 -ParameterFilter { $Message -match 'exit 1|exit code 1' }
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Photos' }
        }
        It 'remoteList: a failed name lookup is remote-failed and neither the envelope nor a log line holds the name' {
            $s = New-TestSetup -Private -Tree
            Mock ConvertTo-EncryptedNames { throw "crypt-names-failed: no encrypted name returned for 'Photos'" }
            $r = Invoke-Req (New-Req 'private.remoteList') $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -Be "Your encrypted folders in PikPak couldn't be listed. Try again."
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Photos' }
            Should -Invoke Find-RemoteEncryptedFolders -Times 0
        }
        It 'remoteList: a configured folder whose encrypted name is missing is remote-failed without the name' {
            $s = New-TestSetup -Private -Tree
            Mock ConvertTo-EncryptedNames { New-Object System.Collections.Hashtable ([StringComparer]::Ordinal) }
            $r = Invoke-Req (New-Req 'private.remoteList') $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -Not -Match 'Photos'
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Photos' }
        }
        It 'download starts Copy-EncryptedFolder.ps1 detached with -RawPath and logs only the raw path' {
            $s = New-TestSetup -Private -Tree
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected))
            Mock Start-GuiDetached { }
            $new = Join-Path $s.Root 'NewFolder'
            $r = Invoke-Req (New-Req 'private.download' @{ rawPath = '_unconnected/zq9k2'; path = $new }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.started | Should -BeTrue
            Should -Invoke Start-GuiDetached -Times 1 -Exactly -ParameterFilter {
                $FilePath -eq 'conhost.exe' -and $Arguments -match '^--headless powershell\.exe' -and $Arguments -match 'Copy-EncryptedFolder\.ps1' -and $Arguments -match ' -RawPath _unconnected/zq9k2 ' -and $Arguments.Contains($new)
            }
            Should -Invoke Write-GuiLog -Times 1 -ParameterFilter { $Message -match 'zq9k2' -and $Message.Contains($new) }
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Kept' }
        }
        It 'download refuses a bad raw path (bad-request), one no longer in PikPak (not-found), a non-empty target, and starts nothing' {
            $s = New-TestSetup -Private -Tree
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected))
            $new = Join-Path $s.Root 'NewFolder'
            foreach ($bad in @('', '../x', 'a\b', '/x', 'x//y', ' x', 'a/./b', 'a/b/', 'a:b', 'a*b')) {
                $r = Invoke-Req (New-Req 'private.download' @{ rawPath = $bad; path = $new }) $s.Path
                $r.ok | Should -BeFalse
                $r.error.code | Should -Be 'bad-request'
            }
            $r = Invoke-Req (New-Req 'private.download' @{ rawPath = '_unconnected/other'; path = $new }) $s.Path
            $r.error.code | Should -Be 'not-found'
            $r.error.message | Should -Be 'That encrypted folder is no longer in PikPak. Press Show again.'
            # the raw path is matched exactly, not by case
            (Invoke-Req (New-Req 'private.download' @{ rawPath = '_unconnected/ZQ9K2'; path = $new }) $s.Path).error.code | Should -Be 'not-found'
            $full = Join-Path $s.Root 'Full'
            New-Item -ItemType Directory -Path $full -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $full 'a.txt'), 'x')
            (Invoke-Req (New-Req 'private.download' @{ rawPath = '_unconnected/zq9k2'; path = $full }) $s.Path).error.code | Should -Be 'refused'
            $file = Join-Path $s.Root 'afile.txt'
            [IO.File]::WriteAllText($file, 'x')
            (Invoke-Req (New-Req 'private.download' @{ rawPath = '_unconnected/zq9k2'; path = $file }) $s.Path).error.code | Should -Be 'refused'
            (Invoke-Req (New-Req 'private.download' @{ rawPath = '_unconnected/zq9k2'; path = 'relative\x' }) $s.Path).error.code | Should -Be 'bad-request'
            Should -Invoke Start-GuiDetached -Times 0
        }
        It 'download on the old layout is refused and searches nothing' {
            $s = New-TestSetup -Private
            $r = Invoke-Req (New-Req 'private.download' @{ rawPath = '_unconnected/zq9k2'; path = (Join-Path $s.Root 'NewFolder') }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match 'old layout'
            Should -Invoke Find-RemoteEncryptedFolders -Times 0
            Should -Invoke Start-GuiDetached -Times 0
        }
        It 'deleteRemote purges the raw path under pikpak:PC-Mirror through New-PurgeArgs and logs only the raw path' {
            $s = New-TestSetup -Private -Tree
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected))
            Mock Invoke-Rclone { [pscustomobject]@{ ExitCode = 0; Bytes = 0; LogFile = $null; BudgetHit = $false } }
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/zq9k2' }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.deleted | Should -BeTrue
            Should -Invoke Invoke-Rclone -Times 1 -Exactly -ParameterFilter {
                $Arguments[0] -eq 'purge' -and $Arguments[1] -eq 'pikpak:PC-Mirror/_unconnected/zq9k2' -and $Arguments.Count -eq 6 -and (($Arguments -join ' ') -match 'delete-encrypted')
            }
            Should -Invoke Write-GuiLog -Times 1 -ParameterFilter { $Message -match 'pikpak:PC-Mirror/_unconnected/zq9k2' }
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Kept' }
        }
        It 'deleteRemote refuses a connected folder and one no longer in PikPak, and purges nothing' {
            $s = New-TestSetup -Private -Tree
            $parentPlace = Get-PlainPlace -Path $s.Root
            $script:found = @((New-EncFound -Place $parentPlace -Leaf 'Photos'), (New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected))
            Mock Invoke-Rclone { throw 'purge must not run' }
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = ($parentPlace + '/enc-Photos') }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be ("'Photos' is synced from {0}. Use Stop sync on its row on Home first." -f $s.Photos)
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/gone' }) $s.Path
            $r.error.code | Should -Be 'not-found'
            foreach ($bad in @('', '../x', 'a\b', '/x', 'x//y', ' x', '..', '.')) {
                (Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = $bad }) $s.Path).error.code | Should -Be 'bad-request'
            }
            Should -Invoke Invoke-Rclone -Times 0
            Mock Test-SyncRunning { $true }
            (Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/zq9k2' }) $s.Path).error.code | Should -Be 'locked'
            Should -Invoke Invoke-Rclone -Times 0
        }
        It 'remoteList marks a folder connected to a stopped entry as stopped, with its PC path' {
            $s = New-TestSetup -Private -Tree
            $parentPlace = Get-PlainPlace -Path $s.Root
            $photos = $s.Photos
            Set-TestRaw $s { param($raw) $raw.PrivatePaths = @(@{ Path = $photos; Name = 'Photos'; Stopped = $true }) }
            $script:found = @((New-EncFound -Place $parentPlace -Leaf 'Photos'), (New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected))
            $f = @((Invoke-Req (New-Req 'private.remoteList') $s.Path).data.folders)
            $f[0].stopped | Should -BeTrue
            $f[0].connectedTo | Should -Be $s.Photos
            $f[1].stopped | Should -BeFalse
            $f[1].connectedTo | Should -BeNullOrEmpty
            # a syncing connected folder is not stopped
            Set-TestRaw $s { param($raw) $raw.PrivatePaths = @(@{ Path = $photos; Name = 'Photos' }) }
            @((Invoke-Req (New-Req 'private.remoteList') $s.Path).data.folders)[0].stopped | Should -BeFalse
            # a folder connected by its ID to a stopped entry is stopped
            $id = New-FolderId
            Set-TestRaw $s { param($raw) $raw.PrivatePaths = @(@{ Path = $photos; Name = 'Photos'; Id = $id; Stopped = $true }) }
            $script:found = @((New-EncFound -Leaf 'Moved' -Raw 'mv3x9' -Unconnected -Id $id))
            $m = @((Invoke-Req (New-Req 'private.remoteList') $s.Path).data.folders)[0]
            $m.stopped | Should -BeTrue
            $m.connectedTo | Should -Be $s.Photos
        }
        It 'remoteList marks a folder inside a stopped one as stopped (it is stopped through the folder above)' {
            $s = New-TestSetup -Private -Tree
            $parentPlace = Get-PlainPlace -Path $s.Root
            $inner = Join-Path $s.Docs 'Vault'
            New-Item -ItemType Directory -Path $inner -Force | Out-Null
            Set-TestRaw $s { param($raw)
                @($raw.Pairs)[0]['Stopped'] = $true
                $raw.PrivatePaths = @(@{ Path = $inner; Name = 'Vault' })
            }
            $script:found = @((New-EncFound -Place ($parentPlace + '/Docs') -Leaf 'Vault'))
            $f = @((Invoke-Req (New-Req 'private.remoteList') $s.Path).data.folders)
            $f[0].connectedTo | Should -Be $inner
            $f[0].stopped | Should -BeTrue
        }
        It 'private.deleteRemote deletes a stopped folder, also with a stopped set-up folder inside it' {
            $s = New-TestSetup -Private -Tree
            $parentPlace = Get-PlainPlace -Path $s.Root
            $raw = $parentPlace + '/enc-Photos'
            $photos = $s.Photos
            $inner = Join-Path $photos 'Inner'
            New-Item -ItemType Directory -Path $inner -Force | Out-Null
            $photosId = New-FolderId; $innerId = New-FolderId
            Set-TestRaw $s { param($r)
                $r.PrivatePaths = @(@{ Path = $photos; Name = 'Photos'; Id = $photosId; Stopped = $true })
                $r.Pairs = @($r.Pairs) + @(@{ Name = 'Inner'; Local = $inner; Remote = ($parentPlace + '/enc-Photos/Inner'); Priority = 2; Id = $innerId; Stopped = $true })
            }
            $script:found = @((New-EncFound -Place $parentPlace -Leaf 'Photos' -Id $photosId))
            # the folder's own top marker and the set-up folder's plain ID file both belong to stopped entries
            $script:lsfOut = @('enc-.pikpak-encrypted.json', 'Inner/.pikpak-sync.json')
            $script:cats["private,remote='pikpak:PC-Mirror/$raw':.pikpak-encrypted.json"] = (New-MarkerJson $photosId 'encrypted')
            $script:cats["pikpak:PC-Mirror/$raw/Inner/.pikpak-sync.json"] = (New-MarkerJson $innerId 'synced')
            Mock Invoke-Rclone { [pscustomobject]@{ ExitCode = 0; Bytes = 0; LogFile = $null; BudgetHit = $false } }
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = $raw }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.deleted | Should -BeTrue
            Should -Invoke Invoke-Rclone -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'purge' -and $Arguments[1] -eq "pikpak:PC-Mirror/$raw" }
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match '(?<!enc-)Photos|Inner' }
            $job = Get-LatestPurgeActivity (Join-Path $s.Root 'state')
            $job.Outcome | Should -BeExactly 'removed'
            $job.Private | Should -BeTrue
        }
        It 'private.deleteRemote deletes a folder that is stopped through the folder above it' {
            $s = New-TestSetup -Private -Tree
            $parentPlace = Get-PlainPlace -Path $s.Root
            $inner = Join-Path $s.Docs 'Vault'
            New-Item -ItemType Directory -Path $inner -Force | Out-Null
            Set-TestRaw $s { param($r)
                @($r.Pairs)[0]['Stopped'] = $true
                $r.PrivatePaths = @(@{ Path = $inner; Name = 'Vault' })
            }
            $raw = $parentPlace + '/Docs/enc-Vault'
            $script:found = @((New-EncFound -Place ($parentPlace + '/Docs') -Leaf 'Vault'))
            Mock Invoke-Rclone { [pscustomobject]@{ ExitCode = 0; Bytes = 0; LogFile = $null; BudgetHit = $false } }
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = $raw }) $s.Path
            $r.data.deleted | Should -BeTrue
            Should -Invoke Invoke-Rclone -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'purge' -and $Arguments[1] -eq "pikpak:PC-Mirror/$raw" }
        }
        It 'private.deleteRemote still refuses a syncing connected folder, and one holding a syncing folder' {
            $s = New-TestSetup -Private -Tree
            $parentPlace = Get-PlainPlace -Path $s.Root
            $raw = $parentPlace + '/enc-Photos'
            $photos = $s.Photos
            $docsId = New-FolderId
            $script:found = @((New-EncFound -Place $parentPlace -Leaf 'Photos'))
            Mock Invoke-Rclone { throw 'purge must not run' }
            # a syncing connected folder: refused before anything is read in PikPak
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = $raw }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be ("'Photos' is synced from {0}. Use Stop sync on its row on Home first." -f $s.Photos)
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -or $RcloneArgs[0] -eq 'cat' }
            # stopped, but a syncing folder (Docs, elsewhere on this PC) has its ID file inside it
            Set-TestRaw $s { param($r)
                $r.PrivatePaths = @(@{ Path = $photos; Name = 'Photos'; Stopped = $true })
                @($r.Pairs)[0]['Id'] = $docsId
            }
            $script:lsfOut = @('sub/.pikpak-sync.json')
            $script:cats["pikpak:PC-Mirror/$raw/sub/.pikpak-sync.json"] = (New-MarkerJson $docsId 'synced')
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = $raw }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be "'Photos' holds a folder that is still synced on this PC; stop that folder first."
            Should -Invoke Invoke-Rclone -Times 0
            # a stopped folder inside does not hide the syncing one next to it
            $inner = Join-Path $photos 'Inner'
            New-Item -ItemType Directory -Path $inner -Force | Out-Null
            $innerId = New-FolderId
            Set-TestRaw $s { param($r)
                $r.Pairs = @($r.Pairs) + @(@{ Name = 'Inner'; Local = $inner; Remote = ($parentPlace + '/enc-Photos/Inner'); Priority = 2; Id = $innerId; Stopped = $true })
            }
            $script:lsfOut = @('Inner/.pikpak-sync.json', 'sub/.pikpak-sync.json')
            $script:cats["pikpak:PC-Mirror/$raw/Inner/.pikpak-sync.json"] = (New-MarkerJson $innerId 'synced')
            (Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = $raw }) $s.Path).error.code | Should -Be 'refused'
            Should -Invoke Invoke-Rclone -Times 0
        }
        It 'deleteRemote on the old layout is refused and purges nothing' {
            $s = New-TestSetup -Private
            Mock Invoke-Rclone { throw 'purge must not run' }
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/zq9k2' }) $s.Path
            $r.error.code | Should -Be 'refused'
            Should -Invoke Find-RemoteEncryptedFolders -Times 0
            Should -Invoke Invoke-Rclone -Times 0
        }
        It 'deleteRemote refuses when a plain folder that is configured on this PC lives inside, and purges nothing' {
            $s = New-TestSetup -Private -Tree
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id }
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected -Label 'Kept label'))
            $script:lsfOut = @('sub/.pikpak-sync.json', 'a/b/.pikpak-sync.json')
            $script:cats['pikpak:PC-Mirror/_unconnected/zq9k2/sub/.pikpak-sync.json'] = (New-MarkerJson (New-FolderId) 'synced')
            $script:cats['pikpak:PC-Mirror/_unconnected/zq9k2/a/b/.pikpak-sync.json'] = (New-MarkerJson $id 'synced')
            Mock Invoke-Rclone { throw 'purge must not run' }
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/zq9k2' }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be "'Kept label' holds a folder that is still synced on this PC; stop that folder first."
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter {
                $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs -contains '-R' -and $RcloneArgs[-1] -eq 'pikpak:PC-Mirror/_unconnected/zq9k2' -and $RcloneArgs -contains '**/.pikpak-sync.json' -and $RcloneArgs -contains '**/enc-.pikpak-encrypted.json'
            }
            Should -Invoke Invoke-Rclone -Times 0
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Kept|Docs' }
        }
        It 'deleteRemote refuses when an encrypted folder that is configured on this PC lives inside (read through its own crypt)' {
            $s = New-TestSetup -Private -Tree
            $id = New-FolderId
            $photos = $s.Photos
            Set-TestRaw $s { param($raw) $raw.PrivatePaths = @(@{ Path = $photos; Name = 'Photos'; Id = $id }) }
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected))
            # the top marker of the folder itself is not "inside"; the one below it is
            $script:lsfOut = @('enc-.pikpak-encrypted.json', 'inner/enc-.pikpak-encrypted.json')
            $script:cats["private,remote='pikpak:PC-Mirror/_unconnected/zq9k2/inner':.pikpak-encrypted.json"] = (New-MarkerJson $id 'encrypted')
            Mock Invoke-Rclone { throw 'purge must not run' }
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/zq9k2' }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be "'Kept' holds a folder that is still synced on this PC; stop that folder first."
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            Should -Invoke Invoke-Rclone -Times 0
        }
        It 'deleteRemote refuses when a configured folder lives inside by its place (ignoring case), even without a marker' {
            $s = New-TestSetup -Private -Tree
            $parentPlace = Get-PlainPlace -Path $s.Root
            # the found place is spelled in capitals; Photos' place is below it
            $seg = $parentPlace.Split('/')[1].ToUpperInvariant(); $drive = $parentPlace.Split('/')[0]
            $script:found = @((New-EncFound -Place $drive -Leaf 'Anc' -Raw $seg))
            Mock Invoke-Rclone { throw 'purge must not run' }
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = ($drive + "/" + $seg) }) $s.Path
            $r.error.code | Should -Be 'refused'
            Should -Invoke Invoke-Rclone -Times 0
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
        }
        It 'deleteRemote refuses when the listing below the folder fails, or a marker cannot be read, and purges nothing' {
            $s = New-TestSetup -Private -Tree
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected))
            Mock Invoke-Rclone { throw 'purge must not run' }
            $script:lsfCode = 1
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/zq9k2' }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'remote-failed'
            $script:lsfCode = 0
            $script:lsfOut = @('sub/.pikpak-sync.json')
            $script:cats['pikpak:PC-Mirror/_unconnected/zq9k2/sub/.pikpak-sync.json'] = 1
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/zq9k2' }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'remote-failed'
            Should -Invoke Invoke-Rclone -Times 0
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Kept' }
        }
        It 'deleteRemote purges as before when the markers inside belong to no configured folder' {
            $s = New-TestSetup -Private -Tree
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected))
            $script:lsfOut = @('sub/.pikpak-sync.json', 'inner/enc-.pikpak-encrypted.json')
            $script:cats['pikpak:PC-Mirror/_unconnected/zq9k2/sub/.pikpak-sync.json'] = (New-MarkerJson (New-FolderId) 'synced')
            $script:cats["private,remote='pikpak:PC-Mirror/_unconnected/zq9k2/inner':.pikpak-encrypted.json"] = (New-MarkerJson (New-FolderId) 'encrypted')
            Mock Invoke-Rclone { [pscustomobject]@{ ExitCode = 0; Bytes = 0; LogFile = $null; BudgetHit = $false } }
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/zq9k2' }) $s.Path
            $r.data.deleted | Should -BeTrue
            Should -Invoke Invoke-GuiRclone -Times 2 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            Should -Invoke Invoke-Rclone -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'purge' }
        }
        It 'a failed purge is remote-failed and says nothing of the folder name' {
            $s = New-TestSetup -Private -Tree
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected))
            Mock Invoke-Rclone { [pscustomobject]@{ ExitCode = 1; Bytes = 0; LogFile = $null; BudgetHit = $false } }
            $r = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/zq9k2' }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -Not -Match 'Kept'
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Kept' }
        }
        It 'download and deleteRemote in preview start and delete nothing' {
            $s = New-TestSetup -Private -Tree
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected))
            Mock Invoke-Rclone { throw 'purge must not run' }
            $empty = Join-Path $s.Root 'Empty'
            New-Item -ItemType Directory -Path $empty -Force | Out-Null
            $r = Invoke-Req (New-Req 'private.download' @{ rawPath = '_unconnected/zq9k2'; path = $empty } -Preview) $s.Path
            $r.ok | Should -BeTrue
            $r.data.started | Should -BeFalse
            $line = @($r.data.preview)[0]
            $line | Should -Match '^Would download the encrypted folder at PC-Mirror/_unconnected/zq9k2 to '
            $line | Should -Match 'Copy-EncryptedFolder\.ps1'
            $line | Should -Match ' -RawPath _unconnected/zq9k2 '
            $line | Should -Match '-Target'
            $line | Should -Not -Match 'Kept'
            $p = Invoke-Req (New-Req 'private.deleteRemote' @{ rawPath = '_unconnected/zq9k2' } -Preview) $s.Path
            $p.data.deleted | Should -BeFalse
            @($p.data.preview).Count | Should -BeGreaterThan 0
            @($p.data.preview)[0] | Should -Not -Match 'Kept'
            Should -Invoke Start-GuiDetached -Times 0
            Should -Invoke Invoke-Rclone -Times 0
            # preview checks nothing inside (no listing, no marker read)
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -or $RcloneArgs[0] -eq 'cat' }
        }
    }

    Context 'private.reconnect' {
        BeforeAll {
            function New-EncFound {
                # A Find-RemoteEncryptedFolders item (as in the Context above).
                param([string]$Place, [string]$Leaf, [string]$Raw, [string]$Id, [string]$Label, [switch]$Unconnected)
                if ([string]::IsNullOrEmpty($Raw)) { $Raw = 'enc-' + $Leaf }
                if ($Unconnected) { $first = @('_unconnected') } else { $first = @($Place.Split('/')) }
                $parts = @($first) + @($Leaf)
                $flags = ('0' * ($first.Count - 1)) + '1'
                @{
                    RawPath = ((@($first) + @($Raw)) -join '/'); Parts = [string[]]$parts; Flags = $flags; Leaf = $Leaf
                    Unconnected = [bool]$Unconnected; Id = $(if ($Id) { $Id } else { $null }); Label = $(if ($Label) { $Label } else { $null }); LastPath = $null
                }
            }
            function Get-TestEntryAt { param($S, [string]$Path) @(@((Get-RawMirrorConfig -Path $S.Path).PrivatePaths) | Where-Object { $_ -and $_.Path -eq $Path }) | Select-Object -First 1 }
        }
        BeforeEach {
            $s = New-TestSetup -Private -Tree
            $target = Join-Path $s.Root 'Target'
            New-Item -ItemType Directory -Path $target -Force | Out-Null
            $keptId = New-FolderId
            $newRaw = (Get-PlainPlace -Path $s.Root) + '/enc-Target'
            $script:found = @((New-EncFound -Leaf 'Kept' -Unconnected -Id $keptId -Label 'KeptLabel'))
            # PikPak places that exist (rclone lsf exit 0); every other one is free (exit 3)
            $script:there = @{ 'pikpak:PC-Mirror/_unconnected/enc-Kept' = 7 }
            $script:lsfCode = $null
            $script:moveCode = 0
            $script:sizeCode = 0
            $script:sizeAfterMove = $null
            $script:logLines = New-Object System.Collections.Generic.List[string]
            Mock Write-GuiLog { $script:logLines.Add([string]$Message) }
            Mock Write-MirrorLog { $script:logLines.Add([string]$Message) }
            Mock Find-RemoteEncryptedFolders { $script:found }
            Mock ConvertTo-EncryptedNames {
                $t = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
                foreach ($n in $Names) { $t[$n] = 'enc-' + $n }
                $t
            }
            # the listing below the folder before a move (Assert-GuiNothingSyncedInside) and the markers it finds
            $script:insideOut = @()
            $script:cats = @{}
            Mock Invoke-GuiRclone {
                if ($RcloneArgs[0] -eq 'listremotes') { return (New-RcloneResult -Output @('pikpak:', 'private:')) }
                if ($RcloneArgs[0] -eq 'lsf' -and $RcloneArgs -contains '-R') { return (New-RcloneResult -Output $script:insideOut) }
                if ($RcloneArgs[0] -eq 'cat') {
                    if (-not $script:cats.ContainsKey($RcloneArgs[1])) { return (New-RcloneResult -ExitCode 3) }
                    return (New-RcloneResult -Output @($script:cats[$RcloneArgs[1]]))
                }
                throw ('unexpected rclone call: ' + ($RcloneArgs -join ' '))
            }
            Mock Invoke-RcloneOutput {
                $a = $Arguments
                if ($a[0] -eq 'lsf') {
                    if ($null -ne $script:lsfCode) { return (New-RcloneResult -ExitCode $script:lsfCode) }
                    if ($script:there.ContainsKey($a[1])) { return (New-RcloneResult -Output @('a.bin')) }
                    return (New-RcloneResult -ExitCode 3)
                }
                if ($a[0] -eq 'size') {
                    if ($script:sizeCode -ne 0) { return (New-RcloneResult -ExitCode $script:sizeCode) }
                    if (-not $script:there.ContainsKey($a[1])) { return (New-RcloneResult -ExitCode 3) }
                    return (New-RcloneResult -Output @(('{"count":2,"bytes":' + $script:there[$a[1]] + '}')))
                }
                if ($a[0] -eq 'moveto') {
                    if ($script:moveCode -ne 0) { return (New-RcloneResult -ExitCode $script:moveCode) }
                    $b = $script:there[$a[1]]
                    if ($null -ne $script:sizeAfterMove) { $b = $script:sizeAfterMove }
                    $script:there.Remove($a[1])
                    $script:there[$a[2]] = $b
                    return (New-RcloneResult)
                }
                throw ('unexpected rclone call: ' + ($a -join ' '))
            }
        }
        It 'moves a folder from _unconnected to the place of the chosen PC folder, then saves the entry' {
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.moved | Should -BeTrue
            $r.data.pikpak | Should -BeExactly ('PC-Mirror/' + $newRaw)
            $r.data.encrypted | Should -BeTrue
            $r.data.saved | Should -BeTrue
            Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter {
                $Arguments[0] -eq 'moveto' -and $Arguments[1] -eq 'pikpak:PC-Mirror/_unconnected/enc-Kept' -and $Arguments[2] -eq ('pikpak:PC-Mirror/' + $newRaw) -and (($Arguments -join ' ') -match 'reconnect-encrypted')
            }
            # measured before and after the move
            Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'size' -and $Arguments[1] -eq 'pikpak:PC-Mirror/_unconnected/enc-Kept' }
            Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'size' -and $Arguments[1] -eq ('pikpak:PC-Mirror/' + $newRaw) }
            $e = Get-TestEntryAt $s $target
            $e.Id | Should -Be $keptId
            $e.Name | Should -Be 'KeptLabel'
            # what lives inside was checked before the move
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[-1] -eq 'pikpak:PC-Mirror/_unconnected/enc-Kept' }
        }
        It 'private.reconnect still refuses a folder connected to a stopped entry' {
            $photos = $s.Photos
            Set-TestRaw $s { param($raw) $raw.PrivatePaths = @(@{ Path = $photos; Name = 'Photos'; Stopped = $true }) }
            $photosRaw = (Get-PlainPlace -Path $s.Root) + '/enc-Photos'
            $script:found = @((New-EncFound -Place (Get-PlainPlace -Path $s.Root) -Leaf 'Photos'))
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = $photosRaw; path = $target }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be ("'Photos' is already connected to {0}." -f $s.Photos)
            Should -Invoke Invoke-RcloneOutput -Times 0 -ParameterFilter { $Arguments[0] -eq 'moveto' }
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
        }
        It 'refuses to move a folder that holds a folder configured on this PC: nothing moved, nothing saved' {
            $docsId = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $docsId }
            $script:insideOut = @('sub/.pikpak-sync.json')
            $script:cats['pikpak:PC-Mirror/_unconnected/enc-Kept/sub/.pikpak-sync.json'] = (New-MarkerJson $docsId 'synced')
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly "'KeptLabel' holds a folder that is still synced on this PC; stop that folder first."
            Should -Invoke Invoke-RcloneOutput -Times 0 -ParameterFilter { $Arguments[0] -eq 'moveto' -or $Arguments[0] -eq 'size' }
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
        }
        It 'a failed save after the move keeps its code and says the folder was already moved' {
            Mock Save-GuiConfig { throw (New-GuiException 'config-invalid' 'The settings could not be saved.') } -ParameterFilter { -not $Ctx.Preview }
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.error.code | Should -Be 'config-invalid'
            $r.error.message | Should -BeExactly ('The settings could not be saved. The folder was already moved in PikPak to PC-Mirror/' + $newRaw + '; Reconnect again to finish.')
            Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'moveto' }
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
        }
        It 'a failed save after the move with no error code still says the folder was already moved, and stays internal' {
            Mock Save-GuiConfig { throw 'disk exploded' } -ParameterFilter { -not $Ctx.Preview }
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'internal'
            $r.error.message | Should -BeExactly ('Something went wrong in PikPak Sync. Details are in the log. The folder was already moved in PikPak to PC-Mirror/' + $newRaw + '; Reconnect again to finish.')
            Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'moveto' }
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
        }
        It 'names the entry after the folder when its marker gives no label, and gives it a new ID when it has none' {
            $script:found = @((New-EncFound -Leaf 'Kept' -Unconnected))
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.data.moved | Should -BeTrue
            $e = Get-TestEntryAt $s $target
            $e.Name | Should -Be 'Kept'
            Test-FolderId ([string]$e.Id) | Should -BeTrue
        }
        It 'does not move a folder that already sits at the place of the chosen PC folder' {
            $place = Get-PlainPlace -Path $s.Root
            # the drive spelled in lower case in PikPak is the same place
            $lower = $place.Substring(0, 1).ToLowerInvariant() + $place.Substring(1)
            $script:found = @((New-EncFound -Place $lower -Leaf 'Target' -Id $keptId))
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = ($lower + '/enc-Target'); path = $target }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.moved | Should -BeFalse
            $r.data.pikpak | Should -BeExactly ('PC-Mirror/' + $newRaw)
            Should -Invoke Invoke-RcloneOutput -Times 0 -ParameterFilter { $Arguments[0] -eq 'moveto' -or $Arguments[0] -eq 'lsf' }
            (Get-TestEntryAt $s $target).Id | Should -Be $keptId
        }
        It 'refuses when PikPak already has a folder at the new place: nothing moved, nothing saved' {
            $script:there[('pikpak:PC-Mirror/' + $newRaw)] = 1
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly ('PikPak already has a folder where this folder would go (PC-Mirror/' + $newRaw + '). Nothing was changed.')
            Should -Invoke Invoke-RcloneOutput -Times 0 -ParameterFilter { $Arguments[0] -eq 'moveto' }
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
        }
        It 'a failed or unverified move is remote-failed and saves nothing' {
            $prefix = "The folder couldn't be moved to its place in PikPak, so it wasn't reconnected: "
            # rclone moveto fails
            $script:moveCode = 1
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message.StartsWith($prefix) | Should -BeTrue
            $r.error.message | Should -Match 'rclone exit code 1'
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
            # moved, but the size at the new place does not match
            $script:moveCode = 0
            $script:sizeAfterMove = 6
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message.StartsWith($prefix) | Should -BeTrue
            $r.error.message | Should -Match 'size does not match'
            $r.error.message | Should -Match ([regex]::Escape(' The folder now sits at PC-Mirror/' + $newRaw + ' in PikPak; check it there before you try again.'))
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
            # the size cannot be read at all
            $script:there = @{ 'pikpak:PC-Mirror/_unconnected/enc-Kept' = 7 }
            $script:sizeAfterMove = $null
            $script:sizeCode = 1
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message.StartsWith($prefix) | Should -BeTrue
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
            # no move was tried without a size to check it by (the two moves are the two cases above)
            Should -Invoke Invoke-RcloneOutput -Times 2 -Exactly -ParameterFilter { $Arguments[0] -eq 'moveto' }
            # the new place cannot be checked
            $script:sizeCode = 0
            $script:lsfCode = 1
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
        }
        It 'a refusal of the add (path already set up, label taken) comes before any move' {
            # the chosen folder is already an encrypted folder
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $s.Photos }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match 'already an encrypted folder'
            # the label is the name of another encrypted folder
            $script:found = @((New-EncFound -Leaf 'Kept' -Unconnected -Id $keptId -Label 'Photos'))
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match "The name 'Photos' is already used"
            # inside a synced folder (refused as today without 'reviewed')
            $inDocs = Join-Path $s.Docs 'Sub'
            $script:found = @((New-EncFound -Leaf 'Kept' -Unconnected -Id $keptId -Label 'KeptLabel'))
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $inDocs }) $s.Path
            $r.error.code | Should -Be 'refused'
            # a folder that is not there
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = (Join-Path $s.Root 'Nope') }) $s.Path
            $r.error.code | Should -Be 'not-found'
            Should -Invoke Invoke-RcloneOutput -Times 0
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
        }
        It 'refuses a connected folder, a raw path no longer in PikPak, a bad raw path, and the old layout' {
            $place = Get-PlainPlace -Path $s.Root
            $script:found = @((New-EncFound -Place $place -Leaf 'Photos'), (New-EncFound -Leaf 'Kept' -Unconnected -Id $keptId))
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = ($place + '/enc-Photos'); path = $target }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly ("'Photos' is already connected to {0}." -f $s.Photos)
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/gone'; path = $target }) $s.Path
            $r.error.code | Should -Be 'not-found'
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/ENC-KEPT'; path = $target }) $s.Path
            $r.error.code | Should -Be 'not-found'
            foreach ($bad in @('', '../x', 'a\b', '/x', 'x//y', ' x', '..')) {
                (Invoke-Req (New-Req 'private.reconnect' @{ rawPath = $bad; path = $target }) $s.Path).error.code | Should -Be 'bad-request'
            }
            (Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = 'relative\x' }) $s.Path).error.code | Should -Be 'bad-request'
            Mock Test-SyncRunning { $true }
            (Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path).error.code | Should -Be 'locked'
            Mock Test-SyncRunning { $false }
            $old = New-TestSetup -Private
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $old.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Match 'old layout'
            Should -Invoke Invoke-RcloneOutput -Times 0
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
        }
        It 'in preview moves and saves nothing and says what it would move' {
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target } -Preview) $s.Path
            $r.ok | Should -BeTrue
            $r.data.moved | Should -BeFalse
            $lines = @($r.data.preview)
            $lines | Should -Contain ('Would move the encrypted folder in PikPak from PC-Mirror/_unconnected/enc-Kept to PC-Mirror/' + $newRaw + ' (server-side; nothing is uploaded).')
            Should -Invoke Invoke-RcloneOutput -Times 0 -ParameterFilter { $Arguments[0] -eq 'moveto' -or $Arguments[0] -eq 'size' }
            # preview checks nothing inside (no listing below the folder)
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
        }
        It 'in preview with the folder already at its place says what it would save and moves nothing' {
            $place = Get-PlainPlace -Path $s.Root
            $script:found = @((New-EncFound -Place $place -Leaf 'Target' -Id $keptId -Label 'KeptLabel'))
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = ($place + '/enc-Target'); path = $target } -Preview) $s.Path
            $r.ok | Should -BeTrue
            $r.data.moved | Should -BeFalse
            $r.data.pikpak | Should -BeExactly ('PC-Mirror/' + $newRaw)
            $lines = @($r.data.preview)
            ($lines -join ' ') | Should -Match ([regex]::Escape("as 'KeptLabel'"))
            ($lines -join ' ') | Should -Not -Match 'Would move'
            Should -Invoke Invoke-RcloneOutput -Times 0
            Get-TestEntryAt $s $target | Should -BeNullOrEmpty
        }
        It 'no log line names the decrypted folder or its label' {
            # scrambled names as rclone's are: hex digits never spell a folder name
            Mock ConvertTo-EncryptedNames {
                $t = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
                foreach ($n in $Names) { $t[$n] = 'x' + (-join @([Text.Encoding]::UTF8.GetBytes($n) | ForEach-Object { $_.ToString('x2') })) }
                $t
            }
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k2' -Unconnected -Id $keptId -Label 'KeptLabel'))
            $script:there = @{ 'pikpak:PC-Mirror/_unconnected/zq9k2' = 7 }
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/zq9k2'; path = $target }) $s.Path
            $r.data.moved | Should -BeTrue
            # a failed move too
            $other = Join-Path $s.Root 'Other2'
            New-Item -ItemType Directory -Path $other -Force | Out-Null
            $script:found = @((New-EncFound -Leaf 'Kept' -Raw 'zq9k3' -Unconnected -Label 'KeptLabel2'))
            $script:there = @{ 'pikpak:PC-Mirror/_unconnected/zq9k3' = 7 }
            $script:moveCode = 1
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/zq9k3'; path = $other }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -Not -Match 'Kept'
            # the new place's encrypted name cannot be had: the message of the lookup names the folder, so it is not kept
            $script:moveCode = 0
            Mock ConvertTo-EncryptedNames {
                if (@($Names) -contains 'Other2') { throw "crypt-names-failed: no encrypted name returned for 'Other2'" }
                $t = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
                foreach ($n in $Names) { $t[$n] = 'x' + (-join @([Text.Encoding]::UTF8.GetBytes($n) | ForEach-Object { $_.ToString('x2') })) }
                $t
            }
            $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/zq9k3'; path = $other }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -Not -Match 'Other2|Kept'
            $script:logLines.Count | Should -BeGreaterThan 0
            @($script:logLines | Where-Object { $_ -match 'Kept|Other2' }).Count | Should -Be 0
            @($script:logLines | Where-Object { $_ -match 'zq9k2' }).Count | Should -BeGreaterThan 0
            $logs = @(Get-ChildItem -LiteralPath $s.StateDir -Recurse -File -Filter '*reconnect-encrypted*')
            $logs.Count | Should -BeGreaterThan 0
            foreach ($f in $logs) { [IO.File]::ReadAllText($f.FullName) | Should -Not -Match 'Kept' }
        }
    }
}

Describe 'Invoke-GuiRequest: final-review fixes' {
    BeforeAll {
        function Set-TestRaw {
            param($S, [scriptblock]$Change)
            $raw = Get-RawMirrorConfig -Path $S.Path
            & $Change $raw
            [IO.File]::WriteAllText($S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        }
        function Write-TestMarker {
            param([string]$Path, [string]$Id, [string]$Kind = 'pair', [string]$Name = 'X', [string]$RemotePath = 'pikpak:PC-Mirror/T/X')
            New-Item -ItemType Directory -Path $Path -Force | Out-Null
            $null = Write-FolderMarker -Folder @{ Kind = $Kind; Name = $Name; Local = $Path; RemotePath = $RemotePath; Id = $Id } -Now $script:Now -Force
        }
        function New-MarkerJson {
            param([string]$Id, [string]$Kind = 'synced')
            '{"app":"pikpak-mirror","version":1,"id":"' + $Id + '","kind":"' + $Kind + '","name":"X"}'
        }
        function Get-TestPair { param($S, [string]$Name) @(@((Get-RawMirrorConfig -Path $S.Path).Pairs) | Where-Object { $_ -and $_.Name -eq $Name })[0] }
        function Get-TestPriv { param($S, [string]$Name) @(@((Get-RawMirrorConfig -Path $S.Path).PrivatePaths) | Where-Object { $_ -and $_.Name -eq $Name })[0] }
        function Get-DerivedRemote { param([string]$Path) (New-MirrorPair -Path $Path -Config @{ Pairs = @() }).Remote }
        function Set-TestState { param($S, [scriptblock]$Change) $st = Get-MirrorState -StateDir $S.StateDir; & $Change $st; Save-MirrorState -StateDir $S.StateDir -State $st }
    }
    BeforeEach {
        Mock Invoke-GuiRclone { throw 'rclone must not run in unit tests' }
        Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
        Mock Invoke-RcloneOutput { throw 'rclone must not run in unit tests' }
        Mock Invoke-Rclone { throw 'rclone must not run in unit tests' }
        Mock Test-RcloneInstalled { $true }
        Mock Test-SyncRunning { $false }
        Mock Start-GuiDetached { throw 'process start in unit test' }
        Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready'; NextRun = $null } }
    }

    Context 'I1a: Reconnect takes the PikPak ID' {
        It 'identify rule 3 returns the id of the ID file at the PikPak place, or null' {
            $s = New-TestSetup
            $x = New-FolderId
            $place = 'pikpak:PC-Mirror/' + (Get-DerivedRemote $s.Pics)
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('a.txt') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @((New-MarkerJson $x)) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq ($place + '/.pikpak-sync.json') }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.data.case | Should -Be 'reconnect'
            $r.data.pikpak.matches | Should -BeFalse
            $r.data.pikpak.id | Should -Be $x
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.data.case | Should -Be 'reconnect'
            $r.data.pikpak.id | Should -BeNullOrEmpty
        }
        It 'identify rule 3 for an encrypted folder reads private:<name>/.pikpak-encrypted.json' {
            $s = New-TestSetup
            $x = New-FolderId
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('pics/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @((New-MarkerJson $x 'encrypted')) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:pics/.pikpak-encrypted.json' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $true }) $s.Path
            $r.data.pikpak.id | Should -Be $x
        }
        It 'identify rule 2 (matches) returns the same id' {
            $s = New-TestSetup
            $id = New-FolderId
            Write-TestMarker -Path $s.Pics -Id $id -Name 'OldPics' -RemotePath 'pikpak:PC-Mirror/Old/Pics'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @((New-MarkerJson $id)) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            $r = Invoke-Req (New-Req 'folders.identify' @{ path = $s.Pics; encrypted = $false }) $s.Path
            $r.data.pikpak.matches | Should -BeTrue
            $r.data.pikpak.id | Should -Be $id
        }
        It 'add with id: a PC ID file with an unused other id is overwritten with that id' {
            $s = New-TestSetup
            $x = New-FolderId
            $mine = New-FolderId
            Write-TestMarker -Path $s.Pics -Id $mine -Name 'Pics'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; id = $x; remote = 'Old/Pics' } -Preview) $s.Path
            $r.ok | Should -BeTrue
            ($r.data.preview -join ' ') | Should -Match 'ID file'
            (Read-FolderMarker -Path $s.Pics).Id | Should -Be $mine
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; id = $x; remote = 'Old/Pics' }) $s.Path
            $r.ok | Should -BeTrue
            [string](Get-TestPair $s 'Pics').Id | Should -Be $x
            $m = Read-FolderMarker -Path $s.Pics
            $m.Id | Should -Be $x
            $m.PikPak | Should -Be 'pikpak:PC-Mirror/Old/Pics'
        }
        It 'add with id: a PC ID file whose id another entry uses is still refused' {
            $s = New-TestSetup
            $docsId = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $docsId }
            Write-TestMarker -Path $s.Pics -Id $docsId -Name 'Docs'
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $s.Pics; id = (New-FolderId) }) $s.Path
            $r.error.code | Should -Be 'refused'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            (Read-FolderMarker -Path $s.Pics).Id | Should -Be $docsId
        }
    }

    Context 'I1b: Use this folder anyway clears a PikPak-side mismatch once' {
        It 'adopt sets AcceptRemoteId in the folder state; preview does not' {
            $s = New-TestSetup -Private
            $id = New-FolderId; $pid2 = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id; @($raw.PrivatePaths)[0]['Id'] = $pid2 }
            $null = Invoke-Req (New-Req 'folders.adopt' @{ name = 'Docs'; private = $false } -Preview) $s.Path
            (Get-MirrorState -StateDir $s.StateDir).Pairs.ContainsKey('Docs') | Should -BeFalse
            Mock Start-GuiDetached { }
            Set-TestState $s { param($st) $st.Pairs['Docs'] = @{ Seeded = $true; LastExit = 0 } }
            $r = Invoke-Req (New-Req 'folders.adopt' @{ name = 'Docs'; private = $false }) $s.Path
            $r.ok | Should -BeTrue
            $st = Get-MirrorState -StateDir $s.StateDir
            $st.Pairs['Docs']['AcceptRemoteId'] | Should -BeTrue
            $st.Pairs['Docs']['Seeded'] | Should -BeTrue
            $r = Invoke-Req (New-Req 'folders.adopt' @{ name = 'Photos'; private = $true }) $s.Path
            $r.ok | Should -BeTrue
            (Get-MirrorState -StateDir $s.StateDir).Pairs['private:Photos']['AcceptRemoteId'] | Should -BeTrue
        }
        It 'M4: adopt of a folder nested in a same-kind folder sets the flag on the region root the run reads' {
            $s = New-TestSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'
            New-Item -ItemType Directory -Path $sub -Force | Out-Null
            Set-TestRaw $s {
                param($raw)
                @($raw.Pairs)[0].Id = (New-FolderId)
                $raw.Pairs = @(@($raw.Pairs) + @(@{ Name = 'Sub'; Local = $sub; Remote = (Get-PlainPlace -Path $sub); Priority = 2; Id = (New-FolderId) }))
            }
            Mock Start-GuiDetached { }
            $r = Invoke-Req (New-Req 'folders.adopt' @{ name = 'Sub'; private = $false }) $s.Path
            $r.ok | Should -BeTrue
            $st = Get-MirrorState -StateDir $s.StateDir
            $st.Pairs['Docs']['AcceptRemoteId'] | Should -BeTrue
            ($null -eq $st.Pairs['Sub'] -or -not $st.Pairs['Sub'].ContainsKey('AcceptRemoteId')) | Should -BeTrue
            # a region root itself keeps its own key
            Set-TestState $s { param($x) $x.Pairs.Clear() }
            $r = Invoke-Req (New-Req 'folders.adopt' @{ name = 'Docs'; private = $false }) $s.Path
            $r.ok | Should -BeTrue
            (Get-MirrorState -StateDir $s.StateDir).Pairs['Docs']['AcceptRemoteId'] | Should -BeTrue
        }

        It 'adopt refuses (and writes nothing) when the sync lock is held' {
            $s = New-TestSetup
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Id'] = $id }
            $other = New-FolderId
            Write-TestMarker -Path $s.Docs -Id $other -Name 'Someone'
            $h = Enter-MirrorLock -StateDir $s.StateDir
            try { $r = Invoke-Req (New-Req 'folders.adopt' @{ name = 'Docs'; private = $false }) $s.Path }
            finally { Exit-MirrorLock -Handle $h }
            $r.error.code | Should -Be 'locked'
            (Read-FolderMarker -Path $s.Docs).Id | Should -Be $other
        }
    }

    Context 'I1c and I4: folders.ensureIds reads PikPak and writes encrypted ID files' {
        It 'adopts the id of the ID file at the PikPak place when it is valid and unused' {
            $s = New-TestSetup -Tree
            $x = New-FolderId
            $script:docsMarker = 'pikpak:PC-Mirror/' + (Get-PlainPlace -Path $s.Docs) + '/.pikpak-sync.json'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @((New-MarkerJson $x)) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq $script:docsMarker }
            $r = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
            $r.data.assigned | Should -Be 1
            [string](Get-TestPair $s 'Docs').Id | Should -Be $x
        }
        It 'a failed PikPak read leaves that entry without an id (later), the others get one' {
            $s = New-TestSetup -Private -Tree
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('dial tcp') } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -like 'pikpak:*' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -like 'private,*' }
            $r = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
            $r.ok | Should -BeTrue
            $r.data.assigned | Should -Be 1
            $r.data.later | Should -BeTrue
            (Get-TestPair $s 'Docs').ContainsKey('Id') | Should -BeFalse
            (Test-FolderId ([string](Get-TestPriv $s 'Photos').Id)) | Should -BeTrue
        }
        It 'writes the encrypted ID file of an encrypted folder that has none, not after it was lost' {
            $s = New-TestSetup -Private -Tree
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            $null = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
            $m = Read-FolderMarker -Path $s.Photos
            $m.Id | Should -Be ([string](Get-TestPriv $s 'Photos').Id)
            $m.FileKind | Should -Be 'private'
            Read-FolderMarker -Path $s.Docs | Should -BeNullOrEmpty
            # a lost ID file (the run wrote it before) is left for the run to report
            $f = $m.File
            [IO.File]::SetAttributes($f, [IO.FileAttributes]::Normal); [IO.File]::Delete($f)
            Set-TestState $s { param($st) $st.Pairs['private:Photos'] = @{ MarkerWritten = $true } }
            $null = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
            Read-FolderMarker -Path $s.Photos | Should -BeNullOrEmpty
        }
        It 'in preview reads nothing in PikPak and writes no ID file' {
            $s = New-TestSetup -Private -Tree
            $r = Invoke-Req (New-Req 'folders.ensureIds' @{} -Preview) $s.Path
            $r.ok | Should -BeTrue
            Read-FolderMarker -Path $s.Photos | Should -BeNullOrEmpty
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
        }
        It 'Amendment B: on an old-layout config ensureIds makes no PikPak call: a valid PC ID file is used, the rest stay later, no encrypted ID file is written' {
            $s = New-TestSetup -Private
            $x = New-FolderId
            $f = @(Get-SyncFolders -Config (Get-MirrorConfig -Path $s.Path) | Where-Object { $_.Kind -eq 'pair' })[0]
            $f.Id = $x
            $null = Write-FolderMarker -Folder $f -Now $script:Now
            $script:rcloneCalls = New-Object System.Collections.Generic.List[string]
            Mock Invoke-GuiRclone { $script:rcloneCalls.Add(($RcloneArgs -join ' ')); New-RcloneResult -ExitCode 3 }
            Mock Invoke-Rclone { $script:rcloneCalls.Add(($Arguments -join ' ')); New-RcloneResult -ExitCode 3 }
            Mock Invoke-RcloneOutput { $script:rcloneCalls.Add(($Arguments -join ' ')); New-RcloneResult -ExitCode 3 }
            $r = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
            $r.ok | Should -BeTrue
            $script:rcloneCalls.Count | Should -Be 0
            $r.data.assigned | Should -Be 1
            $r.data.later | Should -BeTrue
            [string](Get-TestPair $s 'Docs').Id | Should -Be $x
            (Get-TestPriv $s 'Photos').ContainsKey('Id') | Should -BeFalse
            Read-FolderMarker -Path $s.Photos | Should -BeNullOrEmpty
        }
        It 'Amendment B: on an old-layout config an entry with a taken PC id still gets a new id (no PikPak read needed)' {
            $s = New-TestSetup
            $id = New-FolderId
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.Pairs = @(@{ Name = 'Docs'; Local = $s.Docs; Remote = 'T/Docs'; Priority = 1 }, @{ Name = 'Pics'; Local = $s.Pics; Remote = 'T/Pics'; Priority = 2; Id = $id })
            [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            $f = @(Get-SyncFolders -Config (Get-MirrorConfig -Path $s.Path) | Where-Object { $_.Name -eq 'Docs' })[0]
            $f.Id = $id
            $null = Write-FolderMarker -Folder $f -Now $script:Now
            $r = Invoke-Req (New-Req 'folders.ensureIds') $s.Path
            $r.data.assigned | Should -Be 1
            (Test-FolderId ([string](Get-TestPair $s 'Docs').Id)) | Should -BeTrue
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
        }
        It 'folders.pause writes the encrypted ID file of an encrypted folder with an Id' {
            $s = New-TestSetup -Private
            $id = New-FolderId
            Set-TestRaw $s { param($raw) @($raw.PrivatePaths)[0]['Id'] = $id; @($raw.Pairs)[0]['Id'] = (New-FolderId) }
            $r = Invoke-Req (New-Req 'folders.pause' @{ name = 'Photos'; private = $true }) $s.Path
            $r.ok | Should -BeTrue
            $m = Read-FolderMarker -Path $s.Photos
            $m.Id | Should -Be $id
            $m.FileKind | Should -Be 'private'
            $null = Invoke-Req (New-Req 'folders.pause' @{ name = 'Docs'; private = $false }) $s.Path
            Read-FolderMarker -Path $s.Docs | Should -BeNullOrEmpty
        }
    }

    Context 'I2: the Settings add' {
        It 'targeted add of a reviewed encrypted child targets it under a synced parent' {
            $s = New-TestSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'
            (Invoke-Req (New-Req 'folders.add' @{ path = $sub; encrypted = $true }) $s.Path).error.code | Should -Be 'refused'
            $r = Invoke-Req (New-Req 'folders.add' @{ path = $sub; encrypted = $true; reviewed = $true }) $s.Path
            $r.ok | Should -BeTrue
            (Get-TestPriv $s 'Sub').Path | Should -Be $sub
            $r.data.syncTargets -join ',' | Should -Be 'private:Sub'
        }
    }

    Context 'I3: download target' {
        It 'refuses a target inside a synced folder, allows one inside an encrypted folder there' {
            $s = New-TestSetup -Tree
            $enc = Join-Path $s.Docs 'Enc'
            New-Item -ItemType Directory -Path $enc -Force | Out-Null
            Set-TestRaw $s { param($raw) $raw.PrivatePaths = @(@{ Path = $enc; Name = 'Enc' }) }
            Mock Write-GuiLog { }
            Mock ConvertTo-EncryptedNames {
                $t = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
                foreach ($n in $Names) { $t[$n] = 'enc-' + $n }
                $t
            }
            Mock Find-RemoteEncryptedFolders {
                @(@{ RawPath = '_unconnected/old1'; Parts = [string[]]@('_unconnected', 'Old'); Flags = '1'; Leaf = 'Old'; Unconnected = $true; Id = $null; Label = $null; LastPath = $null })
            }
            $r = Invoke-Req (New-Req 'private.download' @{ rawPath = '_unconnected/old1'; path = (Join-Path $s.Docs 'Back') }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be 'This folder is inside the synced folder Docs, so the download would be uploaded readable. Choose a folder outside your synced folders.'
            Mock Start-GuiDetached { }
            $r = Invoke-Req (New-Req 'private.download' @{ rawPath = '_unconnected/old1'; path = (Join-Path $enc 'Back') }) $s.Path
            $r.data.started | Should -BeTrue
        }
    }

    Context 'I5: free place search' {
        It 'a place inside another pair''s PikPak folder is taken; after 50 tries it is refused' {
            $s = New-TestSetup
            $derived = Get-DerivedRemote $s.Docs
            $parent = $derived.Substring(0, $derived.LastIndexOf('/'))
            Set-TestRaw $s { param($raw) @($raw.Pairs)[0]['Remote'] = $parent }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Docs'; private = $false }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be 'No free place for this folder was found in PikPak.'
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
        }
        It 'a place that holds another pair''s PikPak folder is taken' {
            $s = New-TestSetup
            $derived = Get-DerivedRemote $s.Docs
            Set-TestRaw $s { param($raw) $raw.Pairs = @(@($raw.Pairs) + @(@{ Name = 'Pics'; Local = $s.Pics; Remote = ($derived + '/Inner'); Priority = 2 })) }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            $r = Invoke-Req (New-Req 'folders.newId' @{ name = 'Docs'; private = $false }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.remote | Should -Be ($derived + ' (2)')
        }
    }

    Context 'I6: Locate with move when the settings cannot be saved' {
        BeforeEach {
            $script:s6 = New-TestSetup
            $g = New-FolderId
            $gone = Join-Path $script:s6.Root 'Gone'
            Set-TestRaw $script:s6 { param($raw) $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Gone'; Local = $gone; Remote = 'T/Gone'; Priority = 2; Id = $g }) }
            Write-TestMarker -Path $script:s6.Pics -Id $g -Name 'Gone'
            $script:newPlace = 'pikpak:PC-Mirror/' + (Get-DerivedRemote $script:s6.Pics)
            $script:oldPlace = 'pikpak:PC-Mirror/' + (Get-PlainPlace -Path $gone)   # the place follows the old path
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Mock Save-GuiConfig { throw (New-GuiException 'config-invalid' 'disk full') }
        }
        It 'moves the folder back in PikPak and reports the save error' {
            Mock Invoke-GuiRclone { New-RcloneResult } -ParameterFilter { $RcloneArgs[0] -eq 'moveto' }
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $script:s6.Pics; movePikpak = $true }) $script:s6.Path
            $r.ok | Should -BeFalse
            $r.error.message | Should -Match 'disk full'
            $np = $script:newPlace; $op = $script:oldPlace
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'moveto' -and $RcloneArgs[1] -eq $op -and $RcloneArgs[2] -eq $np }
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'moveto' -and $RcloneArgs[1] -eq $np -and $RcloneArgs[2] -eq $op }
        }
        It 'says plainly where the folder is when moving it back fails too' {
            $script:moves = 0
            Mock Invoke-GuiRclone { $script:moves++; if ($script:moves -eq 1) { New-RcloneResult } else { New-RcloneResult -ExitCode 1 -Errors @('boom') } } -ParameterFilter { $RcloneArgs[0] -eq 'moveto' }
            $r = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $script:s6.Pics; movePikpak = $true }) $script:s6.Path
            $r.ok | Should -BeFalse
            $r.error.message | Should -Be ("The folder was moved in PikPak to {0}, but the settings couldn't be saved: disk full. Run Locate again and untick the move box." -f $script:newPlace)
        }
    }

    Context 'A stale AcceptRemoteId is cleared' {
        BeforeAll {
            function Get-TestFlag { param($S, [string]$Key) $e = (Get-MirrorState -StateDir $S.StateDir).Pairs[$Key]; if ($null -eq $e) { return $null }; $e['AcceptRemoteId'] }
        }
        It 'folders.newId clears the flag of the folder' {
            $s = New-TestSetup
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Set-TestState $s { param($st) $st.Pairs['Docs'] = @{ Seeded = $true; AcceptRemoteId = $true } }
            (Invoke-Req (New-Req 'folders.newId' @{ name = 'Docs'; private = $false }) $s.Path).ok | Should -BeTrue
            Get-TestFlag $s 'Docs' | Should -BeNullOrEmpty
            (Get-MirrorState -StateDir $s.StateDir).Pairs['Docs']['Seeded'] | Should -BeTrue
        }
        It 'folders.newId of an encrypted folder clears the old and the new key' {
            $s = New-TestSetup -Private
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('_holding/', 'Photos/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' }
            Set-TestState $s { param($st) $st.Pairs['private:Photos'] = @{ AcceptRemoteId = $true }; $st.Pairs['private:Photos (2)'] = @{ AcceptRemoteId = $true } }
            (Invoke-Req (New-Req 'folders.newId' @{ name = 'Photos'; private = $true }) $s.Path).data.name | Should -Be 'Photos (2)'
            Get-TestFlag $s 'private:Photos' | Should -BeNullOrEmpty
            Get-TestFlag $s 'private:Photos (2)' | Should -BeNullOrEmpty
        }
        It 'folders.locate clears the flag; preview keeps it' {
            $s = New-TestSetup
            $g = New-FolderId
            $gone = Join-Path $s.Root 'Gone'
            Set-TestRaw $s { param($raw) $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Gone'; Local = $gone; Remote = 'T/Gone'; Priority = 2; Id = $g }) }
            Write-TestMarker -Path $s.Pics -Id $g -Name 'Gone'
            Set-TestState $s { param($st) $st.Pairs['Gone'] = @{ AcceptRemoteId = $true } }
            $null = Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics } -Preview) $s.Path
            Get-TestFlag $s 'Gone' | Should -BeTrue
            (Invoke-Req (New-Req 'folders.locate' @{ name = 'Gone'; private = $false; path = $s.Pics }) $s.Path).ok | Should -BeTrue
            Get-TestFlag $s 'Gone' | Should -BeNullOrEmpty
        }
        It 'folders.forget clears the flag of the removed entry only' {
            $s = New-TestSetup -Private
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.Pairs = @(@($raw.Pairs) + @(@{ Name = 'Pics'; Local = $s.Pics; Remote = 'T/Pics'; Priority = 2 }))
            @($raw.Pairs)[0].Stopped = $true
            @($raw.PrivatePaths)[0].Stopped = $true
            [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            Set-TestState $s { param($st) $st.Pairs['Docs'] = @{ AcceptRemoteId = $true }; $st.Pairs['Pics'] = @{ AcceptRemoteId = $true }; $st.Pairs['private:Photos'] = @{ AcceptRemoteId = $true } }
            (Invoke-Req (New-Req 'folders.forget' @{ name = 'Docs'; private = $false }) $s.Path).ok | Should -BeTrue
            Get-TestFlag $s 'Docs' | Should -BeNullOrEmpty
            Get-TestFlag $s 'Pics' | Should -BeTrue
            (Invoke-Req (New-Req 'folders.forget' @{ name = 'Photos'; private = $true }) $s.Path).ok | Should -BeTrue
            Get-TestFlag $s 'private:Photos' | Should -BeNullOrEmpty
            Get-TestFlag $s 'Pics' | Should -BeTrue
        }
    }
}

Describe 'Invoke-GuiRequest: backup' {
    BeforeEach {
        Mock Invoke-GuiRclone { throw 'rclone must not run in unit tests' }
        Mock Invoke-RcloneOutput { throw 'rclone must not run in unit tests' }
        Mock Test-RcloneInstalled { $true }
        Mock Test-SyncRunning { $false }
        Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready'; NextRun = $null } }
        Mock Get-GuiAboutInfo { @{ UsedBytes = $null; TotalBytes = $null; Email = $null; CheckedAt = $null; Error = 'network' } }
    }

    It 'backup.push in preview uploads nothing' {
        $s = New-TestSetup -Private
        $r = Invoke-Req (New-Req 'backup.push' -Preview) $s.Path
        $r.ok | Should -BeTrue
        $r.data.uploaded | Should -BeFalse
        (@($r.data.preview) -join ' ') | Should -Be 'Would upload your folder list to PikPak (pikpak:PC-Mirror/.pikpak-sync-backup.json).'
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
        Test-Path -LiteralPath (Join-Path $s.StateDir 'backup.json') | Should -BeFalse
    }

    It 'backup.push uploads the folder list and reports it' {
        $s = New-TestSetup
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @() } }
        $r = Invoke-Req (New-Req 'backup.push') $s.Path
        $r.ok | Should -BeTrue
        $r.data.uploaded | Should -BeTrue
        $r.data.skipped | Should -BeFalse
        $r.data.error | Should -BeNullOrEmpty
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly
        $again = Invoke-Req (New-Req 'backup.push') $s.Path
        $again.data.skipped | Should -BeTrue
        Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly
    }

    It 'backup.push reports a failed upload as data, not as an error envelope' {
        $s = New-TestSetup
        Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = @() } }
        $r = Invoke-Req (New-Req 'backup.push') $s.Path
        $r.ok | Should -BeTrue
        $r.data.uploaded | Should -BeFalse
        $r.data.error | Should -Not -BeNullOrEmpty
    }

    It 'backup.push needs a config' {
        $r = Invoke-Req (New-Req 'backup.push') (Join-Path $TestDrive 'none\mirror.config.psd1')
        $r.error.code | Should -Be 'config-missing'
    }

    It 'status reports no backup problem by default' {
        $s = New-TestSetup
        $r = Invoke-Req (New-Req 'status') $s.Path
        $r.data.backup.failingSince | Should -BeNullOrEmpty
        $r.data.backup.stale | Should -BeFalse
    }

    It 'status reports a stale backup after StaleRunDays' {
        $s = New-TestSetup
        Save-BackupStatus -StateDir $s.StateDir -Status @{ Hash = ''; LastSuccess = $null; FailingSince = $script:Now.AddDays(-5).ToString('yyyy-MM-dd"T"HH:mm:ss'); EncryptedUploaded = $false }
        $r = Invoke-Req (New-Req 'status') $s.Path
        $r.data.backup.failingSince | Should -Be $script:Now.AddDays(-5).ToString('yyyy-MM-dd"T"HH:mm:ss')
        $r.data.backup.stale | Should -BeTrue
    }

    It 'status does not call a recent failure stale' {
        $s = New-TestSetup
        Save-BackupStatus -StateDir $s.StateDir -Status @{ Hash = ''; LastSuccess = $null; FailingSince = $script:Now.AddDays(-1).ToString('yyyy-MM-dd"T"HH:mm:ss'); EncryptedUploaded = $false }
        $r = Invoke-Req (New-Req 'status') $s.Path
        $r.data.backup.failingSince | Should -Not -BeNullOrEmpty
        $r.data.backup.stale | Should -BeFalse
    }
}

Describe 'Invoke-GuiRequest: using an existing recovery key' {
    BeforeEach {
        $script:KeyRemotes = @('pikpak:')
        $script:KeyDirs = @('Photos/', '_holding/')
        $script:KeyFiles = ''
        $script:RawEntries = @('x1/', 'x2/')
        $script:DecEntries = @('Photos/')
        $script:Marker = '{"app":"pikpak-mirror","version":1,"id":"11111111-2222-3333-4444-555555555555","kind":"encrypted","name":"Photos","pikpak":"private:Photos","lastPath":"D:\\Old\\Photos","updated":"2026-11-01"}'
        Mock Invoke-GuiRclone { throw ('unexpected rclone call: ' + ($RcloneArgs -join ' ')) }
        Mock Invoke-GuiRclone { New-RcloneResult -Output $script:KeyRemotes } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
        Mock Invoke-GuiRclone { New-RcloneResult -Output $script:KeyDirs } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' -and $RcloneArgs[2] -eq '--dirs-only' }
        Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:.pikpak-sync-encrypted.json' }
        Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -like 'private:*/.pikpak-encrypted.json' }
        Mock Invoke-GuiRclone { New-RcloneResult -Output @($script:Marker) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:Photos/.pikpak-encrypted.json' }
        Mock Invoke-RcloneCaptured { throw ('unexpected rclone call: ' + ($RcloneArgs -join ' ')) }
        Mock Invoke-RcloneCaptured { New-RcloneResult -Output $script:RawEntries } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' }
        Mock Invoke-RcloneCaptured { New-RcloneResult -Output $script:DecEntries } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' }
        Mock Test-RcloneInstalled { $true }
        Mock Test-SyncRunning { $false }
        Mock New-MirrorPrivateRemote { [pscustomobject]@{ Name = 'private'; Done = $true; Skipped = $false; Message = 'created'; Warning = ''; Output = @() } }
        Mock Find-RemoteEncryptedFolders { }
        $script:NoCfg = Join-Path $TestDrive 'none\mirror.config.psd1'
    }

    Context 'setup.usekey' {
        It 'setup.usekey accepts a 30-character key in any case with spaces' {
            $key = New-RecoveryKey
            $typed = ($key.ToLowerInvariant() -replace '(.{5})(?=.)', '$1 ')
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = $typed }) $script:NoCfg
            $r.ok | Should -BeTrue
            Should -Invoke New-MirrorPrivateRemote -Times 1 -Exactly -ParameterFilter { $Name -eq 'private' -and $BaseRemote -eq 'pikpak' -and $Password -ceq $key -and $Salt -eq '' -and $Mode -eq 'Existing' }
            $r.data.usedExisting | Should -BeFalse
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match $key
        }

        It 'setup.usekey rejects text that is not a recovery key' {
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = 'not a key' }) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'bad-request'
            $r.error.message | Should -Be "That isn't a recovery key. It has 30 letters and numbers."
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
        }

        It 'setup.usekey passes password and salt as typed' {
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = '  My Old pass-word  '; salt = '  salt/value 9 ' }) $script:NoCfg
            $r.ok | Should -BeTrue
            Should -Invoke New-MirrorPrivateRemote -Times 1 -Exactly -ParameterFilter { $Password -ceq 'My Old pass-word' -and $Salt -ceq 'salt/value 9' -and $Mode -eq 'Existing' }
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match 'My Old pass-word'
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match 'salt/value 9'
        }

        It 'refuses a salt with a double quote or a trailing backslash without calling rclone' {
            foreach ($bad in @('sa"lt', ('salt' + [char]92))) {
                $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = 'goodpassword'; salt = $bad }) $script:NoCfg
                $r.ok | Should -BeFalse
                $r.error.code | Should -Be 'bad-request'
                $r.error.message | Should -Be (Get-UnsafePasswordMessage)
            }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = ('pass' + [char]92); salt = 'goodsalt' }) $script:NoCfg
            $r.error.code | Should -Be 'bad-request'
            $r.error.message | Should -Be (Get-UnsafePasswordMessage)
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly
            Should -Invoke Invoke-RcloneCaptured -Times 0 -Exactly
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
        }

        It 'setup.usekey needs both a password and a salt when a salt is given' {
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = '   '; salt = 'salt1' }) $script:NoCfg
            $r.error.code | Should -Be 'bad-request'
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly
        }

        It 'maps a key that decrypts nothing to bad-key and never echoes the key' {
            $key = New-RecoveryKey
            $salt = 'SaltSaltSalt99'
            Mock New-MirrorPrivateRemote { throw ("pikpak:PC-Private has data but none of it decrypts: the password or salt is wrong. $($Password) $($Salt)") }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = $key }) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'bad-key'
            $r.error.message | Should -Be "That key doesn't open your encrypted folders. Check it and try again."
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match $key
            $r2 = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = 'PlainPassword12'; salt = $salt }) $script:NoCfg
            $r2.error.code | Should -Be 'bad-key'
            ($r2 | ConvertTo-Json -Depth 8) | Should -Not -Match 'PlainPassword12'
            ($r2 | ConvertTo-Json -Depth 8) | Should -Not -Match $salt
        }

        It 'removes the remote it just made and says remote-failed when the key could not be checked' {
            $script:Deleted = $null
            Mock New-MirrorPrivateRemote { [pscustomobject]@{ Name = 'private'; Done = $true; Skipped = $false; Message = 'created'; Warning = "could not verify remote 'private' against existing data; check it with: rclone lsf private:"; Output = @() } }
            Mock Invoke-RcloneCaptured { $script:Deleted = @($RcloneArgs); New-RcloneResult } -ParameterFilter { $RcloneArgs[0] -eq 'config' -and $RcloneArgs[1] -eq 'delete' }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -Be "PikPak couldn't be checked, so the key wasn't kept. Try again."
            ($script:Deleted -join ' ') | Should -Be 'config delete private'
            Should -Invoke Invoke-RcloneCaptured -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'config' -and $RcloneArgs[1] -eq 'delete' -and $RcloneArgs[2] -eq 'private' }
        }

        It 'private.usekey removes the remote it just made when the key could not be checked' {
            $s = New-TestSetup -Private
            Mock New-MirrorPrivateRemote { [pscustomobject]@{ Name = 'private'; Done = $true; Skipped = $false; Message = 'created'; Warning = 'could not verify'; Output = @() } }
            Mock Invoke-RcloneCaptured { New-RcloneResult } -ParameterFilter { $RcloneArgs[0] -eq 'config' -and $RcloneArgs[1] -eq 'delete' }
            $r = Invoke-Req (New-Req 'private.usekey' @{ recoveryKey = (New-RecoveryKey) }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            Should -Invoke Invoke-RcloneCaptured -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'config' -and $RcloneArgs[1] -eq 'delete' -and $RcloneArgs[2] -eq 'private' }
        }

        It 'maps a failure other than "nothing decrypts" to remote-failed and keeps the key out of the message and log' {
            $key = New-RecoveryKey
            $script:Logged = New-Object System.Collections.Generic.List[string]
            Mock Write-GuiLog { $script:Logged.Add([string]$Message) }
            Mock New-MirrorPrivateRemote { throw ("creating remote 'private' failed (exit 1); it was removed, try again. $($Password)") }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = $key }) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'remote-failed'
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match $key
            $script:Logged.Count | Should -BeGreaterThan 0
            ($script:Logged -join ' ') | Should -Match 'creating remote'
            ($script:Logged -join ' ') | Should -Not -Match $key
            $salt = 'SaltSaltSalt99'
            $script:Logged.Clear()
            $r2 = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = 'PlainPassword12'; salt = $salt }) $script:NoCfg
            $r2.error.code | Should -Be 'remote-failed'
            ($r2 | ConvertTo-Json -Depth 8) | Should -Not -Match 'PlainPassword12'
            ($script:Logged -join ' ') | Should -Not -Match 'PlainPassword12'
            ($script:Logged -join ' ') | Should -Not -Match $salt
        }

        It 'says try again, not "different key", when the existing remote cannot be listed after its folders' {
            $script:KeyRemotes = @('pikpak:', 'private:')
            $script:KeyDirs = @()
            Mock Invoke-RcloneCaptured { New-RcloneResult -ExitCode 1 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -Not -Match 'rclone config'
            Get-GuiExistingKeyState -Ctx @{ Config = $null; Args = @{} } | Should -Be 'unchecked'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
        }

        It 'setup.usekey refuses when PC-Private is empty' {
            $script:RawEntries = @()
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
        }

        It 'setup.usekey says so when PC-Private cannot be checked' {
            Mock Invoke-RcloneCaptured { New-RcloneResult -ExitCode 1 } -ParameterFilter { $RcloneArgs[1] -eq 'pikpak:PC-Private' }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.error.code | Should -Be 'remote-failed'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
        }

        It 'setup.usekey in preview calls nothing and writes nothing' {
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) } -Preview) $script:NoCfg
            $r.ok | Should -BeTrue
            @($r.data.preview).Count | Should -BeGreaterThan 0
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly
            Should -Invoke Invoke-RcloneCaptured -Times 0 -Exactly
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
        }

        It 'setup.usekey uses an existing private remote that opens the data and never deletes it' {
            $script:KeyRemotes = @('pikpak:', 'private:')
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.usedExisting | Should -BeTrue
            @($r.data.folders)[0].name | Should -Be 'Photos'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            Should -Invoke Invoke-RcloneCaptured -Times 0 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'config' }
        }

        It 'setup.usekey refuses when an existing private remote does not open the data' {
            $script:KeyRemotes = @('pikpak:', 'private:')
            $script:KeyDirs = @()
            $script:DecEntries = @()
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be "This PC already has a different recovery key in rclone (remote 'private'). Remove it with rclone config, then try again."
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            Should -Invoke Invoke-RcloneCaptured -Times 0 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'config' }
        }
        It 'setup.usekey says try again when an existing private remote cannot be listed' {
            $script:KeyRemotes = @('pikpak:', 'private:')
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 -Errors @('connection reset') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' -and $RcloneArgs[2] -eq '--dirs-only' }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -Match 'try again'
            $r.error.message | Should -Not -Match 'different recovery key'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
        }

        It 'setup.usekey with no key uses an existing private remote that opens the data' {
            $script:KeyRemotes = @('pikpak:', 'private:')
            $r = Invoke-Req (New-Req 'setup.usekey' @{}) $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.usedExisting | Should -BeTrue
            @($r.data.folders)[0].name | Should -Be 'Photos'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            Should -Invoke Invoke-RcloneCaptured -Times 0 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'config' }
        }

        It 'setup.usekey with no key and no private remote asks for the key' {
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = ''; salt = '' }) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'bad-request'
            $r.error.message | Should -Be 'Type your recovery key.'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
            Should -Invoke Invoke-RcloneCaptured -Times 0 -Exactly
        }

        It 'setup.usekey with no key and a private remote that opens nothing asks for the key' {
            $script:KeyRemotes = @('pikpak:', 'private:')
            $script:KeyDirs = @()
            $script:DecEntries = @()
            $r = Invoke-Req (New-Req 'setup.usekey' @{}) $script:NoCfg
            $r.error.code | Should -Be 'bad-request'
            $r.error.message | Should -Be 'Type your recovery key.'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
        }

        It 'private.usekey still needs a key' {
            $r = Invoke-Req (New-Req 'private.usekey' @{}) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.message | Should -Not -Be 'Type your recovery key.'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
        }
    }

    Context 'setup.usekey: encrypted folders at tree places' {
        BeforeEach {
            $script:EncFound = @(
                @{ RawPath = 'D/Parent/enc-Locked'; Parts = [string[]]@('D', 'Parent', 'Locked'); Flags = '01'; Leaf = 'Locked'; Unconnected = $false
                    Id = '22222222-2222-4333-8444-555555555555'; Label = 'L1'; LastPath = 'D:\Parent\Locked' }
                @{ RawPath = '_unconnected/enc-Kept'; Parts = [string[]]@('_unconnected', 'Kept'); Flags = '1'; Leaf = 'Kept'; Unconnected = $true
                    Id = $null; Label = $null; LastPath = $null }
            )
            Mock Find-RemoteEncryptedFolders { $script:EncFound }
            $script:KeyDirs = @('OldOne/')
        }

        It 'without a usable encrypted backup it lists the encrypted folders at tree places, then those left in PC-Private, never _unconnected' {
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeTrue
            $d = $r.data
            $d.source | Should -Be 'idfiles'
            @($d.folders.name) | Should -Be @('L1', 'OldOne')
            $d.folders[0].place | Should -BeExactly 'pikpak:PC-Mirror/D/Parent/enc-Locked'
            $d.folders[0].id | Should -Be '22222222-2222-4333-8444-555555555555'
            $d.folders[0].lastPath | Should -Be 'D:\Parent\Locked'
            $d.folders[0].paused | Should -BeFalse
            $d.folders[0].entry | Should -BeNullOrEmpty
            $d.folders[0].resolved | Should -Not -BeNullOrEmpty
            $d.folders[1].place | Should -BeExactly 'private:OldOne'
            Should -Invoke Find-RemoteEncryptedFolders -Times 1 -Exactly -ParameterFilter {
                $Config.Remote -ceq 'pikpak' -and $Config.MirrorRoot -ceq 'PC-Mirror' -and $Config.PrivateRemote -ceq 'private' -and $null -eq $Config.StateDir
            }
        }

        It 'a found folder without a marker label is named by its decrypted leaf' {
            $script:EncFound = @(@{ RawPath = 'E/enc-Photos'; Parts = [string[]]@('E', 'Photos'); Flags = '1'; Leaf = 'Photos'; Unconnected = $false; Id = $null; Label = $null; LastPath = $null })
            $script:KeyDirs = @()
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            @($r.data.folders.name) | Should -Be @('Photos')
            $r.data.folders[0].place | Should -BeExactly 'pikpak:PC-Mirror/E/enc-Photos'
            $r.data.folders[0].resolved.DriveMissing | Should -BeTrue
        }

        It 'with an encrypted backup each row gets the tree place of the folder with its ID, else private:<Name>; a failed search only loses the places' {
            $raw = @{ Pairs = @(); PrivatePaths = @(@{ Path = 'D:\Parent\Locked'; Name = 'Locked'; Id = '22222222-2222-4333-8444-555555555555'.ToUpperInvariant() }, @{ Path = 'E:\Tax'; Name = 'Tax' }) }
            $docs = ConvertTo-BackupDocuments -RawConfig $raw -Now ([datetime]'2026-11-01T10:00:00') -PcName 'OLD-PC'
            $script:KeyFiles = $docs.Encrypted
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($script:KeyFiles -split "`n") } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:.pikpak-sync-encrypted.json' }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.source | Should -Be 'backup'
            @($r.data.folders.name) | Should -Be @('Locked', 'Tax')
            $r.data.folders[0].place | Should -BeExactly 'pikpak:PC-Mirror/D/Parent/enc-Locked'
            $r.data.folders[1].place | Should -BeExactly 'private:Tax'

            $script:Logged = New-Object System.Collections.Generic.List[string]
            Mock Write-GuiLog { $script:Logged.Add([string]$Message) }
            Mock Find-RemoteEncryptedFolders { throw 'encrypted-search-failed: rclone lsf exit code 1 for pikpak:PC-Mirror' }
            $r2 = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r2.ok | Should -BeTrue
            $r2.data.source | Should -Be 'backup'
            @($r2.data.folders.place) | Should -Be @('private:Locked', 'private:Tax')
            ($script:Logged -join ' ') | Should -Match 'encrypted-search-failed'
            ($script:Logged -join ' ') | Should -Not -Match 'Locked'
        }

        It 'a PC-Private folder whose Id a tree row already has is listed once' {
            $script:Marker = '{"app":"pikpak-mirror","version":1,"id":"22222222-2222-4333-8444-555555555555","kind":"encrypted","name":"OldOne","pikpak":"private:OldOne","lastPath":"D:\\Parent\\Locked","updated":"2026-11-01"}'
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($script:Marker) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:OldOne/.pikpak-encrypted.json' }
            $script:KeyDirs = @('OldOne/', 'Other/')
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeTrue
            @($r.data.folders.name) | Should -Be @('L1', 'Other')
            @($r.data.folders.place) | Should -Be @('pikpak:PC-Mirror/D/Parent/enc-Locked', 'private:Other')
        }

        It 'private.usekey does not search the tree, so a search that would fail cannot fail the accepted key' {
            $s = New-TestSetup -Private
            Mock Find-RemoteEncryptedFolders { throw 'encrypted-search-failed: rclone lsf exit code 1 for pikpak:PC-Mirror' }
            $r = Invoke-Req (New-Req 'private.usekey' @{ recoveryKey = (New-RecoveryKey) }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.source | Should -Be 'idfiles'
            # Settings throws the list away: with no backup nothing of PikPak is listed or read (not even PC-Private)
            @($r.data.folders).Count | Should -Be 0
            Should -Invoke Find-RemoteEncryptedFolders -Times 0 -Exactly
            Should -Invoke New-MirrorPrivateRemote -Times 1 -Exactly
        }

        It 'a failed search without a backup is remote-failed' {
            Mock Find-RemoteEncryptedFolders { throw 'encrypted-search-failed: rclone lsf exit code 1 for pikpak:PC-Mirror' }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -BeExactly "Your encrypted folders in PikPak couldn't be listed. Try again."
        }
    }

    Context 'the folders found' {
        It 'lists encrypted folders from the companion file when present' {
            $raw = @{ Pairs = @(); PrivatePaths = @(@{ Path = 'D:\Secret'; Name = 'Secret'; Id = '99999999-2222-3333-4444-555555555555'; Paused = $true }, @{ Path = 'E:\Tax'; Name = 'Tax' }) }
            $docs = ConvertTo-BackupDocuments -RawConfig $raw -Now ([datetime]'2026-11-01T10:00:00') -PcName 'OLD-PC'
            $script:KeyFiles = $docs.Encrypted
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($script:KeyFiles -split "`n") } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:.pikpak-sync-encrypted.json' }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.source | Should -Be 'backup'
            $f = @($r.data.folders)
            $f.Count | Should -Be 2
            $f[0].name | Should -Be 'Secret'
            $f[0].id | Should -Be '99999999-2222-3333-4444-555555555555'
            $f[0].lastPath | Should -Be 'D:\Secret'
            $f[0].paused | Should -BeTrue
            $f[0].entry.Path | Should -Be 'D:\Secret'
            $f[1].name | Should -Be 'Tax'
            $f[1].paused | Should -BeFalse
            $f[1].id | Should -BeNullOrEmpty
        }

        It 'falls back to the ID files when the companion file is missing' {
            $script:KeyDirs = @('Photos/', '_holding/', 'Videos/')
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.source | Should -Be 'idfiles'
            $f = @($r.data.folders)
            (@($f | ForEach-Object { $_.name }) -join ',') | Should -Be 'Photos,Videos'
            $f[0].id | Should -Be '11111111-2222-3333-4444-555555555555'
            $f[0].lastPath | Should -Be 'D:\Old\Photos'
            $f[0].paused | Should -BeFalse
            $f[0].entry | Should -BeNullOrEmpty
            $f[1].id | Should -BeNullOrEmpty
            $f[1].lastPath | Should -BeNullOrEmpty
        }

        It 'says where each encrypted folder goes on this PC' {
            $script:KeyDirs = @('Photos/', 'Videos/')
            Mock Resolve-RestorePath { @{ Path = 'X:\New\Photos'; Moved = $true; DriveMissing = $false } }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $f = @($r.data.folders)
            $f[0].resolved.Path | Should -Be 'X:\New\Photos'
            $f[0].resolved.DriveMissing | Should -BeFalse
            Should -Invoke Resolve-RestorePath -Times 1 -Exactly -ParameterFilter { $Path -eq 'D:\Old\Photos' }
            # No ID file: no last path, so a place must be chosen.
            $f[1].resolved.Path | Should -BeNullOrEmpty
            $f[1].resolved.DriveMissing | Should -BeTrue
        }

        It 'falls back to the ID files when the companion file is not a backup' {
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('this is not json') } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:.pikpak-sync-encrypted.json' }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.data.source | Should -Be 'idfiles'
            @($r.data.folders).Count | Should -Be 1
        }

        It 'falls back to the ID files when the companion file lists no encrypted folder' {
            $docs = ConvertTo-BackupDocuments -RawConfig @{ Pairs = @(); PrivatePaths = @() } -Now ([datetime]'2026-11-01T10:00:00') -PcName 'OLD-PC'
            $script:KeyFiles = $docs.Encrypted
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($script:KeyFiles -split "`n") } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:.pikpak-sync-encrypted.json' }
            $r = Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.source | Should -Be 'idfiles'
            (@(@($r.data.folders) | ForEach-Object { $_.name }) -join ',') | Should -Be 'Photos'
        }

        It 'a folder list that cannot be listed is remote-failed' {
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' -and $RcloneArgs[2] -eq '--dirs-only' }
            $r =Invoke-Req (New-Req 'setup.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.error.code | Should -Be 'remote-failed'
        }
    }

    Context 'private.usekey and private.keyState' {
        It 'private.usekey refuses when a private remote exists' {
            $s = New-TestSetup -Private
            $script:KeyRemotes = @('pikpak:', 'private:')
            $r = Invoke-Req (New-Req 'private.usekey' @{ recoveryKey = (New-RecoveryKey) }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'config' }
            Should -Invoke Invoke-RcloneCaptured -Times 0 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'config' }
        }

        It 'private.usekey creates the remote and lists the folders when there is none' {
            $s = New-TestSetup -Private
            $key = New-RecoveryKey
            $r = Invoke-Req (New-Req 'private.usekey' @{ recoveryKey = $key }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.source | Should -Be 'idfiles'
            Should -Invoke New-MirrorPrivateRemote -Times 1 -Exactly -ParameterFilter { $Name -eq 'private' -and $BaseRemote -eq 'pikpak' -and $Password -ceq $key -and $Mode -eq 'Existing' }
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match $key
        }

        It 'private.usekey needs a config and refuses while a sync runs' {
            $r = Invoke-Req (New-Req 'private.usekey' @{ recoveryKey = (New-RecoveryKey) }) $script:NoCfg
            $r.error.code | Should -Be 'config-missing'
            $s = New-TestSetup
            Mock Test-SyncRunning { $true }
            $r2 = Invoke-Req (New-Req 'private.usekey' @{ recoveryKey = (New-RecoveryKey) }) $s.Path
            $r2.error.code | Should -Be 'locked'
        }

        It 'private.usekey in preview writes nothing' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'private.usekey' @{ recoveryKey = (New-RecoveryKey) } -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview).Count | Should -BeGreaterThan 0
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
        }

        It 'private.keyState counts PikPak entries only when there is no key' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'private.keyState') $s.Path
            $r.data.hasKey | Should -BeFalse
            $r.data.encryptedData | Should -BeTrue
            Should -Invoke Invoke-RcloneCaptured -Times 1 -Exactly
            $script:KeyRemotes = @('pikpak:', 'private:')
            $r2 = Invoke-Req (New-Req 'private.keyState') $s.Path
            $r2.data.hasKey | Should -BeTrue
            Should -Invoke Invoke-RcloneCaptured -Times 1 -Exactly
            $script:KeyRemotes = @('pikpak:')
            $script:RawEntries = @()
            (Invoke-Req (New-Req 'private.keyState') $s.Path).data.encryptedData | Should -BeFalse
        }

        It 'Test-GuiExistingKeyOpens is false without a private remote, true when the data opens' {
            Test-GuiExistingKeyOpens -Ctx @{ Config = $null } | Should -BeFalse
            $script:KeyRemotes = @('pikpak:', 'private:')
            Test-GuiExistingKeyOpens -Ctx @{ Config = $null } | Should -BeTrue
            $script:KeyDirs = @()
            $script:DecEntries = @()
            Test-GuiExistingKeyOpens -Ctx @{ Config = $null } | Should -BeFalse
        }

        It 'Test-GuiExistingKeyOpens accepts a key that only opens files or the holding folder' {
            $script:KeyRemotes = @('pikpak:', 'private:')
            $script:KeyDirs = @('_holding/')
            $script:DecEntries = @('.pikpak-sync-encrypted.json')
            Test-GuiExistingKeyOpens -Ctx @{ Config = $null } | Should -BeTrue
        }
    }

    Context 'private.restore' {
        BeforeEach {
            $script:GidV = '22222222-aaaa-4bbb-8ccc-000000000001'
            $script:GidT = '22222222-aaaa-4bbb-8ccc-000000000002'
            $script:KeyRemotes = @('pikpak:', 'private:')
            $script:S = New-TestSetup
            # Docs holds an encrypted folder (Vault) and was paused for the missing key; Pics was paused by the
            # owner; Other was paused for the key but nothing restored will sit inside it.
            $raw = Get-RawMirrorConfig -Path $script:S.Path
            $raw.Pairs = @(
                @{ Name = 'Docs'; Local = $script:S.Docs; Remote = 'T/Docs'; Priority = 1; Paused = $true; PausedForKey = $true }
                @{ Name = 'Pics'; Local = $script:S.Pics; Remote = 'T/Pics'; Priority = 2; Paused = $true }
                @{ Name = 'Other'; Local = $script:S.Other; Remote = 'T/Other'; Priority = 3; Paused = $true; PausedForKey = $true }
            )
            [IO.File]::WriteAllText($script:S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            $script:Vault = Join-Path $script:S.Docs 'Vault'
        }

        It 'private.restore adds entries and resumes pairs paused for the key' {
            $e = @(@{ Path = $script:Vault; Name = 'Vault'; Id = $script:GidV }, @{ Path = (Join-Path $script:S.Root 'Taxes'); Name = 'Taxes'; Id = $script:GidT; Paused = $true })
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = $e }) $script:S.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            (@($r.data.added) -join ',') | Should -Be 'Vault,Taxes'
            (@($r.data.resumed) -join ',') | Should -Be 'Docs'
            $raw = Get-RawMirrorConfig -Path $script:S.Path
            $priv = @($raw.PrivatePaths)
            $priv.Count | Should -Be 2
            $priv[0].Name | Should -Be 'Vault'
            $priv[0].Id | Should -Be $script:GidV
            $priv[0].Path | Should -Be $script:Vault
            $priv[1].Name | Should -Be 'Taxes'
            $priv[1].Id | Should -Be $script:GidT
            $priv[1].Paused | Should -BeTrue
            $docs = @($raw.Pairs) | Where-Object { $_.Name -eq 'Docs' }
            $docs.ContainsKey('Paused') | Should -BeFalse
            $docs.ContainsKey('PausedForKey') | Should -BeFalse
            # The encrypted folders are confirmed, so the next sync does not stop on them.
            $state = Get-MirrorState -StateDir $script:S.StateDir
            $state.PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config (Get-MirrorConfig -Path $script:S.Path))
        }

        It 'a restored entry keeps Stopped = $true and drops a Stopped that is not a bool' {
            $e = @(@{ Path = $script:Vault; Name = 'Vault'; Id = $script:GidV; Stopped = $true },
                   @{ Path = (Join-Path $script:S.Root 'Taxes'); Name = 'Taxes'; Id = $script:GidT; Stopped = 'yes'; Paused = 'no' })
            $got = Get-GuiRestoreEntries -Ctx @{ Args = @{ entries = $e } }
            $got.Count | Should -Be 2
            $got[0].Stopped | Should -BeTrue
            $got[1].ContainsKey('Stopped') | Should -BeFalse
            $got[1].ContainsKey('Paused') | Should -BeFalse
        }

        It 'private.restore adds the synced folders inside a restored folder, moved with it, and not twice' {
            $elsewhere = Join-Path $script:S.Root 'Moved\Vault'
            $hp = @{ Name = 'Inner'; Local = (Join-Path $script:Vault 'Inner'); Remote = 'D/Docs/Vault/Inner'; Priority = 2; Id = '33333333-aaaa-4bbb-8ccc-000000000009' }
            $stray = @{ Name = 'Stray'; Local = (Join-Path $script:S.Root 'Elsewhere\Stray'); Remote = 'D/Elsewhere/Stray'; Priority = 3 }
            $e = @(@{ Path = $elsewhere; FromPath = $script:Vault; Name = 'Vault'; Id = $script:GidV })
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = $e; encryptedPairs = @($hp, $stray) }) $script:S.Path
            $r.ok | Should -BeTrue
            (@($r.data.addedPairs) -join ',') | Should -Be 'Inner'
            $raw = Get-RawMirrorConfig -Path $script:S.Path
            $inner = @($raw.Pairs) | Where-Object { $_.Name -eq 'Inner' }
            $inner.Local | Should -Be (Join-Path $elsewhere 'Inner')
            $inner.Id | Should -Be $hp.Id
            $inner.ContainsKey('holdsEncrypted') | Should -BeFalse
            (@($raw.Pairs) | Where-Object { $_.Name -eq 'Stray' }) | Should -BeNullOrEmpty
            @($raw.PrivatePaths)[0].ContainsKey('FromPath') | Should -BeFalse
            @($raw.PrivatePaths)[0].Path | Should -Be $elsewhere
            # a second restore of the same folder adds nothing again
            $again = Invoke-Req (New-Req 'private.restore' @{ entries = $e; encryptedPairs = @($hp) }) $script:S.Path
            $again.ok | Should -BeTrue
            @((Get-RawMirrorConfig -Path $script:S.Path).Pairs | Where-Object { $_.Name -eq 'Inner' }).Count | Should -Be 1
        }

        It 'restore of encrypted folders adds a hidden pair whose name is taken under a new name, and reports a same-path one' {
            $sameId = '33333333-aaaa-4bbb-8ccc-000000000007'
            $taken = Join-Path $script:Vault 'Taken'
            $dupPath = Join-Path $script:Vault 'Same'
            $dupId = Join-Path $script:Vault 'SameId'
            $raw = Get-RawMirrorConfig -Path $script:S.Path
            $raw.Pairs = @($raw.Pairs) + @(
                @{ Name = 'Existing'; Local = $dupPath; Remote = 'T/Existing'; Priority = 3 }
                @{ Name = 'Known'; Local = (Join-Path $script:S.Root 'Known'); Remote = 'T/Known'; Priority = 3; Id = $sameId })
            [IO.File]::WriteAllText($script:S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            $hidden = @(
                @{ Name = 'Docs'; Local = $taken; Remote = 'D/Docs/Vault/Taken'; Priority = 2; Id = '33333333-aaaa-4bbb-8ccc-000000000008' }   # name 'Docs' is a pair already
                @{ Name = 'Fresh'; Local = $dupPath; Remote = 'D/Docs/Vault/Same'; Priority = 2 }                                              # the place of 'Existing'
                @{ Name = 'Other2'; Local = $dupId; Remote = 'D/Docs/Vault/SameId'; Priority = 2; Id = $sameId })                              # the Id of 'Known'
            $e = @(@{ Path = $script:Vault; Name = 'Vault'; Id = $script:GidV })
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = $e; encryptedPairs = $hidden }) $script:S.Path
            $r.ok | Should -BeTrue
            (@($r.data.addedPairs) -join ',') | Should -Be 'Docs (2)'
            (@($r.data.skipped) | Sort-Object) | Should -Be @('Fresh', 'Other2')
            $pairs = @((Get-RawMirrorConfig -Path $script:S.Path).Pairs)
            @($pairs | Where-Object { $_.Name -eq 'Docs' }).Count | Should -Be 1
            @($pairs | Where-Object { $_.Name -eq 'Docs' })[0].Local | Should -Be $script:S.Docs
            @($pairs | Where-Object { $_.Name -eq 'Docs (2)' })[0].Local | Should -Be $taken
            @($pairs | Where-Object { $_.Name -eq 'Fresh' }).Count | Should -Be 0
            @($pairs | Where-Object { $_.Name -eq 'Other2' }).Count | Should -Be 0
        }

        It 'private.restore leaves pairs the owner paused alone' {
            $e = @(@{ Path = $script:Vault; Name = 'Vault'; Id = $script:GidV })
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = $e }) $script:S.Path
            $r.ok | Should -BeTrue
            $pairs = @((Get-RawMirrorConfig -Path $script:S.Path).Pairs)
            $pics = $pairs | Where-Object { $_.Name -eq 'Pics' }
            $pics.Paused | Should -BeTrue
            $pics.ContainsKey('PausedForKey') | Should -BeFalse
            @($r.data.resumed) -contains 'Pics' | Should -BeFalse
        }

        It 'private.restore keeps a pair paused when no encrypted folder of it was restored' {
            $e = @(@{ Path = $script:Vault; Name = 'Vault'; Id = $script:GidV })
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = $e }) $script:S.Path
            $other = @((Get-RawMirrorConfig -Path $script:S.Path).Pairs) | Where-Object { $_.Name -eq 'Other' }
            $other.Paused | Should -BeTrue
            $other.PausedForKey | Should -BeTrue
            (@($r.data.stillPaused) -join ',') | Should -Be 'Other'
        }

        It 'private.restore refuses while a sync runs' {
            Mock Test-SyncRunning { $true }
            $before = [IO.File]::ReadAllText($script:S.Path)
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = $script:Vault; Name = 'Vault' }) }) $script:S.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'locked'
            [IO.File]::ReadAllText($script:S.Path) | Should -BeExactly $before
        }

        It 'private.restore needs a config' {
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = $script:Vault; Name = 'Vault' }) }) $script:NoCfg
            $r.error.code | Should -Be 'config-missing'
        }

        It 'private.restore skips names and places that are already configured' {
            $s2 = New-TestSetup -Private
            $e = @(
                @{ Path = (Join-Path $s2.Root 'Elsewhere'); Name = 'photos'; Id = $script:GidT }
                @{ Path = $s2.Photos; Name = 'Renamed'; Id = $script:GidV }
                @{ Path = (Join-Path $s2.Root 'Taxes'); Name = 'Taxes'; Id = '22222222-aaaa-4bbb-8ccc-000000000003' }
            )
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = $e }) $s2.Path
            $r.ok | Should -BeTrue
            (@($r.data.added) -join ',') | Should -Be 'Taxes'
            (@($r.data.skipped) -join ',') | Should -Be 'photos,Renamed'
            $priv = @((Get-RawMirrorConfig -Path $s2.Path).PrivatePaths)
            (@($priv | ForEach-Object { $_.Name }) -join ',') | Should -Be 'Photos,Taxes'
        }

        It 'private.restore refuses without this PC''s recovery key' {
            $script:KeyRemotes = @('pikpak:')
            $before = [IO.File]::ReadAllText($script:S.Path)
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = $script:Vault; Name = 'Vault' }) }) $script:S.Path
            $r.error.code | Should -Be 'refused'
            [IO.File]::ReadAllText($script:S.Path) | Should -BeExactly $before
        }

        It 'private.restore refuses a folder that is a synced folder or has no name or is not on a drive' {
            $before = [IO.File]::ReadAllText($script:S.Path)
            (Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = $script:S.Pics; Name = 'Pics2' }) }) $script:S.Path).error.code | Should -Be 'refused'
            (Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = $script:Vault; Name = '' }) }) $script:S.Path).error.code | Should -Be 'bad-request'
            (Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = 'Vault'; Name = 'Vault' }) }) $script:S.Path).error.code | Should -Be 'bad-request'
            (Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = $script:Vault; Name = 'Vault'; Id = 'not-an-id' }) }) $script:S.Path).error.code | Should -Be 'bad-request'
            [IO.File]::ReadAllText($script:S.Path) | Should -BeExactly $before
        }

        It 'private.restore with no entries resumes a pair whose encrypted folder is already configured' {
            $raw = Get-RawMirrorConfig -Path $script:S.Path
            $raw.PrivatePaths = @(@{ Path = $script:Vault; Name = 'Vault'; Id = $script:GidV })
            [IO.File]::WriteAllText($script:S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = @() }) $script:S.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            @($r.data.added).Count | Should -Be 0
            (@($r.data.resumed) -join ',') | Should -Be 'Docs'
            (@($r.data.stillPaused) -join ',') | Should -Be 'Other'
            $pairs = @((Get-RawMirrorConfig -Path $script:S.Path).Pairs)
            $docs = $pairs | Where-Object { $_.Name -eq 'Docs' }
            $docs.ContainsKey('Paused') | Should -BeFalse
            $docs.ContainsKey('PausedForKey') | Should -BeFalse
            (@($pairs | Where-Object { $_.Name -eq 'Other' })[0]).PausedForKey | Should -BeTrue
            @((Get-RawMirrorConfig -Path $script:S.Path).PrivatePaths).Count | Should -Be 1
        }

        It 'private.restore with no entries and nothing to resume changes nothing' {
            $raw = Get-RawMirrorConfig -Path $script:S.Path
            foreach ($p in @($raw.Pairs)) { $p.Remove('PausedForKey') }
            [IO.File]::WriteAllText($script:S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            $before = [IO.File]::ReadAllText($script:S.Path)
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = @() }) $script:S.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeFalse
            [IO.File]::ReadAllText($script:S.Path) | Should -BeExactly $before
            Test-Path -LiteralPath ($script:S.Path + '.bak') | Should -BeFalse
        }

        It 'private.restore drops a stale PausedForKey and does not report that pair' {
            # Docs was resumed by hand (older app versions left PausedForKey behind): not paused, flag still set.
            $raw = Get-RawMirrorConfig -Path $script:S.Path
            $docs = @($raw.Pairs) | Where-Object { $_.Name -eq 'Docs' }
            $docs.Remove('Paused')
            [IO.File]::WriteAllText($script:S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = $script:Vault; Name = 'Vault'; Id = $script:GidV }) }) $script:S.Path
            $r.ok | Should -BeTrue
            @($r.data.resumed) -contains 'Docs' | Should -BeFalse
            @($r.data.stillPaused) -contains 'Docs' | Should -BeFalse
            $d = @((Get-RawMirrorConfig -Path $script:S.Path).Pairs) | Where-Object { $_.Name -eq 'Docs' }
            $d.ContainsKey('PausedForKey') | Should -BeFalse
            $d.ContainsKey('Paused') | Should -BeFalse
        }

        It 'folders.resume and folders.pause clear PausedForKey' {
            $r = Invoke-Req (New-Req 'folders.resume' @{ name = 'Docs' }) $script:S.Path
            $r.ok | Should -BeTrue
            $d = @((Get-RawMirrorConfig -Path $script:S.Path).Pairs) | Where-Object { $_.Name -eq 'Docs' }
            $d.ContainsKey('Paused') | Should -BeFalse
            $d.ContainsKey('PausedForKey') | Should -BeFalse
            $r2 = Invoke-Req (New-Req 'folders.pause' @{ name = 'Other' }) $script:S.Path
            $r2.ok | Should -BeTrue
            $o = @((Get-RawMirrorConfig -Path $script:S.Path).Pairs) | Where-Object { $_.Name -eq 'Other' }
            $o.Paused | Should -BeTrue
            $o.ContainsKey('PausedForKey') | Should -BeFalse
        }

        It 'private.restore in preview writes nothing' {
            $before = [IO.File]::ReadAllText($script:S.Path)
            Mock Save-PrivateConfirmation { throw 'must not confirm' }
            $r = Invoke-Req (New-Req 'private.restore' @{ entries = @(@{ Path = $script:Vault; Name = 'Vault'; Id = $script:GidV }) } -Preview) $script:S.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeFalse
            @($r.data.preview).Count | Should -BeGreaterThan 1
            [IO.File]::ReadAllText($script:S.Path) | Should -BeExactly $before
            Test-Path -LiteralPath ($script:S.Path + '.bak') | Should -BeFalse
        }
    }
}

Describe 'Invoke-GuiRequest: restore from the backup' {
    BeforeAll {
        $script:Gid1 = '11111111-aaaa-4bbb-8ccc-000000000001'
        $script:Gid2 = '11111111-aaaa-4bbb-8ccc-000000000002'
        $script:Gid3 = '11111111-aaaa-4bbb-8ccc-000000000003'
        function script:Get-MissingDrive {
            foreach ($l in [char[]]'ZYXWVUTSRQPONMLKJIHG') { if (-not (Test-Path -LiteralPath ([string]$l + ':\'))) { return [string]$l } }
            throw 'no free drive letter for the test'
        }
        function script:New-MarkerJson {
            param([string]$Id, [string]$Kind = 'synced', [string]$Name, [string]$LastPath)
            (@{ app = 'pikpak-mirror'; version = 1; id = $Id; kind = $Kind; name = $Name; pikpak = 'x'; lastPath = $LastPath; updated = '2026-11-01' } | ConvertTo-Json)
        }
        function script:New-RestoreCase {
            # A fresh place for a restored install: two synced folders (Docs holds an encrypted folder) and the
            # backup's settings, plus one encrypted folder (Vault) when -WithKey.
            param([switch]$WithKey, [switch]$KeySkipped)
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $docs = Join-Path $root 'Docs'; $music = Join-Path $root 'Music'; $vault = Join-Path $root 'Docs\Vault'
            New-Item -ItemType Directory -Path $docs, $music -Force | Out-Null
            $settings = @{
                Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
                LocalHolding = (Join-Path $root 'holding'); StateDir = (Join-Path $root 'state'); GlobalFiltersFile = 'filters.txt'
                HoldingDays = 45; MaxDeletePercent = 10; DailyBudgetGB = 2; MonthlyBudgetGB = 40; QuotaWarnPercent = 90
                StaleRunDays = 3; LogKeepDays = 60; SyncTime = '21:00'; SyncIntervalMinutes = 180; SyncAtLogon = $false
                Pairs = @(@{ Name = 'ignored'; Local = 'D:\ignored'; Remote = 'D/ignored' })
            }
            $pairs = @(
                @{ Name = 'Docs'; Local = $docs; Remote = 'OLD/Docs-place'; Priority = 1; Id = $script:Gid1; holdsEncrypted = $true
                    Resolved = @{ Path = $docs; Moved = $false; DriveMissing = $false } }
                @{ Name = 'Music'; Local = $music; Remote = 'D/Music'; Priority = 3; Id = $script:Gid2; Paused = $true }
            )
            $priv = @()
            if ($WithKey) { $priv = @(@{ Path = $vault; Name = 'Vault'; Id = $script:Gid3 }) }
            $restore = @{ settings = $settings; pairs = $pairs; privatePaths = $priv; globalFilters = "- *.tmp`n- Thumbs.db`n"; keySkipped = [bool]$KeySkipped }
            [pscustomobject]@{ Root = $root; Docs = $docs; Music = $music; Vault = $vault; Restore = $restore
                ConfigPath = (Join-Path $root 'config\mirror.config.psd1'); StateDir = (Join-Path $root 'state') }
        }
    }
    BeforeEach {
        Mock Invoke-GuiRclone { throw ('unexpected rclone call: ' + ($RcloneArgs -join ' ')) }
        Mock Invoke-RcloneOutput { throw ('unexpected rclone call: ' + ($Arguments -join ' ')) }
        Mock Invoke-RcloneCaptured { throw ('unexpected rclone call: ' + ($RcloneArgs -join ' ')) }
        Mock Test-RcloneInstalled { $true }
        Mock Test-SyncRunning { $false }
        Mock Register-MirrorTasks { throw 'tasks in unit test' }
        Mock New-MirrorPrivateRemote { throw 'remote in unit test' }
        Mock New-MirrorPikPakRemote { throw 'remote in unit test' }
        Mock Install-MirrorRclone { throw 'install in unit test' }
        Mock Start-GuiDetached { throw 'process start in unit test' }
        Mock Publish-ConfigBackup { throw 'backup upload in unit test' }
        $script:NoCfg = Join-Path $TestDrive 'none\mirror.config.psd1'
        $script:Remotes = @('pikpak:')
        $script:RawEntries = @()
        Mock Invoke-GuiRclone { New-RcloneResult -Output $script:Remotes } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
        Mock Invoke-RcloneCaptured { New-RcloneResult -Output $script:RawEntries } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' }
    }

    Context 'setup.discover' {
        It 'discover returns the parsed backup and encryptedData' {
            $gone = 'zz-gone-user-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
            $missing = Get-MissingDrive
            $raw = @{
                Remote = 'pikpak'; MirrorRoot = 'PC-Mirror'; DailyBudgetGB = 2; SyncTime = '21:00'
                Pairs = @(
                    @{ Name = 'Documents'; Local = ('C:\Users\' + $gone + '\Documents'); Remote = 'C-Users/Documents'; Priority = 1; Id = $script:Gid1 }
                    @{ Name = 'Old'; Local = ($missing + ':\Old'); Remote = ($missing + '/Old'); Priority = 3; Id = $script:Gid2 }
                )
                PrivatePaths = @(@{ Path = ('C:\Users\' + $gone + '\Documents\SecretStuff'); Name = 'SecretStuff' })
            }
            $docs = ConvertTo-BackupDocuments -RawConfig $raw -GlobalFilters '- *.bak' -Now ([datetime]'2026-11-20T09:00:00Z').ToUniversalTime() -PcName 'OLD-PC'
            $script:PlainText = $docs.Plain
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($script:PlainText -split "`n") } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'pikpak:PC-Mirror/.pikpak-sync-backup.json' }
            $script:RawEntries = @('x1/')
            $r = Invoke-Req (New-Req 'setup.discover') $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.encryptedData | Should -BeTrue
            $r.data.hasKey | Should -BeFalse
            $r.data.backupProblem | Should -BeNullOrEmpty
            $b = $r.data.backup
            $b.PcName | Should -Be 'OLD-PC'
            $b.Saved | Should -Not -BeNullOrEmpty
            $b.GlobalFilters | Should -Be '- *.bak'
            $b.Config.DailyBudgetGB | Should -Be 2
            $p = @($b.Pairs)
            $p.Count | Should -Be 2
            $p[0].Id | Should -Be $script:Gid1
            $p[0].Remote | Should -Be 'C-Users/Documents'
            $p[0].holdsEncrypted | Should -BeTrue
            $p[0].Resolved.Path | Should -Be ($env:USERPROFILE.TrimEnd('\') + '\Documents')
            $p[0].Resolved.Moved | Should -BeTrue
            $p[0].Resolved.DriveMissing | Should -BeFalse
            $p[1].Resolved.DriveMissing | Should -BeTrue
            ($r | ConvertTo-Json -Depth 10) | Should -Not -Match 'SecretStuff'
        }

        It 'discover reports a broken backup as backupProblem and backup null' {
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('this is not json') } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            $r = Invoke-Req (New-Req 'setup.discover') $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.backup | Should -BeNullOrEmpty
            $r.data.backupProblem | Should -Be 'The backup file is not valid JSON.'
            $r.data.encryptedData | Should -BeFalse
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            $r2 = Invoke-Req (New-Req 'setup.discover') $script:NoCfg
            $r2.ok | Should -BeTrue
            $r2.data.backup | Should -BeNullOrEmpty
            $r2.data.backupProblem | Should -BeNullOrEmpty
        }

        It 'discover says try again when PikPak cannot be read' {
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            Mock Invoke-RcloneCaptured { New-RcloneResult -ExitCode 1 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' }
            (Invoke-Req (New-Req 'setup.discover') $script:NoCfg).error.code | Should -Be 'remote-failed'
            Mock Invoke-RcloneCaptured { New-RcloneResult -Output @() } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            (Invoke-Req (New-Req 'setup.discover') $script:NoCfg).error.code | Should -Be 'remote-failed'
        }

        It 'discover reports hasKey when this PC already has a key that opens the data' {
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('Photos/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'private:' -and $RcloneArgs[2] -eq '--dirs-only' }
            $script:Remotes = @('pikpak:', 'private:')
            $script:RawEntries = @('x1/')
            $r = Invoke-Req (New-Req 'setup.discover') $script:NoCfg
            $r.data.encryptedData | Should -BeTrue
            $r.data.hasKey | Should -BeTrue
        }

        It 'discover in preview reads nothing' {
            $r = Invoke-Req (New-Req 'setup.discover' -Preview) $script:NoCfg
            $r.ok | Should -BeTrue
            @($r.data.preview).Count | Should -BeGreaterThan 0
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly
            Should -Invoke Invoke-RcloneCaptured -Times 0 -Exactly
        }
    }

    Context 'setup.scan and setup.sizes' {
        It 'scan finds synced folders from ID files and drops nested ones' {
            $gone = 'zz-gone-user-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
            $script:Listing = @('D/Music/.pikpak-sync.json', 'C-Users/Documents/.pikpak-sync.json', 'C-Users/Documents/Sub/.pikpak-sync.json', 'D/Bad/.pikpak-sync.json', 'D/Enc/.pikpak-sync.json')
            $script:Markers = @{
                'pikpak:PC-Mirror/D/Music/.pikpak-sync.json'               = (New-MarkerJson -Id $script:Gid2 -Name 'Music' -LastPath 'D:\Music')
                'pikpak:PC-Mirror/C-Users/Documents/.pikpak-sync.json'     = (New-MarkerJson -Id $script:Gid1 -Name 'Documents' -LastPath ('C:\Users\' + $gone + '\Documents'))
                'pikpak:PC-Mirror/C-Users/Documents/Sub/.pikpak-sync.json' = (New-MarkerJson -Id $script:Gid3 -Name 'Sub' -LastPath 'C:\x\Sub')
                'pikpak:PC-Mirror/D/Bad/.pikpak-sync.json'                 = 'not json'
                'pikpak:PC-Mirror/D/Enc/.pikpak-sync.json'                 = (New-MarkerJson -Id $script:Gid3 -Kind 'encrypted' -Name 'Enc' -LastPath 'D:\Enc')
            }
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = $script:Listing } } -ParameterFilter { $Arguments[0] -eq 'lsf' }
            Mock Invoke-RcloneOutput {
                $t = $script:Markers[[string]$Arguments[1]]
                [pscustomobject]@{ ExitCode = 0; Output = @($t -split "`n") }
            } -ParameterFilter { $Arguments[0] -eq 'cat' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' -and $RcloneArgs[2] -eq '--dirs-only' }
            $r = Invoke-Req (New-Req 'setup.scan') $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.layout | Should -BeExactly 'old'
            $p = @($r.data.pairs)
            (@($p | ForEach-Object { $_.Name }) -join ',') | Should -Be 'Documents,Music'
            $p[0].Remote | Should -Be 'C-Users/Documents'
            $p[0].Id | Should -Be $script:Gid1
            $p[0].Priority | Should -Be 3
            $p[0].Local | Should -Be ('C:\Users\' + $gone + '\Documents')
            $p[0].Resolved.Path | Should -Be ($env:USERPROFILE.TrimEnd('\') + '\Documents')
            $p[0].Resolved.Moved | Should -BeTrue
            $p[1].Local | Should -Be 'D:\Music'
            Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly -ParameterFilter { $Arguments[0] -eq 'cat' -and $Arguments[1] -like '*/Sub/*' }
        }

        It 'scan reports a listing failure as remote-failed and in preview reads nothing' {
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = @() } } -ParameterFilter { $Arguments[0] -eq 'lsf' }
            (Invoke-Req (New-Req 'setup.scan') $script:NoCfg).error.code | Should -Be 'remote-failed'
            $pv = Invoke-Req (New-Req 'setup.scan' -Preview) $script:NoCfg
            $pv.ok | Should -BeTrue
            @($pv.data.preview).Count | Should -BeGreaterThan 0
            Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly
        }

        It 'scan says layout tree when every found folder is at its tree place and PC-Private holds no folder' {
            $script:Listing = @('D/Music/.pikpak-sync.json', 'D/Parent/Sub/.pikpak-sync.json')
            $script:Markers = @{
                'pikpak:PC-Mirror/D/Music/.pikpak-sync.json'      = (New-MarkerJson -Id $script:Gid2 -Name 'Music' -LastPath 'D:\Music')
                'pikpak:PC-Mirror/D/Parent/Sub/.pikpak-sync.json' = (New-MarkerJson -Id $script:Gid3 -Name 'Sub' -LastPath 'D:\Parent\Sub')
            }
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = $script:Listing } } -ParameterFilter { $Arguments[0] -eq 'lsf' }
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @(([string]$script:Markers[[string]$Arguments[1]]) -split "`n") } } -ParameterFilter { $Arguments[0] -eq 'cat' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' -and $RcloneArgs[2] -eq '--dirs-only' }
            $r = Invoke-Req (New-Req 'setup.scan') $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.layout | Should -BeExactly 'tree'
            @($r.data.pairs).Count | Should -Be 2
            # The scan's folders are read once: the layout check reuses them.
            Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'lsf' }
        }

        It 'scan says layout old for an old place or a folder in PC-Private' {
            $script:Listing = @('D/Music/.pikpak-sync.json')
            $script:Markers = @{ 'pikpak:PC-Mirror/D/Music/.pikpak-sync.json' = (New-MarkerJson -Id $script:Gid2 -Name 'Music' -LastPath 'D:\Music') }
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = $script:Listing } } -ParameterFilter { $Arguments[0] -eq 'lsf' }
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @(([string]$script:Markers[[string]$Arguments[1]]) -split "`n") } } -ParameterFilter { $Arguments[0] -eq 'cat' }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('Locked/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' -and $RcloneArgs[2] -eq '--dirs-only' }
            (Invoke-Req (New-Req 'setup.scan') $script:NoCfg).data.layout | Should -BeExactly 'old'

            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' -and $RcloneArgs[2] -eq '--dirs-only' }
            $script:Listing = @('D/Music/.pikpak-sync.json', 'C-Users/Documents/.pikpak-sync.json')
            $script:Markers['pikpak:PC-Mirror/C-Users/Documents/.pikpak-sync.json'] = (New-MarkerJson -Id $script:Gid1 -Name 'Documents' -LastPath 'C:\Users\someone\Documents')
            (Invoke-Req (New-Req 'setup.scan') $script:NoCfg).data.layout | Should -BeExactly 'old'
        }

        It 'scan: a failed layout check is remote-failed as the scan''s own' {
            $script:Listing = @('D/Music/.pikpak-sync.json')
            $script:Markers = @{ 'pikpak:PC-Mirror/D/Music/.pikpak-sync.json' = (New-MarkerJson -Id $script:Gid2 -Name 'Music' -LastPath 'D:\Music') }
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = $script:Listing } } -ParameterFilter { $Arguments[0] -eq 'lsf' }
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @(([string]$script:Markers[[string]$Arguments[1]]) -split "`n") } } -ParameterFilter { $Arguments[0] -eq 'cat' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' -and $RcloneArgs[2] -eq '--dirs-only' }
            $r = Invoke-Req (New-Req 'setup.scan') $script:NoCfg
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'remote-failed'
            $r.error.message | Should -BeExactly "Your folders in PikPak couldn't be looked up. Check your internet connection and try again."
        }

        It 'sizes returns bytes per place and null when PikPak cannot size one' {
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{"count":3,"bytes":2048,"sizeless":0}') } -ParameterFilter { $RcloneArgs[0] -eq 'size' -and $RcloneArgs[1] -eq 'pikpak:PC-Mirror/D/Music' -and $RcloneArgs[2] -eq '--json' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 } -ParameterFilter { $RcloneArgs[0] -eq 'size' -and $RcloneArgs[1] -eq 'private:Vault' }
            $r = Invoke-Req (New-Req 'setup.sizes' @{ places = @('pikpak:PC-Mirror/D/Music', 'private:Vault') }) $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.sizes['pikpak:PC-Mirror/D/Music'] | Should -Be 2048
            $r.data.sizes.ContainsKey('private:Vault') | Should -BeTrue
            $r.data.sizes['private:Vault'] | Should -BeNullOrEmpty
        }

        It 'sizes refuses a place outside PikPak and in preview sizes nothing' {
            foreach ($bad in @('C:\Windows', '--config=x', 'other:thing')) {
                (Invoke-Req (New-Req 'setup.sizes' @{ places = @($bad) }) $script:NoCfg).error.code | Should -Be 'bad-request'
            }
            $pv = Invoke-Req (New-Req 'setup.sizes' @{ places = @('pikpak:PC-Mirror/D/Music') } -Preview) $script:NoCfg
            $pv.ok | Should -BeTrue
            @($pv.data.preview).Count | Should -BeGreaterThan 0
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'size' }
        }
    }

    Context 'setup.layoutCheck' {
        BeforeEach {
            $script:Listing = @()
            $script:Markers = @{}
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = $script:Listing } } -ParameterFilter { $Arguments[0] -eq 'lsf' }
            Mock Invoke-RcloneOutput {
                $t = $script:Markers[[string]$Arguments[1]]
                [pscustomobject]@{ ExitCode = 0; Output = @($t -split "`n") }
            } -ParameterFilter { $Arguments[0] -eq 'cat' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 3 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' -and $RcloneArgs[2] -eq '--dirs-only' }
        }

        It 'setup.layoutCheck names the old synced folders and says when PC-Private holds folders' {
            $script:Listing = @('D/Music/.pikpak-sync.json', 'C-Users/Documents/.pikpak-sync.json', 'Photos/.pikpak-sync.json')
            $script:Markers = @{
                'pikpak:PC-Mirror/D/Music/.pikpak-sync.json'           = (New-MarkerJson -Id $script:Gid2 -Name 'Music' -LastPath 'D:\Music')
                'pikpak:PC-Mirror/C-Users/Documents/.pikpak-sync.json' = (New-MarkerJson -Id $script:Gid1 -Name 'Documents' -LastPath 'C:\Users\someone\Documents')
                'pikpak:PC-Mirror/Photos/.pikpak-sync.json'            = (New-MarkerJson -Id $script:Gid3 -Name 'Photos' -LastPath 'E:\Photos')
            }
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('Locked/') } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' -and $RcloneArgs[2] -eq '--dirs-only' }
            $r = Invoke-Req (New-Req 'setup.layoutCheck') $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.oldLayout | Should -BeTrue
            (@($r.data.folders) -join ',') | Should -Be 'Documents,Photos'
            $r.data.encrypted | Should -BeTrue
        }

        It 'setup.layoutCheck on a tree account answers oldLayout false' {
            $script:Listing = @('D/Music/.pikpak-sync.json', 'D/Parent/Sub/.pikpak-sync.json')
            $script:Markers = @{
                'pikpak:PC-Mirror/D/Music/.pikpak-sync.json'      = (New-MarkerJson -Id $script:Gid2 -Name 'Music' -LastPath 'D:\Music')
                'pikpak:PC-Mirror/D/Parent/Sub/.pikpak-sync.json' = (New-MarkerJson -Id $script:Gid3 -Name 'Sub' -LastPath 'D:\Parent\Sub')
            }
            $r = Invoke-Req (New-Req 'setup.layoutCheck') $script:NoCfg
            $r.ok | Should -BeTrue
            $r.data.oldLayout | Should -BeFalse
            @($r.data.folders).Count | Should -Be 0
            $r.data.encrypted | Should -BeFalse
            # A missing PC-Mirror (exit 3) is an empty account too.
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 3; Output = @() } } -ParameterFilter { $Arguments[0] -eq 'lsf' }
            (Invoke-Req (New-Req 'setup.layoutCheck') $script:NoCfg).data.oldLayout | Should -BeFalse
        }

        It 'Get-GuiOldLayoutInfo uses the folders it is given and reads only PC-Private' {
            $found = @(
                @{ Id = $script:Gid1; Name = 'Zed'; Remote = 'Zed'; LastPath = $null }
                @{ Id = $script:Gid2; Name = 'Music'; Remote = 'D/Music'; LastPath = 'D:\Music' }
                @{ Id = $script:Gid3; Name = 'Alpha'; Remote = 'C-Users/Alpha'; LastPath = 'C:\Users\x\Alpha' }
            )
            $i = Get-GuiOldLayoutInfo -Ctx @{ Config = $null } -Found $found
            $i.Old | Should -BeTrue
            ($i.Folders -join ',') | Should -Be 'Alpha,Zed'
            $i.Encrypted | Should -BeFalse
            $none = Get-GuiOldLayoutInfo -Ctx @{ Config = $null } -Found @()
            $none.Old | Should -BeFalse
            Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
        }

        It 'setup.layoutCheck: a failed listing is remote-failed; in preview nothing is read' {
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = @() } } -ParameterFilter { $Arguments[0] -eq 'lsf' }
            (Invoke-Req (New-Req 'setup.layoutCheck') $script:NoCfg).error.code | Should -Be 'remote-failed'
            Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @() } } -ParameterFilter { $Arguments[0] -eq 'lsf' }
            Mock Invoke-GuiRclone { New-RcloneResult -ExitCode 1 } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' }
            $e = Invoke-Req (New-Req 'setup.layoutCheck') $script:NoCfg
            $e.error.code | Should -Be 'remote-failed'
            $e.error.message | Should -Match "couldn't be checked for folders of an older version"

            $pv = Invoke-Req (New-Req 'setup.layoutCheck' -Preview) $script:NoCfg
            $pv.ok | Should -BeTrue
            $pv.data.oldLayout | Should -BeFalse
            @($pv.data.folders).Count | Should -Be 0
            $pv.data.encrypted | Should -BeFalse
            @($pv.data.preview).Count | Should -BeGreaterThan 0
            Should -Invoke Invoke-RcloneOutput -Times 2 -Exactly
            Should -Invoke Invoke-GuiRclone -Times 1 -Exactly -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -and $RcloneArgs[1] -eq 'pikpak:PC-Private' }
        }
    }

    Context 'setup.finish with restore' {
        BeforeEach {
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{"total":6442450944,"used":0}') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Register-MirrorTasks { New-StepResult 'registered' }
            Mock New-MirrorLocalFolders { New-StepResult 'folders' }
            Mock Publish-ConfigBackup { @{ Uploaded = $true; Skipped = $false; Error = $null } }
            Mock Get-GuiBestDrive { $TestDrive + '\' }
        }

        It 'finish with restore keeps Id, Remote and Name and writes filters.txt' {
            $c = New-RestoreCase -WithKey
            $script:Remotes = @('pikpak:', 'private:')
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeTrue
            (@($r.data.steps) | ForEach-Object { $_.name }) -join ',' | Should -Be 'PikPak account,Settings check,Recovery key,Filters,Settings,Restored folders,Scheduled syncing,Local folders,Encrypted folders confirmed,Folder list backup'
            @($r.data.steps)[2].message | Should -Be 'Recovery key from your earlier install is in use'
            $raw = Get-RawMirrorConfig -Path $c.ConfigPath
            $p = @($raw.Pairs)
            $p.Count | Should -Be 2
            $p[0].Name | Should -Be 'Docs'
            $p[0].Id | Should -Be $script:Gid1
            $p[0].Remote | Should -Be 'OLD/Docs-place'
            $p[0].Local | Should -Be $c.Docs
            foreach ($k in 'holdsEncrypted', 'Resolved') { $p[0].ContainsKey($k) | Should -BeFalse -Because $k }
            $p[1].Paused | Should -BeTrue
            $p[1].ContainsKey('PausedForKey') | Should -BeFalse
            @($raw.PrivatePaths).Count | Should -Be 1
            @($raw.PrivatePaths)[0].Name | Should -Be 'Vault'
            @($raw.PrivatePaths)[0].Id | Should -Be $script:Gid3
            $raw.HoldingDays | Should -Be 45
            $raw.SyncTime | Should -Be '21:00'
            $raw.SyncAtLogon | Should -BeFalse
            $filters = Join-Path (Split-Path -Path $c.ConfigPath -Parent) 'filters.txt'
            $bytes = [IO.File]::ReadAllBytes($filters)
            ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
            [IO.File]::ReadAllText($filters) | Should -BeExactly "- *.tmp`n- Thumbs.db`n"
            Should -Invoke Publish-ConfigBackup -Times 1 -Exactly -ParameterFilter { $Force -and $ConfigPath -eq ([IO.Path]::GetFullPath($c.ConfigPath)) }
        }

        It 'finish with restore from a backup <Desc> writes a config without BwLimit' -TestCases @(
            @{ Desc = 'with the evening BwLimit'; Value = '18:00,2M:off 23:00,off' }
            @{ Desc = 'with an empty BwLimit'; Value = '' }
            @{ Desc = 'without BwLimit'; Value = $null }
        ) {
            $c = New-RestoreCase -WithKey
            if ($null -ne $Value) { $c.Restore.settings['BwLimit'] = $Value }
            $c.Restore.settings.ContainsKey('BwLimit') | Should -Be ($null -ne $Value)
            $script:Remotes = @('pikpak:', 'private:')
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeTrue
            $raw = Get-RawMirrorConfig -Path $c.ConfigPath
            $raw.ContainsKey('BwLimit') | Should -BeFalse
            $raw.HoldingDays | Should -Be 45
        }

        It 'finish with restore: a failing Filters step leaves no config written' {
            $c = New-RestoreCase -KeySkipped
            Mock Save-GuiRestoreFilters { throw 'filter file locked' }
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeFalse
            (@($r.data.steps) | ForEach-Object { $_.name }) -join ',' | Should -Be 'PikPak account,Settings check,Filters'
            Test-Path -LiteralPath $c.ConfigPath | Should -BeFalse
            Should -Invoke Publish-ConfigBackup -Times 0 -Exactly
        }

        It 'finish with restore pauses pairs that hold encrypted folders when the key was skipped' {
            $c = New-RestoreCase -KeySkipped
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            (@($r.data.steps) | ForEach-Object { $_.name }) -notcontains 'Recovery key' | Should -BeTrue
            $p = @((Get-RawMirrorConfig -Path $c.ConfigPath).Pairs)
            $p[0].Name | Should -Be 'Docs'
            $p[0].Paused | Should -BeTrue
            $p[0].PausedForKey | Should -BeTrue
            $p[1].Paused | Should -BeTrue
            $p[1].ContainsKey('PausedForKey') | Should -BeFalse
            @((Get-RawMirrorConfig -Path $c.ConfigPath).PrivatePaths).Count | Should -Be 0
        }

        It 'finish with restore and the key does not pause them' {
            $c = New-RestoreCase -WithKey
            $script:Remotes = @('pikpak:', 'private:')
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            $p = @((Get-RawMirrorConfig -Path $c.ConfigPath).Pairs)
            ($p[0].Paused -eq $true) | Should -BeFalse
            $p[0].ContainsKey('PausedForKey') | Should -BeFalse
        }

        It 'finish with restore leaves a pair the owner paused without PausedForKey' {
            $c = New-RestoreCase -KeySkipped
            $c.Restore.pairs[0]['Paused'] = $true
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            $p = @((Get-RawMirrorConfig -Path $c.ConfigPath).Pairs)
            $p[0].Name | Should -Be 'Docs'
            $p[0].Paused | Should -BeTrue
            $p[0].ContainsKey('PausedForKey') | Should -BeFalse
        }

        It 'finish with restore pauses a pair whose encrypted folder was unticked, even with the key' {
            $c = New-RestoreCase
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            $p = @((Get-RawMirrorConfig -Path $c.ConfigPath).Pairs)
            $p[0].Paused | Should -BeTrue
            $p[0].PausedForKey | Should -BeTrue
        }

        It 'finish with restore pauses a pair whose encrypted folder was moved outside it, even with the key' {
            $c = New-RestoreCase -WithKey
            $c.Restore.privatePaths[0]['Path'] = Join-Path $c.Root 'Elsewhere\Vault'
            $script:Remotes = @('pikpak:', 'private:')
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            $raw = Get-RawMirrorConfig -Path $c.ConfigPath
            @($raw.Pairs)[0].Paused | Should -BeTrue
            @($raw.Pairs)[0].PausedForKey | Should -BeTrue
            @($raw.PrivatePaths)[0].Name | Should -Be 'Vault'
        }

        It 'finish with restore does not make a new key' {
            $c = New-RestoreCase -WithKey
            $script:Remotes = @('pikpak:')
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeFalse
            (@($r.data.steps) | ForEach-Object { $_.name }) -join ',' | Should -Be 'PikPak account,Settings check,Recovery key'
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
            Test-Path -LiteralPath $c.ConfigPath | Should -BeFalse
            Should -Invoke Publish-ConfigBackup -Times 0 -Exactly
        }

        It 'finish with restore under preview writes nothing' {
            $c = New-RestoreCase -WithKey
            Mock Save-MirrorConfig { throw 'must not save' }
            Mock Save-PrivateConfirmation { throw 'must not confirm' }
            Mock Publish-ConfigBackup { throw 'must not upload' }
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore } -Preview) $c.ConfigPath
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeFalse
            @($r.data.preview).Count | Should -BeGreaterThan 5
            Test-Path -LiteralPath $c.ConfigPath | Should -BeFalse
            Test-Path -LiteralPath (Join-Path (Split-Path -Path $c.ConfigPath -Parent) 'filters.txt') | Should -BeFalse
            Should -Invoke Save-MirrorConfig -Times 0 -Exactly
            Should -Invoke Publish-ConfigBackup -Times 0 -Exactly
            Should -Invoke New-MirrorPrivateRemote -Times 0 -Exactly
            Should -Invoke Register-MirrorTasks -Times 1 -Exactly -ParameterFilter { $WhatIf -eq $true }
            Should -Invoke New-MirrorLocalFolders -Times 1 -Exactly -ParameterFilter { $WhatIf -eq $true }
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly
        }

        It 'finish with restore: a failed backup upload is a quiet line, not a failed step' {
            $c = New-RestoreCase -KeySkipped
            Mock Publish-ConfigBackup { @{ Uploaded = $false; Skipped = $false; Error = 'rclone could not upload the folder list (exit code 1).' } }
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            @($r.data.steps)[-1].name | Should -Be 'Folder list backup'
            @($r.data.steps)[-1].done | Should -BeTrue
            @($r.data.steps)[-1].message | Should -Match 'next sync'
        }

        It 'finish with restore needs at least one folder' {
            $c = New-RestoreCase -KeySkipped
            $c.Restore.pairs = @()
            (Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath).error.code | Should -Be 'bad-request'
        }

        It 'finish with restore creates missing folders on present drives' {
            $c = New-RestoreCase -WithKey
            $script:Remotes = @('pikpak:', 'private:')
            Remove-Item -LiteralPath $c.Docs, $c.Music -Recurse -Force
            Test-Path -LiteralPath $c.Docs | Should -BeFalse
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeTrue
            $step = @($r.data.steps | Where-Object { $_.name -eq 'Restored folders' })
            $step.Count | Should -Be 1
            $step[0].done | Should -BeTrue
            foreach ($d in $c.Docs, $c.Music, $c.Vault) { Test-Path -LiteralPath $d -PathType Container | Should -BeTrue -Because $d }
            @($r.data.restored.driveMissing).Count | Should -Be 0
            @($r.data.restored.problems).Count | Should -Be 0
        }

        It 'finish with restore does not create folders on a missing drive and names them' {
            $c = New-RestoreCase -KeySkipped
            $letter = Get-MissingDrive
            $gone = $letter + ':\Media\Music'
            $c.Restore.pairs[1]['Local'] = $gone
            Remove-Item -LiteralPath $c.Docs -Recurse -Force
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeTrue
            Test-Path -LiteralPath ($letter + ':\') | Should -BeFalse
            @($r.data.steps | Where-Object { $_.name -eq 'Restored folders' })[0].done | Should -BeTrue
            Test-Path -LiteralPath $c.Docs -PathType Container | Should -BeTrue
            (@($r.data.restored.driveMissing) -join ',') | Should -Be 'Music'
            @($r.data.restored.problems).Count | Should -Be 0
            @((Get-RawMirrorConfig -Path $c.ConfigPath).Pairs)[1].Local | Should -Be $gone
        }

        It 'finish with restore reports a path that is a file and still completes' {
            $c = New-RestoreCase -KeySkipped
            Remove-Item -LiteralPath $c.Docs -Recurse -Force
            [IO.File]::WriteAllText($c.Docs, 'not a folder')
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeTrue
            @($r.data.restored.problems).Count | Should -Be 1
            @($r.data.restored.problems)[0].name | Should -Be 'Docs'
            @($r.data.restored.problems)[0].reason | Should -Not -BeNullOrEmpty
            Test-Path -LiteralPath $c.Docs -PathType Leaf | Should -BeTrue
            [IO.File]::ReadAllText($c.Docs) | Should -Be 'not a folder'
        }

        It 'resume runs the restored folders step again without errors' {
            $c = New-RestoreCase -KeySkipped
            $first = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $first.data.complete | Should -BeTrue
            Remove-Item -LiteralPath $c.Docs, $c.Music -Recurse -Force
            $r = Invoke-Req (New-Req 'setup.finish' @{ resume = $true }) $c.ConfigPath
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeTrue
            (@($r.data.steps) | ForEach-Object { $_.name }) -join ',' | Should -Be 'Restored folders,Scheduled syncing,Local folders,Encrypted folders confirmed'
            Test-Path -LiteralPath $c.Docs -PathType Container | Should -BeTrue
            Test-Path -LiteralPath $c.Music -PathType Container | Should -BeTrue
            $r.data.restored.count | Should -Be 2
            [IO.File]::WriteAllText((Join-Path $c.Docs 'keep.txt'), 'mine')
            $again = Invoke-Req (New-Req 'setup.finish' @{ resume = $true }) $c.ConfigPath
            $again.data.complete | Should -BeTrue
            @($again.data.steps | Where-Object { $_.name -eq 'Restored folders' })[0].message | Should -Be 'No folders needed creating'
            [IO.File]::ReadAllText((Join-Path $c.Docs 'keep.txt')) | Should -Be 'mine'
        }

        It 'resume reports the date of the backup that Retry sends again' {
            $c = New-RestoreCase -KeySkipped
            $first = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $first.data.complete | Should -BeTrue
            $r = Invoke-Req (New-Req 'setup.finish' @{ resume = $true; restore = @{ saved = '2026-11-20T10:00:00Z' } }) $c.ConfigPath
            $r.ok | Should -BeTrue
            $r.data.restored.saved | Should -Be '2026-11-20T10:00:00Z'
            $none = Invoke-Req (New-Req 'setup.finish' @{ resume = $true }) $c.ConfigPath
            $none.data.restored.saved | Should -Be ''
        }

        It 'restored folders count only real entries and refuse a path without a drive' {
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $one = New-GuiRestoredSummary -Config @{ Pairs = @(@{ Name = 'A'; Local = (Join-Path $root 'A') }) } -Result @{ DriveMissing = @(); Problems = @() }
            $one.count | Should -Be 1
            (New-GuiRestoredSummary -Config @{} -Result @{ DriveMissing = @(); Problems = @() }).count | Should -Be 0
            $r = New-GuiRestoredFolders -Config @{ Pairs = @(@{ Name = 'NoDrive'; Local = '\pikpak-test-nodrive\Folder' }) }
            @($r.Problems).Count | Should -Be 1
            $r.Problems[0].Name | Should -Be 'NoDrive'
            @($r.Created).Count | Should -Be 0
            Test-Path -LiteralPath ([IO.Path]::GetPathRoot((Get-Location).Path) + 'pikpak-test-nodrive') | Should -BeFalse
        }

        It 'finish with restore under preview creates nothing' {
            $c = New-RestoreCase -WithKey
            Mock Save-MirrorConfig { throw 'must not save' }
            Remove-Item -LiteralPath $c.Docs, $c.Music -Recurse -Force
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore } -Preview) $c.ConfigPath
            $r.ok | Should -BeTrue
            Test-Path -LiteralPath $c.Docs | Should -BeFalse
            Test-Path -LiteralPath $c.Music | Should -BeFalse
            Test-Path -LiteralPath $c.Vault | Should -BeFalse
            (@($r.data.preview) -join "`n") | Should -Match 'Would create 3 folder'
            (@($r.data.steps | ForEach-Object { $_.name }) -contains 'Restored folders') | Should -BeTrue
        }

        It 'finish with restore returns the restored summary' {
            $c = New-RestoreCase -KeySkipped
            $letter = Get-MissingDrive
            $c.Restore.pairs[1]['Local'] = $letter + ':\Media\Music'
            $c.Restore['saved'] = '2026-11-20 10:30'
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            $r.data.restored.count | Should -Be 2
            $r.data.restored.saved | Should -Be '2026-11-20 10:30'
            (@($r.data.restored.driveMissing) -join ',') | Should -Be 'Music'
            (@($r.data.restored.pausedForKey) -join ',') | Should -Be 'Docs'
            @($r.data.restored.problems).Count | Should -Be 0
        }
    }
    Context 'pairs inside encrypted folders' {
        BeforeEach {
            $script:Gid9 = '11111111-aaaa-4bbb-8ccc-000000000009'
            $script:Remotes = @('pikpak:', 'private:')
            Mock Invoke-GuiRclone { New-RcloneResult -Output @('{"total":6442450944,"used":0}') } -ParameterFilter { $RcloneArgs[0] -eq 'about' }
            Mock Register-MirrorTasks { New-StepResult 'registered' }
            Mock New-MirrorLocalFolders { New-StepResult 'folders' }
            Mock Publish-ConfigBackup { @{ Uploaded = $true; Skipped = $false; Error = $null } }
            Mock Get-GuiBestDrive { $TestDrive + [string][char]92 }
        }

        It 'finish with restore puts back a synced folder that lay inside the restored encrypted folder' {
            $c = New-RestoreCase -WithKey
            $c.Restore['encryptedPairs'] = @(@{ Name = 'Inner'; Local = (Join-Path $c.Vault 'Inner'); Remote = 'D/Docs/Vault/Inner'; Priority = 2; Id = $script:Gid9; holdsEncrypted = $true })
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            $raw = Get-RawMirrorConfig -Path $c.ConfigPath
            @($raw.Pairs | ForEach-Object { $_.Name }) | Should -Be @('Docs', 'Music', 'Inner')
            $inner = @($raw.Pairs) | Where-Object { $_.Name -eq 'Inner' }
            $inner.Local | Should -Be (Join-Path $c.Vault 'Inner')
            $inner.Id | Should -Be $script:Gid9
            $inner.ContainsKey('holdsEncrypted') | Should -BeFalse
        }

        It 'finish with restore moves that folder with its encrypted folder when it was placed elsewhere' {
            $c = New-RestoreCase -WithKey
            $moved = Join-Path (Split-Path -Parent $c.Docs) 'Elsewhere\Vault'
            $c.Restore.privatePaths[0]['FromPath'] = $c.Vault
            $c.Restore.privatePaths[0]['Path'] = $moved
            $c.Restore['encryptedPairs'] = @(
                @{ Name = 'Inner'; Local = (Join-Path $c.Vault 'Inner\Deep'); Remote = 'x'; Priority = 2; Id = $script:Gid9 }
                @{ Name = 'Unrelated'; Local = (Join-Path (Split-Path -Parent $c.Docs) 'Nowhere\Else'); Remote = 'y'; Priority = 3 }
            )
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            $raw = Get-RawMirrorConfig -Path $c.ConfigPath
            (@($raw.Pairs) | Where-Object { $_.Name -eq 'Inner' }).Local | Should -Be (Join-Path $moved 'Inner\Deep')
            (@($raw.Pairs) | Where-Object { $_.Name -eq 'Unrelated' }) | Should -BeNullOrEmpty
            @($raw.PrivatePaths)[0].Path | Should -Be $moved
            @($raw.PrivatePaths)[0].ContainsKey('FromPath') | Should -BeFalse
        }

        It 'finish with restore in the tree layout gives moved folders the PikPak place of their new path' {
            $c = New-RestoreCase -WithKey
            $c.Restore.settings['Layout'] = 'tree'
            $moved = Join-Path (Split-Path -Parent $c.Docs) 'Elsewhere\Vault'
            $c.Restore.privatePaths[0]['FromPath'] = $c.Vault
            $c.Restore.privatePaths[0]['Path'] = $moved
            $c.Restore['encryptedPairs'] = @(@{ Name = 'Inner'; Local = (Join-Path $c.Vault 'Inner'); Remote = (Get-PlainPlace -Path (Join-Path $c.Vault 'Inner')); Priority = 2; Id = $script:Gid9 })
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            $raw = Get-RawMirrorConfig -Path $c.ConfigPath
            $inner = @($raw.Pairs) | Where-Object { $_.Name -eq 'Inner' }
            $inner.Local | Should -Be (Join-Path $moved 'Inner')
            $inner.Remote | Should -BeExactly (Get-PlainPlace -Path (Join-Path $moved 'Inner'))
            # a synced folder placed elsewhere on the restore screen (its backup Remote is the old place)
            (@($raw.Pairs) | Where-Object { $_.Name -eq 'Docs' }).Remote | Should -BeExactly (Get-PlainPlace -Path $c.Docs)
            @(Test-MirrorConfig -Config (Get-MirrorConfig -Path $c.ConfigPath)) | Should -BeNullOrEmpty
        }

        It 'finish with a restore from an old-layout backup stays on the old layout (its Reorganise moves the data)' {
            $c = New-RestoreCase -WithKey
            $c.Restore.settings.ContainsKey('Layout') | Should -BeFalse
            $script:Remotes = @('pikpak:', 'private:')
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            $raw = Get-RawMirrorConfig -Path $c.ConfigPath
            $raw.ContainsKey('Layout') | Should -BeFalse
            (@($raw.Pairs) | Where-Object { $_.Name -eq 'Docs' }).Remote | Should -BeExactly 'OLD/Docs-place'
            (Get-MirrorStatus -Config (Get-MirrorConfig -Path $c.ConfigPath) -State (New-MirrorState) -Now (Get-Date)).LayoutMigrationNeeded | Should -BeTrue
        }

        It 'finish with a restore from a tree-layout backup restores as tree' {
            $c = New-RestoreCase -WithKey
            $c.Restore.settings['Layout'] = 'tree'
            $script:Remotes = @('pikpak:', 'private:')
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            $raw = Get-RawMirrorConfig -Path $c.ConfigPath
            $raw.Layout | Should -BeExactly 'tree'
            foreach ($p in @($raw.Pairs)) { $p.Remote | Should -BeExactly (Get-PlainPlace -Path $p.Local) }
            @(Test-MirrorConfig -Config (Get-MirrorConfig -Path $c.ConfigPath)) | Should -BeNullOrEmpty
            (Get-MirrorStatus -Config (Get-MirrorConfig -Path $c.ConfigPath) -State (New-MirrorState) -Now (Get-Date)).LayoutMigrationNeeded | Should -BeFalse
        }

        It 'a scan restore sent with settings Layout tree is saved as a tree config with derived Remotes and the encrypted entries' {
            $c = New-RestoreCase
            $script:Remotes = @('pikpak:', 'private:')
            $vault = Join-Path $c.Root 'Locked'
            $stateDir = Join-Path $c.Root 'state'
            # What restore.js sends after setup.scan said 'tree' and setup.usekey listed the encrypted folders from their ID files.
            $restore = @{
                settings = @{ Layout = 'tree'; StateDir = $stateDir }
                pairs = @(@{ Name = 'Music'; Local = $c.Music; Remote = 'D/Music'; Id = $script:Gid2; Priority = 3 })
                privatePaths = @(@{ Path = $vault; Name = 'L1'; Id = $script:Gid3 })
                encryptedPairs = @(); globalFilters = ''; keySkipped = $false
            }
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $restore }) $c.ConfigPath
            $r.ok | Should -BeTrue
            $r.data.complete | Should -BeTrue
            $cfgPath = $c.ConfigPath
            (Get-RawMirrorConfig -Path $cfgPath).Layout | Should -BeExactly 'tree'
            $pair = @((Get-RawMirrorConfig -Path $cfgPath).Pairs)[0]
            $pair.Remote | Should -BeExactly (Get-PlainPlace -Path $pair.Local)
            $pair.Id | Should -Be $script:Gid2
            $priv = @((Get-RawMirrorConfig -Path $cfgPath).PrivatePaths)
            $priv.Count | Should -Be 1
            $priv[0].Name | Should -Be 'L1'
            $priv[0].Id | Should -Be $script:Gid3
            $priv[0].Path | Should -Be $vault
            $cfg = Get-MirrorConfig -Path $cfgPath
            $cfg.StateDir | Should -Be $stateDir
            (Get-MirrorState -StateDir $stateDir).PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config $cfg)
            @(Test-MirrorConfig -Config $cfg) | Should -BeNullOrEmpty
            (Get-MirrorStatus -Config $cfg -State (New-MirrorState) -Now (Get-Date)).LayoutMigrationNeeded | Should -BeFalse
        }

        It 'ConvertTo-GuiRestoredEncryptedPairs rewrites a moved pair''s Remote only in the tree layout' {
            $pairs = @(@{ Name = 'Inner'; Local = 'D:\P\E\Inner'; Remote = 'D/P/E/Inner' })
            $entries = @(@{ Path = 'F:\New\E'; FromPath = 'D:\P\E'; Name = 'E' })
            $t = @(ConvertTo-GuiRestoredEncryptedPairs -Pairs $pairs -Entries $entries -Layout 'tree')[0]
            $t.Local | Should -Be 'F:\New\E\Inner'
            $t.Remote | Should -BeExactly 'F/New/E/Inner'
            $f = @(ConvertTo-GuiRestoredEncryptedPairs -Pairs $pairs -Entries $entries)[0]
            $f.Local | Should -Be 'F:\New\E\Inner'
            $f.Remote | Should -BeExactly 'D/P/E/Inner'
        }

        It 'finish with restore leaves those folders out when the key was skipped' {
            $c = New-RestoreCase -KeySkipped
            $c.Restore['encryptedPairs'] = @(@{ Name = 'Inner'; Local = (Join-Path $c.Vault 'Inner'); Remote = 'x'; Priority = 2; Id = $script:Gid9 })
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            @((Get-RawMirrorConfig -Path $c.ConfigPath).Pairs | ForEach-Object { $_.Name }) | Should -Be @('Docs', 'Music')
        }

        It 'finish with restore leaves them out when their encrypted folder was not ticked' {
            $c = New-RestoreCase -WithKey
            $c.Restore['encryptedPairs'] = @(@{ Name = 'Inner'; Local = 'D:\NotRestored\Inner'; Remote = 'x'; Priority = 2 })
            $r = Invoke-Req (New-Req 'setup.finish' @{ restore = $c.Restore }) $c.ConfigPath
            $r.data.complete | Should -BeTrue
            @((Get-RawMirrorConfig -Path $c.ConfigPath).Pairs | ForEach-Object { $_.Name }) | Should -Be @('Docs', 'Music')
        }

        It 'setup.usekey returns the pairs of the encrypted backup' {
            $raw = @{
                Remote = 'pikpak'; Pairs = @(@{ Name = 'Inner'; Local = 'D:\P\E\Inner'; Remote = 'D/P/E/Inner'; Priority = 2; Id = $script:Gid9 })
                PrivatePaths = @(@{ Path = 'D:\P\E'; Name = 'E'; Id = $script:Gid3 })
            }
            $docs = ConvertTo-BackupDocuments -RawConfig $raw -Now ([datetime]'2026-11-20T09:00:00Z').ToUniversalTime() -PcName 'OLD-PC'
            $script:EncText = $docs.Encrypted
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($script:EncText -split "`n") } -ParameterFilter { $RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:.pikpak-sync-encrypted.json' }
            $res = Get-GuiEncryptedRestoreList -Ctx @{ Config = $null }
            $res.source | Should -Be 'backup'
            @($res.pairs).Count | Should -Be 1
            $res.pairs[0].Id | Should -Be $script:Gid9
            $res.pairs[0].Local | Should -Be 'D:\P\E\Inner'
        }

        It 'with -NoTreeSearch and no backup lists nothing of PikPak and does not fail (Settings key entry)' {
            Mock Invoke-GuiRclone {
                if ($RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -eq 'private:.pikpak-sync-encrypted.json') { return (New-RcloneResult -ExitCode 3) }
                throw ('unexpected rclone call: ' + ($RcloneArgs -join ' '))
            }
            Mock Find-GuiEncryptedTreeFolders { throw 'the tree must not be searched' }
            Mock Get-GuiRemotePrivateNames { throw 'PC-Private must not be listed' }
            $res = Get-GuiEncryptedRestoreList -Ctx @{ Config = $null } -NoTreeSearch
            @($res.folders).Count | Should -Be 0
            Should -Invoke Get-GuiRemotePrivateNames -Times 0 -Exactly
            Should -Invoke Find-GuiEncryptedTreeFolders -Times 0 -Exactly
            Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { $RcloneArgs[0] -eq 'lsf' -or ($RcloneArgs[0] -eq 'cat' -and $RcloneArgs[1] -ne 'private:.pikpak-sync-encrypted.json') }
        }
    }
}

Describe 'Write-GuiEntryMarker: privacy' {
    BeforeEach {
        $script:Root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Enc = Join-Path $script:Root 'SecretVaultX7'
        $script:Inner = Join-Path $script:Enc 'BinsideX7'
        $script:Outer = Join-Path $script:Root 'Plain'
        New-Item -ItemType Directory -Path $script:Inner, $script:Outer -Force | Out-Null
        $script:Cfg = @{
            Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
            PrivatePaths = @(@{ Path = $script:Enc; Name = 'SecretVaultX7'; Id = 'enc-e' })
            Pairs = @(
                @{ Name = 'BinsideX7'; Local = $script:Inner; Remote = 'X/SecretVaultX7/BinsideX7'; Priority = 2; Id = '44444444-aaaa-4bbb-8ccc-00000000000b' }
                @{ Name = 'Plain'; Local = $script:Outer; Remote = 'X/Plain'; Priority = 3; Id = 'id-plain' }
            )
        }
        $script:CryptOk = $true
        $script:TreeCryptCache = $null
        Mock Invoke-RcloneOutput {
            if (-not $script:CryptOk) { return [pscustomobject]@{ ExitCode = 1; Output = @(); Errors = @('boom') } }
            $names = @($Arguments | Select-Object -Skip 4)
            [pscustomobject]@{ ExitCode = 0; Errors = @(); Output = @($names | ForEach-Object { $_ + "`t" + 'zq' + $_.ToLowerInvariant().Replace('x7', '9k') }) }
        }
        function Read-TestMarkerText { param([string]$Dir) [IO.File]::ReadAllText((Join-Path $Dir '.pikpak-sync.json')) }
    }

    It 'leaves lastPath out of the ID file of a pair inside an encrypted folder' {
        $ctx = @{ Config = $script:Cfg; Now = [datetime]'2026-11-22T10:00:00' }
        Write-GuiEntryMarker -Ctx $ctx -Kind 'pair' -Name 'BinsideX7' -Local $script:Inner -Remote 'X/SecretVaultX7/BinsideX7' -Id '44444444-aaaa-4bbb-8ccc-00000000000b'
        $text = Read-TestMarkerText $script:Inner
        $text | Should -Not -Match 'lastPath'
        $text | Should -Not -Match ([regex]::Escape($script:Enc.Replace('\', '\\')))
        ($text | ConvertFrom-Json).id | Should -Be '44444444-aaaa-4bbb-8ccc-00000000000b'
    }

    It 'names the tree place with encrypted names, never the encrypted folder plain name' {
        $ctx = @{ Config = $script:Cfg; Now = [datetime]'2026-11-22T10:00:00' }
        Write-GuiEntryMarker -Ctx $ctx -Kind 'pair' -Name 'BinsideX7' -Local $script:Inner -Remote 'X/SecretVaultX7/BinsideX7' -Id '44444444-aaaa-4bbb-8ccc-00000000000b'
        $pk = [string](Read-TestMarkerText $script:Inner | ConvertFrom-Json).pikpak
        $pk | Should -Match '^pikpak:PC-Mirror/'
        # the encrypted folder is spelled with its encrypted name; the synced folder itself keeps its own plain name
        $pk | Should -Match 'zqsecretvault9k/BinsideX7$'
        $pk | Should -Not -Match 'SecretVaultX7'
    }

    It 'writes an empty pikpak value when the encrypted names cannot be had' {
        $script:CryptOk = $false
        $ctx = @{ Config = $script:Cfg; Now = [datetime]'2026-11-22T10:00:00' }
        Write-GuiEntryMarker -Ctx $ctx -Kind 'pair' -Name 'BinsideX7' -Local $script:Inner -Remote 'X/SecretVaultX7/BinsideX7' -Id '44444444-aaaa-4bbb-8ccc-00000000000b'
        $m = Read-FolderMarker -Path $script:Inner
        $m.Invalid | Should -BeNullOrEmpty
        $m.Id | Should -Be '44444444-aaaa-4bbb-8ccc-00000000000b'
        [string]$m.PikPak | Should -Be ''
        $m.LastPath | Should -BeNullOrEmpty
        Read-TestMarkerText $script:Inner | Should -Not -Match 'SecretVault'
    }

    It 'still writes lastPath and the plain place for a pair that is not inside an encrypted folder' {
        $ctx = @{ Config = $script:Cfg; Now = [datetime]'2026-11-22T10:00:00' }
        Write-GuiEntryMarker -Ctx $ctx -Kind 'pair' -Name 'Plain' -Local $script:Outer -Remote 'X/Plain' -Id '44444444-aaaa-4bbb-8ccc-00000000000c'
        $j = Read-TestMarkerText $script:Outer | ConvertFrom-Json
        $j.lastPath | Should -Be $script:Outer
        $j.pikpak | Should -Be 'pikpak:PC-Mirror/X/Plain'
    }
}

Describe 'Invoke-GuiRequest: migration' {
    BeforeEach {
        Mock Invoke-GuiRclone { throw 'rclone must not run in unit tests' }
        Mock Test-SyncRunning { $false }
        Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready'; NextRun = '2026-10-25T20:00:00' } }
        Mock Start-GuiTask { throw 'task start in unit test' }
        Mock Start-GuiDetached { throw 'process start in unit test' }
        Mock Invoke-MirrorMigration { @{ Ok = $true; Done = [string[]]@(); Message = ''; Plan = @{ Moves = @(); Rewrites = @(); Unconnected = @(); Holding = $null } } }
        function New-MigPlan { param($Moves = @(), $Unconnected = @(), $Holding = $null) @{ Ok = $true; Done = [string[]]@(); Message = ''; Plan = @{ Moves = @($Moves); Rewrites = @(); Unconnected = @($Unconnected); Holding = $Holding } } }
    }

    Context 'migration.preview' {
        It 'asks Invoke-MirrorMigration for the plan only (-Preview) and returns moves with readable places, unconnected folders and the holding' {
            $s = New-TestSetup -Private
            $docsPlace = Get-PlainPlace -Path $s.Docs
            $parent = Get-PlainPlace -Path $s.Root
            $script:plan = New-MigPlan -Moves @(
                @{ StateKey = 'Docs'; Name = 'Docs'; Kind = 'pair'; From = 'pikpak:PC-Mirror/T/Docs'; To = ('pikpak:PC-Mirror/' + $docsPlace); FromMeasure = 'x'; ToMeasure = 'y' }
                @{ StateKey = 'private:Photos'; Name = 'Photos'; Kind = 'private'; From = 'pikpak:PC-Private/zzoldname9k'; To = ('pikpak:PC-Mirror/' + $parent + '/qqnewname7p'); FromMeasure = 'x'; ToMeasure = 'y' }
            ) -Unconnected @(@{ RawName = 'rawabc12'; Name = 'Old stuff' }) -Holding @{ RawName = 'rawhold'; Newest = [datetime]'2026-09-30T10:11:12' }
            Mock Invoke-MirrorMigration { $script:plan } -ParameterFilter { $Preview }
            $script:logGlob = (Join-Path $s.StateDir 'logs') + '\*'
            $r = Invoke-Req (New-Req 'migration.preview') $s.Path
            $r.ok | Should -BeTrue
            Should -Invoke Invoke-MirrorMigration -Times 1 -Exactly -ParameterFilter { $Preview -and $LogFile -like $script:logGlob }
            $r.data.ok | Should -BeTrue
            @($r.data.moves).Count | Should -Be 2
            $d = @($r.data.moves | Where-Object { $_.name -eq 'Docs' })[0]
            $d.kind | Should -Be 'pair'
            $d.from | Should -Be 'pikpak:PC-Mirror/T/Docs'
            $d.to | Should -Be ('pikpak:PC-Mirror/' + $docsPlace)
            $p = @($r.data.moves | Where-Object { $_.name -eq 'Photos' })[0]
            $p.kind | Should -Be 'private'
            $p.from | Should -Be 'pikpak:PC-Private/<encrypted: Photos>'
            $p.to | Should -Be ('pikpak:PC-Mirror/' + $parent + '/<encrypted: Photos>')
            @($r.data.unconnected).Count | Should -Be 1
            $r.data.unconnected[0].rawName | Should -Be 'rawabc12'
            $r.data.unconnected[0].name | Should -Be 'Old stuff'
            $r.data.holding.newest | Should -Be '2026-09-30'
            ($r | ConvertTo-Json -Depth 8) | Should -Not -Match 'zzoldname9k|qqnewname7p'
        }
        It 'a synced folder inside an encrypted folder shows the encrypted folder as encrypted and keeps its own plain name' {
            $s = New-TestSetup -Private
            $inner = Join-Path $s.Photos 'Inner'
            New-Item -ItemType Directory -Path $inner -Force | Out-Null
            $raw = Get-RawMirrorConfig -Path $s.Path
            $raw.Pairs = @($raw.Pairs) + @(@{ Name = 'Inner'; Local = $inner; Remote = 'T/Inner'; Priority = 2 })
            [IO.File]::WriteAllText($s.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
            $parent = Get-PlainPlace -Path $s.Root
            $script:plan = New-MigPlan -Moves @(@{ StateKey = 'Inner'; Name = 'Inner'; Kind = 'pair'; From = 'pikpak:PC-Mirror/T/Inner'; To = ('pikpak:PC-Mirror/' + $parent + '/rawphotos/rawinner'); FromMeasure = 'x'; ToMeasure = 'y' })
            Mock Invoke-MirrorMigration { $script:plan } -ParameterFilter { $Preview }
            $r = Invoke-Req (New-Req 'migration.preview') $s.Path
            $r.data.moves[0].to | Should -Be ('pikpak:PC-Mirror/' + $parent + '/<encrypted: Photos>/Inner')
            $r.data.moves[0].from | Should -Be 'pikpak:PC-Mirror/T/Inner'
        }
        It 'nothing to move or ask: holding is null and the lists are empty' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'migration.preview') $s.Path
            $r.ok | Should -BeTrue
            @($r.data.moves).Count | Should -Be 0
            @($r.data.unconnected).Count | Should -Be 0
            $r.data.holding | Should -BeNullOrEmpty
        }
        It 'a migration error is returned as a message in the data, not thrown' {
            $s = New-TestSetup
            Mock Invoke-MirrorMigration { @{ Ok = $false; Done = [string[]]@(); Message = 'Your recovery key does not open your encrypted folders in PikPak, so nothing was moved.'; Plan = $null } }
            $r = Invoke-Req (New-Req 'migration.preview') $s.Path
            $r.ok | Should -BeTrue
            $r.data.ok | Should -BeFalse
            $r.data.message | Should -Be 'Your recovery key does not open your encrypted folders in PikPak, so nothing was moved.'
            @($r.data.moves).Count | Should -Be 0
            @($r.data.unconnected).Count | Should -Be 0
            $r.data.holding | Should -BeNullOrEmpty
        }
        It 'already done (no plan) is passed on as the message' {
            $s = New-TestSetup
            Mock Invoke-MirrorMigration { @{ Ok = $true; Done = [string[]]@(); Message = 'Already done.'; Plan = $null } }
            $r = Invoke-Req (New-Req 'migration.preview') $s.Path
            $r.data.ok | Should -BeTrue
            $r.data.message | Should -Be 'Already done.'
            @($r.data.moves).Count | Should -Be 0
        }
        It 'puts no folder name into the log' {
            $s = New-TestSetup -Private
            $script:plan = New-MigPlan -Moves @(@{ StateKey = 'private:Photos'; Name = 'Photos'; Kind = 'private'; From = 'pikpak:PC-Private/zzold'; To = 'pikpak:PC-Mirror/X/qqnew'; FromMeasure = 'x'; ToMeasure = 'y' }) -Unconnected @(@{ RawName = 'raw1'; Name = 'SecretUnconnectedName' })
            Mock Invoke-MirrorMigration { $script:plan } -ParameterFilter { $Preview }
            $null = Invoke-Req (New-Req 'migration.preview') $s.Path
            $logs = @(Get-ChildItem -LiteralPath (Join-Path $s.StateDir 'logs') -File -Recurse -ErrorAction SilentlyContinue | Get-Content -Raw)
            ($logs -join "`n") | Should -Not -Match 'SecretUnconnectedName|Photos'
        }
    }

    Context 'migration.run' {
        It 'passes the decisions to Invoke-MirrorMigration (no -Preview) and returns ok, message and done' {
            $s = New-TestSetup
            Mock Invoke-MirrorMigration { @{ Ok = $true; Done = [string[]]@('Docs', 'private:Photos'); Message = 'Done.'; Plan = $null } }
            $script:logGlob = (Join-Path $s.StateDir 'logs') + '\*'
            $r = Invoke-Req (New-Req 'migration.run' @{ decisions = @{ rawabc12 = 'keep' } }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.ok | Should -BeTrue
            $r.data.message | Should -Be 'Done.'
            @($r.data.done) | Should -Be @('Docs', 'private:Photos')
            Should -Invoke Invoke-MirrorMigration -Times 1 -Exactly -ParameterFilter { -not $Preview -and $Decisions['rawabc12'] -ceq 'keep' -and $LogFile -like $script:logGlob }
        }
        It 'runs without decisions' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'migration.run') $s.Path
            $r.data.ok | Should -BeTrue
            Should -Invoke Invoke-MirrorMigration -Times 1 -Exactly -ParameterFilter { -not $Preview -and $Decisions.Count -eq 0 }
        }
        It 'a failed migration comes back as ok false with its message' {
            $s = New-TestSetup
            Mock Invoke-MirrorMigration { @{ Ok = $false; Done = [string[]]@('Docs'); Message = 'A sync is running. Try again when it has finished.'; Plan = $null } }
            $r = Invoke-Req (New-Req 'migration.run') $s.Path
            $r.ok | Should -BeTrue
            $r.data.ok | Should -BeFalse
            $r.data.message | Should -Be 'A sync is running. Try again when it has finished.'
            @($r.data.done) | Should -Be @('Docs')
        }
        It 'a delete decision without confirmDelete is refused and nothing runs' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'migration.run' @{ decisions = @{ rawabc12 = 'delete' } }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            $r = Invoke-Req (New-Req 'migration.run' @{ decisions = @{ rawabc12 = 'delete' }; confirmDelete = $false }) $s.Path
            $r.error.code | Should -Be 'refused'
            Should -Invoke Invoke-MirrorMigration -Times 0 -Exactly
        }
        It 'deleting the old holding needs confirmDelete too' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'migration.run' @{ decisions = @{ _holding = 'delete' } }) $s.Path
            $r.error.code | Should -Be 'refused'
            Should -Invoke Invoke-MirrorMigration -Times 0 -Exactly
            $r = Invoke-Req (New-Req 'migration.run' @{ decisions = @{ _holding = 'delete' }; confirmDelete = $true }) $s.Path
            $r.data.ok | Should -BeTrue
            Should -Invoke Invoke-MirrorMigration -Times 1 -Exactly -ParameterFilter { $Decisions['_holding'] -ceq 'delete' }
        }
        It 'delete with confirmDelete true goes through; keep needs no confirmation' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'migration.run' @{ decisions = @{ a1 = 'delete'; b2 = 'keep' }; confirmDelete = $true }) $s.Path
            $r.data.ok | Should -BeTrue
            Should -Invoke Invoke-MirrorMigration -Times 1 -Exactly -ParameterFilter { $Decisions['a1'] -ceq 'delete' -and $Decisions['b2'] -ceq 'keep' }
        }
        It 'a decision that is not keep or delete is a bad request; _holding can only be deleted' {
            $s = New-TestSetup
            (Invoke-Req (New-Req 'migration.run' @{ decisions = @{ a1 = 'maybe' } }) $s.Path).error.code | Should -Be 'bad-request'
            (Invoke-Req (New-Req 'migration.run' @{ decisions = @{ _holding = 'keep' } }) $s.Path).error.code | Should -Be 'bad-request'
            (Invoke-Req (New-Req 'migration.run' @{ decisions = 'delete' }) $s.Path).error.code | Should -Be 'bad-request'
            Should -Invoke Invoke-MirrorMigration -Times 0 -Exactly
        }
        It 'in a preview request it only says what it would do' {
            $s = New-TestSetup
            $r = Invoke-Req (New-Req 'migration.run' @{} -Preview) $s.Path
            $r.ok | Should -BeTrue
            @($r.data.preview).Count | Should -BeGreaterThan 0
            Should -Invoke Invoke-MirrorMigration -Times 0 -Exactly
        }
    }
}

Describe 'Invoke-GuiRequest: stop, start, remove from list' {
    BeforeAll {
        function Set-TestRaw {
            param($S, [scriptblock]$Change)
            $raw = Get-RawMirrorConfig -Path $S.Path
            & $Change $raw
            [IO.File]::WriteAllText($S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        }
        function Set-TestState { param($S, [scriptblock]$Change) $st = Get-MirrorState -StateDir $S.StateDir; & $Change $st; Save-MirrorState -StateDir $S.StateDir -State $st }
        function Get-TestEntry {
            param($S, [string]$Name, [switch]$Private)
            $key = 'Pairs'; if ($Private) { $key = 'PrivatePaths' }
            @(@((Get-RawMirrorConfig -Path $S.Path)[$key]) | Where-Object { $_ -and $_.Name -eq $Name }) | Select-Object -First 1
        }
        function New-NestedSetup {
            # Docs (pair) > Docs\Sub (pair) and Docs\Lock (encrypted), each with an Id. -Stopped stops all three.
            param([switch]$Stopped, [switch]$Private, [switch]$ShortRoot)
            $s = New-TestSetup -Tree -Private:$Private -ShortRoot:$ShortRoot
            $sub = Join-Path $s.Docs 'Sub'; $lock = Join-Path $s.Docs 'Lock'
            New-Item -ItemType Directory -Path $lock -Force | Out-Null
            $stop = [bool]$Stopped
            Set-TestRaw $s {
                param($raw)
                @($raw.Pairs)[0].Id = (New-FolderId)
                $raw.Pairs = @(@($raw.Pairs) + @(@{ Name = 'Sub'; Local = $sub; Remote = (Get-PlainPlace -Path $sub); Priority = 2; Id = (New-FolderId) }))
                $raw.PrivatePaths = @(@($raw.PrivatePaths) + @(@{ Path = $lock; Name = 'Lock'; Id = (New-FolderId) }))
                if ($stop) {
                    foreach ($e in @(@($raw.Pairs) + @($raw.PrivatePaths))) { if ($e -and ([string]$e.Name -ne 'Photos')) { $e.Stopped = $true } }
                }
            }
            $s | Add-Member -NotePropertyName Sub -NotePropertyValue $sub
            $s | Add-Member -NotePropertyName Lock -NotePropertyValue $lock
            $s
        }
    }
    BeforeEach {
        Mock Invoke-GuiRclone { throw 'rclone must not run in unit tests' }
        Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
        Mock Invoke-RcloneOutput { throw 'rclone must not run in unit tests' }
        Mock Invoke-Rclone { throw 'rclone must not run in unit tests' }
        Mock ConvertTo-EncryptedNames {
            $t = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
            foreach ($n in $Names) { $t[$n] = 'enc' + $n }
            $t
        }
        Mock Test-RcloneInstalled { $true }
        Mock Test-SyncRunning { $false }
        Mock Start-GuiDetached { throw 'process start in unit test' }
        Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready'; NextRun = $null } }
    }

    It 'folders.stop marks the folder and every set-up folder under it, keeps them in the config and deletes nothing' {
        $s = New-NestedSetup
        [IO.File]::WriteAllText((Join-Path $s.Docs 'a.txt'), 'a')
        [IO.File]::WriteAllText((Join-Path $s.Lock 'b.txt'), 'b')
        $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; private = $false }) $s.Path
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeTrue
        @($r.data.stopped | Sort-Object) | Should -Be @('Docs', 'Lock', 'Sub')
        (Get-TestEntry $s 'Docs').Stopped | Should -BeTrue
        (Get-TestEntry $s 'Sub').Stopped | Should -BeTrue
        (Get-TestEntry $s 'Lock' -Private).Stopped | Should -BeTrue
        $raw = Get-RawMirrorConfig -Path $s.Path
        @($raw.Pairs).Count | Should -Be 2
        @($raw.PrivatePaths).Count | Should -Be 1
        Test-Path -LiteralPath (Join-Path $s.Docs 'a.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $s.Lock 'b.txt') | Should -BeTrue
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
        Should -Invoke Invoke-Rclone -Times 0 -Exactly
    }
    Context 'folders.stop with PikPak deletion' {
        BeforeEach {
            $script:stopPurgeExit = 0
            $script:stopListing = @()
            $script:photosRaw = 'encPhotos'
            Mock ConvertTo-EncryptedNames {
                $namesByPlain = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
                foreach ($n in $Names) {
                    $namesByPlain[$n] = if ($n -ceq 'Photos') { $script:photosRaw } else { 'enc' + $n }
                }
                $namesByPlain
            }
            Mock Invoke-GuiRclone { New-RcloneResult -Output $script:stopListing } -ParameterFilter { $RcloneArgs[0] -eq 'lsf' }
            Mock Invoke-Rclone { New-RcloneResult -ExitCode $script:stopPurgeExit } -ParameterFilter { $Arguments[0] -eq 'purge' }
        }
        It 'purges the stopped subtree and keeps the PC files' {
            $s = New-NestedSetup
            $file = Join-Path $s.Lock 'keep.txt'
            [IO.File]::WriteAllText($file, 'keep')
            $target = 'pikpak:PC-Mirror/' + (Get-PlainPlace -Path $s.Docs)
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; deleteRemote = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.remote.deleted | Should -BeTrue
            (Get-TestEntry $s 'Sub').Stopped | Should -BeTrue
            [IO.File]::ReadAllText($file) | Should -BeExactly 'keep'
            Should -Invoke Invoke-Rclone -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'purge' -and $Arguments[1] -eq $target }
            $view = Invoke-Req (New-Req 'activity.get' @{ filter = 'synced'; sort = 'newest'; type = 'removal' }) $s.Path
            $view.data.events.Count | Should -Be 1
            $view.data.events[0].Path | Should -BeExactly 'Docs'
            $view.data.events[0].Scope | Should -BeExactly 'folder'
            $view.data.events[0].Outcome | Should -BeExactly 'removed'
        }
        It 'purges only the stopped subfolder beneath a configured parent' -ForEach @(
            @{ Name = 'Sub'; Private = $false; RawLeaf = 'Sub'; Sibling = 'Lock' },
            @{ Name = 'Lock'; Private = $true; RawLeaf = 'encLock'; Sibling = 'Sub' }
        ) {
            $s = New-NestedSetup
            $file = Join-Path $s.$Name 'keep.txt'
            [IO.File]::WriteAllText($file, 'keep')
            $target = 'pikpak:PC-Mirror/' + (Get-PlainPlace -Path $s.Docs) + '/' + $RawLeaf
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = $Name; private = $Private; deleteRemote = $true }) $s.Path
            $r.ok | Should -BeTrue -Because ('the stop request should succeed. Bridge error: {0}' -f $r.error.message)
            $r.data.remote.deleted | Should -BeTrue
            (Get-TestEntry $s $Name -Private:$Private).Stopped | Should -BeTrue
            (Get-TestEntry $s 'Docs').Stopped | Should -BeFalse
            (Get-TestEntry $s $Sibling -Private:(-not $Private)).Stopped | Should -BeFalse
            $config = Get-MirrorConfig -Path $s.Path
            $parent = Get-SyncRegions -Config $config | Where-Object Name -eq 'Docs'
            $parent.Excludes.PcRel | Should -Contain $Name
            [IO.File]::ReadAllText($file) | Should -BeExactly 'keep'
            Should -Invoke Invoke-Rclone -Times 1 -Exactly
            Should -Invoke Invoke-Rclone -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'purge' -and $Arguments[1] -eq $target }
        }
        It 'keeps the stop saved but protects a parent marker found inside the selected subfolder' {
            $s = New-NestedSetup
            $id = (Get-TestEntry $s 'Docs').Id
            $script:stopMarker = '{"app":"pikpak-mirror","version":1,"id":"' + $id + '","kind":"plain","name":"Docs"}'
            $script:stopListing = @('.pikpak-sync.json')
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($script:stopMarker) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Sub'; deleteRemote = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.remote.deleted | Should -BeFalse
            $r.data.remote.error | Should -Match 'belongs|belonging'
            (Get-TestEntry $s 'Sub').Stopped | Should -BeTrue
            (Get-TestEntry $s 'Docs').Stopped | Should -BeFalse
            Should -Invoke Invoke-Rclone -Times 0 -Exactly
        }
        It 'refuses an independently configured equal or enclosing PikPak path before saving' -ForEach @(
            @{ Nested = $false }, @{ Nested = $true }
        ) {
            $s = New-TestSetup -Tree -Private
            $script:photosRaw = 'dOcS'
            if ($Nested) {
                $sub = Join-Path $s.Docs 'Sub'
                Set-TestRaw $s { param($raw)
                    $raw.Pairs[0].Local = $sub
                    $raw.Pairs[0].Remote = Get-PlainPlace -Path $sub
                }
            }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; deleteRemote = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
            [IO.File]::ReadAllText($s.Path) | Should -BeExactly $before
            Should -Invoke Invoke-Rclone -Times 0 -Exactly
        }
        It 'keeps the stop saved when an independent PikPak folder is inside the target' {
            $s = New-TestSetup -Tree -Private
            $script:photosRaw = 'dOcS'
            $sub = Join-Path $s.Docs 'Sub'
            Set-TestRaw $s { param($raw)
                $raw.Pairs[0].Local = $sub
                $raw.Pairs[0].Remote = Get-PlainPlace -Path $sub
                $raw.Pairs[0].Stopped = $true
            }
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Photos'; private = $true; deleteRemote = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            $r.data.remote.deleted | Should -BeFalse
            $r.data.remote.error | Should -Not -BeNullOrEmpty
            (Get-TestEntry $s 'Photos' -Private).Stopped | Should -BeTrue
            Should -Invoke Invoke-Rclone -Times 0 -Exactly
        }
        It 'keeps the stop saved when the top marker belongs to a different configured folder' {
            $s = New-TestSetup -Tree -Private
            $id = New-FolderId
            Set-TestRaw $s { param($raw) $raw.Pairs[0].Id = $id }
            $script:stopMarker = '{"app":"pikpak-mirror","version":1,"id":"' + $id + '","kind":"encrypted","name":"Fixture"}'
            $script:stopListing = @('enc.pikpak-encrypted.json')
            Mock Invoke-GuiRclone { New-RcloneResult -Output @($script:stopMarker) } -ParameterFilter { $RcloneArgs[0] -eq 'cat' }
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Photos'; private = $true; deleteRemote = $true }) $s.Path
            $r.data.saved | Should -BeTrue
            $r.data.remote.deleted | Should -BeFalse
            $r.data.remote.error | Should -Match 'another configured folder'
            Should -Invoke Invoke-Rclone -Times 0 -Exactly
        }
        It 'purges an encrypted folder through the plain remote with the scrambled name' {
            $s = New-TestSetup -Tree -Private
            $script:photosRaw = 'zq9k2'
            $target = 'pikpak:PC-Mirror/' + (Get-PlainPlace -Path $s.Root) + '/zq9k2'
            Mock Write-GuiLog { }
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Photos'; private = $true; deleteRemote = $true }) $s.Path
            $r.data.remote.deleted | Should -BeTrue
            Should -Invoke Invoke-Rclone -Times 1 -Exactly -ParameterFilter { $Arguments[1] -eq $target }
            Should -Invoke Write-GuiLog -Times 0 -ParameterFilter { $Message -match 'Photos' }
        }
        It 'refuses a drive-root target before saving' {
            $s = New-TestSetup -Tree
            $driveRoot = [IO.Path]::GetPathRoot($s.Docs)
            Set-TestRaw $s { param($raw)
                $raw.Pairs[0].Local = $driveRoot
                $raw.Pairs[0].Remote = Get-PlainPlace -Path $driveRoot
            }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; deleteRemote = $true }) $s.Path
            $r.error.code | Should -Be 'refused'
            [IO.File]::ReadAllText($s.Path) | Should -BeExactly $before
            Should -Invoke Invoke-Rclone -Times 0 -Exactly
        }
        It 'refuses deletion during a sync before saving' {
            $s = New-TestSetup -Tree
            Mock Test-SyncRunning { $true }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; deleteRemote = $true }) $s.Path
            $r.error.code | Should -Be 'locked'
            [IO.File]::ReadAllText($s.Path) | Should -BeExactly $before
            Should -Invoke Invoke-Rclone -Times 0 -Exactly
        }
        It 'refuses an unresolved name before saving' {
            $s = New-TestSetup -Tree -Private
            Mock ConvertTo-EncryptedNames { throw 'crypt-names-failed: missing name for Photos' }
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Photos'; private = $true; deleteRemote = $true }) $s.Path
            $r.error.code | Should -Be 'remote-failed'
            [IO.File]::ReadAllText($s.Path) | Should -BeExactly $before
            Should -Invoke Invoke-Rclone -Times 0 -Exactly
        }
        It 'previews the stop and deletion without saving or listing the remote' {
            $s = New-TestSetup -Tree
            $before = [IO.File]::ReadAllText($s.Path)
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; deleteRemote = $true } -Preview) $s.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeFalse
            $r.data.preview.Count | Should -Be 2
            [IO.File]::ReadAllText($s.Path) | Should -BeExactly $before
            Should -Invoke Invoke-Rclone -Times 0 -Exactly
            Should -Invoke Invoke-GuiRclone -Times 0 -Exactly
            Get-LatestPurgeActivity (Join-Path $s.Root 'state') | Should -BeNullOrEmpty
        }
        It 'reports a saved stop after purge failure and returns already gone when the guarded retry finds it gone' {
            $s = New-TestSetup -Tree
            $script:stopPurgeExit = 1
            (Invoke-Req (New-Req 'folders.deleteRemote' @{ name = 'Docs' }) $s.Path).error.code | Should -Be 'refused'
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; deleteRemote = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.saved | Should -BeTrue
            $r.data.remote.deleted | Should -BeFalse
            $r.data.remote.error | Should -Not -BeNullOrEmpty
            (Get-TestEntry $s 'Docs').Stopped | Should -BeTrue
            (Get-LatestPurgeActivity (Join-Path $s.Root 'state')).Outcome | Should -BeExactly 'failed'
            $script:stopPurgeExit = 3
            $retry = Invoke-Req (New-Req 'folders.deleteRemote' @{ name = 'Docs' }) $s.Path
            $retry.ok | Should -BeTrue
            $retry.data.alreadyGone | Should -BeTrue
            Should -Invoke Invoke-Rclone -Times 2 -Exactly -ParameterFilter { $Arguments[0] -eq 'purge' }
            $removal = @{ filter = 'all'; sort = 'newest'; type = 'removal' }
            $view = (Invoke-Req (New-Req 'activity.get' $removal) $s.Path).data
            $view.events.Count | Should -Be 1
            $view.events[0].Outcome | Should -BeExactly 'already-gone'
            $removal.filter = 'synced'
            (Invoke-Req (New-Req 'activity.get' $removal) $s.Path).data.events.Count | Should -Be 0
        }
        It 'exposes an active folder purge before rclone returns and records a thrown purge as failed' {
            $s = New-TestSetup -Tree
            $script:purgeFixtureState = Join-Path $s.Root 'state'
            $script:purgeDuringCall = $null
            Mock Invoke-Rclone {
                $ctx = @{ Config = @{ StateDir = $script:purgeFixtureState }; Args = @{ sort = 'newest'; type = 'removal' } }
                $script:purgeDuringCall = Invoke-GuiActionActivityGet -Ctx $ctx
                throw 'raw failure detail that must not be in activity'
            } -ParameterFilter { $Arguments[0] -eq 'purge' }
            $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; deleteRemote = $true }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.remote.deleted | Should -BeFalse
            $script:purgeDuringCall.purge.Kind | Should -BeExactly 'active'
            $script:purgeDuringCall.purge.Phase | Should -BeExactly 'deleting'
            $script:purgeDuringCall.events.Count | Should -Be 0
            $job = Get-LatestPurgeActivity $script:purgeFixtureState
            $job.Outcome | Should -BeExactly 'failed'
            ($job | ConvertTo-Json) | Should -Not -Match 'raw failure detail|PC-Mirror|pikpak:'
        }
        It 'does not journal stop alone or a refused deletion' {
            $s = New-TestSetup -Tree
            (Invoke-Req (New-Req 'folders.deleteRemote' @{ name = 'Docs' }) $s.Path).error.code | Should -BeExactly 'refused'
            (Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs' }) $s.Path).ok | Should -BeTrue
            Get-LatestPurgeActivity (Join-Path $s.Root 'state') | Should -BeNullOrEmpty
            Should -Invoke Invoke-Rclone -Times 0 -Exactly
        }
    }
    It 'folders.stop of an encrypted folder inside a synced one writes its missing encrypted ID file' {
        $s = New-NestedSetup
        $file = Join-Path $s.Lock '.pikpak-encrypted.json'
        Test-Path -LiteralPath $file | Should -BeFalse
        $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Lock'; private = $true }) $s.Path
        $r.ok | Should -BeTrue
        @($r.data.stopped) | Should -Be @('Lock')
        Test-Path -LiteralPath $file | Should -BeTrue
        (Read-FolderMarker -Path $s.Lock).Id | Should -Be ([string](Get-TestEntry $s 'Lock' -Private).Id)
        (Get-TestEntry $s 'Docs').ContainsKey('Stopped') | Should -BeFalse
    }
    It 'folders.stop refuses a folder that is stopped already, and refuses while a sync runs (locked)' {
        $s = New-NestedSetup
        (Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; private = $false }) $s.Path).ok | Should -BeTrue
        $before = [IO.File]::ReadAllText($s.Path)
        $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; private = $false }) $s.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be "'Docs' is stopped already."
        $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Sub'; private = $false }) $s.Path
        $r.error.message | Should -Be "'Sub' is stopped already."
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        $t = New-NestedSetup
        Mock Test-SyncRunning { $true }
        $before = [IO.File]::ReadAllText($t.Path)
        $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; private = $false }) $t.Path
        $r.error.code | Should -Be 'locked'
        [IO.File]::ReadAllText($t.Path) | Should -Be $before
    }
    It 'folders.start clears only the folder; with all, every folder under it' {
        $s = New-NestedSetup -Stopped
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false }) $s.Path
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeTrue
        @($r.data.started) | Should -Be @('Docs')
        (Get-TestEntry $s 'Docs').ContainsKey('Stopped') | Should -BeFalse
        (Get-TestEntry $s 'Sub').Stopped | Should -BeTrue
        (Get-TestEntry $s 'Lock' -Private).Stopped | Should -BeTrue
        $t = New-NestedSetup -Stopped
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false; all = $true }) $t.Path
        $r.ok | Should -BeTrue
        @($r.data.started | Sort-Object) | Should -Be @('Docs', 'Lock', 'Sub')
        (Get-TestEntry $t 'Docs').ContainsKey('Stopped') | Should -BeFalse
        (Get-TestEntry $t 'Sub').ContainsKey('Stopped') | Should -BeFalse
        (Get-TestEntry $t 'Lock' -Private).ContainsKey('Stopped') | Should -BeFalse
        # all on a running folder starts what is stopped under it
        (Invoke-Req (New-Req 'folders.stop' @{ name = 'Sub'; private = $false }) $t.Path).ok | Should -BeTrue
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false; all = $true }) $t.Path
        @($r.data.started) | Should -Be @('Sub')
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false }) $t.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be "'Docs' is not stopped."
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false; all = $true }) $t.Path
        $r.error.message | Should -Be "Nothing in 'Docs' is stopped."
    }
    It 'targeted start all inherits a child when its parent also starts' {
        $s = New-NestedSetup -Stopped
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; all = $true }) $s.Path
        $r.ok | Should -BeTrue
        $data = $r.data | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        ($data.syncTargets -is [array]) | Should -BeTrue
        ($data.syncTargets | Sort-Object) -join ',' | Should -Be 'Docs,private:Lock'
        (Get-TestEntry $s 'Sub').ContainsKey('OwnRegion') | Should -BeFalse
        $saved = Get-MirrorState -StateDir $s.StateDir
        $saved.Pairs['Docs'].GuardedResync | Should -BeTrue
        $saved.Pairs['private:Lock'].GuardedResync | Should -BeTrue
        $saved.Pairs.ContainsKey('Sub') | Should -BeFalse
    }

    It 'targeted start all owns a stopped child under an already active parent' {
        $s = New-NestedSetup
        Set-TestRaw $s { param($raw) ($raw.Pairs | Where-Object Name -eq 'Sub').Stopped = $true }
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; all = $true }) $s.Path
        $r.ok | Should -BeTrue
        $r.data.syncTargets -join ',' | Should -Be 'Sub'
        (Get-TestEntry $s 'Sub').OwnRegion | Should -BeTrue
        $saved = Get-MirrorState -StateDir $s.StateDir
        $saved.Pairs['Sub'].ResyncPending | Should -BeTrue
        $saved.Pairs['Sub'].GuardedResync | Should -BeTrue
        $saved.Pairs.ContainsKey('Docs') | Should -BeFalse
    }

    It 'targeted start one includes owned and other-kind descendants that become active' {
        $s = New-NestedSetup
        Set-TestRaw $s {
            param($raw)
            ($raw.Pairs | Where-Object Name -eq 'Docs').Stopped = $true
            ($raw.Pairs | Where-Object Name -eq 'Sub').OwnRegion = $true
        }
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs' }) $s.Path
        $r.ok | Should -BeTrue
        ($r.data.syncTargets | Sort-Object) -join ',' | Should -Be 'Docs,private:Lock,Sub'
        $saved = Get-MirrorState -StateDir $s.StateDir
        foreach ($key in 'Docs', 'Sub', 'private:Lock') {
            $saved.Pairs[$key].ResyncPending | Should -BeTrue
            $saved.Pairs[$key].GuardedResync | Should -BeTrue
        }
    }

    It 'Stage2Review targeted start guards the paused owner without creating a child region' {
        $s = New-NestedSetup
        Set-TestRaw $s {
            param($raw)
            ($raw.Pairs | Where-Object Name -eq 'Docs').Paused = $true
            ($raw.Pairs | Where-Object Name -eq 'Sub').Stopped = $true
        }
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Sub' }) $s.Path
        $r.ok | Should -BeTrue
        (Get-TestEntry $s 'Sub').ContainsKey('Stopped') | Should -BeFalse
        (Get-TestEntry $s 'Sub').ContainsKey('OwnRegion') | Should -BeFalse
        @($r.data.syncTargets | Where-Object { $_ }).Count | Should -Be 0
        ($r.data.syncDeferred -is [array]) | Should -BeTrue
        $r.data.syncDeferred[0].name | Should -Be 'Sub'
        $r.data.syncDeferred[0].reason | Should -Match 'Docs.*resum'
        $saved = Get-MirrorState -StateDir $s.StateDir
        $saved.Pairs['Docs'].ResyncPending | Should -BeTrue
        $saved.Pairs['Docs'].GuardedResync | Should -BeTrue
        $saved.Pairs.ContainsKey('Sub') | Should -BeFalse
    }

    It 'Stage2Review targeted start guards a paused independent root through Resume' {
        $s = New-NestedSetup -Stopped
        Set-TestRaw $s { param($raw) ($raw.Pairs | Where-Object Name -eq 'Docs').Paused = $true }
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs' }) $s.Path
        $r.ok | Should -BeTrue
        $r.data.syncTargets.Count | Should -Be 0
        $r.data.syncDeferred[0].name | Should -Be 'Docs'
        (Get-TestEntry $s 'Docs').ContainsKey('Stopped') | Should -BeFalse
        (Get-TestEntry $s 'Docs').Paused | Should -BeTrue
        $saved = Get-MirrorState -StateDir $s.StateDir
        $saved.Pairs['Docs'].ResyncPending | Should -BeTrue
        $saved.Pairs['Docs'].GuardedResync | Should -BeTrue
        (Invoke-Req (New-Req 'folders.resume' @{ name = 'Docs' }) $s.Path).ok | Should -BeTrue
        (Get-TestEntry $s 'Docs').ContainsKey('Paused') | Should -BeFalse
        $resumed = Get-MirrorState -StateDir $s.StateDir
        $resumed.Pairs['Docs'].ResyncPending | Should -BeTrue
        $resumed.Pairs['Docs'].GuardedResync | Should -BeTrue
    }

    It 'targeted start preview describes the new region without saving it' {
        $s = New-NestedSetup
        Set-TestRaw $s { param($raw) ($raw.Pairs | Where-Object Name -eq 'Sub').Stopped = $true }
        $before = [IO.File]::ReadAllText($s.Path)
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Sub' } -Preview) $s.Path
        $r.ok | Should -BeTrue
        [IO.File]::ReadAllText($s.Path) | Should -BeExactly $before
        (Get-MirrorState -StateDir $s.StateDir).Pairs.Count | Should -Be 0
        $r.data.preview -join "`n" | Should -Match 'Would sync .+ now \(only this folder\)'
        Should -Invoke Start-GuiDetached -Times 0 -Exactly
    }

    It 'folders.start sets ResyncPending on the started region roots only, before the config is saved' {
        $s = New-NestedSetup -Stopped
        Set-TestState $s { param($st) foreach ($k in 'Docs', 'Sub', 'private:Lock') { $st.Pairs[$k] = @{ Seeded = $true } } }
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false; all = $true }) $s.Path
        $r.ok | Should -BeTrue
        $st = Get-MirrorState -StateDir $s.StateDir
        $st.Pairs['Docs'].ResyncPending | Should -BeTrue
        $st.Pairs['private:Lock'].ResyncPending | Should -BeTrue
        $st.Pairs['Sub'].ContainsKey('ResyncPending') | Should -BeFalse
        # the state is written first: when the config cannot be saved, the folder stays stopped (a later resync is harmless)
        $t = New-NestedSetup -Stopped
        Set-TestState $t { param($st) $st.Pairs['Docs'] = @{ Seeded = $true } }
        Mock Save-GuiConfig { throw 'config write failed' }
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false }) $t.Path
        $r.ok | Should -BeFalse
        (Get-MirrorState -StateDir $t.StateDir).Pairs['Docs'].ResyncPending | Should -BeTrue
        (Get-TestEntry $t 'Docs').Stopped | Should -BeTrue
    }
    It 'folders.start refuses a folder inside a stopped one, naming the folder to start' {
        $s = New-NestedSetup -Stopped
        $before = [IO.File]::ReadAllText($s.Path)
        $docs = ConvertTo-MirrorPath $s.Docs
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Lock'; private = $true }) $s.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ("'Lock' is inside {0}, which is stopped. Start {0} first." -f $docs)
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Sub'; private = $false; all = $true }) $s.Path
        $r.error.message | Should -Be ("'Sub' is inside {0}, which is stopped. Start {0} first." -f $docs)
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'folders.start under a held sync lock is locked and changes neither the state nor the config' {
        $s = New-NestedSetup -Stopped
        Set-TestState $s { param($st) $st.Pairs['Docs'] = @{ Seeded = $true } }
        $before = [IO.File]::ReadAllText($s.Path)
        $h = Enter-MirrorLock -StateDir $s.StateDir
        try {
            $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false; all = $true }) $s.Path
        }
        finally { Exit-MirrorLock -Handle $h }
        $r.error.code | Should -Be 'locked'
        $r.error.message | Should -Be 'A sync is running right now. Try again when it has finished.'
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        (Get-MirrorState -StateDir $s.StateDir).Pairs['Docs'].ContainsKey('ResyncPending') | Should -BeFalse
        # the state cannot be saved: the config is not saved either
        Mock Save-MirrorState { throw 'state write failed' }
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false; all = $true }) $s.Path
        $r.ok | Should -BeFalse
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'folders.start keeps Paused: a stopped and paused folder is paused after Start' {
        $s = New-NestedSetup -Stopped
        Set-TestRaw $s { param($raw) @($raw.Pairs)[0].Paused = $true }
        (Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false }) $s.Path).ok | Should -BeTrue
        $e = Get-TestEntry $s 'Docs'
        $e.ContainsKey('Stopped') | Should -BeFalse
        $e.Paused | Should -BeTrue
    }
    It 'folders.forget removes a stopped top-level entry only, re-confirms encrypted folders, keeps markers' {
        $s = New-NestedSetup -Stopped -Private
        $docsF = @{ Kind = 'pair'; Name = 'Docs'; Local = $s.Docs; RemotePath = 'pikpak:PC-Mirror/x'; Id = [string](Get-TestEntry $s 'Docs').Id }
        $null = Write-FolderMarker -Folder $docsF -Now $script:Now
        $r = Invoke-Req (New-Req 'folders.forget' @{ name = 'Docs'; private = $false }) $s.Path
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeTrue
        $null -eq (Get-TestEntry $s 'Docs') | Should -BeTrue
        (Get-TestEntry $s 'Sub').Stopped | Should -BeTrue
        (Get-TestEntry $s 'Lock' -Private).Stopped | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $s.Docs '.pikpak-sync.json') | Should -BeTrue
        # an encrypted top-level folder: removed, the encrypted folders confirmed again, its ID file kept
        $photosF = @{ Kind = 'private'; Name = 'Photos'; Local = $s.Photos; RemotePath = 'private:Photos'; Id = (New-FolderId) }
        Set-TestRaw $s { param($raw) $p = @(@($raw.PrivatePaths) | Where-Object { $_.Name -eq 'Photos' })[0]; $p.Id = $photosF.Id }
        $null = Write-FolderMarker -Folder $photosF -Now $script:Now
        (Invoke-Req (New-Req 'folders.stop' @{ name = 'Photos'; private = $true }) $s.Path).ok | Should -BeTrue
        $r = Invoke-Req (New-Req 'folders.forget' @{ name = 'Photos'; private = $true }) $s.Path
        $r.ok | Should -BeTrue
        $null -eq (Get-TestEntry $s 'Photos' -Private) | Should -BeTrue
        $cfg = Get-MirrorConfig -Path $s.Path
        (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config $cfg)
        Test-Path -LiteralPath (Join-Path $s.Photos '.pikpak-encrypted.json') | Should -BeTrue
    }
    It 'folders.forget removes the state record and the bisync listings of the removed entry only' {
        $s = New-NestedSetup -Stopped -Private -ShortRoot
        Set-TestRaw $s { param($raw) @($raw.PrivatePaths | Where-Object { $_.Name -eq 'Photos' })[0].Stopped = $true }
        Set-TestState $s { param($st) foreach ($k in 'Docs', 'Sub', 'private:Photos') { $st.Pairs[$k] = @{ Seeded = $true; AcceptRemoteId = $true } } }
        $folders = @(Get-SyncFolders -Config (Get-MirrorConfig -Path $s.Path))
        $work = Join-Path $s.StateDir 'bisync'
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $files = @{}
        foreach ($n in 'Docs', 'Sub', 'Photos') {
            $f = @($folders | Where-Object { $_.Name -eq $n })[0]
            $files[$n] = Join-Path $work ((Get-FolderSessionName -Config (Get-MirrorConfig -Path $s.Path) -Folder $f) + '.path1.lst')
            [IO.File]::WriteAllText($files[$n], 'x')
        }
        (Invoke-Req (New-Req 'folders.forget' @{ name = 'Docs'; private = $false }) $s.Path).ok | Should -BeTrue
        $st = Get-MirrorState -StateDir $s.StateDir
        $st.Pairs.ContainsKey('Docs') | Should -BeFalse
        $st.Pairs['Sub'].Seeded | Should -BeTrue
        $st.Pairs['Sub'].AcceptRemoteId | Should -BeTrue
        Test-Path -LiteralPath $files['Docs'] | Should -BeFalse
        Test-Path -LiteralPath $files['Sub'] | Should -BeTrue
        Test-Path -LiteralPath $files['Photos'] | Should -BeTrue
        (Invoke-Req (New-Req 'folders.forget' @{ name = 'Photos'; private = $true }) $s.Path).ok | Should -BeTrue
        (Get-MirrorState -StateDir $s.StateDir).Pairs.ContainsKey('private:Photos') | Should -BeFalse
        Test-Path -LiteralPath $files['Photos'] | Should -BeFalse
        Test-Path -LiteralPath $files['Sub'] | Should -BeTrue
    }
    It 'folders.forget under a held sync lock, or when the state cannot be saved, saves no config' {
        $s = New-NestedSetup -Stopped
        Set-TestState $s { param($st) $st.Pairs['Docs'] = @{ Seeded = $true } }
        $before = [IO.File]::ReadAllText($s.Path)
        $h = Enter-MirrorLock -StateDir $s.StateDir
        try { $r = Invoke-Req (New-Req 'folders.forget' @{ name = 'Docs'; private = $false }) $s.Path }
        finally { Exit-MirrorLock -Handle $h }
        $r.error.code | Should -Be 'locked'
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        (Get-MirrorState -StateDir $s.StateDir).Pairs.ContainsKey('Docs') | Should -BeTrue
        Mock Save-MirrorState { throw 'state write failed' }
        $r = Invoke-Req (New-Req 'folders.forget' @{ name = 'Docs'; private = $false }) $s.Path
        $r.ok | Should -BeFalse
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'folders.stop logs a failed encrypted ID file by the folder Id only and warns' {
        $s = New-NestedSetup
        $script:stopLogs = @()
        Mock Write-GuiLog { $script:stopLogs += [string]$Message }
        Mock Write-FolderMarker { throw ("Access to the path '{0}' is denied." -f (Join-Path $Folder.Local '.pikpak-encrypted.json')) }
        $id = [string](Get-TestEntry $s 'Lock' -Private).Id
        $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; private = $false }) $s.Path
        $r.ok | Should -BeTrue
        $r.warning | Should -Be "'Lock' was stopped, but its ID file couldn't be written; it stays out of syncs."
        (Get-TestEntry $s 'Lock' -Private).Stopped | Should -BeTrue
        @($script:stopLogs).Count | Should -Be 1
        $script:stopLogs[0] | Should -Match ([regex]::Escape($id))
        $script:stopLogs[0] | Should -Not -Match 'Lock'
        $script:stopLogs[0] | Should -Not -Match ([regex]::Escape($s.Docs))
    }
    It 'folders.forget refuses a folder that is not stopped, and a nested stopped one' {
        $s = New-NestedSetup
        $before = [IO.File]::ReadAllText($s.Path)
        $r = Invoke-Req (New-Req 'folders.forget' @{ name = 'Docs'; private = $false }) $s.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be "Stop 'Docs' first. Remove from list is for stopped folders."
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        $t = New-NestedSetup -Stopped
        $before = [IO.File]::ReadAllText($t.Path)
        $docs = ConvertTo-MirrorPath $t.Docs
        $r = Invoke-Req (New-Req 'folders.forget' @{ name = 'Lock'; private = $true }) $t.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ("'Lock' is inside {0}, so it stays on the list; otherwise {0} would sync it again." -f $docs)
        [IO.File]::ReadAllText($t.Path) | Should -Be $before
    }
    It 'preview of stop, start and forget changes neither the config nor the state' {
        $s = New-NestedSetup
        Set-TestState $s { param($st) $st.Pairs['Docs'] = @{ Seeded = $true } }
        $stateFile = Join-Path $s.StateDir 'state.json'
        $before = [IO.File]::ReadAllText($s.Path)
        $stateBefore = [IO.File]::ReadAllText($stateFile)
        $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; private = $false } -Preview) $s.Path
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeFalse
        @($r.data.preview) | Should -Be @("Would stop syncing 'Docs' and the 2 set-up folder(s) inside it. Nothing is deleted on this PC or in PikPak.")
        $r = Invoke-Req (New-Req 'folders.stop' @{ name = 'Sub'; private = $false } -Preview) $s.Path
        @($r.data.preview) | Should -Be @("Would stop syncing 'Sub'. Nothing is deleted on this PC or in PikPak.")
        Test-Path -LiteralPath (Join-Path $s.Lock '.pikpak-encrypted.json') | Should -BeFalse
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        (Invoke-Req (New-Req 'folders.stop' @{ name = 'Docs'; private = $false }) $s.Path).ok | Should -BeTrue
        $before = [IO.File]::ReadAllText($s.Path)
        $stateBefore = [IO.File]::ReadAllText($stateFile)
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Docs'; private = $false; all = $true } -Preview) $s.Path
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeFalse
        foreach ($name in 'Docs', 'Sub', 'Lock') {
            @($r.data.preview) | Should -Contain "Would start '$name'. Its first sync merges both sides and deletes nothing."
        }
        foreach ($name in 'Docs', 'Lock') {
            @($r.data.preview) | Should -Contain "Would sync '$name' now (only this folder)."
        }
        @($r.data.preview) | Should -Not -Contain "Would sync 'Sub' now (only this folder)."
        [IO.File]::ReadAllText($s.Path) | Should -BeExactly $before
        [IO.File]::ReadAllText($stateFile) | Should -BeExactly $stateBefore
        $r = Invoke-Req (New-Req 'folders.forget' @{ name = 'Docs'; private = $false } -Preview) $s.Path
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeFalse
        @($r.data.preview) | Should -Be @("Would remove 'Docs' from the list. Nothing is deleted on this PC or in PikPak.")
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        [IO.File]::ReadAllText($stateFile) | Should -Be $stateBefore
    }
    It 'folders.pause, folders.convertReview and sync.repair refuse a stopped folder; folders.resume does not' {
        $s = New-NestedSetup -Stopped
        $r = Invoke-Req (New-Req 'folders.pause' @{ name = 'Docs'; private = $false }) $s.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be "'Docs' is stopped. Start sync first."
        $r = Invoke-Req (New-Req 'folders.pause' @{ name = 'Lock'; private = $true }) $s.Path
        $r.error.message | Should -Be "'Lock' is stopped. Start sync first."
        $c = New-TestSetup -Tree
        Set-TestRaw $c { param($raw) @($raw.Pairs)[0].Stopped = $true }
        $r = Invoke-Req (New-Req 'folders.convertReview' @{ path = $c.Docs; to = 'encrypted' }) $c.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be 'Start Docs first, then change it.'
        $r = Invoke-Req (New-Req 'sync.repair' @{ name = 'Docs'; private = $false }) $s.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be "'Docs' is stopped. Start sync first."
        Set-TestRaw $s { param($raw) @($raw.Pairs)[0].Paused = $true }
        $r = Invoke-Req (New-Req 'folders.resume' @{ name = 'Docs'; private = $false }) $s.Path
        $r.ok | Should -BeTrue
        $e = Get-TestEntry $s 'Docs'
        $e.ContainsKey('Paused') | Should -BeFalse
        $e.Stopped | Should -BeTrue
    }
    It 'Repair of a folder nested in one of the same kind resyncs that one' {
        $s = New-NestedSetup
        Mock Start-GuiDetached { }
        # Sub is a pair inside the pair Docs: Docs's region syncs it, so Docs is the one resynced
        $r = Invoke-Req (New-Req 'sync.repair' @{ name = 'Sub'; private = $false }) $s.Path
        $r.ok | Should -BeTrue
        $r.data.started | Should -BeTrue
        Should -Invoke Start-GuiDetached -Times 1 -Exactly -ParameterFilter { $Arguments -match '-Resync Docs$' }
        $p = @((Invoke-Req (New-Req 'sync.repair' @{ name = 'Sub'; private = $false } -Preview) $s.Path).data.preview)
        $p[0] | Should -Match "^Would repair 'Sub' \(synced as part of 'Docs'\): conhost\.exe .* -Resync Docs$"
        # the region root itself, and an encrypted folder inside it (another kind: its own region)
        $p = @((Invoke-Req (New-Req 'sync.repair' @{ name = 'Docs'; private = $false } -Preview) $s.Path).data.preview)
        $p[0] | Should -Match "^Would repair 'Docs': conhost\.exe .* -Resync Docs$"
        $p = @((Invoke-Req (New-Req 'sync.repair' @{ name = 'Lock'; private = $true } -Preview) $s.Path).data.preview)
        $p[0] | Should -Match "^Would repair 'Lock': conhost\.exe .* -Resync private:Lock$"
        $r = Invoke-Req (New-Req 'sync.repair' @{ name = 'Lock'; private = $true }) $s.Path
        $r.ok | Should -BeTrue
        Should -Invoke Start-GuiDetached -Times 1 -Exactly -ParameterFilter { $Arguments -match '-Resync private:Lock$' }
    }
    It 'Repair of a folder inside a stopped one names the stopped parent' {
        $s = New-NestedSetup
        Set-TestRaw $s { param($raw) @($raw.Pairs | Where-Object { $_.Name -eq 'Docs' })[0].Stopped = $true }
        $r = Invoke-Req (New-Req 'sync.repair' @{ name = 'Sub'; private = $false }) $s.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ("'Sub' is inside {0}, which is stopped. Start {0} first." -f $s.Docs)
        $r = Invoke-Req (New-Req 'sync.repair' @{ name = 'Docs'; private = $false }) $s.Path
        $r.error.message | Should -Be "'Docs' is stopped. Start sync first."
    }
    It 'folders.remove, private.remove and private.add are unknown actions now (bad-request)' {
        $s = New-TestSetup -Private
        $before = [IO.File]::ReadAllText($s.Path)
        (Invoke-Req (New-Req 'folders.remove' @{ name = 'Docs' }) $s.Path).error.code | Should -Be 'bad-request'
        (Invoke-Req (New-Req 'private.remove' @{ path = $s.Photos }) $s.Path).error.code | Should -Be 'bad-request'
        # private.add is retired too: it skipped the scan for set-up subfolders; folders.add with encrypted adds
        (Invoke-Req (New-Req 'private.add' @{ path = $s.Other }) $s.Path).error.code | Should -Be 'bad-request'
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
}

Describe 'Invoke-GuiRequest: folders.tree' {
    BeforeAll {
        function Set-TestRaw {
            param($S, [scriptblock]$Change)
            $raw = Get-RawMirrorConfig -Path $S.Path
            & $Change $raw
            [IO.File]::WriteAllText($S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        }
        function New-TreeSetup {
            # Docs (pair, with an Id) > Sub (pair, Stopped) and Plain\Inner (not set up).
            $s = New-TestSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'
            New-Item -ItemType Directory -Path (Join-Path $s.Docs 'Plain\Inner') -Force | Out-Null
            Set-TestRaw $s {
                param($raw)
                @($raw.Pairs)[0].Id = (New-FolderId)
                $raw.Pairs = @(@($raw.Pairs) + @(@{ Name = 'Sub'; Local = $sub; Remote = (Get-PlainPlace -Path $sub); Priority = 2; Id = (New-FolderId); Stopped = $true }))
            }
            $s
        }
        function Get-TestLogText {
            param($S)
            $logs = @(Get-ChildItem -LiteralPath (Join-Path $S.StateDir 'logs') -File -Recurse -ErrorAction SilentlyContinue | Get-Content -Raw)
            ($logs -join "`n")
        }
        function Find-TreeChild { param($R, [string]$Name) @($R.data.children | Where-Object { $_.name -eq $Name }) | Select-Object -First 1 }
    }
    BeforeEach {
        Mock Invoke-GuiRclone { throw 'rclone must not run in unit tests' }
        Mock Invoke-RcloneOutput { throw 'rclone must not run in unit tests' }
        Mock Invoke-Rclone { throw 'rclone must not run in unit tests' }
        Mock Invoke-RcloneCaptured { throw 'rclone must not run in unit tests' }
        Mock Test-RcloneInstalled { $true }
        Mock Test-SyncRunning { $false }
        Mock Start-GuiDetached { throw 'process start in unit test' }
    }

    It 'lists one level of a set-up folder and of a folder under it' {
        $s = New-TreeSetup
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs }) $s.Path
        $r.ok | Should -BeTrue
        $r.data.path | Should -Be (ConvertTo-MirrorPath $s.Docs)
        $r.data.missing | Should -BeFalse
        $r.data.unreadable | Should -BeFalse
        $r.data.complete | Should -BeTrue
        $r.data.more | Should -Be 0
        @($r.data.children | ForEach-Object { $_.name }) | Should -Be @('Plain', 'Sub')
        $plain = Find-TreeChild $r 'Plain'
        $plain.hasChildren | Should -BeTrue
        $plain.link | Should -BeFalse
        $plain.missing | Should -BeFalse
        $plain.unreadable | Should -BeFalse
        $plain.path | Should -Be (Join-Path (ConvertTo-MirrorPath $s.Docs) 'Plain')
        (Find-TreeChild $r 'Sub').hasChildren | Should -BeFalse
        $r2 = Invoke-Req (New-Req 'folders.tree' @{ path = (Join-Path $s.Docs 'Plain') }) $s.Path
        $r2.ok | Should -BeTrue
        @($r2.data.children | ForEach-Object { $_.name }) | Should -Be @('Inner')
        (Find-TreeChild $r2 'Inner').hasChildren | Should -BeFalse
    }
    It 'children is an array even for a folder with no subfolders' {
        $s = New-TreeSetup
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = (Join-Path $s.Docs 'Plain\Inner') }) $s.Path
        $r.ok | Should -BeTrue
        ($r.data.children -is [array]) | Should -BeTrue
        @($r.data.children).Count | Should -Be 0
    }
    It 'finds the folder whatever the spelling: case, trailing backslash, non-ASCII' {
        $s = New-TreeSetup
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = ($s.Docs.ToUpperInvariant() + '\') }) $s.Path
        $r.ok | Should -BeTrue
        @($r.data.children | ForEach-Object { $_.name }) | Should -Be @('Plain', 'Sub')
        $nhac = 'Nh' + [char]0x1EA1 + 'c'
        New-Item -ItemType Directory -Path (Join-Path $s.Docs ($nhac + '\Deep')) -Force | Out-Null
        $spelled = $s.Docs + '\' + $nhac.ToUpperInvariant() + '\'
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $spelled }) $s.Path
        $r.ok | Should -BeTrue
        @($r.data.children | ForEach-Object { $_.name }) | Should -Be @('Deep')
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = ($s.Docs.Replace('\', '/') + '/Plain/') }) $s.Path
        $r.ok | Should -BeTrue
        @($r.data.children | ForEach-Object { $_.name }) | Should -Be @('Inner')
    }
    It 'refuses a folder that is not inside a folder you sync, and a link' {
        $s = New-TreeSetup
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Other }) $s.Path
        $r.ok | Should -BeFalse
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ('{0} is not inside a folder you sync.' -f (ConvertTo-MirrorPath $s.Other))
        # a sibling whose name starts like a set-up folder is not inside it
        $near = $s.Docs + 'X'
        New-Item -ItemType Directory -Path $near -Force | Out-Null
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $near }) $s.Path
        $r.error.code | Should -Be 'refused'
        $loop = Join-Path $s.Docs 'Loop'
        $null = New-Item -ItemType Junction -Path $loop -Target $s.Docs
        try {
            $r = Invoke-Req (New-Req 'folders.tree' @{ path = $loop }) $s.Path
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -Be ('{0} is a link. PikPak Sync does not follow links.' -f (ConvertTo-MirrorPath $loop))
            # the link is listed as a link under its parent
            $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs }) $s.Path
            (Find-TreeChild $r 'Loop').link | Should -BeTrue
            (Find-TreeChild $r 'Loop').hasChildren | Should -BeFalse
        }
        finally { [IO.Directory]::Delete($loop) }
        # no folder given, and a relative path, are bad requests
        (Invoke-Req (New-Req 'folders.tree' @{}) $s.Path).error.code | Should -Be 'bad-request'
        (Invoke-Req (New-Req 'folders.tree' @{ path = 'Docs' }) $s.Path).error.code | Should -Be 'bad-request'
    }
    It 'refuses a path that lies under a link, changes nothing and lists nothing' {
        $s = New-TreeSetup
        $loop = Join-Path $s.Docs 'Loop'
        $null = New-Item -ItemType Junction -Path $loop -Target $s.Docs
        $before = [IO.File]::ReadAllText($s.Path)
        try {
            # Docs\Loop\Plain is Docs\Plain through the junction; Docs\Loop\Plain\Inner is deeper still
            foreach ($p in @((Join-Path $loop 'Plain'), (Join-Path $loop 'Plain\Inner'), (Join-Path $loop 'Nothing\There'))) {
                $r = Invoke-Req (New-Req 'folders.tree' @{ path = $p }) $s.Path
                $r.ok | Should -BeFalse
                $r.error.code | Should -Be 'refused'
                $r.error.message | Should -Be ('{0} is a link. PikPak Sync does not follow links.' -f (ConvertTo-MirrorPath $loop))
                $r.ContainsKey('data') | Should -BeFalse
            }
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            # the same folder by its real path is fine
            (Invoke-Req (New-Req 'folders.tree' @{ path = (Join-Path $s.Docs 'Plain') }) $s.Path).ok | Should -BeTrue
        }
        finally { [IO.Directory]::Delete($loop) }
    }
    It 'a LocalHolding or StateDir that does not convert is left out of -Skip alone' {
        # A loaded config has both already canonical, so the config is handed back with a LocalHolding that cannot convert.
        $s = New-TreeSetup
        $state = Join-Path $s.Docs 'st'
        New-Item -ItemType Directory -Path $state -Force | Out-Null
        Set-TestRaw $s { param($raw) $raw.StateDir = $state }
        $script:treeCfg = Get-MirrorConfig -Path $s.Path
        $script:treeCfg['LocalHolding'] = 'D:\bad|name'
        { ConvertTo-MirrorPath 'D:\bad|name' } | Should -Throw
        Mock Get-MirrorConfig { $script:treeCfg }
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs }) $s.Path
        $r.ok | Should -BeTrue
        # the state folder is still skipped; nothing else is lost
        @($r.data.children | ForEach-Object { $_.name }) | Should -Be @('Plain', 'Sub')
        # and when it is the state folder that does not convert, the holding folder is still skipped
        $held = Join-Path $s.Docs 'held'
        New-Item -ItemType Directory -Path $held -Force | Out-Null
        $script:treeCfg['LocalHolding'] = $held
        $script:treeCfg['StateDir'] = 'D:\bad|name'
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs }) $s.Path
        $r.ok | Should -BeTrue
        @($r.data.children | ForEach-Object { $_.name }) | Should -Be @('Plain', 'st', 'Sub')
    }
    It 'a set-up encrypted folder and a folder under it are listed too' {
        $s = New-TestSetup -Tree -Private
        New-Item -ItemType Directory -Path (Join-Path $s.Photos '2024\Trip') -Force | Out-Null
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Photos }) $s.Path
        $r.ok | Should -BeTrue
        @($r.data.children | ForEach-Object { $_.name }) | Should -Be @('2024')
        (Find-TreeChild $r '2024').hasChildren | Should -BeTrue
        (Invoke-Req (New-Req 'folders.tree' @{ path = (Join-Path $s.Photos '2024') }) $s.Path).ok | Should -BeTrue
    }
    It 'makes no rclone call' {
        $s = New-TreeSetup
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs }) $s.Path
        $r.ok | Should -BeTrue
        Should -Invoke Invoke-GuiRclone -Times 0 -Exactly
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
        Should -Invoke Invoke-Rclone -Times 0 -Exactly
        Should -Invoke Invoke-RcloneCaptured -Times 0 -Exactly
    }
    It 'synced comes from the ID index in the state folder' {
        $s = New-TreeSetup
        $plain = Join-Path $s.Docs 'Plain'
        $id = New-FolderId
        Write-DirectoryId -Path $plain -Id $id -Kind 'pair' -Set $true | Out-Null
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs }) $s.Path
        (Find-TreeChild $r 'Plain').synced | Should -BeFalse
        (Find-TreeChild $r 'Plain').recordedKind | Should -Be 'pair'
        $index = New-OrdinalTable
        $index[$id] = @{ Path = $plain.ToUpperInvariant(); Flags = '000'; Kind = 'pair' }
        Save-IdIndex -Config @{ StateDir = $s.StateDir } -Index $index
        Test-Path -LiteralPath (Join-Path $s.StateDir 'id-index.json') | Should -BeTrue
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs }) $s.Path
        (Find-TreeChild $r 'Plain').synced | Should -BeTrue
        (Find-TreeChild $r 'Sub').synced | Should -BeFalse
    }
    It 'never lists LocalHolding or the state folder even when they sit inside' {
        $s = New-TreeSetup
        $holding = Join-Path $s.Docs 'held'
        $state = Join-Path $s.Docs 'st'
        New-Item -ItemType Directory -Path $holding, $state -Force | Out-Null
        Set-TestRaw $s { param($raw) $raw.LocalHolding = $holding; $raw.StateDir = $state }
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs }) $s.Path
        $r.ok | Should -BeTrue
        @($r.data.children | ForEach-Object { $_.name }) | Should -Be @('Plain', 'Sub')
    }
    It "never lists the app's own folder (RepoRoot) when it sits inside, and never skips a set-up folder" {
        $s = New-TreeSetup
        $s2 = New-TestSetup -Tree
        $app = Join-Path $s2.Docs 'AppHere'
        New-Item -ItemType Directory -Path $app -Force | Out-Null
        $r = Invoke-GuiRequest -Request (New-Req 'folders.tree' @{ path = $s2.Docs }) -ConfigPath $s2.Path -RepoRoot $app -Now $script:Now
        $r.ok | Should -BeTrue
        @($r.data.children | ForEach-Object { $_.name }) | Should -Be @('Sub')
        # a set-up folder that is the app's folder is still listed (Skip never covers a set-up folder)
        $r = Invoke-GuiRequest -Request (New-Req 'folders.tree' @{ path = $s.Docs }) -ConfigPath $s.Path -RepoRoot (Join-Path $s.Docs 'Sub') -Now $script:Now
        @($r.data.children | ForEach-Object { $_.name }) | Should -Be @('Plain', 'Sub')
    }
    It 'an unreadable folder inside gives no log line and no internal error' {
        $s = New-TreeSetup
        $locked = Join-Path $s.Docs 'Plain'
        $acl = Get-Acl -LiteralPath $locked
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($me, 'ListDirectory', 'Deny')
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $locked -AclObject $acl
        try {
            $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs }) $s.Path
            $r.ok | Should -BeTrue
            (Find-TreeChild $r 'Plain').unreadable | Should -BeTrue
            (Find-TreeChild $r 'Plain').hasChildren | Should -BeFalse
            # and the unreadable folder itself, asked for directly
            $r = Invoke-Req (New-Req 'folders.tree' @{ path = $locked }) $s.Path
            $r.ok | Should -BeTrue
            $r.data.unreadable | Should -BeTrue
            $r.data.complete | Should -BeFalse
            @($r.data.children).Count | Should -Be 0
            $log = Get-TestLogText $s
            $log | Should -Not -Match 'Plain'
            $log | Should -Not -Match ([regex]::Escape($s.Root))
            $log | Should -Not -Match 'folders\.tree'
        }
        finally {
            $acl = Get-Acl -LiteralPath $locked
            $null = $acl.RemoveAccessRule($rule)
            Set-Acl -LiteralPath $locked -AclObject $acl
        }
    }
    It 'a throw from the listing or the entries logs nothing and returns one fixed message with no path' {
        $s = New-TreeSetup
        $secret = Join-Path $s.Docs 'SecretEncryptedName'
        New-Item -ItemType Directory -Path $secret -Force | Out-Null
        $fixed = "That folder couldn't be read."
        Mock Get-FolderTreeLevel { throw ('boom while listing ' + $Path) }
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $secret }) $s.Path
        $r.ok | Should -BeFalse
        $r.error.message | Should -Be $fixed
        Mock Get-TreeEntries { throw ('invalid path ' + $secret) }
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $secret }) $s.Path
        $r.ok | Should -BeFalse
        $r.error.message | Should -Be $fixed
        $log = Get-TestLogText $s
        $log | Should -Not -Match 'Secret'
        $log | Should -Not -Match ([regex]::Escape($s.Root))
        $log | Should -Not -Match 'boom|invalid path|folders\.tree'
    }
    It 'a path over 260 characters is never an internal error and never logged' {
        $s = New-TreeSetup
        $long = $s.Docs
        while ($long.Length -lt 300) { $long = $long + '\' + ('x' * 40) }
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $long }) $s.Path
        if (-not $r.ok) { $r.error.code | Should -Not -Be 'internal' }
        $log = Get-TestLogText $s
        $log | Should -Not -Match 'xxxxxxxxxx'
        $log | Should -Not -Match 'folders\.tree'
    }
    It 'is not a write action: preview changes nothing and no config save happens' {
        $s = New-TreeSetup
        Mock Save-GuiConfig { throw 'config save in a read action' }
        Mock Save-MirrorState { throw 'state save in a read action' }
        $before = [IO.File]::ReadAllText($s.Path)
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs } -Preview) $s.Path
        $r.ok | Should -BeTrue
        @($r.data.children).Count | Should -Be 2
        $r = Invoke-Req (New-Req 'folders.tree' @{ path = $s.Docs }) $s.Path
        $r.ok | Should -BeTrue
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        Should -Invoke Save-GuiConfig -Times 0 -Exactly
        Should -Invoke Save-MirrorState -Times 0 -Exactly
    }
}

Describe 'Invoke-GuiRequest: folders.stopInside' {
    BeforeAll {
        function Set-TestRaw {
            param($S, [scriptblock]$Change)
            $raw = Get-RawMirrorConfig -Path $S.Path
            & $Change $raw
            [IO.File]::WriteAllText($S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        }
        function Set-TestState { param($S, [scriptblock]$Change) $st = Get-MirrorState -StateDir $S.StateDir; & $Change $st; Save-MirrorState -StateDir $S.StateDir -State $st }
        function Get-TestEntry {
            param($S, [string]$Name, [switch]$Private)
            $key = 'Pairs'; if ($Private) { $key = 'PrivatePaths' }
            @(@((Get-RawMirrorConfig -Path $S.Path)[$key]) | Where-Object { $_ -and $_.Name -eq $Name }) | Select-Object -First 1
        }
        function New-NestedSetup {
            # Docs (pair) > Docs\Sub (pair) and Docs\Lock (encrypted), each with an Id; Docs\Plain and Docs\Lock\Inner
            # are not set up.
            $s = New-TestSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'; $lock = Join-Path $s.Docs 'Lock'
            $plain = Join-Path $s.Docs 'Plain'; $inner = Join-Path $lock 'Inner'
            New-Item -ItemType Directory -Path $lock, $plain, $inner -Force | Out-Null
            Set-TestRaw $s {
                param($raw)
                @($raw.Pairs)[0].Id = (New-FolderId)
                $raw.Pairs = @(@($raw.Pairs) + @(@{ Name = 'Sub'; Local = $sub; Remote = (Get-PlainPlace -Path $sub); Priority = 2; Id = (New-FolderId) }))
                $raw.PrivatePaths = @(@($raw.PrivatePaths) + @(@{ Path = $lock; Name = 'Lock'; Id = (New-FolderId) }))
            }
            $s | Add-Member -NotePropertyName Sub -NotePropertyValue $sub
            $s | Add-Member -NotePropertyName Lock -NotePropertyValue $lock
            $s | Add-Member -NotePropertyName Plain -NotePropertyValue $plain
            $s | Add-Member -NotePropertyName Inner -NotePropertyValue $inner
            $s
        }
        function Get-IdText { param([string]$Id, [string]$Kind, [bool]$Set) '{"id":"' + $Id.ToLowerInvariant() + '","kind":"' + $Kind + '","set":' + ([string]$Set).ToLowerInvariant() + '}' }
        function Read-IdFileText { param([string]$Dir) [IO.File]::ReadAllText((Join-Path $Dir '.pikpak-id')) }
        function Invoke-StopInside { param($S, [string]$Path, [switch]$Preview) Invoke-Req (New-Req 'folders.stopInside' @{ path = $Path } -Preview:$Preview) $S.Path }
    }
    BeforeEach {
        Mock Invoke-GuiRclone { throw 'rclone must not run in unit tests' }
        Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
        Mock Invoke-RcloneOutput { throw 'rclone must not run in unit tests' }
        Mock Invoke-Rclone { throw 'rclone must not run in unit tests' }
        Mock ConvertTo-EncryptedNames {
            $t = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
            foreach ($n in $Names) { $t[$n] = 'enc' + $n }
            $t
        }
        Mock Test-RcloneInstalled { $true }
        Mock Test-SyncRunning { $false }
        Mock Start-GuiDetached { throw 'process start in unit test' }
        $script:stopInsideLogs = @()
        Mock Write-GuiLog { $script:stopInsideLogs += [string]$Message }
        $script:aclUndo = $null
    }
    AfterEach {
        if ($null -ne $script:aclUndo) { & $script:aclUndo; $script:aclUndo = $null }
    }

    It 'records a plain subfolder of a synced folder as a stopped synced folder with the ID from its ID file' {
        $s = New-NestedSetup
        $id = New-FolderId
        Write-DirectoryId -Path $s.Plain -Id $id -Kind 'pair' -Set $false | Out-Null
        $docsBefore = Get-TestEntry $s 'Docs'
        $r = Invoke-StopInside $s $s.Plain
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeTrue
        $r.data.name | Should -Be 'Plain'
        $r.data.private | Should -BeFalse
        @($r.data.stopped) | Should -Be @('Plain')
        $e = Get-TestEntry $s 'Plain'
        $e.Local | Should -Be (ConvertTo-MirrorPath $s.Plain)
        $e.Remote | Should -Be (Get-PlainPlace -Path $s.Plain)
        $e.Id | Should -Be $id.ToLowerInvariant()
        $e.Stopped | Should -BeTrue
        $docs = Get-TestEntry $s 'Docs'
        $docs.ContainsKey('Stopped') | Should -BeFalse
        $docs.Id | Should -Be $docsBefore.Id
        (Get-TestEntry $s 'Sub').ContainsKey('Stopped') | Should -BeFalse
        Read-IdFileText $s.Plain | Should -BeExactly (Get-IdText $id 'pair' $true)
        @($script:stopInsideLogs) | Should -Contain ('Stopped {0}: added to the list as a stopped synced folder.' -f (ConvertTo-MirrorPath $s.Plain))
        Should -Invoke Invoke-RcloneOutput -Times 0 -Exactly
        Should -Invoke Invoke-Rclone -Times 0 -Exactly
    }
    It 'records a subfolder of an encrypted folder as a stopped encrypted folder, with its marker, confirmation and no name in the log' {
        $s = New-NestedSetup
        $r = Invoke-StopInside $s $s.Inner
        $r.ok | Should -BeTrue
        $r.data.name | Should -Be 'Inner'
        $r.data.private | Should -BeTrue
        @($r.data.stopped) | Should -Be @('Inner')
        $e = Get-TestEntry $s 'Inner' -Private
        $e.Path | Should -Be (ConvertTo-MirrorPath $s.Inner)
        $e.Stopped | Should -BeTrue
        $id = [string]$e.Id
        Test-FolderId $id | Should -BeTrue
        Read-IdFileText $s.Inner | Should -BeExactly (Get-IdText $id 'private' $true)
        Test-Path -LiteralPath (Join-Path $s.Inner '.pikpak-encrypted.json') | Should -BeTrue
        (Read-FolderMarker -Path $s.Inner).Id | Should -Be $id
        (Get-TestEntry $s 'Lock' -Private).ContainsKey('Stopped') | Should -BeFalse
        $cfg = Get-MirrorConfig -Path $s.Path
        (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -Be (Get-PrivatePathsHash -Config $cfg)
        $log = @($script:stopInsideLogs) -join "`n"
        $log | Should -Match ([regex]::Escape(('Stopped a folder inside an encrypted folder: added to the list stopped (Id {0}).' -f $id)))
        $log | Should -Not -Match 'Inner'
        $log | Should -Not -Match 'Lock'
        $log | Should -Not -Match ([regex]::Escape($s.Root))
    }
    It 'the parent region leaves the stopped subfolder out on both sides' {
        $s = New-NestedSetup
        (Invoke-StopInside $s $s.Plain).ok | Should -BeTrue
        $cfg = Get-MirrorConfig -Path $s.Path
        $docs = @(Get-SyncRegions -Config $cfg | Where-Object { $_.Kind -eq 'pair' -and $_.Name -eq 'Docs' })[0]
        @($docs.Excludes | ForEach-Object { $_.PcRel }) | Should -Contain 'Plain'
        # the PikPak side: the bisync filter (applied to both paths) excludes it; same kind, so no encrypted-name rule
        $x = @($docs.Excludes | Where-Object { $_.PcRel -eq 'Plain' })[0]
        $x.Encrypted | Should -BeFalse
        $x.EncLeaf | Should -BeNullOrEmpty
        @(New-RegionFilterRules -Region $docs -GlobalRulesPath 'unused' -ExcludesOnly) | Should -Contain '- /Plain/**'
        # the stopped folder is no region of its own
        @(Get-SyncRegions -Config $cfg | Where-Object { $_.Name -eq 'Plain' }).Count | Should -Be 0
    }
    It 'an encrypted parent region leaves the stopped subfolder out on both sides' {
        $s = New-NestedSetup
        (Invoke-StopInside $s $s.Inner).ok | Should -BeTrue
        $cfg = Get-MirrorConfig -Path $s.Path
        $lock = @(Get-SyncRegions -Config $cfg | Where-Object { $_.Kind -eq 'private' -and $_.Name -eq 'Lock' })[0]
        $null -eq $lock | Should -BeFalse
        $lock.CryptError | Should -BeNullOrEmpty
        @($lock.Excludes | ForEach-Object { $_.PcRel }) | Should -Be @('Inner')
        # the crypt remote filters on decrypted names, so the one rule covers the PikPak side too
        @(New-RegionFilterRules -Region $lock -GlobalRulesPath 'unused' -ExcludesOnly) | Should -Be @('- /Inner/**')
        @(Get-SyncRegions -Config $cfg | Where-Object { $_.Name -eq 'Inner' }).Count | Should -Be 0
        # the plain region around Lock still excludes Lock (with its encrypted name) and nothing under it on its own
        $docs = @(Get-SyncRegions -Config $cfg | Where-Object { $_.Kind -eq 'pair' -and $_.Name -eq 'Docs' })[0]
        @($docs.Excludes | ForEach-Object { $_.PcRel }) | Should -Be @('Lock')
    }
    It 'a confirmation that fails after the save is a warning: the entry stays saved and the ID file is still written' {
        $s = New-NestedSetup
        Mock Save-GuiPrivateConfirmation { throw (New-GuiException 'locked' "Your encrypted folders were saved, but a sync started at the same moment, so they couldn't be confirmed yet. Try again when it has finished.") }
        $r = Invoke-StopInside $s $s.Inner
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeTrue
        $r.data.name | Should -Be 'Inner'
        $r.warning | Should -Be "Inner was stopped, but your encrypted folders couldn't be confirmed (a sync may have started at the same moment). Syncs wait until they are: run Confirm-PrivatePaths.ps1."
        $e = Get-TestEntry $s 'Inner' -Private
        $e.Stopped | Should -BeTrue
        Read-IdFileText $s.Inner | Should -BeExactly (Get-IdText ([string]$e.Id) 'private' $true)
        (Read-FolderMarker -Path $s.Inner).Id | Should -Be ([string]$e.Id)
        $log = @($script:stopInsideLogs) -join "`n"
        $log | Should -Match ([regex]::Escape(('Confirming the encrypted folders after stopping the folder with Id {0} failed' -f [string]$e.Id)))
        $log | Should -Not -Match 'Inner'
        $log | Should -Not -Match ([regex]::Escape($s.Root))
        # a plain exception too
        Mock Save-GuiPrivateConfirmation { throw ('state write failed in ' + $s.StateDir) }
        $r = Invoke-StopInside $s (Join-Path $s.Lock 'Nope2')
        $r.error.code | Should -Be 'not-found'
        New-Item -ItemType Directory -Path (Join-Path $s.Lock 'Two') -Force | Out-Null
        $r = Invoke-StopInside $s (Join-Path $s.Lock 'Two')
        $r.ok | Should -BeTrue
        $r.warning | Should -Match "^Two was stopped, but your encrypted folders couldn't be confirmed"
        (Read-DirectoryId -Path (Join-Path $s.Lock 'Two')).Set | Should -BeTrue
        (@($script:stopInsideLogs) -join "`n") | Should -Not -Match 'state write failed'
    }
    It 'stops the configured folders under it too, and names them in stopped' {
        $s = New-NestedSetup
        $deep = Join-Path $s.Plain 'Deep'; $kept = Join-Path $s.Plain 'Kept'; $vault = Join-Path $s.Plain 'Vault'
        New-Item -ItemType Directory -Path $deep, $kept, $vault -Force | Out-Null
        Set-TestRaw $s {
            param($raw)
            $raw.Pairs = @(@($raw.Pairs) + @(@{ Name = 'Deep'; Local = $deep; Remote = (Get-PlainPlace -Path $deep); Priority = 2; Id = (New-FolderId) }) +
                @(@{ Name = 'Kept'; Local = $kept; Remote = (Get-PlainPlace -Path $kept); Priority = 2; Id = (New-FolderId); Stopped = $true }))
            $raw.PrivatePaths = @(@($raw.PrivatePaths) + @(@{ Path = $vault; Name = 'Vault'; Id = (New-FolderId) }))
        }
        $r = Invoke-StopInside $s $s.Plain
        $r.ok | Should -BeTrue
        @($r.data.stopped)[0] | Should -Be 'Plain'
        @($r.data.stopped | Select-Object -Skip 1 | Sort-Object) | Should -Be @('Deep', 'Vault')
        (Get-TestEntry $s 'Deep').Stopped | Should -BeTrue
        (Get-TestEntry $s 'Kept').Stopped | Should -BeTrue
        (Get-TestEntry $s 'Vault' -Private).Stopped | Should -BeTrue
        (Get-TestEntry $s 'Sub').ContainsKey('Stopped') | Should -BeFalse
        (Get-TestEntry $s 'Lock' -Private).ContainsKey('Stopped') | Should -BeFalse
        # a stopped encrypted folder gets its marker, as folders.stop does
        (Read-FolderMarker -Path $vault).Id | Should -Be ([string](Get-TestEntry $s 'Vault' -Private).Id)
        # the preview counts the folders it stops
        $t = New-NestedSetup
        $d = Join-Path $t.Plain 'Deep'
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        Set-TestRaw $t { param($raw) $raw.Pairs = @(@($raw.Pairs) + @(@{ Name = 'Deep'; Local = $d; Remote = (Get-PlainPlace -Path $d); Priority = 2; Id = (New-FolderId) })) }
        $r = Invoke-StopInside $t $t.Plain -Preview
        @($r.data.preview) | Should -Be @(('Would add {0} to your folders as a synced folder, stopped with the 1 set-up folder(s) inside it. Nothing is deleted on this PC or in PikPak.' -f (ConvertTo-MirrorPath $t.Plain)))
    }
    It 'names a second subfolder with the same leaf uniquely' {
        $s = New-NestedSetup
        $a = Join-Path $s.Docs 'A\Photos'; $b = Join-Path $s.Docs 'B\Photos'
        New-Item -ItemType Directory -Path $a, $b -Force | Out-Null
        (Invoke-StopInside $s $a).data.name | Should -Be 'Photos'
        $r = Invoke-StopInside $s $b
        $r.ok | Should -BeTrue
        $r.data.name | Should -Be 'Photos (2)'
        (Get-TestEntry $s 'Photos (2)').Local | Should -Be (ConvertTo-MirrorPath $b)
        $c = Join-Path $s.Lock 'X\Inner'
        New-Item -ItemType Directory -Path $c -Force | Out-Null
        (Invoke-StopInside $s $s.Inner).data.name | Should -Be 'Inner'
        (Invoke-StopInside $s $c).data.name | Should -Be 'Inner (2)'
    }
    It 'refuses: not found, a link, not inside a synced folder, set up already (a second click), inside a stopped folder, inside a paused folder' {
        $s = New-NestedSetup
        $before = [IO.File]::ReadAllText($s.Path)
        $nope = ConvertTo-MirrorPath (Join-Path $s.Docs 'Nope')
        $r = Invoke-StopInside $s $nope
        $r.error.code | Should -Be 'not-found'
        $r.error.message | Should -Be ("The folder {0} wasn't found." -f $nope)
        $other = ConvertTo-MirrorPath $s.Other
        $r = Invoke-StopInside $s $other
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ('{0} is not inside a folder you sync. Add it with Add a folder instead.' -f $other)
        $sub = ConvertTo-MirrorPath $s.Sub
        $r = Invoke-StopInside $s $sub
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ('{0} is set up already. Use Stop sync on its row.' -f $sub)
        $loop = Join-Path $s.Docs 'Loop'
        $null = New-Item -ItemType Junction -Path $loop -Target $s.Docs
        try {
            $loopC = ConvertTo-MirrorPath $loop
            foreach ($p in @($loop, (Join-Path $loop 'Plain'), (Join-Path $loop 'Lock\Inner'))) {
                $r = Invoke-StopInside $s $p
                $r.error.code | Should -Be 'refused'
                $r.error.message | Should -Be ('{0} is a link. PikPak Sync does not follow links, so it is not synced.' -f $loopC)
            }
        }
        finally { [IO.Directory]::Delete($loop) }
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        # a second click
        $plain = ConvertTo-MirrorPath $s.Plain
        (Invoke-StopInside $s $plain).ok | Should -BeTrue
        $before = [IO.File]::ReadAllText($s.Path)
        $idBefore = Read-IdFileText $s.Plain
        $r = Invoke-StopInside $s $plain
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ('{0} is set up already. Use Stop sync on its row.' -f $plain)
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        Read-IdFileText $s.Plain | Should -BeExactly $idBefore
        # inside a stopped folder: named by the top-most one stopped itself
        $t = New-NestedSetup
        Set-TestRaw $t { param($raw) foreach ($e in @(@($raw.Pairs) + @($raw.PrivatePaths))) { if ($e) { $e.Stopped = $true } } }
        $before = [IO.File]::ReadAllText($t.Path)
        $docs = ConvertTo-MirrorPath $t.Docs
        $r = Invoke-StopInside $t $t.Inner
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ('{0} is inside {1}, which is stopped already.' -f (ConvertTo-MirrorPath $t.Inner), $docs)
        $r = Invoke-StopInside $t $t.Plain
        $r.error.message | Should -Be ('{0} is inside {1}, which is stopped already.' -f (ConvertTo-MirrorPath $t.Plain), $docs)
        [IO.File]::ReadAllText($t.Path) | Should -Be $before
        # inside a paused folder
        $u = New-NestedSetup
        Set-TestRaw $u { param($raw) @($raw.PrivatePaths | Where-Object { $_.Name -eq 'Lock' })[0].Paused = $true }
        $before = [IO.File]::ReadAllText($u.Path)
        $lock = ConvertTo-MirrorPath $u.Lock
        $r = Invoke-StopInside $u $u.Inner
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ('{0} is inside {1}, which is paused. Resume {1} first, then stop this folder.' -f (ConvertTo-MirrorPath $u.Inner), $lock)
        [IO.File]::ReadAllText($u.Path) | Should -Be $before
        Test-Path -LiteralPath (Join-Path $u.Inner '.pikpak-id') | Should -BeFalse
        # a folder that overlaps the state folder is refused with the add refusal
        $v = New-NestedSetup
        $state = Join-Path $v.Docs 'st'
        New-Item -ItemType Directory -Path $state -Force | Out-Null
        Set-TestRaw $v { param($raw) $raw.StateDir = $state }
        $before = [IO.File]::ReadAllText($v.Path)
        $r = Invoke-StopInside $v $state
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Match 'where PikPak Sync keeps its own files'
        [IO.File]::ReadAllText($v.Path) | Should -Be $before
    }
    It 'refuses an ID file of the other kind, an unreadable ID file, and an ID a configured folder has' {
        $s = New-NestedSetup
        $before = [IO.File]::ReadAllText($s.Path)
        $plain = ConvertTo-MirrorPath $s.Plain; $inner = ConvertTo-MirrorPath $s.Inner
        Write-DirectoryId -Path $s.Plain -Id (New-FolderId) -Kind 'private' -Set $true | Out-Null
        $r = Invoke-StopInside $s $plain
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ('The ID file of {0} says it was set up as an encrypted folder. Use Add a folder on it to keep that kind.' -f $plain)
        Write-DirectoryId -Path $s.Inner -Id (New-FolderId) -Kind 'pair' -Set $true | Out-Null
        $r = Invoke-StopInside $s $inner
        $r.error.message | Should -Be ('The ID file of {0} says it was set up as a synced folder. Use Add a folder on it to keep that kind.' -f $inner)
        # an ID of a configured folder
        $subId = [string](Get-TestEntry $s 'Sub').Id
        Write-DirectoryId -Path $s.Plain -Id $subId -Kind 'pair' -Set $false | Out-Null
        $r = Invoke-StopInside $s $plain
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ("{0} has the same ID as 'Sub'. Use Add a folder on it to choose what to do." -f $plain)
        $lockId = ([string](Get-TestEntry $s 'Lock' -Private).Id).ToUpperInvariant()
        $innerFile = Join-Path $s.Inner '.pikpak-id'
        [IO.File]::SetAttributes($innerFile, [IO.FileAttributes]::Normal)
        [IO.File]::WriteAllText($innerFile, ('{"id":"' + $lockId + '","kind":"private","set":true}'))
        $r = Invoke-StopInside $s $inner
        $r.error.message | Should -Be ("{0} has the same ID as 'Lock'. Use Add a folder on it to choose what to do." -f $inner)
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        # an ID file that cannot be read
        $file = Join-Path $s.Plain '.pikpak-id'
        Write-DirectoryId -Path $s.Plain -Id (New-FolderId) -Kind 'pair' -Set $false | Out-Null
        $acl = Get-Acl -LiteralPath $file
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($me, 'Read', 'Deny')
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $file -AclObject $acl
        $script:aclUndo = { $a = Get-Acl -LiteralPath $file; $null = $a.RemoveAccessRule($rule); Set-Acl -LiteralPath $file -AclObject $a }.GetNewClosure()
        $r = Invoke-StopInside $s $plain
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Be ("The ID file of {0} couldn't be read. Try again." -f $plain)
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        (@($script:stopInsideLogs) -join "`n") | Should -Not -Match ([regex]::Escape($s.Root))
    }
    It 'an ID file of the other kind not yet set, and an invalid one, are no refusal' {
        $s = New-NestedSetup
        Write-DirectoryId -Path $s.Plain -Id (New-FolderId) -Kind 'private' -Set $false | Out-Null
        $id = (Read-DirectoryId -Path $s.Plain).Id
        (Invoke-StopInside $s $s.Plain).ok | Should -BeTrue
        (Get-TestEntry $s 'Plain').Id | Should -Be $id
        Read-IdFileText $s.Plain | Should -BeExactly (Get-IdText $id 'pair' $true)
        [IO.File]::WriteAllText((Join-Path $s.Inner '.pikpak-id'), 'not json')
        (Invoke-StopInside $s $s.Inner).ok | Should -BeTrue
        $newId = [string](Get-TestEntry $s 'Inner' -Private).Id
        Test-FolderId $newId | Should -BeTrue
        Read-IdFileText $s.Inner | Should -BeExactly (Get-IdText $newId 'private' $true)
    }
    It 'is locked while a sync runs and changes nothing' {
        $s = New-NestedSetup
        Write-DirectoryId -Path $s.Plain -Id (New-FolderId) -Kind 'pair' -Set $false | Out-Null
        $before = [IO.File]::ReadAllText($s.Path)
        $idBefore = Read-IdFileText $s.Plain
        Mock Test-SyncRunning { $true }
        $r = Invoke-StopInside $s $s.Plain
        $r.ok | Should -BeFalse
        $r.error.code | Should -Be 'locked'
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        Read-IdFileText $s.Plain | Should -BeExactly $idBefore
        $r = Invoke-StopInside $s $s.Inner
        $r.error.code | Should -Be 'locked'
        Test-Path -LiteralPath (Join-Path $s.Inner '.pikpak-id') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $s.Inner '.pikpak-encrypted.json') | Should -BeFalse
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'preview changes neither the config nor the ID file' {
        $s = New-NestedSetup
        Write-DirectoryId -Path $s.Plain -Id (New-FolderId) -Kind 'pair' -Set $false | Out-Null
        $before = [IO.File]::ReadAllText($s.Path)
        $idBefore = Read-IdFileText $s.Plain
        $r = Invoke-StopInside $s $s.Plain -Preview
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeFalse
        @($r.data.preview) | Should -Be @(('Would add {0} to your folders as a synced folder, stopped. Nothing is deleted on this PC or in PikPak.' -f (ConvertTo-MirrorPath $s.Plain)))
        $r = Invoke-StopInside $s $s.Inner -Preview
        @($r.data.preview) | Should -Be @(('Would add {0} to your folders as an encrypted folder, stopped. Nothing is deleted on this PC or in PikPak.' -f (ConvertTo-MirrorPath $s.Inner)))
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        Read-IdFileText $s.Plain | Should -BeExactly $idBefore
        Test-Path -LiteralPath (Join-Path $s.Inner '.pikpak-id') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $s.Inner '.pikpak-encrypted.json') | Should -BeFalse
        (Get-MirrorState -StateDir $s.StateDir).PrivateConfirmedHash | Should -BeNullOrEmpty
    }
    It 'a failed ID-file write is logged by Id only and comes back as a warning' {
        $s = New-NestedSetup
        # the long-path warning is pinned on its own; the temp folder of a machine may itself be long
        Mock Get-GuiLongPaths { }
        Mock Write-DirectoryId { throw ('cannot write ' + $Path) }
        Mock Write-FolderMarker { throw ("Access to the path '{0}' is denied." -f (Join-Path $Folder.Local '.pikpak-encrypted.json')) }
        $r = Invoke-StopInside $s $s.Inner
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeTrue
        $r.warning | Should -Be "Inner was stopped, but its ID file couldn't be written; it stays out of syncs."
        $e = Get-TestEntry $s 'Inner' -Private
        $e.Stopped | Should -BeTrue
        $id = [string]$e.Id
        $fails = @($script:stopInsideLogs | Where-Object { $_ -like 'Writing the ID file*' })
        $fails.Count | Should -Be 2
        foreach ($l in $fails) { $l | Should -Be ('Writing the ID file of the stopped folder with Id {0} failed (RuntimeException)' -f $id) }
        $log = @($script:stopInsideLogs) -join "`n"
        $log | Should -Not -Match ([regex]::Escape($s.Root))
        $log | Should -Not -Match 'Inner|cannot write|denied|stopInside'
        # a synced subfolder: the warning names it, the failure is logged by Id
        $script:stopInsideLogs = @()
        $r = Invoke-StopInside $s $s.Plain
        $r.ok | Should -BeTrue
        $r.warning | Should -Be "Plain was stopped, but its ID file couldn't be written; it stays out of syncs."
        @($script:stopInsideLogs | Where-Object { $_ -like 'Writing the ID file*' }) | Should -Be @(('Writing the ID file of the stopped folder with Id {0} failed (RuntimeException)' -f [string](Get-TestEntry $s 'Plain').Id))
    }
    It 'an unexpected failure before the save answers one fixed message, changes nothing and logs no path' {
        $s = New-NestedSetup
        $before = [IO.File]::ReadAllText($s.Path)
        $secret = Join-Path $s.Inner 'SecretFolderName'
        Mock Add-GuiRecordEntries { throw ("Access to the path '{0}' is denied." -f $script:secretPath) }
        $script:secretPath = $secret
        foreach ($target in @($s.Inner, $s.Plain)) {
            $script:stopInsideLogs = @()
            $r = Invoke-StopInside $s $target
            $r.ok | Should -BeFalse
            $r.error.code | Should -Be 'internal'
            $r.error.message | Should -Be "That folder couldn't be stopped."
            [IO.File]::ReadAllText($s.Path) | Should -Be $before
            (@($script:stopInsideLogs) -join "`n") | Should -Not -Match 'SecretFolderName|denied'
        }
        # a coded refusal still comes through unchanged
        $r = Invoke-StopInside $s $s.Docs
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Match 'is set up already'
    }
    It 'a path whose sync list name is too long is still stopped, with a warning in the wording of the add box' {
        $s = New-NestedSetup
        $long = Join-Path $s.Docs ('Long' + ('L' * 120))
        New-Item -ItemType Directory -Path $long -Force | Out-Null
        $cfg = Get-MirrorConfig -Path $s.Path
        $len = Get-FolderListingNameLength -Config $cfg -Folder (New-SyncFolder -Config $cfg -Pair (New-MirrorPair -Path $long -Config $cfg))
        $len | Should -BeGreaterThan 255
        $r = Invoke-StopInside $s $long
        $r.ok | Should -BeTrue
        $r.data.saved | Should -BeTrue
        (Get-TestEntry $s ('Long' + ('L' * 120))).Stopped | Should -BeTrue
        $r.warning | Should -Be ("The path {0} is too long to sync: its sync list name would be {1} characters, and Windows allows 255. Choose a folder with a shorter path, or shorten the names above it." -f (ConvertTo-MirrorPath $long), $len)
        # nothing too long (mocked: the temp folder of this machine may itself be long): no warning
        Mock Get-GuiLongPaths { }
        $r = Invoke-StopInside $s $s.Plain
        $r.ok | Should -BeTrue
        $r.PSObject.Properties.Name -contains 'warning' | Should -BeFalse
    }
    It 'finds the folder whatever the spelling (case, trailing backslash, non-ASCII leaf)' {
        $s = New-NestedSetup
        $r = Invoke-StopInside $s ($s.Plain.ToUpperInvariant() + '\')
        $r.ok | Should -BeTrue
        $r.data.name | Should -Be 'Plain'
        (Get-TestEntry $s 'Plain').Local | Should -BeExactly (ConvertTo-MirrorPath $s.Plain)
        $r = Invoke-StopInside $s ($s.Plain.ToLowerInvariant().Replace('\', '/'))
        $r.error.message | Should -Match 'is set up already'
        $nhac = 'Nh' + [char]0x1EA1 + 'c'
        $dir = Join-Path $s.Lock $nhac
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $r = Invoke-StopInside $s ($s.Lock + '\' + $nhac.ToUpperInvariant() + '\')
        $r.ok | Should -BeTrue
        $r.data.name | Should -BeExactly $nhac
        $r.data.private | Should -BeTrue
        (Get-TestEntry $s $nhac -Private).Path | Should -BeExactly (ConvertTo-MirrorPath $dir)
        (Read-DirectoryId -Path $dir).Kind | Should -Be 'private'
        $r = Invoke-StopInside $s $dir
        $r.error.message | Should -Match 'is set up already'
    }
    It 'targeted start gives stopped same-kind children their own pending regions' {
        $s = New-NestedSetup
        (Invoke-StopInside $s $s.Plain).ok | Should -BeTrue
        (Invoke-StopInside $s $s.Inner).ok | Should -BeTrue
        # nested, so Remove from list is refused
        (Invoke-Req (New-Req 'folders.forget' @{ name = 'Plain'; private = $false }) $s.Path).error.code | Should -Be 'refused'
        Set-TestState $s { param($st) foreach ($k in 'Docs', 'Plain', 'private:Inner') { $st.Pairs[$k] = @{ Seeded = $true } } }
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Plain'; private = $false }) $s.Path
        $r.ok | Should -BeTrue
        @($r.data.started) | Should -Be @('Plain')
        $e = Get-TestEntry $s 'Plain'
        $null -eq $e | Should -BeFalse
        $e.ContainsKey('Stopped') | Should -BeFalse
        $r = Invoke-Req (New-Req 'folders.start' @{ name = 'Inner'; private = $true }) $s.Path
        $r.ok | Should -BeTrue
        (Get-TestEntry $s 'Inner' -Private).ContainsKey('Stopped') | Should -BeFalse
        $st = Get-MirrorState -StateDir $s.StateDir
        $r.data.syncTargets -join ',' | Should -Be 'private:Inner'
        (Get-TestEntry $s 'Plain').OwnRegion | Should -BeTrue
        (Get-TestEntry $s 'Inner' -Private).OwnRegion | Should -BeTrue
        foreach ($key in 'Plain', 'private:Inner') {
            $st.Pairs[$key].ResyncPending | Should -BeTrue
            $st.Pairs[$key].GuardedResync | Should -BeTrue
        }
        $st.Pairs['Docs'].ContainsKey('ResyncPending') | Should -BeFalse
    }
}

Describe 'Invoke-GuiRequest: change of kind' {
    BeforeAll {
        function Set-TestRaw {
            param($S, [scriptblock]$Change)
            $raw = Get-RawMirrorConfig -Path $S.Path
            & $Change $raw
            [IO.File]::WriteAllText($S.Path, (ConvertTo-MirrorConfigText -Config $raw), (New-Object Text.UTF8Encoding $true))
        }
        function New-ConvertSetup {
            # Docs (pair, tree layout) > Docs\Sub (pair) and Docs\Lock (encrypted), each with an Id; Docs\Plain is not
            # set up. Docs holds 1 MB, Sub 2 MB and Lock 3 MB. -NoIds: Docs alone, without an Id.
            param([switch]$NoIds)
            $s = New-TestSetup -Tree
            $sub = Join-Path $s.Docs 'Sub'; $lock = Join-Path $s.Docs 'Lock'; $plain = Join-Path $s.Docs 'Plain'
            New-Item -ItemType Directory -Path $lock, $plain -Force | Out-Null
            [IO.File]::WriteAllBytes((Join-Path $s.Docs 'a.bin'), (New-Object byte[] 1MB))
            [IO.File]::WriteAllBytes((Join-Path $sub 'b.bin'), (New-Object byte[] 2MB))
            [IO.File]::WriteAllBytes((Join-Path $lock 'c.bin'), (New-Object byte[] 3MB))
            if (-not $NoIds) {
                Set-TestRaw $s {
                    param($raw)
                    @($raw.Pairs)[0].Id = (New-FolderId)
                    $raw.Pairs = @(@($raw.Pairs) + @(@{ Name = 'Sub'; Local = $sub; Remote = (Get-PlainPlace -Path $sub); Priority = 2; Id = (New-FolderId) }))
                    $raw.PrivatePaths = @(@($raw.PrivatePaths) + @(@{ Path = $lock; Name = 'Lock'; Id = (New-FolderId) }))
                }
            }
            $s | Add-Member -NotePropertyName Sub -NotePropertyValue $sub
            $s | Add-Member -NotePropertyName Lock -NotePropertyValue $lock
            $s | Add-Member -NotePropertyName Plain -NotePropertyValue $plain
            $s
        }
        function Invoke-Review { param($S, [string]$Path, [string]$To = 'encrypted', [switch]$Preview) Invoke-Req (New-Req 'folders.convertReview' @{ path = $Path; to = $To } -Preview:$Preview) $S.Path }
    }
    BeforeEach {
        Mock Invoke-GuiRclone { throw 'rclone must not run in unit tests' }
        Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
        Mock Invoke-RcloneOutput { throw 'rclone must not run in unit tests' }
        Mock Invoke-Rclone { throw 'rclone must not run in unit tests' }
        Mock ConvertTo-EncryptedNames {
            $t = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
            foreach ($n in $Names) { $t[$n] = 'enc' + $n }
            $t
        }
        Mock Test-RcloneInstalled { $true }
        Mock Test-SyncRunning { $false }
        Mock Start-GuiDetached { throw 'process start in unit test' }
        Mock Get-GuiTaskInfo { @{ Exists = $true; Enabled = $true; State = 'Ready'; NextRun = $null } }
        Mock Get-GuiAccountBytes { @{ TotalBytes = [long]6GB; UsedBytes = [long]1GB; Error = $null; Detail = $null } }
    }

    It 'review gives upload size without the set-up folders inside, free space, days and the moved folders' {
        $s = New-ConvertSetup
        $before = [IO.File]::ReadAllText($s.Path)
        $r = Invoke-Review $s $s.Docs
        $r.ok | Should -BeTrue
        $d = $r.data
        $d.name | Should -Be 'Docs'
        $d.path | Should -Be $s.Docs
        $d.setUp | Should -BeTrue
        $d.sizeComplete | Should -BeTrue
        # 1 MB of Docs' own; Sub (2 MB) and Lock (3 MB) are moved, not uploaded
        [double]$d.sizeGB | Should -Be ([math]::Round(1MB / 1GB, 6))
        [double]$d.freeGB | Should -Be 5
        [double]$d.needGB | Should -Be ([math]::Round((1MB + 128MB) / 1GB, 6))
        $d.spaceOk | Should -BeTrue
        $d.days | Should -Be 1
        @($d.moved).Count | Should -Be 2
        $d.moved[0].name | Should -Be 'Lock'; $d.moved[0].path | Should -Be $s.Lock; $d.moved[0].encrypted | Should -BeTrue
        $d.moved[1].name | Should -Be 'Sub'; $d.moved[1].path | Should -Be $s.Sub; $d.moved[1].encrypted | Should -BeFalse
        $d.oldCopyPlace | Should -Be ('in PikPak at PikPak/PC-Mirror/' + (Get-PlainPlace -Path $s.Docs))
        $d.note | Should -BeNullOrEmpty
        $d.canDeleteOldCopy | Should -BeTrue
        $d.purgeRefusal | Should -BeNullOrEmpty
        Should -Invoke Get-GuiAccountBytes -Times 1 -Exactly -ParameterFilter { $Remote -eq 'pikpak' }
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
        # days at the daily limit (DailyBudgetGB 1): 2.5 GB - 2 x 0.25 GB = 2 GB is 2 days; none when the limit is off
        Mock Measure-GuiFolder { if ($Path -eq $s.Docs) { @{ bytes = [long]2.5GB; complete = $true } } else { @{ bytes = [long]0.25GB; complete = $true } } }
        $d = (Invoke-Review $s $s.Docs).data
        [double]$d.sizeGB | Should -Be 2
        $d.days | Should -Be 2
        Set-TestRaw $s { param($raw) $raw.DailyBudgetGB = 0 }
        (Invoke-Review $s $s.Docs).data.days | Should -BeNullOrEmpty
        # the moved folders share the folder's 20 s: a size cut short says so
        Mock Measure-GuiFolder { @{ bytes = [long]5MB; complete = ($Path -ne $s.Sub) } }
        (Invoke-Review $s $s.Docs).data.sizeComplete | Should -BeFalse
        Should -Invoke Measure-GuiFolder -ParameterFilter { $Path -eq $s.Docs -and $MaxSeconds -eq 20 }
        Should -Invoke Measure-GuiFolder -ParameterFilter { $Path -eq $s.Sub -and $MaxSeconds -ge 1 -and $MaxSeconds -le 20 }
    }
    It 'review of a subfolder that is not set up works and says setUp false' {
        $s = New-ConvertSetup
        [IO.File]::WriteAllBytes((Join-Path $s.Plain 'p.bin'), (New-Object byte[] 1MB))
        $before = [IO.File]::ReadAllText($s.Path)
        $r = Invoke-Review $s $s.Plain
        $r.ok | Should -BeTrue
        $r.data.setUp | Should -BeFalse
        $r.data.name | Should -Be 'Plain'
        $r.data.path | Should -Be $s.Plain
        [double]$r.data.sizeGB | Should -Be ([math]::Round(1MB / 1GB, 6))
        @($r.data.moved).Count | Should -Be 0
        $r.data.canDeleteOldCopy | Should -BeTrue
        $r.data.oldCopyPlace | Should -Be ('in PikPak at PikPak/PC-Mirror/' + (Get-PlainPlace -Path $s.Plain))
        # in preview too, and nothing is written (no ID file, no config change)
        (Invoke-Review $s $s.Plain -Preview).data.setUp | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $s.Plain '.pikpak-id') | Should -BeFalse
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'review with too little space says spaceOk false; with about failing spaceOk null' {
        $s = New-ConvertSetup
        Mock Get-GuiAccountBytes { @{ TotalBytes = [long]6GB; UsedBytes = ([long]6GB - [long]100MB); Error = $null; Detail = $null } }
        $d = (Invoke-Review $s $s.Docs).data
        $d.spaceOk | Should -BeFalse
        [double]$d.freeGB | Should -Be ([math]::Round(100MB / 1GB, 6))
        [double]$d.needGB | Should -Be ([math]::Round((1MB + 128MB) / 1GB, 6))
        # used above total: no free space, not a negative number
        Mock Get-GuiAccountBytes { @{ TotalBytes = [long]6GB; UsedBytes = [long]7GB; Error = $null; Detail = $null } }
        $d = (Invoke-Review $s $s.Docs).data
        [double]$d.freeGB | Should -Be 0
        $d.spaceOk | Should -BeFalse
        Mock Get-GuiAccountBytes { @{ TotalBytes = $null; UsedBytes = $null; Error = 'network'; Detail = 'rclone about exit 1: x' } }
        $r = Invoke-Review $s $s.Docs
        $r.ok | Should -BeTrue
        $r.data.spaceOk | Should -BeNullOrEmpty
        $r.data.freeGB | Should -BeNullOrEmpty
        [double]$r.data.needGB | Should -BeGreaterThan 0
        Mock Get-GuiAccountBytes { throw 'boom' }
        $r = Invoke-Review $s $s.Docs
        $r.ok | Should -BeTrue
        $r.data.spaceOk | Should -BeNullOrEmpty
    }
    It 'review refuses with the plan''s messages (stopped, paused, old layout)' {
        $s = New-ConvertSetup
        Set-TestRaw $s { param($raw) @($raw.Pairs)[0].Stopped = $true }
        foreach ($a in 'folders.convertReview', 'folders.convert') {
            $r = Invoke-Req (New-Req $a @{ path = $s.Docs; to = 'encrypted' }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly 'Start Docs first, then change it.'
        }
        Set-TestRaw $s { param($raw) @($raw.Pairs)[0].Remove('Stopped'); @($raw.Pairs)[0].Paused = $true }
        foreach ($a in 'folders.convertReview', 'folders.convert') {
            $r = Invoke-Req (New-Req $a @{ path = $s.Plain; to = 'encrypted' }) $s.Path
            $r.error.code | Should -Be 'refused'
            $r.error.message | Should -BeExactly 'Resume Docs first, then change it.'
        }
        $old = New-TestSetup
        $r = Invoke-Req (New-Req 'folders.convertReview' @{ path = $old.Docs; to = 'encrypted' }) $old.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -BeExactly "Changing a folder's kind needs the folder tree in PikPak. Open PikPak Sync to reorganise PikPak first."
        (Invoke-Review $s $s.Docs 'sideways').error.code | Should -Be 'bad-request'
        $r = Invoke-Review $s $s.Sub 'plain'
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Match 'is already a synced folder'
        Should -Invoke Start-GuiDetached -Times 0 -Exactly
    }
    It 'review says an old copy cannot be deleted for a set-up folder without an ID; convert refuses deleting it' {
        $s = New-ConvertSetup -NoIds
        $r = Invoke-Review $s $s.Docs
        $r.ok | Should -BeTrue
        $r.data.canDeleteOldCopy | Should -BeFalse
        $r.data.purgeRefusal | Should -BeExactly 'the folder has no ID yet'
        # a folder that is not set up takes a new ID: its old copy can be deleted
        (Invoke-Review $s $s.Plain).data.canDeleteOldCopy | Should -BeTrue
        Mock Start-GuiDetached { }
        $r = Invoke-Req (New-Req 'folders.convert' @{ path = $s.Docs; to = 'encrypted'; deleteOldCopy = $true }) $s.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Match 'the folder has no ID yet'
        Should -Invoke Start-GuiDetached -Times 0 -Exactly
        (Invoke-Req (New-Req 'folders.convert' @{ path = $s.Docs; to = 'encrypted'; deleteOldCopy = $false }) $s.Path).data.started | Should -BeTrue
    }
    It 'convert preview words the new order and starts nothing' {
        $s = New-ConvertSetup
        Mock Start-GuiDetached { }
        $before = [IO.File]::ReadAllText($s.Path)
        $place = 'in PikPak at PikPak/PC-Mirror/' + (Get-PlainPlace -Path $s.Docs)
        $r = Invoke-Req (New-Req 'folders.convert' @{ path = $s.Docs; to = 'encrypted'; deleteOldCopy = $true } -Preview) $s.Path
        $r.ok | Should -BeTrue
        $r.data.started | Should -BeFalse
        $lines = @($r.data.preview)
        $lines[0] | Should -BeExactly ("Would change 'Docs' ({0}) to encrypted (locked with your recovery key). Would check PikPak's free space and sync it one last time first; if either fails, nothing changes." -f $s.Docs)
        $lines[1] | Should -Match '^Would start in the background: conhost\.exe --headless powershell\.exe .*Convert-Folder\.ps1.* -To encrypted -DeleteOldCopy$'
        $lines[2] | Should -BeExactly ("The old copy {0} would be deleted once the new copy is complete and checked (it goes to PikPak's trash)." -f $place)
        $r = Invoke-Req (New-Req 'folders.convert' @{ path = $s.Docs; to = 'encrypted'; deleteOldCopy = $false } -Preview) $s.Path
        @($r.data.preview)[2] | Should -BeExactly ('The old copy {0} would stay.' -f $place)
        (@($r.data.preview) -join "`n") | Should -Not -Match ([regex]::Escape('pikpak:'))
        # a subfolder that is not set up
        $r = Invoke-Req (New-Req 'folders.convert' @{ path = $s.Plain; to = 'encrypted' } -Preview) $s.Path
        @($r.data.preview)[0] | Should -Match "^Would change 'Plain'"
        Should -Invoke Start-GuiDetached -Times 0 -Exactly
        [IO.File]::ReadAllText($s.Path) | Should -Be $before
    }
    It 'convert starts the job with the right arguments, quotes a path with spaces, and goes the other way' {
        $s = New-ConvertSetup
        Mock Start-GuiDetached { }
        $r = Invoke-Req (New-Req 'folders.convert' @{ path = $s.Docs; to = 'encrypted'; deleteOldCopy = $true }) $s.Path
        $r.ok | Should -BeTrue
        $r.data.started | Should -BeTrue
        Should -Invoke Start-GuiDetached -Times 1 -Exactly -ParameterFilter {
            $FilePath -eq 'conhost.exe' -and $Arguments -match '^--headless powershell\.exe' -and $Arguments -match 'Convert-Folder\.ps1' -and
            $Arguments -match ('-Path ' + [regex]::Escape($s.Docs) + ' -To encrypted -DeleteOldCopy$')
        }
        $r = Invoke-Req (New-Req 'folders.convert' @{ path = $s.Docs; to = 'encrypted' }) $s.Path
        Should -Invoke Start-GuiDetached -Times 1 -Exactly -ParameterFilter { $Arguments -match '-To encrypted$' -and $Arguments -notmatch 'DeleteOldCopy' }
        # a subfolder that is not set up is changed by the same job
        $r = Invoke-Req (New-Req 'folders.convert' @{ path = $s.Plain; to = 'encrypted'; deleteOldCopy = $true }) $s.Path
        $r.data.started | Should -BeTrue
        $spaced = Join-Path $s.Root 'My Photos'
        New-Item -ItemType Directory -Path $spaced -Force | Out-Null
        Set-TestRaw $s { param($raw) $raw.PrivatePaths = @(@($raw.PrivatePaths) + @(@{ Path = $spaced; Name = 'My Photos'; Id = (New-FolderId) })) }
        $r = Invoke-Req (New-Req 'folders.convert' @{ path = $spaced; to = 'plain'; deleteOldCopy = $true }) $s.Path
        $r.ok | Should -BeTrue
        Should -Invoke Start-GuiDetached -Times 1 -Exactly -ParameterFilter { $Arguments.EndsWith('-Path "' + $spaced + '" -To plain -DeleteOldCopy') }
        # nothing in the config changed: the job does that
        @((Get-MirrorConfig -Path $s.Path).PrivatePaths).Count | Should -Be 2
    }
    It 'convert refuses without a recovery key (to encrypted), while a sync runs and while syncing is paused by a limit' {
        $s = New-ConvertSetup
        Mock Start-GuiDetached { }
        Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
        $r = Invoke-Req (New-Req 'folders.convert' @{ path = $s.Docs; to = 'encrypted' }) $s.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Match 'recovery key'
        Mock Invoke-GuiRclone { New-RcloneResult -Output @('pikpak:', 'private:') } -ParameterFilter { $RcloneArgs[0] -eq 'listremotes' }
        Mock Test-SyncRunning { $true }
        (Invoke-Req (New-Req 'folders.convert' @{ path = $s.Docs; to = 'encrypted' }) $s.Path).error.code | Should -Be 'locked'
        Mock Test-SyncRunning { $false }
        $st = New-MirrorState; $st.DayStopped = '2026-10-25'
        Save-MirrorState -StateDir $s.StateDir -State $st
        $r = Invoke-Req (New-Req 'folders.convert' @{ path = $s.Docs; to = 'encrypted' }) $s.Path
        $r.error.code | Should -Be 'refused'
        $r.error.message | Should -Match 'change the folder after the limit resets tomorrow\.$'
        Should -Invoke Start-GuiDetached -Times 0 -Exactly
    }
}
