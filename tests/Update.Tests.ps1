# The updater decides "idle" from the engine's real `status` envelope (simple-updater-plan.md, section 4b).
BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
    function Get-StatusEnvelope($ConfigPath) {
        $request = '{"action":"status"}' | ConvertFrom-Json
        Invoke-GuiRequest -Request $request -RepoRoot $TestDrive -ConfigPath $ConfigPath |
            ConvertTo-Json -Depth 8 -Compress | ConvertFrom-Json
    }
}
Describe 'status, as the updater reads it' {
    BeforeEach {
        Mock Get-CimInstance { @() }
        Mock Get-GuiTaskInfo { @{ Exists = $false; Enabled = $false; NextRun = $null } }
        Mock Get-GuiAboutInfo { @{ UsedBytes = $null; TotalBytes = $null; Error = $null } }
    }
    It 'returns the expanded StateDir and three boolean busy flags' {
        $env:PPS_UPDATE_TEST = Join-Path $TestDrive 'expanded'
        $path = Join-Path $TestDrive 'mirror.config.psd1'
        $config = @{ Remote = 'r'; PrivateRemote = 'p'; MirrorRoot = 'm'; HoldingRoot = 'h'
            LocalHolding = (Join-Path $TestDrive 'holding'); StateDir = '%PPS_UPDATE_TEST%\state'; Pairs = @(); PrivatePaths = @() }
        [IO.File]::WriteAllText($path, (ConvertTo-MirrorConfigText -Config $config))
        try { $result = Get-StatusEnvelope $path } finally { Remove-Item Env:PPS_UPDATE_TEST }
        $result.ok | Should -BeTrue
        $result.data.StateDir | Should -BeExactly (Join-Path $TestDrive 'expanded\state')
        foreach ($key in 'SyncRunning', 'ConversionActive', 'PurgeActive') { $result.data.$key | Should -BeOfType ([bool]) }
    }
    It 'answers <Code> in an error envelope when the settings file is <Case>' -ForEach @(
        @{ Case = 'absent'; Text = $null; Code = 'config-missing' }
        @{ Case = 'broken'; Text = '@{ broken'; Code = 'config-invalid' }
    ) {
        $path = Join-Path $TestDrive "$Case.psd1"
        if ($Text) { [IO.File]::WriteAllText($path, $Text) }
        $result = Get-StatusEnvelope $path
        $result.ok | Should -BeFalse
        $result.error.code | Should -BeExactly $Code
    }
}
