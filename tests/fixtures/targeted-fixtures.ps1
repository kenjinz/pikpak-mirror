function New-ChangeFixture {
    param([string]$Root, [string[]]$Keys = @('Alpha', 'Beta'))
    $cfg = @{
        Layout = 'tree'; Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
        StateDir = (Join-Path $Root 'state'); LocalHolding = (Join-Path $Root 'holding')
        GlobalFiltersFile = (Join-Path $Root 'filters.txt'); PrivatePaths = @(); Pairs = @()
        HoldingDays = 30; MaxDeletePercent = 10; DailyBudgetGB = 8; MonthlyBudgetGB = 250
        QuotaWarnPercent = 90; StaleRunDays = 3; LogKeepDays = 60; BwLimit = 'off'; SyncIntervalMinutes = 60
    }
    $i = 0
    foreach ($key in $Keys) {
        $i++
        $local = Join-Path $Root $key
        $null = New-Item -ItemType Directory -Path $local -Force
        $cfg.Pairs += @{ Name = $key; Local = $local; Remote = (Get-PlainPlace -Path $local); Priority = $i }
    }
    [IO.File]::WriteAllText($cfg.GlobalFiltersFile, '')
    $cfg
}

function Get-FixtureDigest {
    param([string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function New-InventoryGeneration {
    param([string]$Key, [datetime]$Captured, [string]$Digest = 'existing', [switch]$Trusted,
        [string]$Signature = ('a' * 64))
    @{
        StateKey = $Key; Signature = $Signature; Generation = [guid]::NewGuid().ToString('N')
        Captured = $Captured.ToString('o'); LastScan = $Captured.ToString('o'); Trusted = [bool]$Trusted
        Dirs = @{ '' = (Get-FixtureDigest $Digest) }; Files = 1; Ms = 1
    }
}
