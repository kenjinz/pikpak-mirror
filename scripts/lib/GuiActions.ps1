# The desktop app's bridge: one JSON request in, one envelope out (scripts\Invoke-GuiAction.ps1).
#   request : { action, args, preview }
#   envelope: @{ ok = $true; data = ... }  or  @{ ok = $false; error = @{ code; message } }
# Each action is a small Invoke-GuiAction<Name> function taking the request context hashtable.
# Secrets (PikPak password, recovery key) only ever arrive in args; they never go into an envelope,
# a log line or an error message. Windows PowerShell 5.1 compatible; ASCII source.
# Requires every other lib file (loaded by _load.ps1 before this one).

# ===== Envelope, errors and small helpers ===========================================================

function New-GuiException {
    # A handled error: Invoke-GuiRequest turns it into { ok: false, error: { code, message } }.
    param([Parameter(Mandatory)][string]$Code, [Parameter(Mandatory)][string]$Message)
    $e = New-Object System.Exception $Message
    $e.Data['GuiCode'] = $Code
    $e
}

function Get-GuiErrorCode {
    # The GuiCode of a handled error anywhere in the exception chain, else $null.
    param($Exception)
    $e = $Exception
    while ($null -ne $e) {
        if ($e.Data -and $e.Data.Contains('GuiCode')) { return [string]$e.Data['GuiCode'] }
        $e = $e.InnerException
    }
    $null
}

function Get-GuiErrorMessage {
    param($Exception)
    $e = $Exception
    while ($null -ne $e) {
        if ($e.Data -and $e.Data.Contains('GuiCode')) { return $e.Message }
        $e = $e.InnerException
    }
    $Exception.Message
}

function ConvertTo-GuiValue {
    # JSON (PSCustomObject) -> hashtables and arrays the config writer understands. Whole numbers become
    # [int] (or [long] when large), so budgets and days are written as 30, not 30.0.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $Value.PSObject.Properties) { $h[$p.Name] = ConvertTo-GuiValue $p.Value }
        return $h
    }
    if ($Value -is [hashtable]) {
        $h = @{}
        foreach ($k in @($Value.Keys)) { $h[[string]$k] = ConvertTo-GuiValue $Value[$k] }
        return $h
    }
    if ($Value -is [string] -or $Value -is [bool] -or $Value -is [char]) { return $Value }
    if ($Value -is [System.Collections.IEnumerable]) {
        $list = @(foreach ($x in $Value) { , (ConvertTo-GuiValue $x) })
        return , $list
    }
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
        $d = [decimal]$Value
        if ($d -eq [decimal]::Truncate($d) -and $d -ge [decimal][long]::MinValue -and $d -le [decimal][long]::MaxValue) {
            $Value = [long]$d
        }
        else { return $Value }
    }
    if ($Value -is [long] -and $Value -ge [int]::MinValue -and $Value -le [int]::MaxValue) { return [int]$Value }
    $Value
}

function Get-GuiArg {
    # One request argument, or $Default when it is missing or null.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$Name, $Default = $null)
    if ($Ctx.Args.ContainsKey($Name) -and $null -ne $Ctx.Args[$Name]) { return $Ctx.Args[$Name] }
    $Default
}

function Get-GuiPathArg {
    # A folder path argument in canonical spelling; bad-request unless it is an absolute drive path.
    param([Parameter(Mandatory)][hashtable]$Ctx, [string]$Name = 'path')
    $raw = [string](Get-GuiArg $Ctx $Name '')
    if ([string]::IsNullOrWhiteSpace($raw)) { throw (New-GuiException 'bad-request' 'No folder was given.') }
    $p = $null
    try { $p = ConvertTo-MirrorPath $raw } catch { $p = $null }
    if ($null -eq $p -or $p -notmatch '^[A-Za-z]:\\' -or $p.Contains('%')) {
        throw (New-GuiException 'bad-request' ("'{0}' isn't a folder on a drive of this PC (like D:\Photos)." -f $raw))
    }
    $p
}

function Remove-GuiSecretText {
    # Blanks every secret value of the request out of a text before it is logged.
    param([string]$Text, [string[]]$Secrets)
    $t = [string]$Text
    foreach ($s in @($Secrets)) {
        if (-not [string]::IsNullOrEmpty($s) -and $s.Length -ge 3) { $t = $t.Replace($s, '***') }
    }
    $t
}

function Write-GuiLog {
    # Best effort: the engine's daily log when the config is known.
    param($Config, [string]$Message)
    if ($null -eq $Config) { return }
    try { Write-MirrorLog -Config $Config -Message ('App: ' + $Message) } catch { }
}

function Test-GuiPreview { param([hashtable]$Ctx) [bool]$Ctx.Preview }

function Get-GuiPrefixKey {
    param([string]$Path)
    $n = $Path
    try { $n = ConvertTo-MirrorPath $Path } catch { }
    ConvertTo-PrefixKey $n
}

function Get-GuiFolderRelation {
    # 'same', 'inside' (A is inside B), 'contains' (A contains B) or $null.
    param([string]$A, [string]$B)
    $ka = Get-GuiPrefixKey $A; $kb = Get-GuiPrefixKey $B
    if ($ka -eq $kb) { return 'same' }
    if ($ka.StartsWith($kb)) { return 'inside' }
    if ($kb.StartsWith($ka)) { return 'contains' }
    $null
}

function Get-GuiPairList {
    # The config's pairs as one array object (emitted with the comma operator, so a caller gets an array
    # even when there is exactly one pair).
    param([hashtable]$Config)
    , @(@($Config['Pairs']) | Where-Object { $_ })
}

function Test-GuiConfigCandidate {
    # Validates a raw config without touching the real file: writes it to a temp file, loads it the way
    # the engine does and runs Test-MirrorConfig. Returns @{ Errors; Config (expanded, or $null) }.
    param([Parameter(Mandatory)][hashtable]$Config, [string]$NextTo)
    $dir = [IO.Path]::GetTempPath()
    $tmp = Join-Path $dir ('pikpak-gui-{0}.psd1' -f [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($tmp, (ConvertTo-MirrorConfigText -Config $Config), (New-Object System.Text.UTF8Encoding $true))
        try {
            $loaded = Get-MirrorConfig -Path $tmp
            # A relative filter file resolves next to the real config, not the temp file.
            if ($NextTo -and $Config.ContainsKey('GlobalFiltersFile')) {
                $f = [Environment]::ExpandEnvironmentVariables([string]$Config['GlobalFiltersFile'])
                if (-not [IO.Path]::IsPathRooted($f)) { $loaded['GlobalFiltersFile'] = Join-Path (Split-Path -Path $NextTo -Parent) $f }
            }
        }
        catch { return @{ Errors = @("Config could not be loaded: $($_.Exception.Message)"); Config = $null } }
        return @{ Errors = @(Test-MirrorConfig -Config $loaded); Config = $loaded }
    }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

function Save-GuiConfig {
    # Saves a raw config (or under preview only validates it). config-invalid with every message on failure.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][hashtable]$Config)
    if (Test-GuiPreview $Ctx) {
        $check = Test-GuiConfigCandidate -Config $Config -NextTo $Ctx.ConfigPath
        $errs = @($check.Errors)
    }
    else { $errs = @(Save-MirrorConfig -Path $Ctx.ConfigPath -Config $Config) }
    if ($errs.Count -gt 0) { throw (New-GuiException 'config-invalid' ($errs -join ' ')) }
}

# ===== Wrappers around the outside world (mocked in tests) ==========================================

function Invoke-GuiRclone {
    # Runs rclone with stdout and stderr captured separately; nothing is shown. rclone writes UTF-8, so the
    # console decoding is switched to UTF-8 for the call (names like Songs with diacritics survive).
    param([Parameter(Mandatory)][string[]]$RcloneArgs)
    $out = New-Object System.Collections.Generic.List[string]
    $err = New-Object System.Collections.Generic.List[string]
    $prevPref = $ErrorActionPreference
    $prevEnc = $null
    try { $prevEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch { $prevEnc = $null }
    $ErrorActionPreference = 'Continue'
    $code = 0
    try {
        $global:LASTEXITCODE = 0
        & rclone @RcloneArgs 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { $err.Add([string]$_) } else { $out.Add([string]$_) }
        }
        $code = [int]$global:LASTEXITCODE
    }
    catch [System.Management.Automation.CommandNotFoundException] { $code = 127 }
    finally {
        $ErrorActionPreference = $prevPref
        if ($null -ne $prevEnc) { try { [Console]::OutputEncoding = $prevEnc } catch { } }
    }
    [pscustomobject]@{ ExitCode = $code; Output = $out.ToArray(); Errors = $err.ToArray() }
}

function Get-GuiTaskInfo {
    # @{ Exists; Enabled; State; NextRun ('yyyy-MM-ddTHH:mm:ss' or $null) } of a scheduled task.
    param([Parameter(Mandatory)][string]$TaskName)
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -eq $t) { return @{ Exists = $false; Enabled = $false; State = $null; NextRun = $null } }
    $next = $null
    try {
        $i = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop
        if ($null -ne $i.NextRunTime) { $next = ([datetime]$i.NextRunTime).ToString('s', [Globalization.CultureInfo]::InvariantCulture) }
    }
    catch { }
    @{ Exists = $true; Enabled = ([string]$t.State -ne 'Disabled'); State = [string]$t.State; NextRun = $next }
}

function Set-GuiTaskEnabled {
    param([Parameter(Mandatory)][string]$TaskName, [Parameter(Mandatory)][bool]$Enabled)
    if ($Enabled) { Enable-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Out-Null }
    else { Disable-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Out-Null }
}

function Start-GuiTask {
    param([Parameter(Mandatory)][string]$TaskName)
    Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Out-Null
}

function Start-GuiDetached {
    # Starts a process with no window and does not wait for it.
    param([Parameter(Mandatory)][string]$FilePath, [Parameter(Mandatory)][string]$Arguments)
    Start-Process -FilePath $FilePath -ArgumentList $Arguments -WindowStyle Hidden | Out-Null
}

function Get-GuiKnownFolderPath {
    param([Parameter(Mandatory)][string]$Which)
    [Environment]::GetFolderPath($Which)
}

function Get-GuiBestDrive {
    # Root ('D:\') of the fixed drive with the most free space.
    $best = [IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady } |
        Sort-Object -Property AvailableFreeSpace -Descending | Select-Object -First 1
    if ($null -eq $best) { return 'C:\' }
    [string]$best.Name
}

# ===== PikPak account (about) ======================================================================

function Get-GuiRcloneConfigDump {
    # `rclone config dump` as an object, or $null. Holds secrets in memory only; callers take single fields.
    $r = Invoke-GuiRclone -RcloneArgs @('config', 'dump')
    if ($r.ExitCode -ne 0) { return $null }
    try { return ((@($r.Output) -join "`n") | ConvertFrom-Json) } catch { return $null }
}

function Get-GuiRemoteEntry {
    param($Dump, [string]$Name)
    if ($null -eq $Dump -or [string]::IsNullOrEmpty($Name)) { return $null }
    $p = $Dump.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    $p.Value
}

function Resolve-GuiRemoteTarget {
    # The real remote behind a name, following one level of alias ('pikpak' = alias of 'Pikpak remote:'):
    # @{ Name; User } or $null when it is not in the dump.
    param($Dump, [Parameter(Mandatory)][string]$Remote)
    $name = $Remote
    $e = Get-GuiRemoteEntry $Dump $name
    if ($null -eq $e) { return $null }
    if ([string]$e.type -eq 'alias') {
        $target = [string]$e.remote
        $colon = $target.IndexOf(':')
        if ($colon -le 0) { return $null }
        $name = $target.Substring(0, $colon)
        $e = Get-GuiRemoteEntry $Dump $name
        if ($null -eq $e) { return $null }
    }
    $user = $null
    if ($null -ne $e.PSObject.Properties['user']) { $user = [string]$e.user }
    @{ Name = $name; User = $user }
}

function Get-GuiRemoteEmail {
    # The PikPak user of a remote, following one level of alias.
    param([Parameter(Mandatory)][string]$Remote)
    $t = Resolve-GuiRemoteTarget -Dump (Get-GuiRcloneConfigDump) -Remote $Remote
    if ($null -eq $t) { return $null }
    $t.User
}

function Clear-GuiAboutCache {
    # Forgets the cached account check (e.g. an old "signed out" after a successful sign-in).
    param([Parameter(Mandatory)][hashtable]$Ctx)
    if ($null -eq $Ctx.Config -or [string]::IsNullOrWhiteSpace([string]$Ctx.Config.StateDir)) { return }
    $cache = Join-Path ([string]$Ctx.Config.StateDir) 'gui-about.json'
    if (Test-Path -LiteralPath $cache) { Remove-Item -LiteralPath $cache -Force -ErrorAction SilentlyContinue }
}

function Get-GuiAccountBytes {
    # `rclone about --json <remote>:` -> @{ TotalBytes; UsedBytes; Error ($null|'auth'|'network'); Detail }.
    # Short timeouts: the app waits on this call (status polls included).
    param([Parameter(Mandatory)][string]$Remote)
    $r = Invoke-GuiRclone -RcloneArgs @('about', '--json', '--contimeout', '10s', '--timeout', '30s', ($Remote + ':'))
    $text = ((@($r.Output) + @($r.Errors)) -join ' ')
    if ($r.ExitCode -ne 0) {
        $kind = 'network'
        if ($text -match '401|unauthori|invalid_grant|captcha') { $kind = 'auth' }
        return @{ TotalBytes = $null; UsedBytes = $null; Error = $kind; Detail = ('rclone about exit {0}: {1}' -f $r.ExitCode, $text) }
    }
    $json = (@($r.Output) -join "`n")
    $a = $json.IndexOf('{'); $b = $json.LastIndexOf('}')
    $obj = $null
    if ($a -ge 0 -and $b -gt $a) { try { $obj = $json.Substring($a, $b - $a + 1) | ConvertFrom-Json } catch { $obj = $null } }
    if ($null -eq $obj) { return @{ TotalBytes = $null; UsedBytes = $null; Error = 'network'; Detail = 'rclone about gave no JSON: ' + $text } }
    $total = $null; $used = $null
    if ($null -ne $obj.PSObject.Properties['total']) { $total = [long]$obj.total }
    if ($null -ne $obj.PSObject.Properties['used']) { $used = [long]$obj.used }
    @{ TotalBytes = $total; UsedBytes = $used; Error = $null; Detail = $null }
}

function Get-GuiAboutInfo {
    # Account size and email, cached in <StateDir>\gui-about.json for 10 minutes (errors too, so an
    # offline PC does not run rclone on every status poll). -Refresh always asks PikPak.
    param([Parameter(Mandatory)][hashtable]$Config, [switch]$Refresh, [datetime]$Now = (Get-Date))
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $cache = Join-Path ([string]$Config.StateDir) 'gui-about.json'
    if (-not $Refresh -and (Test-Path -LiteralPath $cache)) {
        try {
            $c = [IO.File]::ReadAllText($cache, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $checked = ConvertTo-GuiDate $c.CheckedAt
            if ($null -ne $checked) {
                $age = ($Now - $checked).TotalMinutes
                if ($age -ge 0 -and $age -lt 10) {
                    $info = @{ UsedBytes = $null; TotalBytes = $null; Email = $null; CheckedAt = (ConvertTo-IsoText $c.CheckedAt); Error = $null }
                    if ($null -ne $c.UsedBytes) { $info.UsedBytes = [long]$c.UsedBytes }
                    if ($null -ne $c.TotalBytes) { $info.TotalBytes = [long]$c.TotalBytes }
                    if ($null -ne $c.Email) { $info.Email = [string]$c.Email }
                    if ($null -ne $c.Error) { $info.Error = [string]$c.Error }
                    return $info
                }
            }
        }
        catch { }
    }
    $info = @{ UsedBytes = $null; TotalBytes = $null; Email = $null; CheckedAt = $Now.ToString('o', $inv); Error = $null }
    if (-not (Test-RcloneInstalled)) {
        $info.Error = 'rclone-missing'
        return $info
    }
    $acct = Get-GuiAccountBytes -Remote ([string]$Config.Remote)
    $info.UsedBytes = $acct.UsedBytes; $info.TotalBytes = $acct.TotalBytes; $info.Error = $acct.Error
    if ($null -ne $acct.Detail) { Write-GuiLog $Config ('PikPak account check failed: ' + $acct.Detail) }
    try { $info.Email = Get-GuiRemoteEmail -Remote ([string]$Config.Remote) } catch { }
    try {
        if (-not (Test-Path -LiteralPath $Config.StateDir)) { New-Item -ItemType Directory -Path $Config.StateDir -Force | Out-Null }
        [IO.File]::WriteAllText($cache, ($info | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding $false))
    }
    catch { }
    $info
}

function Get-GuiAccountErrorMessage {
    param([string]$Code)
    switch ($Code) {
        'auth' { return 'PikPak signed you out. Sign in again so syncing can carry on.' }
        'rclone-missing' { return "rclone isn't installed on this PC, so PikPak can't be reached. Run the setup again to install it." }
        default { return "Couldn't reach PikPak. Check your internet connection and try again." }
    }
}

# ===== The request ==================================================================================

function Invoke-GuiRequest {
    # One request -> one envelope hashtable. Never throws.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowNull()]$Request,
        [Parameter(Mandatory)][string]$ConfigPath,
        [string]$RepoRoot = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)),
        [datetime]$Now = (Get-Date)
    )
    $ctx = @{ Action = $null; Args = @{}; Preview = $false; Config = $null; ConfigPath = $ConfigPath; RepoRoot = $RepoRoot; Now = $Now }
    $secrets = @()
    try {
        if ($null -eq $Request -or $null -eq $Request.PSObject.Properties['action'] -or [string]::IsNullOrWhiteSpace([string]$Request.action)) {
            throw (New-GuiException 'bad-request' 'The request names no action.')
        }
        $ctx.Action = [string]$Request.action
        if ($null -ne $Request.PSObject.Properties['args'] -and $null -ne $Request.args) {
            $a = ConvertTo-GuiValue $Request.args
            if ($a -isnot [hashtable]) { throw (New-GuiException 'bad-request' 'The request args must be an object.') }
            $ctx.Args = $a
        }
        foreach ($k in @('password', 'recoveryKey', 'salt')) { if ($ctx.Args.ContainsKey($k)) { $secrets += [string]$ctx.Args[$k] } }
        if ($null -ne $Request.PSObject.Properties['preview']) { $ctx.Preview = [bool]$Request.preview }

        $needsConfig = $true
        switch -CaseSensitive ($ctx.Action) {
            'status' { $fn = 'Invoke-GuiActionStatus' }
            'activity.get' { $fn = 'Invoke-GuiActionActivityGet' }
            'about' { $fn = 'Invoke-GuiActionAbout' }
            'config.get' { $fn = 'Invoke-GuiActionConfigGet' }
            'config.save' { $fn = 'Invoke-GuiActionConfigSave' }
            'folders.suggest' { $fn = 'Invoke-GuiActionFoldersSuggest'; $needsConfig = $false }
            'folders.size' { $fn = 'Invoke-GuiActionFoldersSize'; $needsConfig = $false }
            'folders.add' { $fn = 'Invoke-GuiActionFoldersAdd' }
            'folders.convert' { $fn = 'Invoke-GuiActionFoldersConvert' }
            'folders.convertReview' { $fn = 'Invoke-GuiActionFoldersConvertReview' }
            'folders.pause' { $fn = 'Invoke-GuiActionFoldersPause' }
            'folders.resume' { $fn = 'Invoke-GuiActionFoldersResume' }
            'folders.stop' { $fn = 'Invoke-GuiActionFoldersStop' }
            'folders.deleteRemote' { $fn = 'Invoke-GuiActionFoldersDeleteRemote' }
            'folders.stopInside' { $fn = 'Invoke-GuiActionFoldersStopInside' }
            'folders.start' { $fn = 'Invoke-GuiActionFoldersStart' }
            'folders.forget' { $fn = 'Invoke-GuiActionFoldersForget' }
            'folders.tree' { $fn = 'Invoke-GuiActionFoldersTree' }
            'folders.ensureIds' { $fn = 'Invoke-GuiActionFoldersEnsureIds' }
            'folders.identify' { $fn = 'Invoke-GuiActionFoldersIdentify' }
            'folders.locateReview' { $fn = 'Invoke-GuiActionFoldersLocateReview' }
            'folders.locate' { $fn = 'Invoke-GuiActionFoldersLocate' }
            'folders.adopt' { $fn = 'Invoke-GuiActionFoldersAdopt' }
            'folders.newId' { $fn = 'Invoke-GuiActionFoldersNewId' }
            'private.review' { $fn = 'Invoke-GuiActionPrivateReview' }
            'private.remoteList' { $fn = 'Invoke-GuiActionPrivateRemoteList' }
            'private.pikpakNames' { $fn = 'Invoke-GuiActionPrivatePikpakNames' }
            'private.download' { $fn = 'Invoke-GuiActionPrivateDownload' }
            'private.deleteRemote' { $fn = 'Invoke-GuiActionPrivateDeleteRemote' }
            'private.reconnect' { $fn = 'Invoke-GuiActionPrivateReconnect' }
            'migration.preview' { $fn = 'Invoke-GuiActionMigrationPreview' }
            'migration.run' { $fn = 'Invoke-GuiActionMigrationRun' }
            'sync.start' { $fn = 'Invoke-GuiActionSyncStart' }
            'sync.startTargets' { $fn = 'Invoke-GuiActionSyncStartTargets' }
            'sync.repair' { $fn = 'Invoke-GuiActionSyncRepair' }
            'sync.folder' { $fn = 'Invoke-GuiActionSyncFolder' }
            'watch.roots' { $fn = 'Invoke-GuiActionWatchRoots' }
            'watch.changed' { $fn = 'Invoke-GuiActionWatchChanged' }
            'cleanup' { $fn = 'Invoke-GuiActionCleanup' }
            'schedule.get' { $fn = 'Invoke-GuiActionScheduleGet' }
            'schedule.set' { $fn = 'Invoke-GuiActionScheduleSet' }
            'holding.list' { $fn = 'Invoke-GuiActionHoldingList' }
            'holding.restore' { $fn = 'Invoke-GuiActionHoldingRestore' }
            'key.show' { $fn = 'Invoke-GuiActionKeyShow' }
            'backup.push' { $fn = 'Invoke-GuiActionBackupPush' }
            'private.usekey' { $fn = 'Invoke-GuiActionPrivateUsekey' }
            'private.keyState' { $fn = 'Invoke-GuiActionPrivateKeyState' }
            'private.restore' { $fn = 'Invoke-GuiActionPrivateRestore' }
            'setup.signin' { $fn = 'Invoke-GuiActionSetupSignin'; $needsConfig = $false }
            'setup.finish' { $fn = 'Invoke-GuiActionSetupFinish'; $needsConfig = $false }
            'setup.newkey' { $fn = 'Invoke-GuiActionSetupNewkey'; $needsConfig = $false }
            'setup.usekey' { $fn = 'Invoke-GuiActionSetupUsekey'; $needsConfig = $false }
            'setup.discover' { $fn = 'Invoke-GuiActionSetupDiscover'; $needsConfig = $false }
            'setup.scan' { $fn = 'Invoke-GuiActionSetupScan'; $needsConfig = $false }
            'setup.sizes' { $fn = 'Invoke-GuiActionSetupSizes'; $needsConfig = $false }
            'setup.layoutCheck' { $fn = 'Invoke-GuiActionSetupLayoutCheck'; $needsConfig = $false }
            default { throw (New-GuiException 'bad-request' ("Unknown action '{0}'." -f $ctx.Action)) }
        }

        if ($needsConfig) {
            if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
                throw (New-GuiException 'config-missing' "PikPak Sync isn't set up on this PC yet. Run the setup to choose what to sync.")
            }
            try { $ctx.Config = Get-MirrorConfig -Path $ConfigPath }
            catch { throw (New-GuiException 'config-invalid' ("Your settings file couldn't be read: {0}" -f $_.Exception.Message)) }
        }
        elseif (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
            # Only for logging; these actions work without a config.
            try { $ctx.Config = Get-MirrorConfig -Path $ConfigPath } catch { $ctx.Config = $null }
        }

        $data = & $fn -Ctx $ctx 3>$null 4>$null 5>$null 6>$null
        $envelope = @{ ok = $true; data = $data }
        if ($ctx.ContainsKey('Warning') -and $ctx.Warning) { $envelope['warning'] = [string]$ctx.Warning }
        return $envelope
    }
    catch {
        $code = Get-GuiErrorCode $_.Exception
        if ($null -ne $code) {
            return @{ ok = $false; error = @{ code = $code; message = (Remove-GuiSecretText (Get-GuiErrorMessage $_.Exception) $secrets) } }
        }
        $where = ''
        if ($_.InvocationInfo) { $where = ' at ' + $_.InvocationInfo.PositionMessage.Replace("`r", ' ').Replace("`n", ' ') }
        Write-GuiLog $ctx.Config (Remove-GuiSecretText ('action {0} failed: {1}{2}' -f $ctx.Action, $_.Exception.Message, $where) $secrets)
        return @{ ok = $false; error = @{ code = 'internal'; message = 'Something went wrong in PikPak Sync. Details are in the log.' } }
    }
    finally {
        if ($ctx.Args.ContainsKey('password')) { $ctx.Args['password'] = $null }
        if ($ctx.Args.ContainsKey('recoveryKey')) { $ctx.Args['recoveryKey'] = $null }
        if ($ctx.Args.ContainsKey('salt')) { $ctx.Args['salt'] = $null }
        $secrets = $null
    }
}

# ===== Actions: Home ================================================================================

function Invoke-GuiActionActivityGet {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $stateDir = $Ctx.Config.StateDir
    $snapshot = Get-RunStatus -StateDir $stateDir
    $state = Get-MirrorState -StateDir $stateDir
    $run = Resolve-RunActivity -Snapshot $snapshot -LastRunInfo $state.LastRunInfo
    $id = [string](Get-GuiArg $Ctx 'runId' '')
    if ($id -and $id -cnotmatch '^[0-9a-f]{32}$') { throw (New-GuiException 'bad-request' 'Invalid run ID.') }
    $since = 0L
    if (-not [long]::TryParse([string](Get-GuiArg $Ctx 'since' '0'), [ref]$since) -or $since -lt 0) {
        throw (New-GuiException 'bad-request' 'Invalid activity cursor.')
    }
    $limit = 50
    if (-not [int]::TryParse([string](Get-GuiArg $Ctx 'limit' '50'), [ref]$limit)) {
        throw (New-GuiException 'bad-request' 'Invalid activity page size.')
    }
    $filter = [string](Get-GuiArg $Ctx 'filter' 'all')
    if ($filter -cnotin @('all', 'failed', 'ok', 'synced')) { throw (New-GuiException 'bad-request' 'Invalid activity filter.') }
    $type = [string](Get-GuiArg $Ctx 'type' 'all')
    if ($type -cnotin @('all', 'transfer', 'removal', 'conversion')) { throw (New-GuiException 'bad-request' 'Invalid activity type.') }
    $sort = [string](Get-GuiArg $Ctx 'sort' 'oldest')
    if ($sort -cnotin @('oldest', 'newest')) { throw (New-GuiException 'bad-request' 'Invalid activity sort.') }
    $before = [string](Get-GuiArg $Ctx 'before' '')
    if ($before -and $before -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z:(?:[ef][0-9]{16}|c[0-9a-f]{32})$') {
        throw (New-GuiException 'bad-request' 'Invalid activity boundary.')
    }
    $folder = [string](Get-GuiArg $Ctx 'folder' '')
    if ($folder -and $folder -cnotmatch '^[0-9a-f]{64}$') { throw (New-GuiException 'bad-request' 'Invalid activity folder.') }
    $currentId = [string]$run.Run.RunId
    $latest = -not $id
    if ($latest) { $id = $currentId }
    $cursorRunId = [string](Get-GuiArg $Ctx 'cursorRunId' '')
    $includeEvents = Get-GuiArg $Ctx 'events' $true
    if ($includeEvents -isnot [bool]) { throw (New-GuiException 'bad-request' 'Invalid activity events option.') }
    $view = Get-ActivityView -StateDir $stateDir -RunId $id -Since $since -Limit $limit -Filter $filter -Folder $folder -IncludeEvents $includeEvents -Sort $sort -Before $before -Type $type -IncludeConversions:$latest -Latest:$latest -Active:($run.Kind -eq 'active') -CursorRunId $cursorRunId
    $view.currentRunId = $currentId
    $view.run = $run
    $view
}

function Invoke-GuiActionStatus {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $cfg = $Ctx.Config
    $task = Get-GuiTaskInfo -TaskName 'PikPakMirror-Sync'
    $watch = Get-GuiTaskInfo -TaskName 'PikPakMirror-Watch'
    $about = Get-GuiAboutInfo -Config $cfg -Now $Ctx.Now
    # Drive letters of the synced folders whose drive is not there (an unplugged drive, not a moved folder).
    $missingDrives = @()
    $missingLocal = @{}
    $seenDrives = @{}
    foreach ($f in @(Get-SyncFolders -Config $cfg)) {
        $loc = [string]$f.Local
        if ($loc -match '^[A-Za-z]:') {
            $letter = $loc.Substring(0, 1).ToUpperInvariant()
            if (-not $seenDrives.ContainsKey($letter)) {
                $seenDrives[$letter] = $true
                if (-not (Test-Path -LiteralPath ($letter + ':\'))) { $missingDrives += $letter }
            }
            if ($missingDrives -contains $letter) { continue }
        }
        if ($f.Paused -or $f.Stopped -or -not $loc) { continue }
        try {
            if (-not (Test-Path -LiteralPath $loc -PathType Container -ErrorAction Stop)) { $missingLocal[$loc] = $true }
        }
        catch { }  # An unreadable path doesn't establish that the folder is gone.
    }
    # The finished snapshot is published after state. Read them in that order so its issue advice is available.
    $snapshot = Get-RunStatus -StateDir $cfg.StateDir
    $state = Get-MirrorState -StateDir $cfg.StateDir
    $facts = @{
        MissingDrives = [string[]]$missingDrives
        MissingLocal  = $missingLocal
        SyncRunning  = [bool](Test-SyncRunning -StateDir $cfg.StateDir)
        Activity     = (Resolve-RunActivity -Snapshot $snapshot -LastRunInfo $state.LastRunInfo)
        TaskEnabled  = ([bool]$task.Exists -and [bool]$task.Enabled)
        NextRun      = $task.NextRun
        About        = @{ UsedBytes = $about['UsedBytes']; TotalBytes = $about['TotalBytes']; Error = $about['Error'] }
        ConfigErrors = @(Test-MirrorConfig -Config $cfg)
        ChangeDetection = (Get-GuiChangeDetection -Config $cfg -SyncEnabled:$task.Enabled -WatchEnabled:$watch.Enabled -Now $Ctx.Now)
        WaitingChanges = (Get-GuiWaitingChanges -Config $cfg -Queue (Get-TargetQueue -StateDir $cfg.StateDir))
    }
    $status = Get-GuiStatus -Config $cfg -State $state -Now $Ctx.Now -Facts $facts
    $status['backup'] = Get-GuiBackupInfo -Config $cfg -Now $Ctx.Now
    $conversions = @(Get-ConversionActivity $cfg.StateDir)
    # The app updater takes sync.lock here while it replaces the program.
    $status['StateDir'] = [string]$cfg.StateDir
    $status['ConversionActive'] = @($conversions | Where-Object Kind -eq 'active').Count -gt 0
    $status['ConversionStamp'] = (@($conversions | ForEach-Object { $_.Id + ':' + $_.Updated + ':' + $_.Kind }) -join '|')
    $purge = Get-LatestPurgeActivity $cfg.StateDir
    $status['PurgeActive'] = $null -ne $purge -and $purge.Kind -eq 'active'
    $status['PurgeStamp'] = if ($purge) { $purge.Id + ':' + $purge.Updated + ':' + $purge.Kind } else { '' }
    $status
}

function Invoke-GuiActionAbout {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $info = Get-GuiAboutInfo -Config $Ctx.Config -Refresh:([bool](Get-GuiArg $Ctx 'refresh' $false)) -Now $Ctx.Now
    if ($info.Error) { throw (New-GuiException ([string]$info.Error) (Get-GuiAccountErrorMessage ([string]$info.Error))) }
    @{ usedBytes = $info.UsedBytes; totalBytes = $info.TotalBytes; email = $info.Email; checkedAt = $info.CheckedAt }
}

# ===== Actions: settings file =======================================================================

function Invoke-GuiActionConfigGet {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $cfg = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    # A file that only has the old per-run RunBudgetGB shows (and, once saved, keeps) that number as the daily limit.
    if (-not $cfg.ContainsKey('DailyBudgetGB') -and $cfg.ContainsKey('RunBudgetGB')) { $cfg['DailyBudgetGB'] = Get-DailyBudgetGB -Config $cfg }
    $cfg
}

function Invoke-GuiActionConfigSave {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $cfg = Get-GuiArg $Ctx 'config'
    if ($cfg -isnot [hashtable]) { throw (New-GuiException 'bad-request' 'No settings were given to save.') }
    Save-GuiConfig -Ctx $Ctx -Config $cfg
    if (Test-GuiPreview $Ctx) { return @{ saved = $false; preview = @('Would save the settings to ' + $Ctx.ConfigPath) } }
    @{ saved = $true }
}

# ===== Actions: folders =============================================================================

function Invoke-GuiActionFoldersSuggest {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $rows = foreach ($k in @(@('Pictures', 'MyPictures'), @('Documents', 'MyDocuments'), @('Desktop', 'Desktop'), @('Music', 'MyMusic'), @('Videos', 'MyVideos'))) {
        $p = [string](Get-GuiKnownFolderPath -Which $k[1])
        @{ name = $k[0]; path = $p; exists = (-not [string]::IsNullOrEmpty($p) -and (Test-Path -LiteralPath $p -PathType Container)) }
    }
    , @($rows)
}

function Measure-GuiFolder {
    # Bytes under a folder, giving up after $MaxSeconds (complete = $false). Never follows junctions.
    # changed: the newest file's last-write day ('yyyy-MM-dd', local time; the ID files left out), or $null.
    param([Parameter(Mandatory)][string]$Path, [int]$MaxSeconds = 20)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $limit = [long]$MaxSeconds * 1000
    $bytes = [long]0
    $newest = [datetime]::MinValue
    $flag = [IO.FileAttributes]::ReparsePoint
    $stack = New-Object System.Collections.Generic.Stack[IO.DirectoryInfo]
    $stack.Push((New-Object IO.DirectoryInfo $Path))
    $complete = $true
    while ($stack.Count -gt 0) {
        if ($sw.ElapsedMilliseconds -ge $limit) { $complete = $false; break }
        $dir = $stack.Pop()
        try { $items = $dir.GetFileSystemInfos() } catch { continue }
        foreach ($i in $items) {
            if ($i -is [IO.FileInfo]) {
                $bytes += $i.Length
                if ($i.Name -ine '.pikpak-sync.json' -and $i.Name -ine '.pikpak-encrypted.json' -and $i.LastWriteTime -gt $newest) { $newest = $i.LastWriteTime }
            }
            elseif (($i.Attributes -band $flag) -eq 0) { $stack.Push($i) }
        }
    }
    $changed = $null
    if ($newest -gt [datetime]::MinValue) { $changed = $newest.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
    @{ bytes = $bytes; complete = $complete; changed = $changed }
}

function Invoke-GuiActionFoldersSize {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $p = Get-GuiPathArg $Ctx
    $max = 20
    try { $max = [int](Get-GuiArg $Ctx 'maxSeconds' 20) } catch { $max = 20 }
    if ($max -lt 1) { $max = 1 }
    if (Test-Path -LiteralPath $p -PathType Leaf) {
        $fi = Get-Item -LiteralPath $p -Force
        return @{ bytes = [long]$fi.Length; complete = $true; changed = $fi.LastWriteTime.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
    }
    if (-not (Test-Path -LiteralPath $p -PathType Container)) { throw (New-GuiException 'not-found' ("The folder {0} wasn't found." -f $p)) }
    Measure-GuiFolder -Path $p -MaxSeconds $max
}

function Get-GuiAddRefusal {
    # Plain-words reason why $Path cannot be added as -Kind ('pair' synced, 'private' encrypted), or $null when it
    # can (first match wins): a drive root; the same as, inside or around LocalHolding, StateDir or -RepoRoot (the
    # app's own folder); the same path as a stopped configured folder, a synced one or an encrypted one
    # (-SamePrivateOk lets private.restore keep an already configured private folder); inside a stopped folder.
    # Every other nesting is allowed. Messages name PC paths: for the app only,
    # never for a log.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('pair', 'private')][string]$Kind, [string]$RepoRoot, [switch]$SamePrivateOk)
    $canon = $Path
    try { $canon = ConvertTo-MirrorPath $Path } catch { }
    if ($canon -match '^[A-Za-z]:\\?$') { return ('{0} is a whole drive. Choose a folder on it.' -f $Path) }
    $lh = [string]$Config['LocalHolding']
    if ($lh -and $null -ne (Get-GuiFolderRelation $Path $lh)) {
        return ('{0} overlaps {1}, where PikPak Sync keeps deleted files. Choose another folder.' -f $Path, $lh)
    }
    foreach ($own in @([string]$Config['StateDir'], $RepoRoot)) {
        if ([string]::IsNullOrWhiteSpace($own)) { continue }
        if ($null -ne (Get-GuiFolderRelation $Path $own)) {
            return ('{0} overlaps {1}, where PikPak Sync keeps its own files. Choose another folder.' -f $Path, $own)
        }
    }
    $key = Get-GuiPrefixKey $Path
    $entries = @(Get-TreeEntries -Config $Config)
    $same = @($entries | Where-Object { $_.Key -eq $key })
    foreach ($t in $same) {
        if ($t.Stopped) { return ("{0} is set up already (as '{1}') and stopped. Use Start sync on its row on Home." -f $Path, [string]$t.Entry['Name']) }
    }
    foreach ($t in @($same | Where-Object { $_.Kind -eq 'pair' })) {
        if ($Kind -eq 'pair') { return ("{0} is already synced (as '{1}')." -f $Path, [string]$t.Entry['Name']) }
        return ('{0} is synced now. Use Make encrypted on its row on Home, so it is synced one last time first.' -f $Path)
    }
    foreach ($t in @($same | Where-Object { $_.Kind -eq 'private' })) {
        if ($Kind -eq 'pair') { return ('{0} is an encrypted folder; it is synced locked with your recovery key, so it cannot also be synced unencrypted.' -f $Path) }
        if (-not $SamePrivateOk) { return ('{0} is already an encrypted folder.' -f $Path) }
    }
    # Inside a stopped folder: named by the top-most enclosing folder that is stopped itself.
    $top = $null
    foreach ($t in $entries) {
        if (-not [bool]$t.Entry['Stopped']) { continue }
        if ($t.Key.Length -ge $key.Length -or -not $key.StartsWith($t.Key, [StringComparison]::Ordinal)) { continue }
        if ($null -eq $top -or $t.Key.Length -lt $top.Key.Length) { $top = $t }
    }
    if ($null -ne $top) { return ('{0} is inside {1}, which is stopped. Use Start sync on {1} first.' -f $Path, $top.Local) }
    $null
}

# ----- folders.add: set-up subfolders recorded with the folder ---------------------------------------
# A folder below the one being added whose ID file says it was set up as the other kind is recorded as a folder of
# its own kind, in the same save, so adding a parent never changes a folder's kind.

function Get-GuiAddRecordPlan {
    # What adding $Path as -Kind records: @{ Record (Get-AddTreePlan items); Inside; Problem (why the add is refused,
    # or $null: Record is then empty) }. -Scan: a Find-SetUpFolders result. -OwnIds: the IDs of the folder itself (a
    # found folder with one of them is a copy of it). Problem names PC paths: for the app only, never for a log.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('pair', 'private')][string]$Kind, [Parameter(Mandatory)][hashtable]$Scan, [string[]]$OwnIds)
    $own = @{}
    foreach ($i in @($OwnIds)) { if (-not [string]::IsNullOrWhiteSpace($i)) { $own[$i.ToLowerInvariant()] = $true } }
    foreach ($f in @($Scan.Items)) {
        if ($null -eq $f -or [string]::IsNullOrEmpty([string]$f.Id)) { continue }
        if ($own.ContainsKey(([string]$f.Id).ToLowerInvariant())) {
            return @{ Record = @(); Inside = @(); Problem = ('{0} has the same ID as {1}. Add {0} on its own first to choose what to do.' -f [string]$f.Path, $Path) }
        }
    }
    $plan = Get-AddTreePlan -Config $Config -Path $Path -Kind $Kind -Found @($Scan.Items)
    @{ Record = @($plan.Record); Inside = @($plan.Inside); Problem = $plan.Problem }
}

function Get-GuiAddRecords {
    # folders.add: scans $Path and returns the records to save with it (refused when the plan has a Problem). Warns
    # (Ctx.Warning) when not every folder could be checked; only what was found is recorded. Emitted unrolled.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Kind, [string]$Id)
    $scan = Find-SetUpFolders -Path $Path
    $ids = @($Id)
    $m = Read-GuiValidMarker -Path $Path
    if ($null -ne $m) { $ids += [string]$m.Id }
    $plan = Get-GuiAddRecordPlan -Config $Ctx.Config -Path $Path -Kind $Kind -Scan $scan -OwnIds $ids
    if ($null -ne $plan.Problem) { throw (New-GuiException 'refused' $plan.Problem) }
    if (-not $scan.Complete) { $Ctx.Warning = 'Not every folder inside this folder could be checked for folders that were set up before.' }
    @($plan.Record)
}

function Add-GuiRecordEntries {
    # Appends a raw config entry to -Raw for each of -Records (Get-AddTreePlan Record items), named uniquely against
    # what -Raw holds (the folder being added and the records before it): a synced folder as New-MirrorPair makes
    # it, an encrypted one named as an encrypted add names it; each with the ID from its ID file (a new one when it has
    # none) and Stopped when it lies inside a stopped folder. Emits the entries unrolled.
    param([Parameter(Mandatory)][hashtable]$Raw, [object[]]$Records)
    foreach ($r in @($Records | Where-Object { $_ })) {
        $id = [string]$r.Id
        if ([string]::IsNullOrWhiteSpace($id)) { $id = New-FolderId }
        if ([string]$r.Kind -eq 'private') {
            $e = @{ Path = [string]$r.Path; Name = (New-ConversionPrivateName -Config $Raw -Path ([string]$r.Path)); Id = $id }
            if ($r.Stopped) { $e['Stopped'] = $true }
            $Raw['PrivatePaths'] = @(@($Raw['PrivatePaths']) | Where-Object { $_ }) + @($e)
        }
        else {
            $e = New-MirrorPair -Path ([string]$r.Path) -Config $Raw
            $e['Id'] = $id
            if ($r.Stopped) { $e['Stopped'] = $true }
            $Raw['Pairs'] = @(@($Raw['Pairs']) | Where-Object { $_ }) + @($e)
        }
        $e
    }
}

function Get-GuiRecordPreview {
    # The preview line of each recorded entry (raw entries: a synced one has Local). Emitted unrolled.
    param([object[]]$Entries)
    foreach ($e in @($Entries | Where-Object { $_ })) {
        if ($e.ContainsKey('Local')) { 'Would also set up {0} as a synced folder: its ID file says it was set up that way.' -f [string]$e['Local'] }
        else { 'Would also set up {0} as an encrypted folder: its ID file says it was set up that way.' -f [string]$e['Path'] }
    }
}

function Get-GuiLongPaths {
    # The folders among $Path (added as -Kind) and -Records whose longest bisync listing file name would pass
    # $script:ListingNameLimit: @{ path; length } each, emitted unrolled. Worked out on the config plus those
    # entries; a folder whose entry or place cannot be had is left out (never fails the caller).
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('pair', 'private')][string]$Kind, [object[]]$Records)
    $probe = @{} + $Config
    $probe['Pairs'] = @(@($Config['Pairs']) | Where-Object { $_ })
    $probe['PrivatePaths'] = @(@($Config['PrivatePaths']) | Where-Object { $_ })
    # The entries first (each into $probe, so later names stay unique), then their places on the whole probe.
    $all = New-Object System.Collections.Generic.List[hashtable]
    try {
        if ($Kind -eq 'pair') {
            $chosen = New-MirrorPair -Path $Path -Config $probe
            $probe['Pairs'] = @($probe['Pairs']) + @($chosen)
        }
        else {
            $chosen = @{ Path = (ConvertTo-MirrorPath $Path); Name = (New-ConversionPrivateName -Config $probe -Path $Path) }
            $probe['PrivatePaths'] = @($probe['PrivatePaths']) + @($chosen)
        }
        $all.Add($chosen)
    }
    catch { }
    foreach ($r in @($Records | Where-Object { $_ })) {
        try { foreach ($e in @(Add-GuiRecordEntries -Raw $probe -Records @($r))) { $all.Add($e) } }
        catch { }
    }
    foreach ($e in $all) {
        $len = $null
        try {
            if ($e.ContainsKey('Local')) { $f = New-SyncFolder -Config $probe -Pair $e; $where = [string]$e['Local'] }
            else { $f = New-SyncFolder -Config $probe -Private $e; $where = [string]$e['Path'] }
            $len = Get-FolderListingNameLength -Config $probe -Folder $f
        }
        catch { $len = $null }
        if ($null -ne $len -and $len -gt $script:ListingNameLimit) { @{ path = $where; length = [int]$len } }
    }
}

function Write-GuiRecordLog {
    # One log line per recorded entry. Only a synced folder outside every encrypted folder (in -Raw, the saved
    # config) is named by its PC path; an encrypted folder and a folder inside one never are.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][hashtable]$Raw, [object[]]$Entries)
    $privKeys = @(@($Raw['PrivatePaths']) | Where-Object { $_ } | ForEach-Object { Get-GuiPrefixKey ([string]$_['Path']) })
    foreach ($e in @($Entries | Where-Object { $_ })) {
        if (-not $e.ContainsKey('Local')) { Write-GuiLog $Ctx.Config 'Recorded an encrypted folder found inside the added folder.'; continue }
        $k = Get-GuiPrefixKey ([string]$e['Local'])
        $inEnc = @($privKeys | Where-Object { $k.Length -gt $_.Length -and $k.StartsWith($_, [StringComparison]::Ordinal) }).Count -gt 0
        if ($inEnc) { Write-GuiLog $Ctx.Config 'Recorded a synced folder found inside an encrypted folder.' }
        else { Write-GuiLog $Ctx.Config ('Recorded {0} as a synced folder found inside the added folder.' -f [string]$e['Local']) }
    }
}

function Invoke-GuiFolderChange {
    param([hashtable]$Ctx, [scriptblock]$Change)
    if (Test-GuiPreview $Ctx) { return (& $Change $Ctx) }
    $stateDir = [string]$Ctx.Config.StateDir
    $lock = Enter-MirrorLock -StateDir $stateDir
    if ($null -eq $lock) { throw (New-GuiException 'locked' 'A sync is running right now. Try again when it has finished.') }
    try {
        $latest = Get-MirrorConfig -Path $Ctx.ConfigPath
        if ([string]$latest.StateDir -ine $stateDir) {
            throw (New-GuiException 'locked' 'The sync settings changed. Try again.')
        }
        $Ctx.Config = $latest
        & $Change $Ctx
    }
    finally { Exit-MirrorLock -Handle $lock }
}

function Save-GuiFolderChange {
    # Called inside the mirror lock, except in preview.
    param([hashtable]$Ctx, [hashtable]$Raw, [string[]]$Pending, [switch]$ConfirmPrivate, [string[]]$ClearRemoteAcceptance)
    $ErrorActionPreference = 'Stop'
    if (Test-GuiPreview $Ctx) {
        Save-GuiConfig -Ctx $Ctx -Config $Raw
        return
    }
    if ($Pending.Count -gt 0 -or $ConfirmPrivate -or $ClearRemoteAcceptance.Count -gt 0) {
        $state = Get-MirrorState -StateDir $Ctx.Config.StateDir
        foreach ($key in ($Pending | Select-Object -Unique)) {
            if (-not $state.Pairs.ContainsKey($key)) { $state.Pairs[$key] = @{} }
            $state.Pairs[$key]['ResyncPending'] = $true
            $state.Pairs[$key]['GuardedResync'] = $true
        }
        foreach ($key in $ClearRemoteAcceptance) {
            if ($state.Pairs.ContainsKey($key)) { $state.Pairs[$key].Remove('AcceptRemoteId') }
        }
        if ($Pending.Count -gt 0 -or $ClearRemoteAcceptance.Count -gt 0) {
            Save-MirrorState -StateDir $Ctx.Config.StateDir -State $state
        }
    }
    Save-GuiConfig -Ctx $Ctx -Config $Raw
    if ($ConfirmPrivate) {
        $saved = Get-MirrorConfig -Path $Ctx.ConfigPath
        $state.PrivateConfirmedHash = Get-PrivatePathsHash -Config $saved
        Save-MirrorState -StateDir $Ctx.Config.StateDir -State $state
    }
}

function Get-GuiDeferredPendingKey {
    param([hashtable]$TreeEntry)
    $owner = Get-TreeRegionRoot -TreeEntry $TreeEntry
    for ($t = $TreeEntry; -not [object]::ReferenceEquals($t, $owner); $t = $t.Parent) {
        if ($t.Entry['Paused']) {
            # The owner can run while this separate pause still excludes the branch. Give the deferred folder
            # a boundary so its guard survives until that subtree can sync.
            $TreeEntry.Entry['OwnRegion'] = $true
            $owner = $TreeEntry
            break
        }
    }
    Get-GuiTreeStateKey -TreeEntry $owner
}

function Get-GuiPausedSyncReason {
    param([hashtable]$TreeEntry)
    $paused = $null
    for ($t = $TreeEntry; $null -ne $t; $t = $t.Parent) {
        if ($t.Entry['Paused']) { $paused = $t.Entry['Name'] }
    }
    "Syncs when '$paused' is resumed."
}

function Add-GuiSyncResult {
    param([hashtable]$Result, [string[]]$Targets, [object[]]$Deferred, [switch]$Preview)
    $Result['syncTargets'] = [string[]]@($Targets | Where-Object { $_ } | Select-Object -Unique)
    $Result['syncDeferred'] = [object[]]@($Deferred | Where-Object { $_ })
    if ($Preview) {
        foreach ($key in $Result.syncTargets) {
            $name = $key -creplace '^private:', ''
            $Result.preview += "Would sync '$name' now (only this folder)."
        }
        foreach ($row in $Result.syncDeferred) {
            $Result.preview += ("Would wait for the next sync: {0}. {1}" -f $row.name, $row.reason)
        }
        $Result['syncTargets'] = [string[]]@()
    }
    $Result
}

function Invoke-GuiActionFoldersAdd {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    Invoke-GuiFolderChange -Ctx $Ctx -Change { param($Context) Invoke-GuiFoldersAddSave -Ctx $Context }
}

function Get-GuiAddSyncPlan {
    param([hashtable]$Before, [hashtable]$Raw, [hashtable]$Added, [object[]]$Records)
    $tree = @(Get-TreeEntries -Config $Raw)
    $addedTree = $tree | Where-Object { [object]::ReferenceEquals($_.Entry, $Added) } | Select-Object -First 1
    $newEntries = @($Added) + @($Records | Where-Object { $_ })
    $previous = @{}
    foreach ($t in @(Get-TreeEntries -Config $Before)) { $previous[$t.Key] = $t }
    $pending = New-Object System.Collections.Generic.List[string]
    if (-not $addedTree.Paused -and $null -ne $addedTree.Parent -and $addedTree.Parent.Kind -eq $addedTree.Kind) {
        $owner = Get-TreeRegionRoot -TreeEntry $previous[$addedTree.Parent.Key]
        $Added['OwnRegion'] = $true
        # The path is new, and every configured ancestor up to the former owner is active and inherits that
        # region. The exact subtree exclusion is therefore new even if a broader global rule already covers it.
        $pending.Add((Get-GuiTreeStateKey -TreeEntry $owner))
    }

    # Keep existing same-kind subregions independent if this Add would otherwise absorb them.
    foreach ($t in $tree) {
        if ($t.Stopped -or (Test-TreeRegionRoot -TreeEntry $t)) { continue }
        $prior = $previous[$t.Key]
        if ($null -ne $prior -and (Test-TreeRegionRoot -TreeEntry $prior)) { $t.Entry['OwnRegion'] = $true }
    }

    $targets = New-Object System.Collections.Generic.List[string]
    $deferred = New-Object System.Collections.Generic.List[object]
    foreach ($t in $tree) {
        if (-not ($newEntries | Where-Object { [object]::ReferenceEquals($_, $t.Entry) } | Select-Object -First 1)) { continue }
        if ($t.Stopped) { continue }
        if ($t.Paused) {
            $deferred.Add(@{ name = [string]$t.Entry['Name']; reason = (Get-GuiPausedSyncReason -TreeEntry $t) })
            $pending.Add((Get-GuiDeferredPendingKey -TreeEntry $t))
        }
        elseif (Test-TreeRegionRoot -TreeEntry $t) {
            $key = Get-GuiTreeStateKey -TreeEntry $t
            $targets.Add($key)
            $pending.Add($key)
        }
    }
    @{ Targets = $targets.ToArray(); Deferred = $deferred.ToArray(); Pending = $pending.ToArray() }
}

function Invoke-GuiFoldersAddSave {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $p = Get-GuiPathArg $Ctx
    $enc = Get-GuiArg $Ctx 'encrypted' $false
    if ($enc -is [bool] -and $enc) {
        # A folder that is already synced or encrypted is changed with folders.convert.
        $why = Get-GuiAddRefusal -Config $Ctx.Config -Path $p -Kind 'private' -RepoRoot $Ctx.RepoRoot
        if ($null -ne $why) { throw (New-GuiException 'refused' $why) }
        # Inside a synced folder the files are already in PikPak, readable: the add from Settings (reviewed) has
        # shown that copy in its box first; from Home it is refused.
        $rv = Get-GuiArg $Ctx 'reviewed' $false
        if (-not ($rv -is [bool] -and $rv)) {
            foreach ($pair in @(@($Ctx.Config['Pairs']) | Where-Object { $_ })) {
                if ((Get-GuiFolderRelation $p ([string]$pair.Local)) -eq 'inside') {
                    throw (New-GuiException 'refused' ('{0} is inside the synced folder {1}, so it is already in PikPak readable. Use Settings, Add encrypted folder: it shows that copy and what to do with it.' -f $p, $pair.Name))
                }
            }
        }
        if (-not (Test-Path -LiteralPath $p -PathType Container)) { throw (New-GuiException 'not-found' ("The folder {0} wasn't found." -f $p)) }
        $ident = Resolve-GuiAddIdentity -Ctx $Ctx -Path $p -Encrypted $true
        $raw0 = Get-RawMirrorConfig -Path $Ctx.ConfigPath
        $name = Resolve-GuiAddPrivateName -Ctx $Ctx -Raw $raw0 -Path $p -NewId $ident.NewId
        $records = @(Get-GuiAddRecords -Ctx $Ctx -Path $p -Kind 'private' -Id $ident.Id)
        Assert-GuiNotSyncing $Ctx
        Assert-GuiPrivateRemote $Ctx
        $entry = @{ Path = $p; Name = $name; Id = $ident.Id }
        $raw0['PrivatePaths'] = @(@($raw0['PrivatePaths']) | Where-Object { $_ }) + @($entry)
        $entries = @(Add-GuiRecordEntries -Raw $raw0 -Records $records)
        $plan = Get-GuiAddSyncPlan -Before $Ctx.Config -Raw $raw0 -Added $entry -Records $entries
        Save-GuiFolderChange -Ctx $Ctx -Raw $raw0 -Pending $plan.Pending -ConfirmPrivate
        $preview = Test-GuiPreview $Ctx
        $out = @{ pairs = (Get-GuiPairList $raw0); encrypted = $true; saved = (-not $preview) }
        if ($preview) {
            $out['preview'] = @(("Would make {0} an encrypted folder (locked with your recovery key) as '{1}'." -f $p, $name))
            $out['preview'] += @(Get-GuiRecordPreview -Entries $entries)
            $out['preview'] += 'Would record that you confirmed the encrypted folders.'
        }
        else {
            $out['privatePaths'] = @($raw0['PrivatePaths'] | Where-Object { $_ })
            Write-GuiRecordLog -Ctx $Ctx -Raw $raw0 -Entries $entries
        }
        if ($ident.NewId) {
            if (Test-GuiPreview $Ctx) { $out['preview'] = @($out['preview']) + @(('Would give {0} a new ID and rewrite its ID file.' -f $p), 'Would check PikPak first that this new place is free; if it is taken there, the next free name is used.') }
            else { Write-GuiEntryMarker -Ctx $Ctx -Kind 'private' -Name $name -Local $p -Id $ident.Id }
        }
        elseif ($ident.Rewrite) {
            if (Test-GuiPreview $Ctx) { $out['preview'] = @($out['preview']) + @(('Would replace the ID in the ID file of {0} with the one in PikPak.' -f $p)) }
            else { Write-GuiEntryMarker -Ctx $Ctx -Kind 'private' -Name $name -Local $p -Id $ident.Id }
        }
        return (Add-GuiSyncResult -Result $out -Targets $plan.Targets -Deferred $plan.Deferred -Preview:$preview)
    }
    $why = Get-GuiAddRefusal -Config $Ctx.Config -Path $p -Kind 'pair' -RepoRoot $Ctx.RepoRoot
    if ($null -ne $why) { throw (New-GuiException 'refused' $why) }
    if (-not (Test-Path -LiteralPath $p -PathType Container)) { throw (New-GuiException 'not-found' ("The folder {0} wasn't found." -f $p)) }
    $ident = Resolve-GuiAddIdentity -Ctx $Ctx -Path $p -Encrypted $false
    $records = @(Get-GuiAddRecords -Ctx $Ctx -Path $p -Kind 'pair' -Id $ident.Id)
    if ($ident.NewId -or $ident.Rewrite -or $records.Count -gt 0) { Assert-GuiNotSyncing $Ctx }
    $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    $pair = New-MirrorPair -Path $p -Config $raw
    $pair['Remote'] = Resolve-GuiAddRemote -Ctx $Ctx -Raw $raw -Path $p -NewId $ident.NewId
    $pair['Id'] = $ident.Id
    $raw['Pairs'] = @(@($raw['Pairs']) | Where-Object { $_ }) + @($pair)
    $entries = @(Add-GuiRecordEntries -Raw $raw -Records $records)
    # An encrypted folder recorded here needs the recovery key, and its confirmation after the save.
    $withPrivate = @($entries | Where-Object { -not $_.ContainsKey('Local') }).Count -gt 0
    if ($withPrivate) { Assert-GuiPrivateRemote $Ctx }
    $plan = Get-GuiAddSyncPlan -Before $Ctx.Config -Raw $raw -Added $pair -Records $entries
    Save-GuiFolderChange -Ctx $Ctx -Raw $raw -Pending $plan.Pending -ConfirmPrivate:$withPrivate
    $preview = Test-GuiPreview $Ctx
    $out = @{ pairs = (Get-GuiPairList $raw); saved = (-not $preview) }
    if ($preview) {
        $lines = @(("Would sync {0} as '{1}' (PikPak folder {2}/{3})." -f $pair.Local, $pair.Name, $raw['MirrorRoot'], $pair.Remote))
        if ($ident.NewId) { $lines += ('Would give {0} a new ID and rewrite its ID file.' -f $p); $lines += 'Would check PikPak first that this new place is free; if it is taken there, the next free name is used.' }
        elseif ($ident.Rewrite) { $lines += ('Would replace the ID in the ID file of {0} with the one in PikPak.' -f $p) }
        $lines += @(Get-GuiRecordPreview -Entries $entries)
        if ($withPrivate) { $lines += 'Would record that you confirmed the encrypted folders.' }
        $out['preview'] = $lines
    }
    else {
        if ($ident.NewId -or $ident.Rewrite) { Write-GuiEntryMarker -Ctx $Ctx -Kind 'pair' -Name $pair.Name -Local $p -Remote $pair.Remote -Id $ident.Id }
        Write-GuiRecordLog -Ctx $Ctx -Raw $raw -Entries $entries
    }
    Add-GuiSyncResult -Result $out -Targets $plan.Targets -Deferred $plan.Deferred -Preview:$preview
}

function Set-GuiFolderPaused {
    # folders.pause / folders.resume: name + private pick the entry (as sync.repair does). Pausing sets Paused;
    # resuming removes it (and PausedForKey). The encrypted-folder paths hash covers paths only, so it does not change.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][bool]$Paused)
    $name = [string](Get-GuiArg $Ctx 'name' '')
    if ([string]::IsNullOrWhiteSpace($name)) { throw (New-GuiException 'bad-request' 'No folder name was given.') }
    $isPrivate = $false
    $priv = Get-GuiArg $Ctx 'private' $false
    if ($priv -is [bool] -and $priv) { $isPrivate = $true }
    $key = 'Pairs'; if ($isPrivate) { $key = 'PrivatePaths' }
    Assert-GuiNotSyncing $Ctx
    $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    $entry = @(@($raw[$key]) | Where-Object { $_ -and [string]$_.Name -ieq $name }) | Select-Object -First 1
    if ($null -eq $entry) { throw (New-GuiException 'not-found' ("No synced folder is called '{0}'." -f $name)) }
    if ($Paused) {
        # A stopped folder (its own flag or an enclosing folder's) is not synced at all: Start it first.
        $kind = 'pair'; if ($isPrivate) { $kind = 'private' }
        $t = @(Get-TreeEntries -Config $Ctx.Config | Where-Object { $_.Kind -eq $kind -and [string]$_.Entry['Name'] -ieq $name }) | Select-Object -First 1
        if ($null -ne $t -and $t.Stopped) { throw (New-GuiException 'refused' ("'{0}' is stopped. Start sync first." -f [string]$entry.Name)) }
    }
    # PausedForKey says a restore paused it for the missing key; once the owner pauses or resumes it, that is no longer so.
    $entry.Remove('PausedForKey')
    if ($Paused) { $entry['Paused'] = $true } else { $entry.Remove('Paused') }
    Save-GuiConfig -Ctx $Ctx -Config $raw
    if (Test-GuiPreview $Ctx) {
        $line = "Would pause '{0}'. It is skipped until you resume it. Nothing is deleted on this PC or in PikPak." -f $name
        if (-not $Paused) { $line = "Would resume '{0}'. It syncs again at the next sync." -f $name }
        return @{ saved = $false; preview = @($line) }
    }
    if ($Paused -and $isPrivate) {
        $f = @(Get-SyncFolders -Config $Ctx.Config | Where-Object { $_.Kind -eq 'private' -and [string]$_.Name -ieq $name }) | Select-Object -First 1
        if ($null -ne $f) {
            try { $null = Write-GuiEncryptedMarkerIfMissing -Folder $f -State (Get-MirrorState -StateDir $Ctx.Config.StateDir) -Now $Ctx.Now }
            catch {
                # Logged by the folder's config Id and the error's type only: the message may hold its PC path.
                Write-GuiLog $Ctx.Config ('Writing the ID file of the encrypted folder with Id {0} failed ({1})' -f [string]$f.Id, $_.Exception.GetType().Name)
            }
        }
    }
    @{ saved = $true }
}

function Write-GuiEncryptedMarkerIfMissing {
    # An encrypted folder that is paused (or never synced) has no ID file yet, so a synced folder it is moved into
    # would not leave it out (--exclude-if-present). Writes it (on this PC only) when the folder is there, has an
    # Id and no ID file, and no run wrote one before (a lost one is the run's to report). $true when written.
    param([Parameter(Mandatory)][hashtable]$Folder, $State, [Parameter(Mandatory)][datetime]$Now)
    if ($Folder.Kind -ne 'private' -or [string]::IsNullOrEmpty([string]$Folder.Id)) { return $false }
    if (-not (Test-Path -LiteralPath ([string]$Folder.Local) -PathType Container)) { return $false }
    if ($null -ne (Read-FolderMarker -Path ([string]$Folder.Local))) { return $false }
    if ($null -ne $State) {
        $ps = $State.Pairs[[string]$Folder.StateKey]
        if ($null -ne $ps -and [bool]$ps['MarkerWritten']) { return $false }
    }
    [bool](Write-FolderMarker -Folder $Folder -Now $Now)
}

function Invoke-GuiActionFoldersPause {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    Set-GuiFolderPaused -Ctx $Ctx -Paused $true
}

function Invoke-GuiActionFoldersResume {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    Set-GuiFolderPaused -Ctx $Ctx -Paused $false
}

# ----- Stop sync, Start sync, Remove from list ---------------------------------------------------------
# Stop sets Stopped on the folder and on every configured folder under it, with an optional PikPak purge.
# Start clears it (on the folder, or with all on everything under it too) and marks each
# folder that then syncs on its own for a resync (a merge that deletes nothing). Remove from list drops a stopped
# top-level entry and leaves every file, marker and ID file where it is.

function Get-GuiTreeOf {
    # The tree entry of the selected folder (Get-GuiFolderSelection) in -Config: @{ Tree; Under (the tree entries
    # strictly under it); StoppedAncestor (the top-most strict ancestor with its own Stopped, or $null) }.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][hashtable]$Sel)
    $entries = @(Get-TreeEntries -Config $Config)
    $kind = [string]$Sel.Folder.Kind
    $tree = @($entries | Where-Object { $_.Kind -eq $kind -and [string]$_.Entry['Name'] -ieq [string]$Sel.Name }) | Select-Object -First 1
    if ($null -eq $tree) { throw (New-GuiException 'not-found' ("No synced folder is called '{0}'." -f $Sel.Name)) }
    $under = @($entries | Where-Object { $_.Key.Length -gt $tree.Key.Length -and $_.Key.StartsWith($tree.Key, [StringComparison]::Ordinal) })
    $anc = $null
    for ($n = $tree.Parent; $null -ne $n; $n = $n.Parent) { if ([bool]$n.Entry['Stopped']) { $anc = $n } }
    @{ Tree = $tree; Under = $under; StoppedAncestor = $anc }
}

function Set-GuiRawStopped {
    # Sets ($true) or removes the Stopped key of the -Raw config entries of -Trees (tree entries: list by Kind,
    # entry by Name).
    param([Parameter(Mandatory)][hashtable]$Raw, [object[]]$Trees, [Parameter(Mandatory)][bool]$Stopped)
    foreach ($t in @($Trees | Where-Object { $_ })) {
        $key = 'Pairs'; if ($t.Kind -eq 'private') { $key = 'PrivatePaths' }
        $e = @(@($Raw[$key]) | Where-Object { $_ -and [string]$_.Name -ieq [string]$t.Entry['Name'] }) | Select-Object -First 1
        if ($null -eq $e) { continue }
        if ($Stopped) { $e['Stopped'] = $true } else { $e.Remove('Stopped') }
    }
}

function Get-GuiTreeStateKey {
    # The state key of a tree entry (as New-SyncFolder makes it).
    param([Parameter(Mandatory)][hashtable]$TreeEntry)
    if ($TreeEntry.Kind -eq 'private') { return ('private:' + [string]$TreeEntry.Entry['Name']) }
    [string]$TreeEntry.Entry['Name']
}

function Invoke-GuiActionFoldersStop {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $sel = Get-GuiFolderSelection $Ctx
    $of = Get-GuiTreeOf -Config $Ctx.Config -Sel $sel
    if ($of.Tree.Stopped) { throw (New-GuiException 'refused' ("'{0}' is stopped already." -f $sel.Name)) }
    Assert-GuiNotSyncing $Ctx
    $delete = Get-GuiArg $Ctx 'deleteRemote' $false
    if ($delete -isnot [bool]) { throw (New-GuiException 'bad-request' 'The delete option must be true or false.') }
    if (-not $delete) { return (Save-GuiFoldersStopped -Ctx $Ctx -Of $of -Name $sel.Name) }

    if (Test-GuiPreview $Ctx) {
        $plan = Get-GuiFolderDeletePlan -Ctx $Ctx -Of $of
        $result = Save-GuiFoldersStopped -Ctx $Ctx -Of $of -Name $sel.Name -DeleteRemote
        $result.preview += ('Would delete {0} in PikPak.' -f $plan.Target)
        return $result
    }
    $lock = Enter-MirrorLock -StateDir $Ctx.Config.StateDir
    if ($null -eq $lock) { throw (New-GuiException 'locked' 'A sync is running right now. Try again when it has finished.') }
    try {
        $plan = Get-GuiFolderDeletePlan -Ctx $Ctx -Of $of
        $result = Save-GuiFoldersStopped -Ctx $Ctx -Of $of -Name $sel.Name
        try {
            $Ctx.Config = Get-MirrorConfig -Path $Ctx.ConfigPath
            $saved = Get-GuiTreeOf -Config $Ctx.Config -Sel $sel
            $result.remote = Invoke-GuiFolderRemoteDelete -Ctx $Ctx -Of $saved -ExpectedRaw $plan.Raw
        }
        catch {
            $reason = 'The PikPak copy could not be checked or deleted.'
            if ($null -ne (Get-GuiErrorCode $_.Exception)) { $reason = Get-GuiErrorMessage $_.Exception }
            $result.remote = @{ deleted = $false; alreadyGone = $false; error = $reason }
        }
        $result
    }
    finally { Exit-MirrorLock -Handle $lock }
}

function Save-GuiFoldersStopped {
    param([hashtable]$Ctx, [hashtable]$Of, [string]$Name, [switch]$DeleteRemote)
    $trees = @(@($of.Tree) + @($of.Under))
    $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    Set-GuiRawStopped -Raw $raw -Trees $trees -Stopped $true
    Save-GuiConfig -Ctx $Ctx -Config $raw
    $names = [string[]]@($trees | ForEach-Object { [string]$_.Entry['Name'] })
    if (Test-GuiPreview $Ctx) {
        $inside = ''
        if ($of.Under.Count -gt 0) { $inside = ' and the {0} set-up folder(s) inside it' -f $of.Under.Count }
        $tail = 'Nothing is deleted on this PC or in PikPak.'
        if ($DeleteRemote) { $tail = 'Files on this PC stay in place.' }
        return @{ saved = $false; preview = [string[]]@(("Would stop syncing '{0}'{1}. {2}" -f $Name, $inside, $tail)) }
    }
    # A stopped encrypted folder needs its ID file, or a synced folder around it would pick it up readable.
    $warnings = @()
    $encrypted = @($trees | Where-Object { $_.Kind -eq 'private' })
    if ($encrypted.Count -gt 0) {
        $folders = @(Get-SyncFolders -Config $Ctx.Config | Where-Object { $_.Kind -eq 'private' })
        $state = $null
        try { $state = Get-MirrorState -StateDir $Ctx.Config.StateDir } catch { }
        foreach ($t in $encrypted) {
            $f = @($folders | Where-Object { [string]$_.Name -ieq [string]$t.Entry['Name'] }) | Select-Object -First 1
            if ($null -eq $f) { continue }
            try { $null = Write-GuiEncryptedMarkerIfMissing -Folder $f -State $state -Now $Ctx.Now }
            catch {
                # Logged by the folder's config Id and the error's type only: the message may hold its PC path.
                Write-GuiLog $Ctx.Config ('Writing the ID file of the encrypted folder with Id {0} failed ({1})' -f [string]$f.Id, $_.Exception.GetType().Name)
                $warnings += ("'{0}' was stopped, but its ID file couldn't be written; it stays out of syncs." -f [string]$f.Name)
            }
        }
    }
    if ($warnings.Count -gt 0) { $Ctx.Warning = ($warnings -join ' ') }
    @{ saved = $true; stopped = $names }
}

function Get-GuiFolderDeletePlan {
    param([hashtable]$Ctx, [hashtable]$Of, [switch]$RequireStopped)
    Assert-GuiTreeLayout -Ctx $Ctx
    $tree = $Of.Tree
    if ($RequireStopped -and -not $tree.Stopped) {
        throw (New-GuiException 'refused' 'Stop syncing this folder before deleting its PikPak copy.')
    }
    if ($tree.Kind -eq 'private') { Assert-GuiPrivateRemote -Ctx $Ctx }
    $name = [string]$tree.Entry['Name']
    $unresolved = 'A configured folder has no verifiable PikPak location.'
    $places = @(Get-GuiConfiguredRawPlaces -Ctx $Ctx -AllKinds -FailedMessage $unresolved)
    $selected = @($places | Where-Object { $_.Folder.Kind -ceq $tree.Kind -and $_.Folder.Name -ceq $name })
    if ($selected.Count -ne 1) { throw (New-GuiException 'remote-failed' $unresolved) }
    foreach ($place in $places) {
        if ($place.Folder.PlaceError -or -not (Test-RemoteRawPath -RawPath $place.Raw)) {
            throw (New-GuiException 'remote-failed' $unresolved)
        }
    }
    $raw = [string]$selected[0].Raw
    if ($raw.Split('/').Count -lt 2) {
        throw (New-GuiException 'refused' 'A whole drive cannot be deleted from PikPak here.')
    }

    $covered = @{}
    foreach ($item in (@($tree) + @($Of.Under))) {
        if (-not $RequireStopped -or $item.Stopped) { $covered[(Get-GuiTreeStateKey -TreeEntry $item)] = $true }
    }
    $protected = @($places | Where-Object { -not $covered.ContainsKey($_.Folder.StateKey) })
    foreach ($place in $protected) {
        $other = [string]$place.Raw
        # A configured ancestor excludes the stopped subtree. Its marker is still protected during the purge check.
        if ($raw.StartsWith($other + '/', [StringComparison]::Ordinal)) {
            $otherKey = ConvertTo-PrefixKey $place.Folder.Local
            if ($otherKey.Length -lt $tree.Key.Length -and $tree.Key.StartsWith($otherKey, [StringComparison]::Ordinal)) { continue }
        }
        if ((Test-GuiSameRawPath $raw $other) -or $raw.StartsWith($other + '/', [StringComparison]::OrdinalIgnoreCase)) {
            throw (New-GuiException 'refused' 'Another configured folder shares or contains this PikPak location.')
        }
    }
    @{ Raw = $raw; Target = (Join-RemotePath $Ctx.Config.Remote @($Ctx.Config.MirrorRoot, $raw)); Protected = $protected }
}

function Invoke-GuiActivityPurge {
    param([hashtable]$Ctx, [string[]]$Arguments, [string]$Name, [bool]$Private)
    $job = $null
    $outcome = 'failed'
    try { $job = New-PurgeActivity -StateDir $Ctx.Config.StateDir -Name $Name -Private $Private } catch { }
    try {
        $result = Invoke-Rclone -Arguments $Arguments
        if ($null -ne $result -and $null -ne $result.ExitCode) {
            if ($result.ExitCode -eq 0) { $outcome = 'removed' }
            elseif ($result.ExitCode -eq 3) { $outcome = 'already-gone' }
        }
        return $result
    }
    finally {
        try { Set-ActivityJob $job -Phase done -Outcome $outcome } catch { }
    }
}

function Invoke-GuiFolderRemoteDelete {
    param([hashtable]$Ctx, [hashtable]$Of, [string]$ExpectedRaw)
    $plan = Get-GuiFolderDeletePlan -Ctx $Ctx -Of $Of -RequireStopped
    if ($ExpectedRaw -and -not (Test-GuiSameRawPath $ExpectedRaw $plan.Raw)) {
        throw (New-GuiException 'refused' 'The PikPak location changed after Stop sync. Check the folder before deleting its copy.')
    }
    if (Test-GuiPreview $Ctx) {
        return @{ deleted = $false; alreadyGone = $false; preview = @(('Would delete {0} in PikPak.' -f $plan.Target)) }
    }
    Assert-GuiNothingSyncedInside -Ctx $Ctx -RawPath $plan.Raw -Label ([string]$Of.Tree.Entry['Name']) `
        -LogLabel 'stop-delete-check' -ProtectedPlaces $plan.Protected
    $log = Get-GuiMigrationLogFile -Ctx $Ctx -Label 'stop-delete'
    Write-GuiLog $Ctx.Config ('Deleting {0} in PikPak' -f $plan.Target)
    $purge = [string[]](New-PurgeArgs -Target $plan.Target -LogFile $log)
    try {
        $result = Invoke-GuiActivityPurge -Ctx $Ctx -Arguments $purge -Name ([string]$Of.Tree.Entry['Name']) -Private ($Of.Tree.Kind -eq 'private')
    }
    catch { throw (New-GuiException 'remote-failed' 'The PikPak copy could not be deleted. Try again.') }
    Write-GuiLog $Ctx.Config ('Delete of {0} ended with exit {1}' -f $plan.Target, $result.ExitCode)
    if ($result.ExitCode -ne 0 -and $result.ExitCode -ne 3) {
        throw (New-GuiException 'remote-failed' 'The PikPak copy could not be deleted. Try again.')
    }
    @{ deleted = ($result.ExitCode -eq 0); alreadyGone = ($result.ExitCode -eq 3); error = $null }
}

function Invoke-GuiActionFoldersDeleteRemote {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    Assert-GuiNotSyncing $Ctx
    $sel = Get-GuiFolderSelection $Ctx
    $of = Get-GuiTreeOf -Config $Ctx.Config -Sel $sel
    if (Test-GuiPreview $Ctx) { return (Invoke-GuiFolderRemoteDelete -Ctx $Ctx -Of $of) }
    $lock = Enter-MirrorLock -StateDir $Ctx.Config.StateDir
    if ($null -eq $lock) { throw (New-GuiException 'locked' 'A sync is running right now. Try again when it has finished.') }
    try { Invoke-GuiFolderRemoteDelete -Ctx $Ctx -Of $of }
    finally { Exit-MirrorLock -Handle $lock }
}

function Get-GuiStopInsideLink {
    # The first directory from -From down to -Path (both canonical, -Path at or under -From; -From itself included)
    # that is a link (ReparsePoint), or $null. A directory that is not there ends the walk; an attribute that cannot
    # be read is no link. Never throws.
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$Path)
    $cur = $From
    $rel = ''
    if ($Path.Length -gt $From.Length) { $rel = $Path.Substring($From.Length) }
    $walk = @('') + @($rel.Split('\') | Where-Object { $_.Length -gt 0 })
    foreach ($seg in $walk) {
        $isLink = $false
        try {
            if ($seg.Length -gt 0) { $cur = [IO.Path]::Combine($cur, $seg) }
            if (-not [IO.Directory]::Exists($cur)) { return $null }
            $isLink = (((New-Object IO.DirectoryInfo $cur).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
        }
        catch { $isLink = $false }
        if ($isLink) { return $cur }
    }
    $null
}

function Invoke-GuiActionFoldersStopInside {
    # Stop sync on a subfolder that is not set up (Home tree view): one save appends an entry of the kind it inherits,
    # with its own Stopped, and stops every configured folder under it (as folders.stop). Its ID is the one in its ID
    # file (a new one when it has none or an invalid one); after the save its ID file is rewritten set:true with that
    # ID and kind and an encrypted one gets its top marker, both best effort. No subtree scan: stopping is never held
    # back by a folder deep inside, and the inherited kind changes no folder's kind. Every IO call here catches its
    # own exceptions (their messages carry paths); a failure is logged by config Id and exception type only.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $p = Get-GuiPathArg $Ctx
    $key = ConvertTo-PrefixKey $p
    $isDir = $false
    try { $isDir = [IO.Directory]::Exists($p) } catch { $isDir = $false }
    if (-not $isDir) { throw (New-GuiException 'not-found' ("The folder {0} wasn't found." -f $p)) }
    $entries = $null
    try { $entries = @(Get-TreeEntries -Config $Ctx.Config) } catch { throw (New-GuiException 'internal' "Your folders couldn't be read.") }
    $owner = $null
    foreach ($t in $entries) {
        if (-not $key.StartsWith($t.Key, [StringComparison]::Ordinal)) { continue }
        if ($null -eq $owner -or $t.Key.Length -gt $owner.Key.Length) { $owner = $t }
    }
    # A link on the way down from the set-up folder (or the folder itself, outside every set-up folder).
    $from = $p
    if ($null -ne $owner) { $from = [string]$owner.Local }
    $link = Get-GuiStopInsideLink -From $from -Path $p
    if ($null -ne $link) { throw (New-GuiException 'refused' ('{0} is a link. PikPak Sync does not follow links, so it is not synced.' -f $link)) }
    if ($null -eq $owner) { throw (New-GuiException 'refused' ('{0} is not inside a folder you sync. Add it with Add a folder instead.' -f $p)) }
    if ($owner.Key -eq $key) { throw (New-GuiException 'refused' ('{0} is set up already. Use Stop sync on its row.' -f $p)) }
    $topStopped = $null; $topPaused = $null
    foreach ($t in $entries) {
        if ($t.Key.Length -ge $key.Length -or -not $key.StartsWith($t.Key, [StringComparison]::Ordinal)) { continue }
        if ([bool]$t.Entry['Stopped'] -and ($null -eq $topStopped -or $t.Key.Length -lt $topStopped.Key.Length)) { $topStopped = $t }
        if ([bool]$t.Entry['Paused'] -and ($null -eq $topPaused -or $t.Key.Length -lt $topPaused.Key.Length)) { $topPaused = $t }
    }
    if ($null -ne $topStopped) { throw (New-GuiException 'refused' ('{0} is inside {1}, which is stopped already.' -f $p, $topStopped.Local)) }
    if ($null -ne $topPaused) { throw (New-GuiException 'refused' ('{0} is inside {1}, which is paused. Resume {1} first, then stop this folder.' -f $p, $topPaused.Local)) }
    # Everything up to and including the save runs under one catch: a coded refusal (or locked) goes through as it is,
    # any other failure (its message can name a path inside an encrypted folder) becomes one fixed message, so nothing
    # reaches Invoke-GuiRequest's internal-error log. The log gets the exception type only.
    $kind = $null; $found = $null; $id = $null; $local = $p; $toStop = @(); $new = $null; $longWarn = $null
    try {
        $kind = Get-TreeKindOf -Entries $entries -Key $key
        $why = Get-GuiAddRefusal -Config $Ctx.Config -Path $p -Kind $kind -RepoRoot $Ctx.RepoRoot
        if ($null -ne $why) { throw (New-GuiException 'refused' $why) }

        # Its ID file: one that is there but cannot be read refuses (its ID would be lost); an invalid one is no ID.
        $idFile = $null
        $hasFile = $false
        try { $idFile = [IO.Path]::Combine($p, (Get-DirectoryIdFileName)); $hasFile = [IO.File]::Exists($idFile) } catch { $hasFile = $false }
        if ($hasFile) {
            $text = $null
            $read = $true
            try { $text = [IO.File]::ReadAllText($idFile, (New-Object Text.UTF8Encoding $false)) } catch { $read = $false }
            if (-not $read) { throw (New-GuiException 'refused' ("The ID file of {0} couldn't be read. Try again." -f $p)) }
            $found = ConvertFrom-DirectoryIdText -Text $text
        }
        if ($null -ne $found -and $found.Set -and $null -ne $found.Kind -and $found.Kind -ne $kind) {
            $was = 'a synced folder'; if ($found.Kind -eq 'private') { $was = 'an encrypted folder' }
            throw (New-GuiException 'refused' ('The ID file of {0} says it was set up as {1}. Use Add a folder on it to keep that kind.' -f $p, $was))
        }
        if ($null -ne $found) {
            # From the tree entries (Get-SyncFolders would build encrypted names): the same test as Find-GuiFolderById.
            $same = @($entries | Where-Object { -not [string]::IsNullOrEmpty([string]$_.Entry['Id']) -and [string]$_.Entry['Id'] -eq $found.Id }) | Select-Object -First 1
            if ($null -ne $same) { throw (New-GuiException 'refused' ("{0} has the same ID as '{1}'. Use Add a folder on it to choose what to do." -f $p, [string]$same.Entry['Name'])) }
        }
        Assert-GuiNotSyncing $Ctx

        if ($null -ne $found) { $id = [string]$found.Id } else { $id = New-FolderId }
        $id = $id.ToLowerInvariant()
        # Recorded in the spelling the PikPak tree uses (the set-up folders' own, then the disk's), whatever was asked.
        try {
            $segs = @(Get-TreeSpelledSegments -Entries $entries -Path $p)
            if ($segs.Count -gt 1) { $local = $segs[0] + ':\' + (@($segs | Select-Object -Skip 1) -join '\') }
        }
        catch { $local = $p }
        # A path whose sync list name would pass the limit is still stopped (never refused), with the add box's warning.
        $longKind = 'pair'; if ($kind -eq 'private') { $longKind = 'private' }
        $longLines = @(foreach ($lp in @(Get-GuiLongPaths -Config $Ctx.Config -Path $local -Kind $longKind)) {
                'The path {0} is too long to sync: its sync list name would be {1} characters, and Windows allows 255. Choose a folder with a shorter path, or shorten the names above it.' -f [string]$lp.path, [int]$lp.length
            })
        if ($longLines.Count -gt 0) { $longWarn = ($longLines -join ' ') }
        $under = @($entries | Where-Object { $_.Key.Length -gt $key.Length -and $_.Key.StartsWith($key, [StringComparison]::Ordinal) })
        $toStop = @($under | Where-Object { -not [bool]$_.Entry['Stopped'] })
        $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
        $new = @(Add-GuiRecordEntries -Raw $raw -Records @(@{ Path = $local; Kind = $kind; Id = $id; Stopped = $true }))[0]
        Set-GuiRawStopped -Raw $raw -Trees $toStop -Stopped $true
        Save-GuiConfig -Ctx $Ctx -Config $raw
    }
    catch {
        if ($null -ne (Get-GuiErrorCode $_.Exception)) { throw }
        Write-GuiLog $Ctx.Config ('Stop sync on a subfolder failed before it was saved ({0}).' -f $_.Exception.GetType().Name)
        throw (New-GuiException 'internal' "That folder couldn't be stopped.")
    }
    $name = [string]$new['Name']
    $isPrivate = ($kind -eq 'private')
    if (Test-GuiPreview $Ctx) {
        $as = 'a synced folder'; if ($isPrivate) { $as = 'an encrypted folder' }
        $inside = ''
        if ($toStop.Count -gt 0) { $inside = ' with the {0} set-up folder(s) inside it' -f $toStop.Count }
        if ($null -ne $longWarn) { $Ctx.Warning = $longWarn }
        return @{ saved = $false; preview = [string[]]@(('Would add {0} to your folders as {1}, stopped{2}. Nothing is deleted on this PC or in PikPak.' -f $local, $as, $inside)) }
    }
    $names = [string[]]@(@($name) + @($toStop | ForEach-Object { [string]$_.Entry['Name'] }))

    # Named by its PC path only when it is a synced folder outside every encrypted folder.
    $inEnc = $isPrivate
    foreach ($t in $entries) {
        if ($t.Kind -eq 'private' -and $key.StartsWith($t.Key, [StringComparison]::Ordinal)) { $inEnc = $true }
    }
    if ($inEnc) { Write-GuiLog $Ctx.Config ('Stopped a folder inside an encrypted folder: added to the list stopped (Id {0}).' -f $id) }
    else { Write-GuiLog $Ctx.Config ('Stopped {0}: added to the list as a stopped synced folder.' -f $local) }
    $warnings = New-Object System.Collections.Generic.List[string]
    if ($null -ne $longWarn) { $warnings.Add($longWarn) }
    # The config is saved: from here nothing fails the action (never locked), a failure only warns.
    if ($isPrivate) {
        try { Save-GuiPrivateConfirmation $Ctx }
        catch {
            Write-GuiLog $Ctx.Config ('Confirming the encrypted folders after stopping the folder with Id {0} failed ({1})' -f $id, $_.Exception.GetType().Name)
            # Syncs then stop at private-unconfirmed (Run.ps1), whose message names Confirm-PrivatePaths.ps1 too.
            $warnings.Add("{0} was stopped, but your encrypted folders couldn't be confirmed (a sync may have started at the same moment). Syncs wait until they are: run Confirm-PrivatePaths.ps1." -f $name)
        }
    }
    $fail = {
        param([string]$FailId, [string]$FailName, $Err)
        # Logged by the folder's config Id and the error's type only: the message may hold its PC path.
        Write-GuiLog $Ctx.Config ('Writing the ID file of the stopped folder with Id {0} failed ({1})' -f $FailId, $Err.Exception.GetType().Name)
        $w = "{0} was stopped, but its ID file couldn't be written; it stays out of syncs." -f $FailName
        if (-not $warnings.Contains($w)) { $warnings.Add($w) }
    }
    try { $null = Write-DirectoryId -Path $local -Id $id -Kind $kind -Set $true }
    catch { & $fail $id $name $_ }
    # A stopped encrypted folder needs its top marker, or a synced folder around it would pick it up readable.
    $encrypted = @()
    if ($isPrivate) { $encrypted += @{ Name = $name; Id = $id } }
    foreach ($t in @($toStop | Where-Object { $_.Kind -eq 'private' })) { $encrypted += @{ Name = [string]$t.Entry['Name']; Id = [string]$t.Entry['Id'] } }
    if ($encrypted.Count -gt 0) {
        $folders = $null
        try { $folders = @(Get-SyncFolders -Config (Get-MirrorConfig -Path $Ctx.ConfigPath) | Where-Object { $_.Kind -eq 'private' }) } catch { $folders = $null }
        $state = $null
        try { $state = Get-MirrorState -StateDir $Ctx.Config.StateDir } catch { $state = $null }
        foreach ($x in $encrypted) {
            try {
                if ($null -eq $folders) { throw (New-Object InvalidOperationException 'The folders could not be read.') }
                $f = @($folders | Where-Object { [string]$_.Name -ieq $x.Name }) | Select-Object -First 1
                if ($null -ne $f) { $null = Write-GuiEncryptedMarkerIfMissing -Folder $f -State $state -Now $Ctx.Now }
            }
            catch { & $fail $x.Id $x.Name $_ }
        }
    }
    if ($warnings.Count -gt 0) { $Ctx.Warning = ($warnings.ToArray() -join ' ') }
    @{ saved = $true; name = $name; private = $isPrivate; stopped = $names }
}

function Invoke-GuiActionFoldersStart {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    Invoke-GuiFolderChange -Ctx $Ctx -Change { param($Context) Invoke-GuiFoldersStartSave -Ctx $Context }
}

function Invoke-GuiFoldersStartSave {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $sel = Get-GuiFolderSelection $Ctx
    $all = $false
    $av = Get-GuiArg $Ctx 'all' $false
    if ($av -is [bool] -and $av) { $all = $true }
    $of = Get-GuiTreeOf -Config $Ctx.Config -Sel $sel
    if ($null -ne $of.StoppedAncestor) {
        throw (New-GuiException 'refused' ("'{0}' is inside {1}, which is stopped. Start {1} first." -f $sel.Name, $of.StoppedAncestor.Local))
    }
    $targets = @(@($of.Tree) | Where-Object { [bool]$_.Entry['Stopped'] })
    if ($all) { $targets += @($of.Under | Where-Object { [bool]$_.Entry['Stopped'] }) }
    if ($targets.Count -eq 0) {
        if ($all) { throw (New-GuiException 'refused' ("Nothing in '{0}' is stopped." -f $sel.Name)) }
        throw (New-GuiException 'refused' ("'{0}' is not stopped." -f $sel.Name))
    }
    $names = [string[]]@($targets | ForEach-Object { [string]$_.Entry['Name'] })

    $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    Set-GuiRawStopped -Raw $raw -Trees $targets -Stopped $false
    $previous = @{}
    foreach ($t in @(Get-TreeEntries -Config $Ctx.Config)) { $previous[$t.Key] = $t }
    $started = @{}
    foreach ($t in $targets) { $started[$t.Key] = $true }
    $after = @(Get-TreeEntries -Config $raw)
    foreach ($t in $after) {
        if (-not $started.ContainsKey($t.Key) -or $t.Stopped -or $t.Paused -or $null -eq $t.Parent -or
            $t.Parent.Kind -ne $t.Kind) { continue }
        # Start all inherits a child into a same-kind parent started by that action. An already-owned
        # child keeps its boundary even when the parent starts alongside it.
        if (-not $all -or -not $previous[$t.Parent.Key].Stopped) { $t.Entry['OwnRegion'] = $true }
    }

    $syncKeys = New-Object System.Collections.Generic.List[string]
    $pending = New-Object System.Collections.Generic.List[string]
    $deferred = New-Object System.Collections.Generic.List[object]
    foreach ($t in ($after | Sort-Object { $_.Key.Length })) {
        if ($t.Stopped -or -not $previous[$t.Key].Stopped) { continue }
        $isRoot = Test-TreeRegionRoot -TreeEntry $t
        if ($t.Paused) {
            if ($isRoot -or $started.ContainsKey($t.Key) -or $t.Entry['Paused']) {
                $pending.Add((Get-GuiDeferredPendingKey -TreeEntry $t))
                $deferred.Add(@{ name = [string]$t.Entry['Name']; reason = (Get-GuiPausedSyncReason -TreeEntry $t) })
            }
        }
        elseif ($isRoot) {
            $key = Get-GuiTreeStateKey -TreeEntry $t
            $syncKeys.Add($key)
            $pending.Add($key)
        }
    }
    Save-GuiFolderChange -Ctx $Ctx -Raw $raw -Pending $pending.ToArray()
    $preview = Test-GuiPreview $Ctx
    $out = @{ saved = (-not $preview) }
    if ($preview) {
        $out['preview'] = @($names | ForEach-Object { "Would start '{0}'. Its first sync merges both sides and deletes nothing." -f $_ })
    }
    else { $out['started'] = $names }
    Add-GuiSyncResult -Result $out -Targets $syncKeys.ToArray() -Deferred $deferred.ToArray() -Preview:$preview
}

function Invoke-GuiActionFoldersForget {
    # Remove from list: only a stopped top-level entry. The entries inside it stay (now top-level, still stopped).
    # Its state record and bisync listings go too (under the sync lock, before the config is saved), so a later add
    # of the folder starts with a seed resync and never runs a normal bisync on stale listings.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $sel = Get-GuiFolderSelection $Ctx
    $of = Get-GuiTreeOf -Config $Ctx.Config -Sel $sel
    if (-not $of.Tree.Stopped) { throw (New-GuiException 'refused' ("Stop '{0}' first. Remove from list is for stopped folders." -f $sel.Name)) }
    if ($null -ne $of.Tree.Parent) {
        throw (New-GuiException 'refused' ("'{0}' is inside {1}, so it stays on the list; otherwise {1} would sync it again." -f $sel.Name, $of.Tree.Parent.Local))
    }
    Assert-GuiNotSyncing $Ctx
    $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    $raw[$sel.Key] = @(@($raw[$sel.Key]) | Where-Object { $_ -and [string]$_.Name -ine $sel.Name })
    if (Test-GuiPreview $Ctx) {
        Save-GuiConfig -Ctx $Ctx -Config $raw
        return @{ saved = $false; preview = [string[]]@(("Would remove '{0}' from the list. Nothing is deleted on this PC or in PikPak." -f $sel.Name)) }
    }
    $f = $sel.Folder
    $stateKey = [string]$f.StateKey
    # Its listings, unless another configured folder has the same session name (then they are that folder's too).
    $session = $null
    try { $session = Get-FolderSessionName -Config $Ctx.Config -Folder $f } catch { $session = $null }
    if ($null -ne $session) {
        foreach ($o in @(Get-SyncFolders -Config $Ctx.Config)) {
            if ($o.Kind -eq $f.Kind -and [string]$o.Name -ieq [string]$f.Name) { continue }
            $os = $null
            try { $os = Get-FolderSessionName -Config $Ctx.Config -Folder $o } catch { $os = $null }
            if ($null -ne $os -and $os -ieq $session) { $session = $null; break }
        }
    }
    $lock = Enter-MirrorLock -StateDir $Ctx.Config.StateDir
    if ($null -eq $lock) { throw (New-GuiException 'locked' 'A sync is running right now. Try again when it has finished.') }
    try {
        $state = Get-MirrorState -StateDir $Ctx.Config.StateDir
        if ($state.Pairs.ContainsKey($stateKey)) {
            $state.Pairs.Remove($stateKey)
            Save-MirrorState -StateDir $Ctx.Config.StateDir -State $state
        }
        if ($null -ne $session) { $null = Remove-BisyncListings -WorkDir (Join-Path $Ctx.Config.StateDir 'bisync') -Session $session }
        Save-GuiConfig -Ctx $Ctx -Config $raw
    }
    finally { Exit-MirrorLock -Handle $lock }
    if ($sel.Key -eq 'PrivatePaths') { Save-GuiPrivateConfirmation $Ctx }
    @{ saved = $true }
}

function Invoke-GuiActionFoldersTree {
    # One level of a folder the app syncs, for the Home tree view: a read action (no write, no lock, no PikPak or
    # rclone call). -Path must be a set-up folder or lie under one, and neither it nor a folder on the way down from the set-up folder may be a link. Answers the Task 1 listing
    # (Get-FolderTreeLevel) in lower camel case: @{ path; missing; unreadable; complete; more; children = @(@{ name;
    # path; missing; unreadable; link; hasChildren; synced; recordedKind }) }. LocalHolding, the state folder and the
    # app's own folder are never listed (-Skip); a set-up folder is never skipped.
    # Anything the listing code throws (a path too long, say) can carry a folder's path in its message, so it is
    # caught here and answered with one fixed message: nothing reaches Invoke-GuiRequest's internal-error log.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $path = Get-GuiPathArg $Ctx
    $key = ConvertTo-PrefixKey $path
    $owner = $null
    $link = $false
    $linkPath = $null
    $level = $null
    try {
        $entries = @(Get-TreeEntries -Config $Ctx.Config)
        foreach ($t in $entries) {
            if (-not $key.StartsWith($t.Key, [StringComparison]::Ordinal)) { continue }
            if ($null -eq $owner -or $t.Key.Length -gt $owner.Key.Length) { $owner = $t }
        }
        if ($null -ne $owner) {
            # Every directory from the set-up folder's own down to the path: a link anywhere on the way refuses it (the
            # listing would follow it). A directory that is not there ends the walk; an unreadable attribute is no link.
            $cur = $owner.Local
            $rel = ''
            if ($path.Length -gt $cur.Length) { $rel = $path.Substring($cur.Length) }
            $walk = @('') + @($rel.Split('\') | Where-Object { $_.Length -gt 0 })
            foreach ($seg in $walk) {
                if ($seg.Length -gt 0) { $cur = [IO.Path]::Combine($cur, $seg) }
                if (-not [IO.Directory]::Exists($cur)) { break }
                $isLink = $false
                try { $isLink = (((New-Object IO.DirectoryInfo $cur).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) } catch { $isLink = $false }
                if ($isLink) { $link = $true; $linkPath = $cur; break }
            }
        }
        if ($null -ne $owner -and -not $link) {
            # Only these three, and never one that is or holds a set-up folder: that one can only be started from its row.
            $skip = New-Object System.Collections.Generic.List[string]
            foreach ($p in @($Ctx.Config['LocalHolding'], $Ctx.Config['StateDir'], $Ctx.RepoRoot)) {
                if ([string]::IsNullOrWhiteSpace([string]$p)) { continue }
                # one that does not convert is left out of -Skip alone; the expand still works
                $pk = $null
                try { $pk = ConvertTo-PrefixKey (ConvertTo-MirrorPath ([string]$p)) } catch { continue }
                $holdsEntry = $false
                foreach ($t in $entries) { if ($t.Key.StartsWith($pk, [StringComparison]::Ordinal)) { $holdsEntry = $true; break } }
                if (-not $holdsEntry) { $skip.Add([string]$p) }
            }
            # no index (one that cannot be read, a state folder that does not convert) only means nothing shows as synced
            $index = $null
            try { $index = Get-IdIndex -Config $Ctx.Config } catch { $index = $null }
            $level = Get-FolderTreeLevel -Config $Ctx.Config -Path $path -Index $index -Skip $skip.ToArray()
        }
    }
    catch { throw (New-GuiException 'internal' "That folder couldn't be read.") }
    if ($null -eq $owner) { throw (New-GuiException 'refused' ("{0} is not inside a folder you sync." -f $path)) }
    if ($link) { throw (New-GuiException 'refused' ("{0} is a link. PikPak Sync does not follow links." -f $linkPath)) }
    $kids = New-Object System.Collections.Generic.List[object]
    foreach ($c in @($level.Children)) {
        $kids.Add(@{
                name = [string]$c.Name; path = [string]$c.Path; missing = [bool]$c.Missing; unreadable = [bool]$c.Unreadable
                link = [bool]$c.Link; hasChildren = [bool]$c.HasChildren; synced = [bool]$c.Synced; recordedKind = $c.RecordedKind
            })
    }
    @{
        path = [string]$level.Path; missing = [bool]$level.Missing; unreadable = [bool]$level.Unreadable
        complete = [bool]$level.Complete; more = [int]$level.More; children = $kids.ToArray()
    }
}

function Invoke-GuiActionFoldersEnsureIds {
    # Every entry without an Id gets one: the PC marker's id when that id is free; without a valid PC marker, the id
    # of the marker at its PikPak place when valid and free (none when PikPak can't be read: later); else a new one.
    # One save. Then encrypted folders without an ID file get one (Write-GuiEncryptedMarkerIfMissing).
    # While a sync runs it waits (later) instead of refusing: the app calls it on its own at start-up.
    # Before the migration (the config has no Layout 'tree') nothing is read from or written to PikPak: the tree places
    # do not exist yet. An entry with a valid PC ID file takes its id (or a new one when that is taken); the others stay
    # later, and no encrypted ID file is written.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    if (Test-SyncRunning -StateDir $Ctx.Config.StateDir) { return @{ assigned = 0; later = $true } }
    $preview = Test-GuiPreview $Ctx
    $treeLayout = ([string]$Ctx.Config['Layout'] -ceq 'tree')
    $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    $localOf = @{}
    $remoteOf = @{}
    foreach ($f in @(Get-SyncFolders -Config $Ctx.Config)) {
        $localOf[[string]$f.Kind + '|' + [string]$f.Name] = [string]$f.Local
        $remoteOf[[string]$f.Kind + '|' + [string]$f.Name] = [string]$f.RemotePath
    }
    $later = $false
    $taken = @{}
    foreach ($key in 'Pairs', 'PrivatePaths') {
        foreach ($e in @(@($raw[$key]) | Where-Object { $_ })) {
            if ($e.ContainsKey('Id') -and -not [string]::IsNullOrWhiteSpace([string]$e['Id'])) { $taken[([string]$e['Id']).ToLowerInvariant()] = $true }
        }
    }
    $assigned = 0
    foreach ($key in 'Pairs', 'PrivatePaths') {
        $kind = 'pair'; if ($key -eq 'PrivatePaths') { $kind = 'private' }
        foreach ($e in @(@($raw[$key]) | Where-Object { $_ })) {
            if ($e.ContainsKey('Id') -and -not [string]::IsNullOrWhiteSpace([string]$e['Id'])) { continue }
            $id = $null
            $local = $localOf[$kind + '|' + [string]$e['Name']]
            $pcValid = $false
            if (-not [string]::IsNullOrEmpty($local)) {
                $m = Read-FolderMarker -Path $local
                if ($null -ne $m -and -not $m.ContainsKey('Invalid')) {
                    $pcValid = $true
                    if (-not $taken.ContainsKey(([string]$m.Id).ToLowerInvariant())) { $id = [string]$m.Id }
                }
            }
            # No valid PC ID file: the ID file at its PikPak place, when there is one with a valid, unused id. When
            # PikPak can't be read, no id is made up for this entry now (later); the others go ahead.
            $remote = $remoteOf[$kind + '|' + [string]$e['Name']]
            if (-not $pcValid -and -not $treeLayout) {
                $later = $true
                continue
            }
            if (-not $pcValid -and -not $preview -and -not [string]::IsNullOrEmpty($remote)) {
                $rr = Invoke-GuiRclone -RcloneArgs @('cat', ($remote.TrimEnd('/') + '/' + (Get-FolderMarkerName -Kind $kind)))
                $found = ConvertTo-RemoteMarkerResult -Result $rr
                if ($found.Failed) {
                    Write-GuiLog $Ctx.Config ('Reading the ID file at {0} failed (exit {1}): {2}' -f $remote, $rr.ExitCode, (@($rr.Errors) -join ' '))
                    $later = $true
                    continue
                }
                if ($found.Found -and -not $found.Marker.ContainsKey('Invalid') -and -not $taken.ContainsKey(([string]$found.Marker.Id).ToLowerInvariant())) {
                    $id = [string]$found.Marker.Id
                }
            }
            if ($null -eq $id) { $id = New-FolderId }
            $taken[$id.ToLowerInvariant()] = $true
            $e['Id'] = $id
            $assigned++
        }
    }
    $out = @{ assigned = $assigned }
    if ($later) { $out['later'] = $true }
    if ($assigned -gt 0) {
        Save-GuiConfig -Ctx $Ctx -Config $raw
        if ($preview) {
            $out['preview'] = @(("Would give {0} folder(s) an ID. Nothing is moved or deleted." -f $assigned))
            return $out
        }
    }
    elseif ($preview) { return $out }
    if (-not $treeLayout) { return $out }
    # Encrypted folders that are there without an ID file get one now (on this PC only), paused ones included.
    $written = 0
    try {
        $state = Get-MirrorState -StateDir $Ctx.Config.StateDir
        foreach ($f in @(Get-SyncFolders -Config (Get-MirrorConfig -Path $Ctx.ConfigPath) | Where-Object { $_.Kind -eq 'private' })) {
            try { if (Write-GuiEncryptedMarkerIfMissing -Folder $f -State $state -Now $Ctx.Now) { $written++ } }
            catch { Write-GuiLog $Ctx.Config ('Writing the ID file of the encrypted folder with Id {0} failed ({1})' -f [string]$f.Id, $_.Exception.GetType().Name) }
        }
    }
    catch { Write-GuiLog $Ctx.Config ('Writing the encrypted ID files failed ({0})' -f $_.Exception.GetType().Name) }
    if ($written -gt 0) { $out['markers'] = $written }
    $out
}

# ===== Actions: the one-time migration to the mirror tree ============================================

function Get-GuiMigrationLogFile {
    # The rclone log file of one migration call (the migration logs every rclone call to it).
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$Label)
    $log = New-RunLogFile -Context @{ StateDir = $Ctx.Config.StateDir; Now = $Ctx.Now; LogCounter = 0 } -Label $Label
    try {
        $dir = Split-Path -Path $log -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    }
    catch { }
    $log
}

function Get-GuiMigrationPlaceText {
    # A move's old and new place as the app shows them: plain segments as they are, encrypted ones as
    # '<encrypted: Name>' (the raw rclone place holds the encrypted names). The new place is built from the folder's
    # PC path (Get-PlaceSegments knows which segments are encrypted, also under an encrypted parent); the old place of
    # an encrypted folder is <base>/enc(Name): its last segment is the folder. Nothing is decoded; the result goes to
    # the app only, never to a log.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][hashtable]$Move)
    $cfg = $Ctx.Config
    $kind = [string]$Move.Kind
    $name = [string]$Move.Name
    $from = [string]$Move.From
    $to = [string]$Move.To
    $local = $null
    if ($kind -eq 'private') {
        foreach ($e in @(@($cfg['PrivatePaths']) | Where-Object { $null -ne $_ })) { if ([string]$e['Name'] -ceq $name) { $local = [string]$e['Path']; break } }
        $cut = $from.LastIndexOf('/')
        if ($cut -lt 0) { $cut = $from.IndexOf(':') }
        $from = $from.Substring(0, $cut + 1) + ('<encrypted: {0}>' -f $name)
    }
    else {
        foreach ($e in @(@($cfg['Pairs']) | Where-Object { $null -ne $_ })) { if ([string]$e['Name'] -ceq $name) { $local = [string]$e['Local']; break } }
    }
    $segs = $null
    if (-not [string]::IsNullOrWhiteSpace($local)) {
        try { $segs = @(Get-PlaceSegments -Config $cfg -Path $local) } catch { $segs = $null }
    }
    if ($null -ne $segs -and $segs.Count -gt 0) {
        $parts = @($segs | ForEach-Object { if ($_.Encrypted) { '<encrypted: {0}>' -f $_.Name } else { [string]$_.Name } })
        $to = Join-RemotePath ([string]$cfg['Remote']) (@([string]$cfg['MirrorRoot']) + $parts)
    }
    elseif ($kind -eq 'private') {
        $to = Join-RemotePath ([string]$cfg['Remote']) @([string]$cfg['MirrorRoot'], ('<encrypted: {0}>' -f $name))
    }
    @{ from = $from; to = $to }
}

function Invoke-GuiActionMigrationPreview {
    # What the migration would do, nothing changed: Invoke-MirrorMigration -Preview (it takes the sync lock for the
    # check and gives it back). { ok; message; moves = [{ name; kind; from; to }]; unconnected = [{ rawName; name }];
    # holding = $null | { newest 'yyyy-MM-dd' } }. A migration problem (key does not open the folders, a sync is
    # running, ...) is { ok = $false; message } with empty lists, not an error.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $out = @{ ok = $true; message = ''; moves = @(); unconnected = @(); holding = $null }
    $log = Get-GuiMigrationLogFile -Ctx $Ctx -Label 'migration-preview'
    $r = $null
    try { $r = Invoke-MirrorMigration -ConfigPath $Ctx.ConfigPath -Decisions @{} -Now $Ctx.Now -LogFile $log -Preview }
    catch {
        Write-GuiLog $Ctx.Config ('Migration preview failed: ' + $_.Exception.Message)
        $out.ok = $false
        $out.message = 'PikPak could not be checked. Details are in the log.'
        return $out
    }
    $out.ok = [bool]$r.Ok
    $out.message = [string]$r.Message
    $plan = $r.Plan
    if ($out.ok -and $null -ne $plan) {
        $out.moves = @(foreach ($m in @($plan.Moves)) {
                if ($null -eq $m) { continue }
                $text = Get-GuiMigrationPlaceText -Ctx $Ctx -Move $m
                @{ name = [string]$m.Name; kind = [string]$m.Kind; from = $text.from; to = $text.to }
            })
        $out.unconnected = @(foreach ($u in @($plan.Unconnected)) {
                if ($null -eq $u) { continue }
                @{ rawName = [string]$u.RawName; name = [string]$u.Name }
            })
        if ($null -ne $plan.Holding) {
            $out.holding = @{ newest = ([datetime]$plan.Holding.Newest).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
        }
    }
    Write-GuiLog $Ctx.Config ('Migration preview: {0} move(s), {1} unconnected folder(s), log {2}' -f @($out.moves).Count, @($out.unconnected).Count, $log)
    $out
}

function Invoke-GuiActionMigrationRun {
    # Runs the migration (Invoke-MirrorMigration; it holds the sync lock to the end and resumes an interrupted run).
    # args: decisions = { <rawName of an unconnected folder>: 'keep' | 'delete'; _holding: 'delete' }, confirmDelete.
    # Any 'delete' needs confirmDelete = true (a file that was deleted is gone), else it is refused before anything
    # runs. Answers { ok; message; done } (done = the folders moved so far); a failed migration is ok = $false with
    # its message, not an error.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $decisions = New-OrdinalTable
    $wantsDelete = $false
    $given = Get-GuiArg $Ctx 'decisions' $null
    if ($null -ne $given) {
        if ($given -isnot [hashtable]) { throw (New-GuiException 'bad-request' 'The decisions must be an object.') }
        foreach ($k in @($given.Keys)) {
            $v = $given[$k]
            if ($v -isnot [string]) { throw (New-GuiException 'bad-request' 'Every decision must be keep or delete.') }
            if ($k -ceq '_holding') {
                if ($v -cne 'delete') { throw (New-GuiException 'bad-request' 'The old encrypted holding can only be deleted.') }
            }
            elseif ($v -cne 'keep' -and $v -cne 'delete') {
                throw (New-GuiException 'bad-request' 'Every decision must be keep or delete.')
            }
            if ($v -ceq 'delete') { $wantsDelete = $true }
            $decisions[[string]$k] = [string]$v
        }
    }
    if ($wantsDelete) {
        $confirm = Get-GuiArg $Ctx 'confirmDelete' $false
        if ($confirm -isnot [bool] -or -not $confirm) {
            throw (New-GuiException 'refused' 'Deleting folders in PikPak needs your confirmation first. Nothing was changed.')
        }
    }
    if (Test-GuiPreview $Ctx) {
        return @{ ok = $true; message = ''; done = @(); preview = @('Would move your PikPak folders into the new folder tree, one verified server-side move at a time. Nothing is uploaded or downloaded.') }
    }
    $log = Get-GuiMigrationLogFile -Ctx $Ctx -Label 'migration'
    Write-GuiLog $Ctx.Config ('Migration started (log {0})' -f $log)
    $r = Invoke-MirrorMigration -ConfigPath $Ctx.ConfigPath -Decisions $decisions -Now $Ctx.Now -LogFile $log
    $ended = 'stopped'
    if ($r.Ok) { $ended = 'ok' }
    Write-GuiLog $Ctx.Config ('Migration ended: ' + $ended)
    @{ ok = [bool]$r.Ok; message = [string]$r.Message; done = @($r.Done) }
}

# ===== Actions: private folders =====================================================================

function Get-GuiPlainCopyCheck {
    # Is a plain (unencrypted) copy of the folder already in PikPak? One `rclone lsf` per place it would be.
    param([Parameter(Mandatory)][string[]]$RemotePaths)
    $verified = $true; $found = $false; $where = @(); $unverified = @()
    if (-not (Test-RcloneInstalled)) {
        return @{ verified = $false; found = $false; message = "rclone isn't installed, so PikPak couldn't be checked for a plain copy." }
    }
    foreach ($rp in $RemotePaths) {
        $r = Invoke-GuiRclone -RcloneArgs @('lsf', $rp)
        $c = Get-PlainCopyCheckResult -ExitCode $r.ExitCode -Listing ([string[]]@($r.Output)) -RemotePath $rp
        if (-not $c.Verified) { $verified = $false; $unverified += $rp }
        elseif ($c.Found) { $found = $true; $where += $rp }
    }
    if ($found) {
        $msg = 'A plain (unencrypted) copy is already in PikPak at {0}. Making the folder encrypted does not delete it; delete it there yourself.' -f ($where -join ', ')
    }
    elseif (-not $verified) { $msg = "Couldn't check PikPak for a plain copy ({0}). Check your internet connection." -f ($unverified -join ', ') }
    else { $msg = 'No plain copy is in PikPak.' }
    @{ verified = $verified; found = $found; message = $msg }
}

function Invoke-GuiActionPrivateReview {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $cfg = $Ctx.Config
    $p = Get-GuiPathArg $Ctx
    $probe = @{} + $cfg
    $probe['PrivatePaths'] = @(@{ Path = $p; Name = 'review' })
    $rep = @(Get-PrivatePathReport -Config $probe)[0]
    $also = $null; $targets = @()
    foreach ($pair in @(@($cfg['Pairs']) | Where-Object { $_ })) {
        if ((Get-GuiFolderRelation $p ([string]$pair.Local)) -eq 'same') {
            $also = [string]$pair.Name
            $targets += (Join-RemotePath $cfg.Remote @($cfg.MirrorRoot, $pair.Remote))
        }
    }
    foreach ($by in @($rep.ExcludedBy)) { if ($null -ne $by) { $targets += [string]$by.RemotePath } }
    if ($targets.Count -eq 0) { $plain = @{ verified = $true; found = $false; message = 'Not inside a synced folder, so no plain copy can be in PikPak.' } }
    else { $plain = Get-GuiPlainCopyCheck -RemotePaths $targets }
    @{ path = $p; exists = [bool]$rep.Exists; sizeGB = $rep.SizeGB; plainCopy = $plain; alsoPair = $also }
}

function Assert-GuiNotSyncing {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    if (Test-SyncRunning -StateDir $Ctx.Config.StateDir) {
        throw (New-GuiException 'locked' 'A sync is running right now. Try again when it has finished.')
    }
}

function Get-GuiRemoteList {
    # `rclone listremotes` output. A failure to read is an error, never "no such remote": acting on an
    # empty list could create (or replace) a remote that is really there.
    $list = Invoke-GuiRclone -RcloneArgs @('listremotes')
    if ($list.ExitCode -ne 0) {
        throw (New-GuiException 'internal' "Couldn't read this PC's rclone settings. Try again.")
    }
    @($list.Output)
}

function Assert-GuiPrivateRemote {
    # Private folders are encrypted with the recovery key (the private rclone remote): without it every
    # backup of them would fail.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    if (-not (Test-RemoteListed -Listing (Get-GuiRemoteList) -Name ([string]$Ctx.Config.PrivateRemote))) {
        throw (New-GuiException 'refused' "Encrypted folders need a recovery key, and this PC doesn't have one yet. Set it up with the setup steps in docs\README.md.")
    }
}

function Save-GuiPrivateConfirmation {
    # Records the confirmation hash for the private folders now in the config file.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $saved = Get-MirrorConfig -Path $Ctx.ConfigPath
    if (-not (Save-PrivateConfirmation -Config $saved)) {
        throw (New-GuiException 'locked' "Your encrypted folders were saved, but a sync started at the same moment, so they couldn't be confirmed yet. Try again when it has finished.")
    }
}

# ===== Actions: choose and change a folder's kind ===================================================

function Get-GuiConvertPlan {
    # The plan for changing the folder at -Path (refused with the plan's own message when not allowed: stopped, paused,
    # the old layout and the rest are the plan's refusals).
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$To)
    $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    try { $plan = Get-FolderConversionPlan -Config $raw -Path $Path -To $To }
    catch { throw (New-GuiException 'refused' $_.Exception.Message) }
    $plan
}

function Get-GuiConvertPurgeRefusal {
    # Why the old copy of the plan's folder can't be deleted, or $null when it can: a set-up folder without an Id has
    # no ID in its old top marker, so the guards could never tell its old copy apart.
    param([Parameter(Mandatory)][hashtable]$Plan)
    if ([bool]$Plan.FromSetUp -and [string]::IsNullOrWhiteSpace([string]$Plan.From.Id)) { return 'the folder has no ID yet' }
    $null
}

function Invoke-GuiActionFoldersConvertReview {
    # What the confirm box needs before a change (D7): the bytes uploaded (the PC folder minus the set-up folders inside
    # it, which are moved in PikPak; one 20 s budget for all the measuring), PikPak's free space and what the change
    # needs, the days the upload takes at the daily limit, the folders moved, the old copy's place. Changes nothing;
    # works in preview.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $p = Get-GuiPathArg $Ctx
    $to = [string](Get-GuiArg $Ctx 'to' '')
    if ($to -ne 'encrypted' -and $to -ne 'plain') { throw (New-GuiException 'bad-request' "The change must be to 'encrypted' or 'plain'.") }
    $plan = Get-GuiConvertPlan -Ctx $Ctx -Path $p -To $to
    $moves = @(@($plan.Moves) | Where-Object { $_ })
    $budget = 20
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $bytes = $null
    $complete = $true
    if (Test-Path -LiteralPath $p -PathType Container) {
        $m = Measure-GuiFolder -Path $p -MaxSeconds $budget
        $bytes = [long]$m.bytes
        $complete = [bool]$m.complete
        foreach ($mv in $moves) {
            $mp = [string]$mv.Path
            if (-not (Test-Path -LiteralPath $mp -PathType Container)) { continue }
            $left = $budget - [int][math]::Floor($sw.Elapsed.TotalSeconds)
            if ($left -lt 1) { $complete = $false; break }
            $mm = Measure-GuiFolder -Path $mp -MaxSeconds $left
            $bytes -= [long]$mm.bytes
            if (-not [bool]$mm.complete) { $complete = $false }
        }
        if ($bytes -lt 0) { $bytes = [long]0 }
    }
    $sizeGB = $null; $needGB = $null; $days = $null
    if ($null -ne $bytes) {
        $sizeGB = [math]::Round(([double]$bytes) / 1GB, 6)
        $needGB = [math]::Round(([double]$bytes + [double]$script:ConversionSpaceMarginBytes) / 1GB, 6)
        $daily = 0.0
        try { $daily = [double](Get-DailyBudgetGB -Config (Get-RawMirrorConfig -Path $Ctx.ConfigPath)) } catch { $daily = 0.0 }
        if ($daily -gt 0) { $days = [int][math]::Ceiling(([double]$bytes / 1GB) / $daily) }
    }
    # Free space (rclone about): unknown when it fails; the job checks it again before it starts.
    $freeGB = $null; $spaceOk = $null
    $acct = $null
    try { $acct = Get-GuiAccountBytes -Remote ([string]$Ctx.Config.Remote) } catch { $acct = $null }
    if ($null -ne $acct -and $null -eq $acct.Error -and $null -ne $acct.TotalBytes -and $null -ne $acct.UsedBytes) {
        $free = [long]$acct.TotalBytes - [long]$acct.UsedBytes
        if ($free -lt 0) { $free = [long]0 }
        $freeGB = [math]::Round(([double]$free) / 1GB, 6)
        if ($null -ne $bytes) { $spaceOk = ($free -ge ([long]$bytes + [long]$script:ConversionSpaceMarginBytes)) }
    }
    $moved = @(foreach ($mv in $moves) { @{ name = [string]$mv.Name; path = [string]$mv.Path; encrypted = ([string]$mv.Kind -eq 'private') } })
    $refusal = Get-GuiConvertPurgeRefusal -Plan $plan
    @{
        name = [string]$plan.From.Name; path = $p; setUp = [bool]$plan.FromSetUp; sizeGB = $sizeGB; sizeComplete = $complete
        freeGB = $freeGB; needGB = $needGB; spaceOk = $spaceOk; days = $days; moved = $moved
        oldCopyPlace = [string]$plan.OldCopyPlace; note = $plan.Note
        canDeleteOldCopy = ($null -eq $refusal); purgeRefusal = $refusal
    }
}

function Invoke-GuiActionFoldersConvert {
    # Changes a folder (set up, or a subfolder of one) to encrypted, or to a normal synced one, as a detached job
    # (scripts\Convert-Folder.ps1: free space, last sync, move the set-up folders inside, switch, first sync; the old copy,
    # when asked, is deleted once the new copy is complete and checked). The app never deletes anything itself.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $p = Get-GuiPathArg $Ctx
    $to = [string](Get-GuiArg $Ctx 'to' '')
    if ($to -ne 'encrypted' -and $to -ne 'plain') { throw (New-GuiException 'bad-request' "The change must be to 'encrypted' or 'plain'.") }
    $del = $false
    $dv = Get-GuiArg $Ctx 'deleteOldCopy' $false
    if ($dv -is [bool] -and $dv) { $del = $true }
    $plan = Get-GuiConvertPlan -Ctx $Ctx -Path $p -To $to
    if ($del) {
        $why = Get-GuiConvertPurgeRefusal -Plan $plan
        if ($null -ne $why) {
            throw (New-GuiException 'refused' ("The old copy of {0} can't be deleted safely ({1}). Change it without deleting the old copy." -f $plan.From.Name, $why))
        }
    }
    if ($to -eq 'encrypted') { Assert-GuiPrivateRemote $Ctx }
    Assert-GuiNotSyncing $Ctx
    Assert-GuiNotBudgetPaused -Ctx $Ctx -Then 'change the folder'
    $script = Join-Path $Ctx.RepoRoot 'scripts\Convert-Folder.ps1'
    $cfgFull = [IO.Path]::GetFullPath($Ctx.ConfigPath)
    $line = (Get-HeadlessPowerShellArgument -ScriptPath $script -ConfigPath $cfgFull) + ' -Path ' + (ConvertTo-ProcessArgument $p) + ' -To ' + $to
    if ($del) { $line += ' -DeleteOldCopy' }
    if (Test-GuiPreview $Ctx) {
        $what = 'encrypted (locked with your recovery key)'
        if ($to -eq 'plain') { $what = 'a normal synced folder (readable in PikPak)' }
        $lines = @(
            ("Would change '{0}' ({1}) to {2}. Would check PikPak's free space and sync it one last time first; if either fails, nothing changes." -f $plan.From.Name, $p, $what),
            ('Would start in the background: conhost.exe {0}' -f $line)
        )
        if ($del) { $lines += ("The old copy {0} would be deleted once the new copy is complete and checked (it goes to PikPak's trash)." -f $plan.OldCopyPlace) }
        else { $lines += ('The old copy {0} would stay.' -f $plan.OldCopyPlace) }
        if ($plan.Note) { $lines += [string]$plan.Note }
        return @{ started = $false; preview = [string[]]$lines }
    }
    Start-GuiDetached -FilePath 'conhost.exe' -Arguments $line
    @{ started = $true }
}

# ===== Actions: folder identity (identify, add, Locate..., adopt, Give a new ID) =====================
# A folder's ID file (Marker.ps1) says which configured folder it is. These actions use it to recognise a folder
# being added, to point an entry at a folder that moved, to make a folder take its entry's ID ("Use this folder
# anyway") and to split a copy off with a new ID. The app calls the write actions only after the owner confirmed
# them in a box. Spec: docs\superpowers\specs\2026-11-19-folder-identity-design.md.

function Get-GuiFolderSelection {
    # name + private pick one configured folder, as sync.repair does: @{ Name; Key; Folder (Get-SyncFolders item) }.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $name = [string](Get-GuiArg $Ctx 'name' '')
    if ([string]::IsNullOrWhiteSpace($name)) { throw (New-GuiException 'bad-request' 'No folder name was given.') }
    $kind = 'pair'
    $priv = Get-GuiArg $Ctx 'private' $false
    if ($priv -is [bool] -and $priv) { $kind = 'private' }
    $folder = @(Get-SyncFolders -Config $Ctx.Config | Where-Object { $_.Kind -eq $kind -and [string]$_.Name -ieq $name }) | Select-Object -First 1
    if ($null -eq $folder) { throw (New-GuiException 'not-found' ("No synced folder is called '{0}'." -f $name)) }
    $key = 'Pairs'; if ($kind -eq 'private') { $key = 'PrivatePaths' }
    @{ Name = [string]$folder.Name; Key = $key; Folder = $folder }
}

function Get-GuiRawEntry {
    # The raw config entry (the hashtable a save writes) named $Sel.Name in $Sel.Key.
    param([Parameter(Mandatory)][hashtable]$Raw, [Parameter(Mandatory)][hashtable]$Sel)
    @(@($Raw[$Sel.Key]) | Where-Object { $_ -and [string]$_.Name -ieq $Sel.Name }) | Select-Object -First 1
}

function Find-GuiFolderById {
    # The configured folder (Get-SyncFolders item) whose Id is $Id, or $null.
    param([Parameter(Mandatory)][hashtable]$Config, [string]$Id)
    if ([string]::IsNullOrWhiteSpace($Id)) { return $null }
    @(Get-SyncFolders -Config $Config | Where-Object { -not [string]::IsNullOrEmpty([string]$_.Id) -and [string]$_.Id -eq $Id }) | Select-Object -First 1
}

function ConvertTo-GuiConfiguredInfo {
    # @{ name; private; path; exists; stopped } of a configured folder (a Get-SyncFolders item), or $null.
    param($Folder)
    if ($null -eq $Folder) { return $null }
    $p = [string]$Folder.Local
    @{ name = [string]$Folder.Name; private = ($Folder.Kind -eq 'private'); path = $p; exists = (Test-Path -LiteralPath $p -PathType Container); stopped = [bool]$Folder.Stopped }
}

function Read-GuiValidMarker {
    # The folder's ID file when it is valid, else $null (none, or one that can't be read).
    param([Parameter(Mandatory)][string]$Path)
    $m = Read-FolderMarker -Path $Path
    if ($null -eq $m -or $m.ContainsKey('Invalid')) { return $null }
    $m
}

function Get-GuiMarkerKind {
    # 'synced' or 'encrypted': the marker's kind field, else the kind its file name stands for.
    param([Parameter(Mandatory)][hashtable]$Marker)
    $k = [string]$Marker.Kind
    if ($k -eq 'synced' -or $k -eq 'encrypted') { return $k }
    if ($Marker.FileKind -eq 'private') { return 'encrypted' }
    'synced'
}

function Get-GuiKindNote {
    param([Parameter(Mandatory)][string]$MarkerKind)
    if ($MarkerKind -eq 'encrypted') { return 'This folder was encrypted before; it will be reconnected encrypted.' }
    'This folder was synced normally before; it will be reconnected that way.'
}

function Get-GuiNestedFolders {
    # The ID files inside $Path, as the add and Locate boxes list them: @{ Items; Complete }.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$Path)
    $scan = Find-NestedMarkers -Path $Path
    $items = @(foreach ($i in @($scan.Items)) {
            $m = $i.Marker
            if ($m.ContainsKey('Invalid')) { continue }
            @{
                path = [string]$i.Path; kind = (Get-GuiMarkerKind $m); name = [string]$m.Name
                configured = (ConvertTo-GuiConfiguredInfo (Find-GuiFolderById -Config $Ctx.Config -Id ([string]$m.Id)))
            }
        })
    @{ Items = $items; Complete = [bool]$scan.Complete }
}

function Get-GuiPairRemoteUser {
    # The pair whose Remote is the same as, inside or around $Remote, or $null. $Except: a pair Name to skip.
    # On the tree layout (folders nest, each place follows its path) only the same place counts.
    param([Parameter(Mandatory)][hashtable]$Config, [string]$Remote, [string]$Except)
    $k = (ConvertTo-RemoteKey $Remote) + '/'
    if ($k -eq '/') { return $null }
    $tree = ([string]$Config['Layout'] -ceq 'tree')
    foreach ($pair in @(@($Config['Pairs']) | Where-Object { $_ })) {
        if ($Except -and [string]$pair.Name -ieq $Except) { continue }
        $o = (ConvertTo-RemoteKey ([string]$pair.Remote)) + '/'
        if ($o -eq '/') { continue }
        if ($tree) { if ($k -eq $o) { return $pair } else { continue } }
        if ($k.StartsWith($o, [StringComparison]::Ordinal) -or $o.StartsWith($k, [StringComparison]::Ordinal)) { return $pair }
    }
    $null
}

function Get-GuiPairRemoteKeys {
    # @{ <remote key> = $true } of the pairs, except the one named $Except.
    param([Parameter(Mandatory)][hashtable]$Config, [string]$Except)
    $t = @{}
    foreach ($pair in @(@($Config['Pairs']) | Where-Object { $_ })) {
        if ($Except -and [string]$pair.Name -ieq $Except) { continue }
        $t[(ConvertTo-RemoteKey ([string]$pair.Remote))] = $true
    }
    $t
}

$script:GuiFreePlaceTries = 50

function Get-GuiFreePairRemote {
    # The path-derived Remote of $Path, with ' (2)', ' (3)'... appended while it is taken: the same as, inside or
    # around a remote key in $Taken. With -Ctx (a new copy: add with newId, folders.newId) a place that exists in
    # PikPak is taken too (`rclone lsf <place> --max-depth 1` must exit 3); not checked in preview.
    # Refused after $script:GuiFreePlaceTries names.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][hashtable]$Taken, [hashtable]$Ctx)
    $check = ($null -ne $Ctx -and -not (Test-GuiPreview $Ctx))
    $base = (New-MirrorPair -Path $Path -Config $Config).Remote
    $isTaken = {
        param([string]$k)
        foreach ($t in @($Taken.Keys)) {
            $o = [string]$t
            if ($o -eq '') { continue }
            if ($o -eq $k -or $k.StartsWith($o + '/', [StringComparison]::Ordinal) -or $o.StartsWith($k + '/', [StringComparison]::Ordinal)) { return $true }
        }
        $false
    }
    $r = $base; $n = 2
    while ($true) {
        if ($n -gt $script:GuiFreePlaceTries + 1) { throw (New-GuiException 'refused' 'No free place for this folder was found in PikPak.') }
        if (-not (& $isTaken (ConvertTo-RemoteKey $r))) {
            if (-not $check) { return $r }
            $place = Join-RemotePath ([string]$Ctx.Config.Remote) @([string]$Ctx.Config.MirrorRoot, $r)
            $x = Invoke-GuiRclone -RcloneArgs @('lsf', $place, '--max-depth', '1')
            if ($x.ExitCode -eq 3) { return $r }
            if ($x.ExitCode -ne 0) { Assert-GuiNewPlaceChecked -Ctx $Ctx -What $place -Result $x }
        }
        $r = '{0} ({1})' -f $base, $n; $n++
    }
}

function Assert-GuiNewPlaceChecked {
    # Refuses (nothing saved) when PikPak could not be checked for a new copy's place.
    param([Parameter(Mandatory)][hashtable]$Ctx, [string]$What, $Result)
    Write-GuiLog $Ctx.Config ('Checking {0} failed (exit {1}): {2}' -f $What, $Result.ExitCode, (@($Result.Errors) -join ' '))
    throw (New-GuiException 'refused' "PikPak couldn't be checked, so a new place for this folder couldn't be chosen. Try again.")
}

function Get-GuiFreePrivateName {
    # The next free Name for an encrypted folder at $Path that starts a new copy: names in the config and (not in
    # preview) the folders in <PrivateRemote>: count as taken.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][hashtable]$Raw, [Parameter(Mandatory)][string]$Path)
    $probe = @{ PrivatePaths = @(@($Raw['PrivatePaths']) | Where-Object { $_ }) }
    if (-not (Test-GuiPreview $Ctx)) {
        $root = [string]$Ctx.Config.PrivateRemote + ':'
        $x = Invoke-GuiRclone -RcloneArgs @('lsf', $root, '--dirs-only')
        if ($x.ExitCode -ne 0) { Assert-GuiNewPlaceChecked -Ctx $Ctx -What $root -Result $x }
        foreach ($d in @($x.Output)) {
            $n = ([string]$d).Trim().TrimEnd('/')
            if ($n) { $probe.PrivatePaths += @(@{ Name = $n }) }
        }
    }
    New-ConversionPrivateName -Config $probe -Path $Path
}

function Write-GuiEntryMarker {
    # Writes a folder's ID file now, replacing whatever ID it had (-Force).
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Local, [string]$Remote, [Parameter(Mandatory)][string]$Id)
    $cfg = $Ctx.Config
    if ($Kind -eq 'private') { $rp = Join-RemotePath ([string]$cfg.PrivateRemote) @($Name) }
    else { $rp = Join-RemotePath ([string]$cfg.Remote) @([string]$cfg.MirrorRoot, $Remote) }
    # The ID file syncs to PikPak, so a folder inside an encrypted one must not name its local path (lastPath): true when
    # any segment above the folder's own is encrypted. A path that cannot be placed counts as inside (fails closed).
    $inEncrypted = $false
    try {
        $segs = @(Get-PlaceSegments -Config $cfg -Path $Local)
        for ($i = 0; $i -lt $segs.Count - 1; $i++) { if ($segs[$i].Encrypted) { $inEncrypted = $true; break } }
    }
    catch { $inEncrypted = $true }
    if ($inEncrypted) {
        # The place of a folder inside an encrypted one comes from the tree (encrypted names), never from its plain
        # Remote, which spells the encrypted folder's name. An encrypted folder inside another one has a place that
        # spells its plain names, and when the names cannot be had there is none: the ID file then holds an empty
        # pikpak value, which Get-GuiMarkerPlace treats as no place.
        $rp = ''
        if ($Kind -ne 'private') {
            try {
                $lkey = ConvertTo-PrefixKey (ConvertTo-MirrorPath $Local)
                $entry = $null
                foreach ($x in @(@($cfg['Pairs']) | Where-Object { $_ })) {
                    if ((ConvertTo-PrefixKey (ConvertTo-MirrorPath ([string]$x['Local']))) -ceq $lkey) { $entry = $x; break }
                }
                if ($null -eq $entry) { $entry = @{ Local = $Local; Name = $Name; Id = $Id; Remote = $Remote; Priority = 3 } }
                $sf = New-SyncFolder -Config $cfg -Pair $entry
                if (-not [string]::IsNullOrEmpty([string]$sf.RemotePath)) { $rp = [string]$sf.RemotePath }
            }
            catch { $rp = '' }
        }
    }
    $null = Write-FolderMarker -Folder @{ Kind = $Kind; Name = $Name; Local = $Local; RemotePath = $rp; Id = $Id; InEncrypted = $inEncrypted } -Now $Ctx.Now -Force
}

# ----- folders.identify ------------------------------------------------------------------------------

function Get-GuiMarkerPlace {
    # The PikPak place an ID file names, when this config could use it and no configured folder does:
    # @{ Remote; Name } or $null. Synced: <Remote>:<MirrorRoot>/<rel> (Name = <rel>, a pair's Remote);
    # encrypted: <PrivateRemote>:<Name> (one folder, never _holding).
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][hashtable]$Marker, [Parameter(Mandatory)][string]$Kind)
    $pk = [string]$Marker.PikPak
    $cmp = [StringComparison]::OrdinalIgnoreCase
    if ($Kind -eq 'encrypted') {
        $prefix = [string]$Config.PrivateRemote + ':'
        if (-not $pk.StartsWith($prefix, $cmp)) { return $null }
        $name = $pk.Substring($prefix.Length).Trim('/')
        if ($name -eq '' -or $name.Contains('/') -or $name -ieq '_holding') { return $null }
        if (@(@($Config['PrivatePaths']) | Where-Object { $_ -and ([string]$_.Name).Trim() -ieq $name }).Count -gt 0) { return $null }
        return @{ Remote = $prefix + $name; Name = $name }
    }
    $prefix = [string]$Config.Remote + ':' + ([string]$Config.MirrorRoot).Trim('/') + '/'
    if (-not $pk.StartsWith($prefix, $cmp)) { return $null }
    $rel = $pk.Substring($prefix.Length).Trim('/')
    if ($rel -eq '' -or $null -ne (Get-GuiPairRemoteUser -Config $Config -Remote $rel)) { return $null }
    @{ Remote = $prefix + $rel; Name = $rel }
}

function Get-GuiEarlierCopy {
    # Rules 2 and 3 of folders.identify: an earlier copy of the folder in PikPak.
    # @{ Pikpak = $null | @{ remote; name; matches; id (of the ID file there, or $null) }; Failed = [bool] (rclone
    # could not check) }.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Kind, $Marker)
    $cfg = $Ctx.Config
    $none = @{ Pikpak = $null; Failed = $false }
    $failed = @{ Pikpak = $null; Failed = $true }
    $fileKind = 'pair'; if ($Kind -eq 'encrypted') { $fileKind = 'private' }
    # 2. The ID file names its PikPak place, and the ID file there has the same ID.
    if ($null -ne $Marker) {
        $place = Get-GuiMarkerPlace -Config $cfg -Marker $Marker -Kind $Kind
        if ($null -ne $place) {
            $target = $place.Remote.TrimEnd('/') + '/' + (Get-FolderMarkerName -Kind $fileKind)
            $r = Invoke-GuiRclone -RcloneArgs @('cat', $target)
            $found = ConvertTo-RemoteMarkerResult -Result $r
            if ($found.Failed) { return $failed }
            if ($found.Found) {
                $rm = $found.Marker
                if (-not $rm.ContainsKey('Invalid') -and [string]$rm.Id -eq [string]$Marker.Id) {
                    return @{ Pikpak = @{ remote = $place.Remote; name = $place.Name; matches = $true; id = [string]$rm.Id }; Failed = $false }
                }
            }
        }
    }
    # 3. A folder already sits where this one would go, and no configured folder uses it. The ID file there (if
    # any) gives its id: a Reconnect takes it, so the run's PikPak ID check passes.
    $placeId = {
        param([string]$Remote)
        $x = ConvertTo-RemoteMarkerResult -Result (Invoke-GuiRclone -RcloneArgs @('cat', ($Remote.TrimEnd('/') + '/' + (Get-FolderMarkerName -Kind $fileKind))))
        if ($x.Failed) { return @{ Failed = $true; Id = $null } }
        if ($x.Found -and -not $x.Marker.ContainsKey('Invalid')) { return @{ Failed = $false; Id = [string]$x.Marker.Id } }
        @{ Failed = $false; Id = $null }
    }
    # On the tree layout an encrypted folder's place follows its path and reconcile moves encrypted folders by their
    # IDs, so <PrivateRemote>: is not listed; a plain place counts only with an ID file there (without one the first
    # sync merges it).
    $tree = ([string]$cfg['Layout'] -ceq 'tree')
    if ($Kind -eq 'encrypted' -and $tree) { return $none }
    if ($Kind -eq 'encrypted') {
        $leaf = New-ConversionPrivateName -Config @{ PrivatePaths = @() } -Path $Path
        if (@(@($cfg['PrivatePaths']) | Where-Object { $_ -and ([string]$_.Name).Trim() -ieq $leaf }).Count -gt 0) { return $none }
        $r = Invoke-GuiRclone -RcloneArgs @('lsf', ([string]$cfg.PrivateRemote + ':'), '--dirs-only')
        if ($r.ExitCode -ne 0) { return $failed }
        $hit = @(@($r.Output) | ForEach-Object { ([string]$_).Trim().TrimEnd('/') } | Where-Object { $_ -ieq $leaf }) | Select-Object -First 1
        if ($null -eq $hit) { return $none }
        $where = [string]$cfg.PrivateRemote + ':' + $hit
        $pid3 = & $placeId $where
        if ($pid3.Failed) { return $failed }
        return @{ Pikpak = @{ remote = $where; name = $hit; matches = $false; id = $pid3.Id }; Failed = $false }
    }
    $remote = (New-MirrorPair -Path $Path -Config $cfg).Remote
    if ($null -ne (Get-GuiPairRemoteUser -Config $cfg -Remote $remote)) { return $none }
    $place = Join-RemotePath ([string]$cfg.Remote) @([string]$cfg.MirrorRoot, $remote)
    if ($tree) {
        $x = ConvertTo-RemoteMarkerResult -Result (Invoke-GuiRclone -RcloneArgs @('cat', ($place.TrimEnd('/') + '/' + (Get-FolderMarkerName -Kind $fileKind))))
        if ($x.Failed) { return $failed }
        if (-not $x.Found) { return $none }
        $tid = $null
        if (-not $x.Marker.ContainsKey('Invalid')) { $tid = [string]$x.Marker.Id }
        return @{ Pikpak = @{ remote = $place; name = $remote; matches = $false; id = $tid }; Failed = $false }
    }
    $r = Invoke-GuiRclone -RcloneArgs @('lsf', $place, '--max-depth', '1')
    if ($r.ExitCode -eq 3) { return $none }
    if ($r.ExitCode -ne 0) { return $failed }
    $pid3 = & $placeId $place
    if ($pid3.Failed) { return $failed }
    @{ Pikpak = @{ remote = $place; name = $remote; matches = $false; id = $pid3.Id }; Failed = $false }
}

function Invoke-GuiActionFoldersIdentify {
    # What the add box needs to know about a folder before it is added (spec: Adding a folder). Changes nothing.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $p = Get-GuiPathArg $Ctx
    if (-not (Test-Path -LiteralPath $p -PathType Container)) { throw (New-GuiException 'not-found' ("The folder {0} wasn't found." -f $p)) }
    $want = 'synced'
    $enc = Get-GuiArg $Ctx 'encrypted' $false
    if ($enc -is [bool] -and $enc) { $want = 'encrypted' }
    $m = Read-GuiValidMarker -Path $p
    $kind = $want; $note = $null; $markerOut = $null
    if ($null -ne $m) {
        $kind = Get-GuiMarkerKind $m
        if ($kind -ne $want) { $note = Get-GuiKindNote $kind }
        $markerOut = @{ id = [string]$m.Id; kind = $kind; name = [string]$m.Name }
    }
    $nested = Get-GuiNestedFolders -Ctx $Ctx -Path $p
    $out = @{
        path = $p; marker = $markerOut; case = 'new'; configured = $null; pikpak = $null
        kind = $kind; kindNote = $note; nested = $nested.Items; nestedComplete = $nested.Complete
    }
    # What is inside the folder for either kind it may be added as: one scan, two plans.
    $scan = Find-SetUpFolders -Path $p
    $own = @(); if ($null -ne $m) { $own = @([string]$m.Id) }
    $out.insideByKind = @{}; $out.insideProblem = @{}; $out.longPaths = @{}
    $out.insideComplete = [bool]$scan.Complete
    foreach ($k in @(@{ Out = 'synced'; Kind = 'pair' }, @{ Out = 'encrypted'; Kind = 'private' })) {
        $plan = Get-GuiAddRecordPlan -Config $Ctx.Config -Path $p -Kind $k.Kind -Scan $scan -OwnIds $own
        $out.insideByKind[$k.Out] = @(foreach ($i in @($plan.Inside)) {
                $rowKind = 'synced'; if ($i.Kind -eq 'private') { $rowKind = 'encrypted' }
                $rowName = [string]$i.Name
                if ([string]::IsNullOrEmpty($rowName)) { $rowName = Split-Path -Path ([string]$i.Path) -Leaf }
                @{ path = [string]$i.Path; kind = $rowKind; name = $rowName; state = [string]$i.State }
            })
        $out.insideProblem[$k.Out] = $plan.Problem
        $out.longPaths[$k.Out] = @(Get-GuiLongPaths -Config $Ctx.Config -Path $p -Kind $k.Kind -Records @($plan.Record))
    }
    # 1. Its ID is a configured folder's: moved (that path is gone) or a copy (it is still there).
    $owner = $null
    if ($null -ne $m) { $owner = Find-GuiFolderById -Config $Ctx.Config -Id ([string]$m.Id) }
    if ($null -ne $owner) {
        $out.configured = ConvertTo-GuiConfiguredInfo $owner
        if ($out.configured.exists) { $out.case = 'copy' } else { $out.case = 'moved' }
        return $out
    }
    # 2 and 3. An earlier copy in PikPak; 4. otherwise new.
    $copy = Get-GuiEarlierCopy -Ctx $Ctx -Path $p -Kind $kind -Marker $m
    if ($copy.Failed) {
        $Ctx.Warning = "PikPak couldn't be checked for an earlier copy of this folder."
        return $out
    }
    if ($null -ne $copy.Pikpak) { $out.case = 'reconnect'; $out.pikpak = $copy.Pikpak }
    $out
}

# ----- folders.add: ID, place and name of the folder being added -------------------------------------

function Resolve-GuiAddIdentity {
    # The refusals for a folder's ID file when it is added, then the ID it gets: @{ Id; NewId; Rewrite } (Rewrite:
    # the PC ID file has another, unused id and is overwritten with Id).
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][bool]$Encrypted)
    $nv = Get-GuiArg $Ctx 'newId' $false
    if ($nv -is [bool] -and $nv) { return @{ Id = (New-FolderId); NewId = $true; Rewrite = $false } }
    $m = Read-GuiValidMarker -Path $Path
    if ($null -ne $m) {
        $mk = Get-GuiMarkerKind $m
        $want = 'synced'; if ($Encrypted) { $want = 'encrypted' }
        if ($mk -ne $want) { throw (New-GuiException 'refused' (Get-GuiKindNote $mk)) }
        $owner = Find-GuiFolderById -Config $Ctx.Config -Id ([string]$m.Id)
        if ($null -ne $owner) {
            throw (New-GuiException 'refused' ("This folder has the same ID as '{0}'. Choose what to do in the box." -f $owner.Name))
        }
    }
    $idArg = [string](Get-GuiArg $Ctx 'id' '')
    if (-not [string]::IsNullOrWhiteSpace($idArg)) {
        if (-not (Test-FolderId $idArg)) { throw (New-GuiException 'bad-request' ("'{0}' isn't a folder ID." -f $idArg)) }
        $owner = Find-GuiFolderById -Config $Ctx.Config -Id $idArg
        if ($null -ne $owner) { throw (New-GuiException 'refused' ("That ID is already used by '{0}'." -f $owner.Name)) }
        # The id comes from the ID file in PikPak (Reconnect, confirmed in its box). A PC ID file with another id
        # that no configured folder uses (one that is used was refused above) is overwritten with it.
        $rewrite = ($null -ne $m -and [string]$m.Id -ne $idArg)
        return @{ Id = $idArg; NewId = $false; Rewrite = $rewrite }
    }
    if ($null -ne $m) { return @{ Id = [string]$m.Id; NewId = $false; Rewrite = $false } }
    @{ Id = (New-FolderId); NewId = $false; Rewrite = $false }
}

function Resolve-GuiAddRemote {
    # A synced folder's Remote when it is added: the free path-derived one (new ID), the exact one asked for
    # (a reconnect), else the path-derived one as always.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][hashtable]$Raw, [Parameter(Mandatory)][string]$Path, [bool]$NewId)
    if ($NewId) { return Get-GuiFreePairRemote -Config $Raw -Path $Path -Taken (Get-GuiPairRemoteKeys -Config $Raw) -Ctx $Ctx }
    $arg = [string](Get-GuiArg $Ctx 'remote' '')
    if ([string]::IsNullOrWhiteSpace($arg)) { return (New-MirrorPair -Path $Path -Config $Raw).Remote }
    $segs = @($arg.Split('/') | ForEach-Object { $_.Trim() })
    if ($arg.Contains('\') -or $arg.Contains(':') -or $arg.Trim().StartsWith('/') -or ($segs -contains '..') -or ($segs -contains '.')) {
        throw (New-GuiException 'bad-request' ("'{0}' isn't a folder path inside {1} in PikPak." -f $arg, $Raw['MirrorRoot']))
    }
    $user = Get-GuiPairRemoteUser -Config $Raw -Remote $arg
    if ($null -ne $user) { throw (New-GuiException 'refused' ("The PikPak folder {0} is already used by '{1}'." -f $arg, $user.Name)) }
    $arg
}

function Resolve-GuiAddPrivateName {
    # An encrypted folder's Name when it is added: the exact one asked for (a reconnect), else the next free name.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][hashtable]$Raw, [Parameter(Mandatory)][string]$Path, [bool]$NewId)
    $arg = [string](Get-GuiArg $Ctx 'name' '')
    if ($NewId) { return Get-GuiFreePrivateName -Ctx $Ctx -Raw $Raw -Path $Path }
    if ([string]::IsNullOrWhiteSpace($arg)) { return New-ConversionPrivateName -Config $Raw -Path $Path }
    if ($arg -match '[\\/:*?"<>|]' -or $arg.Trim() -ne $arg) { throw (New-GuiException 'bad-request' ("'{0}' can't be the name of an encrypted folder." -f $arg)) }
    $used = @(@($Raw['PrivatePaths']) | Where-Object { $_ -and ([string]$_.Name).Trim() -ieq $arg }).Count -gt 0
    if ($used -or $arg -ieq '_holding') { throw (New-GuiException 'refused' ("The name '{0}' is already used by another encrypted folder." -f $arg)) }
    $arg
}

# ----- folders.locateReview / folders.locate ---------------------------------------------------------

function Get-GuiLocateMatch {
    # How the folder at $Path relates to $Folder: @{ Match = 'same'|'none'|'other'; OtherName }.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][hashtable]$Folder, [Parameter(Mandatory)][string]$Path)
    $m = Read-GuiValidMarker -Path $Path
    if ($null -eq $m) { return @{ Match = 'none'; OtherName = $null } }
    if (-not [string]::IsNullOrEmpty([string]$Folder.Id) -and [string]$m.Id -eq [string]$Folder.Id) { return @{ Match = 'same'; OtherName = $null } }
    $other = [string]$m.Name
    $owner = Find-GuiFolderById -Config $Ctx.Config -Id ([string]$m.Id)
    if ($null -ne $owner) { $other = [string]$owner.Name }
    @{ Match = 'other'; OtherName = $other }
}

function Get-GuiLocateRemote {
    # The Remote a synced folder found at $Path would get (path-derived, made free), or $null when that is its
    # current Remote. An encrypted folder keeps private:<Name>: always $null.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][hashtable]$Sel, [Parameter(Mandatory)][string]$Path)
    if ($Sel.Key -ne 'Pairs') { return $null }
    $r = Get-GuiFreePairRemote -Config $Ctx.Config -Path $Path -Taken (Get-GuiPairRemoteKeys -Config $Ctx.Config -Except $Sel.Name)
    if ((ConvertTo-RemoteKey $r) -eq (ConvertTo-RemoteKey ([string]$Sel.Folder.Remote))) { return $null }
    $r
}

function Assert-GuiLocatePath {
    # The add rules for a folder's new path, checked against the config without that folder.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][hashtable]$Sel, [Parameter(Mandatory)][string]$Path)
    $probe = @{} + $Ctx.Config
    $probe[$Sel.Key] = @(@($Ctx.Config[$Sel.Key]) | Where-Object { $_ -and [string]$_.Name -ine $Sel.Name })
    $kind = 'pair'; if ($Sel.Key -ne 'Pairs') { $kind = 'private' }
    $why = Get-GuiAddRefusal -Config $probe -Path $Path -Kind $kind -RepoRoot $Ctx.RepoRoot
    if ($null -ne $why) { throw (New-GuiException 'refused' $why) }
}

function Get-GuiAlsoLocate {
    # The encrypted folders that moved with the located one: @{ Name; Path } each, checked (an encrypted folder,
    # its new folder there, its ID file with that folder's ID). Emitted unrolled.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    foreach ($a in @(Get-GuiArg $Ctx 'alsoLocate' @())) {
        if ($a -isnot [hashtable]) { throw (New-GuiException 'bad-request' 'The folders to update too are not valid.') }
        $n = [string]$a['name']
        $f = @(Get-SyncFolders -Config $Ctx.Config | Where-Object { $_.Kind -eq 'private' -and [string]$_.Name -ieq $n }) | Select-Object -First 1
        if ($null -eq $f) { throw (New-GuiException 'not-found' ("No encrypted folder is called '{0}'." -f $n)) }
        $p = Get-GuiPathArg -Ctx @{ Args = $a } -Name 'path'
        if (-not (Test-Path -LiteralPath $p -PathType Container)) { throw (New-GuiException 'not-found' ("The folder {0} wasn't found." -f $p)) }
        $match = Get-GuiLocateMatch -Ctx $Ctx -Folder $f -Path $p
        if ($match.Match -eq 'none') { throw (New-GuiException 'refused' ("{0} has no ID, so the app can't tell if it is '{1}'." -f $p, $f.Name)) }
        if ($match.Match -eq 'other') { throw (New-GuiException 'refused' ("This is '{0}', not '{1}'." -f $match.OtherName, $f.Name)) }
        @{ Name = [string]$f.Name; Path = $p }
    }
}

function Move-GuiPairInPikPak {
    # Moves a synced folder inside PikPak (server side, nothing is uploaded). The new place must not exist yet.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To)
    $r = Invoke-GuiRclone -RcloneArgs @('lsf', $To, '--max-depth', '1')
    if ($r.ExitCode -eq 0) { throw (New-GuiException 'refused' ('PikPak already has a folder at {0}. Nothing was changed.' -f $To)) }
    if ($r.ExitCode -ne 3) {
        Write-GuiLog $Ctx.Config ('Checking {0} failed (exit {1}): {2}' -f $To, $r.ExitCode, (@($r.Errors) -join ' '))
        throw (New-GuiException 'refused' ("PikPak couldn't be checked, so the folder wasn't moved there. Nothing was changed."))
    }
    $r = Invoke-GuiRclone -RcloneArgs @('moveto', $From, $To)
    if ($r.ExitCode -ne 0) {
        Write-GuiLog $Ctx.Config ('Moving {0} to {1} failed (exit {2}): {3}' -f $From, $To, $r.ExitCode, (@($r.Errors) -join ' '))
        throw (New-GuiException 'refused' ("The folder couldn't be moved in PikPak from {0} to {1}. Your settings were not changed." -f $From, $To))
    }
}

function Invoke-GuiActionFoldersLocateReview {
    # What the Locate... box needs. Changes nothing.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $sel = Get-GuiFolderSelection $Ctx
    $p = Get-GuiPathArg $Ctx
    if (-not (Test-Path -LiteralPath $p -PathType Container)) { throw (New-GuiException 'not-found' ("The folder {0} wasn't found." -f $p)) }
    $match = Get-GuiLocateMatch -Ctx $Ctx -Folder $sel.Folder -Path $p
    $nested = Get-GuiNestedFolders -Ctx $Ctx -Path $p
    @{
        match = $match.Match; otherName = $match.OtherName; oldPath = [string]$sel.Folder.Local
        newRemote = (Get-GuiLocateRemote -Ctx $Ctx -Sel $sel -Path $p); nested = $nested.Items; nestedComplete = $nested.Complete
    }
}

function Invoke-GuiActionFoldersLocate {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    Assert-GuiNotSyncing $Ctx
    Invoke-GuiFolderChange -Ctx $Ctx -Change { param($Context) Invoke-GuiFoldersLocateSave -Ctx $Context }
}

function Invoke-GuiFoldersLocateSave {
    # Points a folder (and the encrypted folders that moved with it) at its new path; with movePikpak a synced
    # folder's PikPak copy is moved to its new path-derived place first. One config save.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $sel = Get-GuiFolderSelection $Ctx
    # A stopped folder is not synced, so a new path would keep it stopped while the caller says it syncs: Start it first.
    if ([bool]$sel.Folder.Stopped) { throw (New-GuiException 'refused' ("'{0}' is stopped. Start sync first." -f $sel.Name)) }
    $p = Get-GuiPathArg $Ctx
    if (-not (Test-Path -LiteralPath $p -PathType Container)) { throw (New-GuiException 'not-found' ("The folder {0} wasn't found." -f $p)) }
    Assert-GuiLocatePath -Ctx $Ctx -Sel $sel -Path $p
    $match = Get-GuiLocateMatch -Ctx $Ctx -Folder $sel.Folder -Path $p
    if ($match.Match -eq 'other') { throw (New-GuiException 'refused' ("This is '{0}', not '{1}'." -f $match.OtherName, $sel.Name)) }
    $force = Get-GuiArg $Ctx 'force' $false
    if ($match.Match -eq 'none' -and -not ($force -is [bool] -and $force)) {
        throw (New-GuiException 'refused' 'This folder has no ID. Confirm to use it anyway.')
    }
    $also = @(Get-GuiAlsoLocate -Ctx $Ctx)
    $isPair = ($sel.Key -eq 'Pairs')
    $newRemote = $null
    $mv = Get-GuiArg $Ctx 'movePikpak' $false
    if ($isPair -and $mv -is [bool] -and $mv) { $newRemote = Get-GuiLocateRemote -Ctx $Ctx -Sel $sel -Path $p }

    $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    $entry = Get-GuiRawEntry -Raw $raw -Sel $sel
    if ($isPair) { $entry['Local'] = $p } else { $entry['Path'] = $p }
    if ($null -ne $newRemote) { $entry['Remote'] = $newRemote }
    foreach ($a in $also) { (Get-GuiRawEntry -Raw $raw -Sel @{ Key = 'PrivatePaths'; Name = $a.Name })['Path'] = $a.Path }
    $confirmPrivate = (-not $isPair) -or ($also.Count -gt 0)
    $cfg = $Ctx.Config
    $locatedKeys = @([string]$sel.Folder.StateKey) + @($also | ForEach-Object { 'private:' + [string]$_.Name })
    $deferSync = Get-GuiArg $Ctx 'deferSync' $false
    $deferSync = ($deferSync -is [bool] -and $deferSync)
    $tree = @(Get-TreeEntries -Config $raw)
    if (-not $deferSync) {
        $priorRoots = @{}
        foreach ($t in (Get-TreeEntries -Config $cfg)) {
            if (Test-TreeRegionRoot -TreeEntry $t) { $priorRoots[$t.Key] = $true }
        }
        # Keep prior roots under the new locations independent so a targeted merge excludes them.
        foreach ($t in $tree) {
            if ($t.Stopped -or -not $priorRoots.ContainsKey($t.Key) -or
                (Get-GuiTreeStateKey -TreeEntry $t) -in $locatedKeys -or (Test-TreeRegionRoot -TreeEntry $t)) { continue }
            for ($ancestor = $t.Parent; $null -ne $ancestor; $ancestor = $ancestor.Parent) {
                if ((Get-GuiTreeStateKey -TreeEntry $ancestor) -in $locatedKeys) {
                    $t.Entry['OwnRegion'] = $true
                    break
                }
            }
        }
        # Resolve ancestors first so a relocated child can inherit a boundary created for its relocated parent.
        $tree = @($tree | Sort-Object { $_.Key.Length })
    }
    $pending = New-Object System.Collections.Generic.List[string]
    $targets = New-Object System.Collections.Generic.List[string]
    $deferred = New-Object System.Collections.Generic.List[object]
    foreach ($t in $tree) {
        $key = Get-GuiTreeStateKey -TreeEntry $t
        if ($t.Stopped -or $key -notin $locatedKeys) { continue }
        if ($deferSync) {
            $pending.Add((Get-GuiDeferredPendingKey -TreeEntry $t))
            continue
        }
        if ($t.Paused) {
            $pending.Add((Get-GuiDeferredPendingKey -TreeEntry $t))
            $deferred.Add(@{ name = [string]$t.Entry['Name']; reason = (Get-GuiPausedSyncReason -TreeEntry $t) })
            continue
        }
        $ownerKey = Get-GuiTreeStateKey -TreeEntry (Get-TreeRegionRoot -TreeEntry $t)
        if ($ownerKey -notin $locatedKeys) {
            # The owner's exclusion changes. Keep its guarded merge pending for a full run.
            $t.Entry['OwnRegion'] = $true
            $pending.Add($ownerKey)
            $ownerKey = $key
        }
        $pending.Add($ownerKey)
        $targets.Add($ownerKey)
    }
    $pendingKeys = $pending.ToArray()
    $acceptanceKeys = @($locatedKeys + $pendingKeys + @($locatedKeys | ForEach-Object {
        Get-GuiRegionStateKey -Ctx $Ctx -StateKey $_
    }) | Select-Object -Unique)
    $oldPlace = $null; $newPlace = $null
    if ($null -ne $newRemote) {
        $oldPlace = Join-RemotePath ([string]$cfg.Remote) @([string]$cfg.MirrorRoot, [string]$sel.Folder.Remote)
        $newPlace = Join-RemotePath ([string]$cfg.Remote) @([string]$cfg.MirrorRoot, $newRemote)
    }

    if (Test-GuiPreview $Ctx) {
        Save-GuiConfig -Ctx $Ctx -Config $raw
        $lines = @(("Would use {0} for '{1}' from now on (was {2}). The first sync merges both sides and deletes nothing." -f $p, $sel.Name, $sel.Folder.Local))
        if ($null -ne $newPlace) { $lines += ('Would move it in PikPak from {0} to {1} (moved inside PikPak, nothing is uploaded).' -f $oldPlace, $newPlace) }
        foreach ($a in $also) { $lines += ("Would use {0} for '{1}' too." -f $a.Path, $a.Name) }
        if ($match.Match -eq 'none') { $lines += ("Would give the folder the ID of '{0}'." -f $sel.Name) }
        return (Add-GuiSyncResult -Result @{ saved = $false; preview = [string[]]$lines } -Targets $targets.ToArray() -Deferred $deferred.ToArray() -Preview)
    }
    if ($null -ne $newPlace) {
        # The settings must be valid before anything moves in PikPak.
        $check = Test-GuiConfigCandidate -Config $raw -NextTo $Ctx.ConfigPath
        if (@($check.Errors).Count -gt 0) { throw (New-GuiException 'config-invalid' (@($check.Errors) -join ' ')) }
        Move-GuiPairInPikPak -Ctx $Ctx -From $oldPlace -To $newPlace
        Write-GuiLog $cfg ("Locate: moved '{0}' in PikPak from {1} to {2}" -f $sel.Name, $oldPlace, $newPlace)
        # The folder moved in PikPak: when the settings can't be saved, it goes back, or the owner is told where it is.
        try { Save-GuiFolderChange -Ctx $Ctx -Raw $raw -Pending $pendingKeys -ClearRemoteAcceptance $acceptanceKeys }
        catch {
            $saveErr = $_
            $reason = Get-GuiErrorMessage $_.Exception
            $back = $null
            try { $back = Invoke-GuiRclone -RcloneArgs @('moveto', $newPlace, $oldPlace) } catch { $back = $null }
            if ($null -ne $back -and $back.ExitCode -eq 0) {
                Write-GuiLog $cfg ("Locate: settings not saved ({0}); moved '{1}' back in PikPak to {2}" -f $reason, $sel.Name, $oldPlace)
                throw $saveErr
            }
            $why = 'it could not be started'
            if ($null -ne $back) { $why = 'exit {0}: {1}' -f $back.ExitCode, (@($back.Errors) -join ' ') }
            Write-GuiLog $cfg ("Locate: settings not saved ({0}); moving '{1}' back to {2} failed ({3})" -f $reason, $sel.Name, $oldPlace, $why)
            $reasonText = $reason.TrimEnd('.')
            throw (New-GuiException 'internal' ("The folder was moved in PikPak to {0}, but the settings couldn't be saved: {1}. Run Locate again and untick the move box." -f $newPlace, $reasonText))
        }
    }
    else { Save-GuiFolderChange -Ctx $Ctx -Raw $raw -Pending $pendingKeys -ClearRemoteAcceptance $acceptanceKeys }
    $Ctx.Config = Get-MirrorConfig -Path $Ctx.ConfigPath
    $id = [string]$sel.Folder.Id
    if ($match.Match -eq 'none' -and -not [string]::IsNullOrEmpty($id)) {
        Write-GuiEntryMarker -Ctx $Ctx -Kind ([string]$sel.Folder.Kind) -Name $sel.Name -Local $p -Remote ([string]$entry['Remote']) -Id $id
    }
    $state = Get-MirrorState -StateDir $cfg.StateDir
    if ($confirmPrivate) { $state.PrivateConfirmedHash = Get-PrivatePathsHash -Config $Ctx.Config }
    if ($null -ne $state.LastRunInfo) {
        $state.LastRunInfo['Issues'] = @($state.LastRunInfo['Issues'] | Where-Object {
            if ($null -eq $_) { return $false }
            if ($_['Kind'] -ne 'folder-missing') { return $true }
            $key = [string]$_['Pair']
            if ($_['Private']) { $key = 'private:' + $key }
            $key -notin $locatedKeys
        })
    }
    foreach ($key in $locatedKeys) { $state.Notified.Remove($key + '|folder-missing') }
    Save-MirrorState -StateDir $cfg.StateDir -State $state
    $out = @{ saved = $true; path = $p }
    if ($isPair) { $out['remote'] = [string]$entry['Remote'] }
    Add-GuiSyncResult -Result $out -Targets $targets.ToArray() -Deferred $deferred.ToArray()
}

# ----- folders.adopt / folders.newId -----------------------------------------------------------------

function Invoke-GuiActionFoldersAdopt {
    # "Use this folder anyway": the folder at the configured path takes the entry's ID, then a repair (a merge
    # that deletes nothing) starts. Returns the repair's result.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $sel = Get-GuiFolderSelection $Ctx
    $f = $sel.Folder
    # Checked before the ID is written: a stopped folder is refused by the repair too, but only after the changes.
    if ([bool]$f.Stopped) { throw (New-GuiException 'refused' ("'{0}' is stopped. Start sync first." -f $sel.Name)) }
    if (-not (Test-Path -LiteralPath ([string]$f.Local) -PathType Container)) { throw (New-GuiException 'not-found' ("The folder {0} wasn't found." -f $f.Local)) }
    if ([string]::IsNullOrEmpty([string]$f.Id)) { throw (New-GuiException 'refused' ("'{0}' has no ID yet. Open the app again, then try again." -f $sel.Name)) }
    Assert-GuiNotSyncing $Ctx
    Assert-GuiNotBudgetPaused -Ctx $Ctx -Then 'repair'
    if (Test-GuiPreview $Ctx) {
        $r = Invoke-GuiActionSyncRepair -Ctx $Ctx
        $r['preview'] = [string[]](@(("Would give the folder at {0} the ID of '{1}'." -f $f.Local, $sel.Name),
                "Would skip the PikPak ID check once, so the repair writes this folder's ID file in PikPak too.") + @($r['preview']))
        return $r
    }
    Set-GuiAcceptRemoteId -Ctx $Ctx -StateKey ([string]$f.StateKey)
    $null = Write-FolderMarker -Folder $f -Now $Ctx.Now -Force
    Invoke-GuiActionSyncRepair -Ctx $Ctx
}

function Clear-GuiAcceptRemoteId {
    # Forgets AcceptRemoteId of these state keys (after Give a new ID, Locate or Stop syncing), so a flag left from
    # an earlier "Use this folder anyway" can't skip a later PikPak ID check. Best effort, under the sync lock: when
    # a run holds it, or the state can't be read, it is logged and left.
    # A nested folder's flag lives on its region root (Set-GuiAcceptRemoteId): that key is cleared too.
    param([Parameter(Mandatory)][hashtable]$Ctx, [string[]]$StateKeys)
    $StateKeys = [string[]]@(@($StateKeys | Where-Object { $_ }) + @($StateKeys | Where-Object { $_ } | ForEach-Object { Get-GuiRegionStateKey -Ctx $Ctx -StateKey ([string]$_) }) | Select-Object -Unique)
    $lock = Enter-MirrorLock -StateDir $Ctx.Config.StateDir
    if ($null -eq $lock) { Write-GuiLog $Ctx.Config 'AcceptRemoteId not cleared: a sync holds the lock'; return }
    try {
        $state = Get-MirrorState -StateDir $Ctx.Config.StateDir
        $changed = $false
        foreach ($k in @($StateKeys | Where-Object { $_ })) {
            $ps = $state.Pairs[[string]$k]
            if ($null -ne $ps -and $ps.ContainsKey('AcceptRemoteId')) { $ps.Remove('AcceptRemoteId'); $changed = $true }
        }
        if ($changed) { Save-MirrorState -StateDir $Ctx.Config.StateDir -State $state }
    }
    catch { Write-GuiLog $Ctx.Config ('AcceptRemoteId not cleared: ' + $_.Exception.Message) }
    finally { Exit-MirrorLock -Handle $lock }
}

function Get-GuiRegionStateKey {
    # The StateKey of the region that syncs the folder whose StateKey is -StateKey (ignoring case): its region root
    # (Get-TreeRegionRoot) in the saved config (read again: the caller may just have saved it). -StateKey itself when
    # no entry has it, the folder is stopped, or the config cannot be read.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$StateKey)
    try {
        $cfg = $Ctx.Config
        if (-not [string]::IsNullOrEmpty([string]$Ctx.ConfigPath) -and (Test-Path -LiteralPath ([string]$Ctx.ConfigPath))) { $cfg = Get-MirrorConfig -Path ([string]$Ctx.ConfigPath) }
        $tree = @(Get-TreeEntries -Config $cfg | Where-Object { (Get-GuiTreeStateKey -TreeEntry $_) -ieq $StateKey }) | Select-Object -First 1
        if ($null -eq $tree) { return $StateKey }
        $root = Get-TreeRegionRoot -TreeEntry $tree
        if ($null -eq $root) { return $StateKey }
        return (Get-GuiTreeStateKey -TreeEntry $root)
    }
    catch { return $StateKey }
}

function Set-GuiAcceptRemoteId {
    # "Use this folder anyway" also clears a mismatch of the ID file in PikPak: the folder's state gets
    # AcceptRemoteId, so its next resync skips the PikPak ID check once and (path1 wins) writes the PC ID file there.
    # Load, set and save under the sync lock, as Save-PrivateConfirmation does; locked when a run holds it.
    # The flag goes on the state of the folder's region root (Get-GuiRegionStateKey): a folder nested in one of the
    # same kind is synced, and its PikPak ID checked, by that region, which reads only its own state.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$StateKey)
    $key = Get-GuiRegionStateKey -Ctx $Ctx -StateKey $StateKey
    $lock = Enter-MirrorLock -StateDir $Ctx.Config.StateDir
    if ($null -eq $lock) { throw (New-GuiException 'locked' 'A sync is running right now. Try again when it has finished.') }
    try {
        $state = Get-MirrorState -StateDir $Ctx.Config.StateDir
        $ps = $state.Pairs[$key]
        if ($null -eq $ps) { $ps = @{}; $state.Pairs[$key] = $ps }
        $ps['AcceptRemoteId'] = $true
        Save-MirrorState -StateDir $Ctx.Config.StateDir -State $state
    }
    finally { Exit-MirrorLock -Handle $lock }
}

function Invoke-GuiActionFoldersNewId {
    # "Give a new ID". Before the tree: the folder starts a new copy in PikPak (the old one stays where it is); a
    # synced folder gets its path-derived place (with a suffix while taken, its current place included), an
    # encrypted folder the next free name. On the tree the place is the PC path, so nothing moves: the folder keeps its
    # place (an encrypted one only gets a free Name, a label) and the next resync is a merge. The ID file is
    # rewritten now when the folder is there.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $sel = Get-GuiFolderSelection $Ctx
    Assert-GuiNotSyncing $Ctx
    $f = $sel.Folder
    $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    $entry = Get-GuiRawEntry -Raw $raw -Sel $sel
    $id = New-FolderId
    $out = @{}
    $name = $sel.Name; $remote = $null
    $onTree = ([string]$raw['Layout'] -ceq 'tree')
    if ($sel.Key -eq 'Pairs' -and $onTree) {
        # On the tree a folder's place is its path (the config must say so): the new ID goes to the same place, and
        # the next resync merges the PC folder with what is there, the PC ID file winning.
        $remote = Get-PlainPlace -Path ([string]$f.Local)
        $entry['Remote'] = $remote
        $out['remote'] = $remote
    }
    elseif ($sel.Key -eq 'Pairs') {
        $remote = Get-GuiFreePairRemote -Config $raw -Path ([string]$f.Local) -Taken (Get-GuiPairRemoteKeys -Config $raw) -Ctx $Ctx
        $entry['Remote'] = $remote
        $out['remote'] = $remote
        $place = '{0}/{1}' -f $raw['MirrorRoot'], $remote
    }
    else {
        $name = Get-GuiFreePrivateName -Ctx $Ctx -Raw $raw -Path ([string]$f.Local)
        $entry['Name'] = $name
        $out['name'] = $name
        # On the tree the Name is only a label and the state key: the place in PikPak comes from the PC path, so
        # nothing moves (Get-TreePlaceParts never reads Name).
        if (-not $onTree) { $place = 'encrypted as ' + $name }
    }
    $entry['Id'] = $id
    Save-GuiConfig -Ctx $Ctx -Config $raw
    if (Test-GuiPreview $Ctx) {
        $out['saved'] = $false
        if ($onTree) {
            $out['preview'] = @(("Would give '{0}' a new ID. Its copy in PikPak stays at its place and takes the new ID at the next sync (a merge: nothing is deleted)." -f $sel.Name))
        }
        else {
            $out['preview'] = @(("Would give '{0}' a new ID. It would be uploaded as a new folder ({1}); its old copy in PikPak stays where it is." -f $sel.Name, $place), 'Would check PikPak first that this new place is free; if it is taken there, the next free name is used.')
        }
        return $out
    }
    if (Test-Path -LiteralPath ([string]$f.Local) -PathType Container) {
        Write-GuiEntryMarker -Ctx $Ctx -Kind ([string]$f.Kind) -Name $name -Local ([string]$f.Local) -Remote $remote -Id $id
    }
    $newKey = $name; if ($sel.Key -ne 'Pairs') { $newKey = 'private:' + $name }
    Clear-GuiAcceptRemoteId -Ctx $Ctx -StateKeys @([string]$f.StateKey, $newKey)
    if ($onTree) {
        # The next resync skips the PikPak ID check once, so the PC ID file (the new Id) is written over the one in
        # PikPak at the folder's own place. The config is saved already: a sync that started meanwhile only delays it.
        try { Set-GuiAcceptRemoteId -Ctx $Ctx -StateKey $newKey }
        catch {
            $Ctx.Warning = ("'{0}' has a new ID, but a sync started meanwhile, so PikPak still has the old one. When the sync has finished, use Use this folder anyway on it." -f $name)
        }
    }
    $out['saved'] = $true
    $out
}

# ===== Actions: running syncs, schedule, cleanup ===================================================

function Get-GuiExistingTask {
    param([Parameter(Mandatory)][string]$TaskName)
    $t = Get-GuiTaskInfo -TaskName $TaskName
    if (-not $t.Exists) { throw (New-GuiException 'not-found' ("The scheduled task {0} isn't set up on this PC. Run the setup again." -f $TaskName)) }
    $t
}

function Assert-GuiNotBudgetPaused {
    # Sync now and Repair would start a run that does nothing while today's (or this month's) transfer limit is
    # used up: refuse instead of answering "started".
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$Then)
    $pause = $null
    try {
        $state = Get-MirrorState -StateDir $Ctx.Config.StateDir
        $pause = Get-BudgetPause -State $state -Config $Ctx.Config -Now $Ctx.Now
    }
    catch { $pause = $null }   # an unreadable state is not a reason to refuse
    if ($pause -eq 'day') {
        throw (New-GuiException 'refused' ("Today's transfer limit is reached. Try again to {0} after the limit resets tomorrow." -f $Then))
    }
    if ($pause -eq 'month') {
        $next = (New-Object DateTime ($Ctx.Now.Year), ($Ctx.Now.Month), 1).AddMonths(1)
        throw (New-GuiException 'refused' ("This month's transfer limit is reached. Try again to {1} after the limit resets on 1 {0}." -f $next.ToString('MMMM', [Globalization.CultureInfo]::InvariantCulture), $Then))
    }
}

function Invoke-GuiActionSyncStart {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $t = Get-GuiExistingTask 'PikPakMirror-Sync'
    if (-not $t.Enabled) { throw (New-GuiException 'refused' 'Syncing is paused. Turn it back on in Settings first.') }
    Assert-GuiNotBudgetPaused -Ctx $Ctx -Then 'sync'
    Assert-GuiLockFree -Ctx $Ctx
    if (Test-GuiPreview $Ctx) { return @{ started = $false; preview = @('Would start the sync now (scheduled task PikPakMirror-Sync).') } }
    Start-GuiTask -TaskName 'PikPakMirror-Sync'
    @{ started = $true }
}

function Invoke-GuiActionSyncStartTargets {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $keys = $Ctx.Args['keys']
    if ($keys -isnot [array] -or $keys.Count -eq 0) {
        throw (New-GuiException 'bad-request' 'First sync needs a nonempty array of folder keys.')
    }
    $unique = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $requested = New-Object System.Collections.Generic.List[string]
    foreach ($key in $keys) {
        if ($key -isnot [string] -or [string]::IsNullOrWhiteSpace($key) -or $key.IndexOf([char]0) -ge 0) {
            throw (New-GuiException 'bad-request' 'Every first-sync folder key must be a nonempty string.')
        }
        if ($unique.Add($key)) { $requested.Add($key) }
    }
    if ($requested.Count -gt 100) {
        return @{ started = $false; dropped = [object[]]@(); syncDeferred = [object[]]@(
            foreach ($key in $requested) { @{ name = $key; reason = 'Too many folders at once. They sync with the next run.' } }
        ) }
    }

    try { $Ctx.Config = Get-MirrorConfig -Path $Ctx.ConfigPath }
    catch { throw (New-GuiException 'config-invalid' "Your saved settings couldn't be read. Check Settings before syncing.") }
    $configErrors = @(Test-MirrorConfig -Config $Ctx.Config)
    if ($configErrors.Count -gt 0) { throw (New-GuiException 'config-invalid' ($configErrors -join ' ')) }

    $state = Get-MirrorState -StateDir $Ctx.Config.StateDir
    $entries = @{}
    foreach ($entry in @(Get-TreeEntries -Config $Ctx.Config)) {
        $entries[(Get-GuiTreeStateKey -TreeEntry $entry)] = $entry
    }
    $targets = New-Object System.Collections.Generic.List[string]
    $preview = New-Object System.Collections.Generic.List[string]
    $dropped = New-Object System.Collections.Generic.List[object]
    foreach ($key in $requested) {
        $entry = $entries[$key]
        $prior = $state.Pairs[$key]
        $reason = $null
        if ($null -eq $entry) { $reason = 'The folder is no longer set up.' }
        elseif ($entry.Stopped) { $reason = 'The folder is stopped.' }
        elseif ($entry.Paused) { $reason = Get-GuiPausedSyncReason -TreeEntry $entry }
        elseif (-not (Test-TreeRegionRoot -TreeEntry $entry)) { $reason = 'An enclosing folder now syncs it.' }
        elseif ($null -ne $prior -and $prior['Seeded'] -and -not ($prior['ResyncPending'] -or $prior['GuardedResync'])) {
            $reason = 'The folder is no longer waiting for first sync.'
        }
        if ($reason) { $dropped.Add(@{ key = $key; reason = $reason }); continue }
        $targets.Add((Get-GuiTreeStateKey -TreeEntry $entry))
        $preview.Add(("Would sync '{0}' now (only this folder)." -f $entry.Entry['Name']))
    }
    $out = @{ started = $false; dropped = [object[]]$dropped.ToArray() }
    if ($targets.Count -eq 0) { return $out }
    if ([string]$Ctx.Config.Layout -cne 'tree') {
        throw (New-GuiException 'refused' 'PikPak needs to be reorganised before these folders can sync.')
    }

    $task = Get-GuiExistingTask 'PikPakMirror-Sync'
    if (-not $task.Enabled) {
        throw (New-GuiException 'refused' 'Syncing is paused. These folders will sync when you turn it back on in Settings.')
    }
    try {
        Assert-GuiNotBudgetPaused -Ctx $Ctx -Then 'sync'
        Assert-GuiLockFree -Ctx $Ctx
    }
    catch {
        $code = Get-GuiErrorCode $_.Exception
        if ($null -eq $code) { throw }
        $message = (Get-GuiErrorMessage $_.Exception) + ' The folders will sync with the next run.'
        throw (New-GuiException $code $message)
    }
    if (Test-GuiPreview $Ctx) {
        $out['preview'] = [string[]]$preview.ToArray()
        return $out
    }

    $json = ConvertTo-Json -InputObject ($targets.ToArray()) -Compress
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    $script = Join-Path $Ctx.RepoRoot 'scripts\Invoke-Sync.ps1'
    $cfgFull = [IO.Path]::GetFullPath($Ctx.ConfigPath)
    $line = (Get-HeadlessPowerShellArgument -ScriptPath $script -ConfigPath $cfgFull) +
        ' -FirstSyncKeys ' + (ConvertTo-ProcessArgument $encoded)
    Start-GuiDetached -FilePath 'conhost.exe' -Arguments $line
    $out['started'] = $true
    $out
}

function Assert-GuiLockFree {
    # A sync or the migration holds the sync lock: starting the scheduled task now would only make it skip its run.
    # Takes the lock for an instant and gives it back (Test-SyncRunning cannot see the migration, which runs in the
    # app's own process).
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $h = Enter-MirrorLock -StateDir $Ctx.Config.StateDir
    if ($null -eq $h) {
        throw (New-GuiException 'locked' 'PikPak Sync is busy right now: a sync is running, or PikPak is being reorganised. Try again when it has finished.')
    }
    Exit-MirrorLock -Handle $h
}

function Invoke-GuiActionCleanup {
    # The one-time cleanup of the old drives and Explorer menu (see Invoke-MirrorCleanup); the app calls it
    # once per start. Returns what it did (or, in preview, what it would do); parts with nothing to do say nothing.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $isPreview = Test-GuiPreview $Ctx
    $cfgFull = [IO.Path]::GetFullPath($Ctx.ConfigPath)
    $res = Invoke-MirrorCleanup -Config $Ctx.Config -ConfigPath $cfgFull -RepoRoot $Ctx.RepoRoot -WhatIf:$isPreview
    $messages = @()
    foreach ($d in @($res.Details)) {
        if (-not $d.Skipped) { $messages += [string]$d.Message }
        if ($d.Warning) { $messages += [string]$d.Warning }
        if (-not $isPreview) {
            # Logged only when something happened or went wrong: this runs at every app start.
            if ($d.Done) { Write-GuiLog $Ctx.Config ('cleanup: ' + [string]$d.Message) }
            if ($d.Warning) { Write-GuiLog $Ctx.Config ('cleanup: ' + [string]$d.Warning) }
        }
    }
    $out = @{ done = [bool]$res.Done; messages = [string[]]$messages }
    if ($isPreview) { $out['preview'] = [string[]]$messages }
    $out
}

function Invoke-GuiActionSyncFolder {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $path = Get-GuiPathArg $Ctx
    $target = Resolve-TargetRegion -Config $Ctx.Config -Path $path
    if ($target.Refusal) { throw (New-GuiException $target.Refusal.Code $target.Refusal.Message) }
    $task = Get-GuiExistingTask 'PikPakMirror-Sync'
    if (-not $task.Enabled) { throw (New-GuiException 'refused' 'Syncing is paused. Turn it back on in Settings first.') }
    Assert-GuiNotBudgetPaused -Ctx $Ctx -Then 'sync this folder'
    $canQueue = (Get-GuiTaskInfo -TaskName 'PikPakMirror-Watch').Enabled
    $busy = $false
    try { Assert-GuiLockFree -Ctx $Ctx }
    catch {
        if (-not $canQueue -or (Get-GuiErrorCode $_.Exception) -ne 'locked') { throw }
        $busy = $true
    }

    $script = Join-Path $Ctx.RepoRoot 'scripts\Invoke-Sync.ps1'
    $cfgFull = [IO.Path]::GetFullPath($Ctx.ConfigPath)
    $line = (Get-HeadlessPowerShellArgument -ScriptPath $script -ConfigPath $cfgFull) +
        ' -TargetPath ' + (ConvertTo-ProcessArgument $path) + ' -Targets ' + (ConvertTo-ProcessArgument $target.StateKey)
    if (Test-GuiPreview $Ctx) {
        if ($busy) { return @{ started = $false; preview = @(("Would queue '{0}' for sync." -f $target.Name)) } }
        return @{ started = $false; preview = @(("Would sync '{0}': conhost.exe {1}" -f $target.Name, $line)) }
    }
    try {
        $null = Invoke-QueueUpdate -StateDir $Ctx.Config.StateDir -Action {
            param($queued)
            Add-TargetWork -Queue $queued -StateKey $target.StateKey -Source manual -Now $Ctx.Now -Manual -Path $path
        }
    }
    catch { throw (New-GuiException 'refused' 'The folder sync request could not be saved. Try again.') }
    $scope = @{ name = $target.Name; private = $target.Private; partOf = $target.PartOf }
    if ($busy) { return @{ started = $false; queued = $true; scope = $scope } }
    try { Start-GuiDetached -FilePath 'conhost.exe' -Arguments $line }
    catch {
        if (-not $canQueue) { throw (New-GuiException 'refused' 'The folder sync could not start. Try again.') }
        return @{ started = $false; queued = $true; scope = $scope }
    }
    @{ started = $true; scope = $scope }
}

function Invoke-GuiActionWatchRoots {
    # The folders the app watches for changes: every folder that syncs as a region of its own, on a drive letter.
    # Paused or stopped folders are left out; a change to them waits for Resume or Start. The app reloads this list
    # when the config file changes. Paths stay on this PC: the app never logs them.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $cfg = $Ctx.Config
    $enabled = [string]$cfg.Layout -ceq 'tree'
    $roots = New-Object System.Collections.Generic.List[string]
    if ($enabled) {
        foreach ($entry in @(Get-TreeEntries -Config $cfg)) {
            if ($entry.Paused -or $entry.Stopped -or -not (Test-TreeRegionRoot -TreeEntry $entry)) { continue }
            $raw = [string]$entry.Entry['Local']
            if ($entry.Kind -eq 'private') { $raw = [string]$entry.Entry['Path'] }
            try { $local = ConvertTo-MirrorPath $raw } catch { continue }
            if ($local -match '^[A-Za-z]:\\' -and -not $roots.Contains($local)) { $roots.Add($local) }
        }
    }
    @{ enabled = $enabled; roots = [string[]]$roots.ToArray(); config = [IO.Path]::GetFullPath($Ctx.ConfigPath) }
}

function Invoke-GuiActionWatchChanged {
    # The app saw files change under a watched folder. Phase 'mark' (at the first change) queues the folder, so Home
    # shows Changes waiting at once; phase 'sync' (once the changes went quiet) also starts a sync of that folder.
    # While a sync holds the lock it answers busy and changes nothing: the app keeps the folder and asks again, so
    # what a sync writes itself is never marked as a change.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $path = Get-GuiPathArg $Ctx
    $phase = [string](Get-GuiArg $Ctx 'phase' 'mark')
    if ($phase -notin @('mark', 'sync')) { throw (New-GuiException 'bad-request' 'Unknown watch phase.') }
    $cfg = $Ctx.Config
    if ([string]$cfg.Layout -cne 'tree') { return @{ done = $false; reason = 'layout' } }
    $target = Resolve-TargetRegion -Config $cfg -Path $path
    if ($target.Refusal) { return @{ done = $false; reason = 'not-synced' } }
    if (-not (Get-GuiExistingTask 'PikPakMirror-Sync').Enabled) { return @{ done = $false; reason = 'paused' } }
    $lock = Enter-MirrorLock -StateDir $cfg.StateDir
    if ($null -eq $lock) { return @{ done = $false; reason = 'busy' } }
    Exit-MirrorLock -Handle $lock
    $budget = $null
    if ($phase -eq 'sync') {
        try { Assert-GuiNotBudgetPaused -Ctx $Ctx -Then 'sync' } catch { $budget = 'limit' }
    }
    $script = Join-Path $Ctx.RepoRoot 'scripts\Invoke-Sync.ps1'
    $line = (Get-HeadlessPowerShellArgument -ScriptPath $script -ConfigPath ([IO.Path]::GetFullPath($Ctx.ConfigPath))) +
        ' -Targets ' + (ConvertTo-ProcessArgument $target.StateKey)
    if (Test-GuiPreview $Ctx) {
        $what = "Would mark '{0}' as changed." -f $target.Name
        if ($phase -eq 'sync' -and -not $budget) { $what = "Would sync '{0}': conhost.exe {1}" -f $target.Name, $line }
        return @{ done = $false; preview = @($what) }
    }
    try {
        $null = Invoke-QueueUpdate -StateDir $cfg.StateDir -Action {
            param($queued)
            Add-TargetWork -Queue $queued -StateKey $target.StateKey -Source pc-change -Now $Ctx.Now
        }
    }
    catch { return @{ done = $false; reason = 'queue' } }
    if ($phase -eq 'mark') { return @{ done = $true; reason = $null } }
    # The change stays queued: the next run after the limit resets carries it.
    if ($budget) { return @{ done = $false; reason = $budget } }
    try { Start-GuiDetached -FilePath 'conhost.exe' -Arguments $line }
    catch { return @{ done = $false; reason = 'start-failed' } }
    @{ done = $true; reason = $null }
}

function Invoke-GuiActionSyncRepair {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    # name = the folder's Name; private = $true for an encrypted folder (its -Resync key is private:<Name>).
    $name = [string](Get-GuiArg $Ctx 'name' '')
    if ([string]::IsNullOrWhiteSpace($name)) { throw (New-GuiException 'bad-request' 'No folder name was given.') }
    $kind = 'pair'
    $priv = Get-GuiArg $Ctx 'private' $false
    if ($priv -is [bool] -and $priv) { $kind = 'private' }
    $folder = @(Get-SyncFolders -Config $Ctx.Config | Where-Object { $_.Kind -eq $kind -and [string]$_.Name -ieq $name }) | Select-Object -First 1
    if ($null -eq $folder) { throw (New-GuiException 'not-found' ("No synced folder is called '{0}'." -f $name)) }
    $tree = @(Get-TreeEntries -Config $Ctx.Config | Where-Object { $_.Kind -eq $kind -and [string]$_.Entry['Name'] -ieq [string]$folder.Name }) | Select-Object -First 1
    if ([bool]$folder.Stopped) {
        # Stopped by an enclosing folder (not by its own flag): name the top-most stopped one.
        $anc = $null
        if ($null -ne $tree -and -not [bool]$tree.Entry['Stopped']) {
            for ($n = $tree.Parent; $null -ne $n; $n = $n.Parent) { if ([bool]$n.Entry['Stopped']) { $anc = $n } }
        }
        if ($null -ne $anc) { throw (New-GuiException 'refused' ("'{0}' is inside {1}, which is stopped. Start {1} first." -f $folder.Name, $anc.Local)) }
        throw (New-GuiException 'refused' ("'{0}' is stopped. Start sync first." -f $folder.Name))
    }
    Assert-GuiNotSyncing $Ctx
    Assert-GuiNotBudgetPaused -Ctx $Ctx -Then 'repair'
    # A folder nested in one of the same kind is synced by that one's region (there is no state of its own to
    # resync): the region root is repaired.
    $resyncKey = [string]$folder.StateKey
    $partOf = $null
    if ($null -ne $tree) {
        $regionRoot = Get-TreeRegionRoot -TreeEntry $tree
        if ($null -eq $regionRoot) { throw (New-GuiException 'refused' ("'{0}' is stopped. Start sync first." -f $folder.Name)) }
        $resyncKey = Get-GuiTreeStateKey -TreeEntry $regionRoot
        if ($resyncKey -cne (Get-GuiTreeStateKey -TreeEntry $tree)) { $partOf = [string]$regionRoot.Entry['Name'] }
    }
    $script = Join-Path $Ctx.RepoRoot 'scripts\Invoke-Sync.ps1'
    $cfgFull = [IO.Path]::GetFullPath($Ctx.ConfigPath)
    $line = (Get-HeadlessPowerShellArgument -ScriptPath $script -ConfigPath $cfgFull) + ' -Resync ' + (ConvertTo-ProcessArgument $resyncKey)
    if (Test-GuiPreview $Ctx) {
        $what = "Would repair '{0}'" -f $folder.Name
        if ($null -ne $partOf) { $what = "Would repair '{0}' (synced as part of '{1}')" -f $folder.Name, $partOf }
        return @{ started = $false; preview = @(("{0}: conhost.exe {1}" -f $what, $line)) }
    }
    Start-GuiDetached -FilePath 'conhost.exe' -Arguments $line
    @{ started = $true }
}

# ----- Encrypted folders in PikPak (Settings): list, download, delete --------------------------------

function Get-GuiRemotePrivateNames {
    # The folders directly in <PrivateRemote>: (never _holding). A failure to list is remote-failed.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $x = Invoke-GuiRclone -RcloneArgs @('lsf', ([string]$Ctx.Config.PrivateRemote + ':'), '--dirs-only')
    if ($x.ExitCode -ne 0) {
        Write-GuiLog $Ctx.Config ('Listing the encrypted folders in PikPak failed (exit {0}): {1}' -f $x.ExitCode, (@($x.Errors) -join ' '))
        throw (New-GuiException 'remote-failed' "Your encrypted folders in PikPak couldn't be listed. Try again.")
    }
    @(@($x.Output) | ForEach-Object { ([string]$_).TrimEnd('/') } | Where-Object { Test-EncryptedFolderName $_ })
}

function Assert-GuiTreeLayout {
    # The Settings list, download, delete and reconnect of encrypted folders look in the PikPak tree; before the
    # one-time reorganisation (the box on Home) the folders still sit in the old layout, so they are refused.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    if ([string]$Ctx.Config['Layout'] -cne 'tree') {
        throw (New-GuiException 'refused' 'Your PikPak folders still have the old layout. Reorganise them first (the box on Home), then try again.')
    }
}

function Test-GuiSameRawPath {
    # $true when two places below the mirror root are the same, ignoring case over the whole path (PikPak may spell
    # the drive 'd' where the config has 'D'). Used to guard a purge: a false "same" only refuses, a false "not the
    # same" would delete a folder that is in use.
    param([string]$A, [string]$B)
    $A.Equals($B, [StringComparison]::OrdinalIgnoreCase)
}

function Format-GuiEncryptedPlace {
    # A found folder's place as the app shows it: 'PC-Mirror/D/Parent/<encrypted: Locked>'. -Parts: the drive (or
    # '_unconnected') first, then each segment, decrypted where it decrypts; -Flags: one char per segment after the
    # first, '1' = that segment is decrypted. Goes to the app only, never to a log.
    param([Parameter(Mandatory)][string]$MirrorRoot, [Parameter(Mandatory)][string[]]$Parts, [AllowEmptyString()][string]$Flags = '')
    $segs = New-Object System.Collections.Generic.List[string]
    $segs.Add($MirrorRoot)
    for ($i = 0; $i -lt $Parts.Count; $i++) {
        if ($i -ge 1 -and $i -le $Flags.Length -and $Flags.Substring($i - 1, 1) -ceq '1') { $segs.Add(('<encrypted: {0}>' -f $Parts[$i])) }
        else { $segs.Add([string]$Parts[$i]) }
    }
    $segs.ToArray() -join '/'
}

function Get-GuiConfiguredRawPlaces {
    # Where each configured encrypted folder (every configured folder with -AllKinds) sits in PikPak, as
    # @(@{ Folder = <Get-SyncFolders item>; Raw = <Get-RawTreePath> }), emitted unrolled (wrap in @()). The encrypted
    # names are fetched in one call first. A failed lookup is remote-failed and the log never holds a decrypted name
    # (a crypt-names-failed message names the folder, so only a message without a name is kept).
    # -SkipStopped leaves out every (effectively) stopped folder (only a purge of a stopped folder passes it).
    # The engine's Get-ConfiguredRawPlaces does the work; this keeps the app's refusal and log line.
    param([Parameter(Mandatory)][hashtable]$Ctx, [string]$Log, [switch]$AllKinds, [switch]$SkipStopped,
        [string]$FailedMessage = "Your encrypted folders in PikPak couldn't be listed. Try again.")
    $cfg = $Ctx.Config
    $kindArg = @{}
    if (-not $AllKinds) { $kindArg['Kind'] = 'private' }
    $places = $null
    try { $places = @(Get-ConfiguredRawPlaces -Config $cfg -LogFile $Log -SkipStopped:$SkipStopped @kindArg) }
    catch { Write-GuiPlacesFailed -Config $cfg -ErrorRecord $_ -FailedMessage $FailedMessage }
    $places
}

function Write-GuiPlacesFailed {
    # Internal: a failed lookup of the configured places in PikPak: logs it (only a crypt-names-failed message without
    # a name is kept) and throws remote-failed with -FailedMessage.
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)]$ErrorRecord, [Parameter(Mandatory)][string]$FailedMessage)
    $detail = ''
    if ([string]$ErrorRecord.Exception.Message -match '^crypt-names-failed: rclone cryptdecode exited with code \d+$') { $detail = ' (' + $ErrorRecord.Exception.Message + ')' }
    Write-GuiLog $Config ('Working out where your encrypted folders belong in PikPak failed' + $detail + '.')
    throw (New-GuiException 'remote-failed' $FailedMessage)
}

function Get-GuiRemoteEncryptedRows {
    # The encrypted folders in the PikPak tree, each with the configured folder it is connected to:
    # @(@{ Found = <Find-RemoteEncryptedFolders item>; Connected = <Get-SyncFolders item or $null> }), emitted unrolled
    # (wrap in @()). Connected: the configured encrypted folder whose place (Get-RawTreePath) is the found place, else
    # the one whose Id is the one in the folder's marker. The encrypted names of the configured folders are fetched in
    # one call first. A failed search or name lookup is remote-failed; the log never holds a decrypted name (a
    # crypt-names-failed message names the folder, so only a message without a name is kept).
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $cfg = $Ctx.Config
    $failed = "Your encrypted folders in PikPak couldn't be listed. Try again."
    $log = Get-GuiMigrationLogFile -Ctx $Ctx -Label 'encrypted-search'

    $places = @(Get-GuiConfiguredRawPlaces -Ctx $Ctx -Log $log)

    $found = $null
    try { $found = @(Find-RemoteEncryptedFolders -Config $cfg -LogFile $log) }
    catch {
        Write-GuiLog $cfg ('Searching for encrypted folders in PikPak failed: ' + $_.Exception.Message)
        throw (New-GuiException 'remote-failed' $failed)
    }

    foreach ($item in $found) {
        $connected = $null
        foreach ($p in $places) { if (Test-GuiSameRawPath ([string]$p.Raw) ([string]$item.RawPath)) { $connected = $p.Folder; break } }
        if ($null -eq $connected -and -not [string]::IsNullOrEmpty([string]$item.Id)) { $connected = Find-GuiFolderById -Config $cfg -Id ([string]$item.Id) }
        @{ Found = $item; Connected = $connected }
    }
}

function Get-GuiRemoteEncryptedRow {
    # The row of Get-GuiRemoteEncryptedRows whose found place is exactly $RawPath, from a fresh search. A bad raw
    # path is bad-request; one the search no longer finds is not-found (the app's list is out of date).
    param([Parameter(Mandatory)][hashtable]$Ctx, [string]$RawPath)
    if (-not (Test-RemoteRawPath -RawPath $RawPath)) {
        throw (New-GuiException 'bad-request' "That isn't an encrypted folder in PikPak.")
    }
    $row = @(Get-GuiRemoteEncryptedRows -Ctx $Ctx | Where-Object { [string]$_.Found.RawPath -ceq $RawPath }) | Select-Object -First 1
    if ($null -eq $row) {
        throw (New-GuiException 'not-found' 'That encrypted folder is no longer in PikPak. Press Show again.')
    }
    $row
}

function Invoke-GuiActionPrivateRemoteList {
    # The encrypted folders in PikPak, at their places in the tree, and the configured folder each is connected to
    # (stopped: that folder is stopped, on its own or through a folder above it). Changes nothing. The decrypted names go to the app only.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    Assert-GuiPrivateRemote -Ctx $Ctx
    Assert-GuiTreeLayout -Ctx $Ctx
    $cfg = $Ctx.Config
    $mirrorRoot = [string]$cfg['MirrorRoot']
    $folders = New-Object System.Collections.Generic.List[object]
    foreach ($row in @(Get-GuiRemoteEncryptedRows -Ctx $Ctx)) {
        $f = $row.Found
        $bytes = $null
        $sz = Invoke-GuiRclone -RcloneArgs @('size', (Join-RemotePath ([string]$cfg['Remote']) @($mirrorRoot, [string]$f.RawPath)), '--json')
        if ($sz.ExitCode -eq 0) {
            try { $bytes = [long]((@($sz.Output) -join "`n" | ConvertFrom-Json -ErrorAction Stop).bytes) } catch { $bytes = $null }
        }
        $conn = $null; $paused = $false; $stopped = $false
        if ($null -ne $row.Connected) { $conn = [string]$row.Connected.Local; $paused = [bool]$row.Connected.Paused; $stopped = [bool]$row.Connected.Stopped }
        $label = [string]$f.Leaf
        if (-not [string]::IsNullOrEmpty([string]$f.Label)) { $label = [string]$f.Label }
        $folders.Add(@{
                name        = [string]$f.Leaf
                label       = $label
                rawPath     = [string]$f.RawPath
                place       = (Format-GuiEncryptedPlace -MirrorRoot $mirrorRoot -Parts ([string[]]$f.Parts) -Flags ([string]$f.Flags))
                pikpak      = ($mirrorRoot + '/' + [string]$f.RawPath)
                bytes       = $bytes
                id          = $f.Id
                connectedTo = $conn
                paused      = $paused
                stopped     = $stopped
                unconnected = [bool]$f.Unconnected
            })
    }
    @{ folders = $folders.ToArray() }
}

function Invoke-GuiActionPrivatePikpakNames {
    # Where each encrypted folder Name (a config entry's Name, matched exactly) sits in PikPak, for the app's tooltip
    # and "Copy PikPak folder name": <MirrorRoot>/<its tree path, encrypted segments scrambled>. `rclone cryptdecode
    # --reverse` works the scrambled names out from the key on this PC without contacting PikPak. A name with no
    # entry, or an entry with no place (a drive root), is left out; on the old layout nothing is answered (the folders
    # are not in the tree yet). Nothing is stored, and the log never holds a real name.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $cfg = $Ctx.Config
    $names = @(@(Get-GuiArg $Ctx 'names' @()) | ForEach-Object { [string]$_ } | Select-Object -Unique)
    if ($names.Count -eq 0 -or [string]$cfg['Layout'] -cne 'tree') { return @{ folders = @() } }
    $places = @(Get-GuiConfiguredRawPlaces -Ctx $Ctx -FailedMessage "The PikPak names of your encrypted folders couldn't be worked out.")
    $mirrorRoot = [string]$cfg['MirrorRoot']
    $folders = New-Object System.Collections.Generic.List[object]
    foreach ($n in $names) {
        $p = @($places | Where-Object { [string]$_.Folder.Name -ceq $n -and [string]::IsNullOrEmpty([string]$_.Folder.PlaceError) -and -not [string]::IsNullOrEmpty([string]$_.Raw) }) | Select-Object -First 1
        if ($null -eq $p) { continue }
        $folders.Add(@{ name = $n; pikpak = ($mirrorRoot + '/' + [string]$p.Raw) })
    }
    @{ folders = $folders.ToArray() }
}

function Assert-GuiNothingSyncedInside {
    # Before a purge of the folder at $RawPath: refuses when a folder that is configured on this PC lives inside it.
    # The engine's Find-ConfiguredInsideRawPlace does the check, rclone run through Invoke-GuiRclone: one recursive
    # listing of <Remote>:<MirrorRoot>/<RawPath> finds every plain ID file (.pikpak-sync.json) and every encrypted top
    # marker (under its encrypted name) below the folder; a marker belongs to a configured folder when the place it
    # sits at is that folder's place (ignoring case), or when its Id is the Id of a configured folder; a configured
    # folder whose place is inside the folder is refused even without a marker (never synced yet). A listing or a read
    # that fails refuses too: "nothing inside" must never be a guess.
    # The message names the label of the folder being deleted only; logs name raw places only.
    # -LogLabel: the label of the rclone log file of the check (a reconnect checks the same way before its move).
    # -AllowStopped: a stopped configured folder (own flag or a folder above it) neither matches a place nor an Id, so
    # a purge of a stopped folder is not held up by stopped folders inside it; a folder that is not stopped still counts.
    param([Parameter(Mandatory)][hashtable]$Ctx, [Parameter(Mandatory)][string]$RawPath, [Parameter(Mandatory)][string]$Label,
        [string]$LogLabel = 'delete-encrypted-check', [switch]$AllowStopped, [object[]]$ProtectedPlaces)
    $cfg = $Ctx.Config
    $refused = "'{0}' holds a folder that is still synced on this PC; stop that folder first." -f $Label
    $unchecked = "The encrypted folder couldn't be checked in PikPak. Try again."
    $log = Get-GuiMigrationLogFile -Ctx $Ctx -Label $LogLabel
    $runner = { param([string[]]$A) Invoke-GuiRclone -RcloneArgs $A }
    $found = $null
    $scope = @{}
    if ($PSBoundParameters.ContainsKey('ProtectedPlaces')) {
        $scope.ProtectedPlaces = $ProtectedPlaces
        $refused = 'This PikPak location contains a copy belonging to another configured folder.'
        $unchecked = 'The folder could not be checked in PikPak. Try again.'
    }
    try { $found = Find-ConfiguredInsideRawPlace -Config $cfg -RawPath $RawPath -LogFile $log -AllowStopped:$AllowStopped -Runner $runner @scope }
    catch {
        $ex = $_.Exception
        if ([string]$ex.Data['Stage'] -eq 'places') {
            Write-GuiPlacesFailed -Config $cfg -ErrorRecord $_ -FailedMessage "Your encrypted folders in PikPak couldn't be listed. Try again."
        }
        if ([string]$ex.Message -like 'remote-check-failed:*') {
            Write-GuiLog $cfg ([string]$ex.Data['Detail'])
            throw (New-GuiException 'remote-failed' $unchecked)
        }
        throw
    }
    if ($found.Inside) { throw (New-GuiException 'refused' $refused) }
}

function Invoke-GuiActionPrivateDownload {
    # Starts a download of one encrypted folder of PikPak (found by its raw path) into a new or empty folder,
    # detached (like repair).
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $raw = [string](Get-GuiArg $Ctx 'rawPath' '')
    if (-not (Test-RemoteRawPath -RawPath $raw)) { throw (New-GuiException 'bad-request' "That isn't an encrypted folder in PikPak.") }
    $target = Get-GuiPathArg $Ctx 'path'
    if (Test-Path -LiteralPath $target -PathType Leaf) {
        throw (New-GuiException 'refused' ('{0} is a file. Choose a folder that is empty or does not exist yet.' -f $target))
    }
    if ((Test-Path -LiteralPath $target -PathType Container) -and @(Get-ChildItem -LiteralPath $target -Force -ErrorAction SilentlyContinue | Select-Object -First 1).Count -gt 0) {
        throw (New-GuiException 'refused' ('{0} is not empty. Choose a folder that is empty or does not exist yet.' -f $target))
    }
    $inside = Get-DownloadTargetProblem -Config $Ctx.Config -Target $target
    if ($null -ne $inside) { throw (New-GuiException 'refused' $inside) }
    Assert-GuiPrivateRemote -Ctx $Ctx
    Assert-GuiTreeLayout -Ctx $Ctx
    $null = Get-GuiRemoteEncryptedRow -Ctx $Ctx -RawPath $raw
    $pikpak = [string]$Ctx.Config['MirrorRoot'] + '/' + $raw
    $script = Join-Path $Ctx.RepoRoot 'scripts\Copy-EncryptedFolder.ps1'
    $cfgFull = [IO.Path]::GetFullPath($Ctx.ConfigPath)
    $line = (Get-HeadlessPowerShellArgument -ScriptPath $script -ConfigPath $cfgFull) + ' -RawPath ' + (ConvertTo-ProcessArgument $raw) + ' -Target ' + (ConvertTo-ProcessArgument $target)
    if (Test-GuiPreview $Ctx) { return @{ started = $false; preview = @(("Would download the encrypted folder at {0} to {1}: conhost.exe {2}" -f $pikpak, $target, $line)) } }
    Write-GuiLog $Ctx.Config ('Downloading the encrypted folder at {0} to {1}' -f $pikpak, $target)
    Start-GuiDetached -FilePath 'conhost.exe' -Arguments $line
    @{ started = $true }
}

function Invoke-GuiActionPrivateDeleteRemote {
    # Deletes the scrambled folder of one encrypted folder in PikPak (found by its raw path; it goes to PikPak's
    # trash) through the plain remote, for a folder no syncing folder uses: a folder connected to a stopped entry may be
    # deleted (stopped folders inside it too); one that is not stopped, and any not-stopped folder inside, may not.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $raw = [string](Get-GuiArg $Ctx 'rawPath' '')
    if (-not (Test-RemoteRawPath -RawPath $raw)) { throw (New-GuiException 'bad-request' "That isn't an encrypted folder in PikPak.") }
    Assert-GuiPrivateRemote -Ctx $Ctx
    Assert-GuiTreeLayout -Ctx $Ctx
    Assert-GuiNotSyncing $Ctx
    $row = Get-GuiRemoteEncryptedRow -Ctx $Ctx -RawPath $raw
    $label = [string]$row.Found.Leaf
    if (-not [string]::IsNullOrEmpty([string]$row.Found.Label)) { $label = [string]$row.Found.Label }
    if ($null -ne $row.Connected -and -not [bool]$row.Connected.Stopped) {
        throw (New-GuiException 'refused' ("'{0}' is synced from {1}. Use Stop sync on its row on Home first." -f $label, $row.Connected.Local))
    }
    $target = Join-RemotePath ([string]$Ctx.Config['Remote']) @([string]$Ctx.Config['MirrorRoot'], $raw)
    if (Test-GuiPreview $Ctx) {
        return @{ deleted = $false; preview = @(("Would delete the encrypted folder at {0} in PikPak. It goes to PikPak's trash." -f $target)) }
    }
    Assert-GuiNothingSyncedInside -Ctx $Ctx -RawPath $raw -Label $label -AllowStopped
    $log = New-RunLogFile -Context @{ StateDir = $Ctx.Config.StateDir; Now = $Ctx.Now; LogCounter = 0 } -Label 'delete-encrypted'
    $purge = [string[]](New-PurgeArgs -Target $target -LogFile $log)
    Write-GuiLog $Ctx.Config ('Deleting {0} in PikPak (rclone purge, log {1})' -f $target, $log)
    $p = Invoke-GuiActivityPurge -Ctx $Ctx -Arguments $purge -Name ([string]$row.Found.Label) -Private $true
    Write-GuiLog $Ctx.Config ('Delete of {0} ended with exit {1}' -f $target, $p.ExitCode)
    if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3) {
        throw (New-GuiException 'remote-failed' "The encrypted folder couldn't be deleted in PikPak. Try again.")
    }
    @{ deleted = $true }
}

function Invoke-GuiActionPrivateReconnect {
    # Connects one encrypted folder of PikPak (found by its raw path) to a PC folder. When the place of that PC folder
    # in the tree differs from where the folder sits, it is moved there server-side first (checked like a migration
    # move: never onto a place that exists, sizes compared before and after), then the entry is saved by folders.add.
    # Every refusal of the add comes before anything moves (a dry run of it). Logs name raw places only.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    Assert-GuiTreeLayout -Ctx $Ctx
    $p = Get-GuiPathArg $Ctx 'path'
    Assert-GuiPrivateRemote -Ctx $Ctx
    $isPreview = Test-GuiPreview $Ctx
    if (-not $isPreview) { Assert-GuiNotSyncing $Ctx }
    $rawPath = [string](Get-GuiArg $Ctx 'rawPath' '')
    $row = Get-GuiRemoteEncryptedRow -Ctx $Ctx -RawPath $rawPath
    $found = $row.Found
    $label = [string]$found.Leaf
    if (-not [string]::IsNullOrEmpty([string]$found.Label)) { $label = [string]$found.Label }
    if ($null -ne $row.Connected) {
        throw (New-GuiException 'refused' ("'{0}' is already connected to {1}." -f $label, $row.Connected.Local))
    }
    $addArgs = @{ path = $p; encrypted = $true; name = $label }
    if (-not [string]::IsNullOrEmpty([string]$found.Id)) { $addArgs['id'] = [string]$found.Id }

    # The add's refusals (today's, unchanged) throw here, before anything moves.
    $dryCtx = $Ctx.Clone()
    $dryCtx.Args = $addArgs.Clone()
    $dryCtx.Preview = $true
    $dry = Invoke-GuiActionFoldersAdd -Ctx $dryCtx

    # Where the folder belongs once it is connected to $p.
    $cfg = $Ctx.Config
    $mirrorRoot = [string]$cfg['MirrorRoot']
    $remote = [string]$cfg['Remote']
    $probe = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    if ([string]::IsNullOrWhiteSpace([string]$probe['PrivateRemote'])) { $probe['PrivateRemote'] = [string]$cfg['PrivateRemote'] }
    $entry = @{ Path = $p; Name = $label }
    if ($addArgs.ContainsKey('id')) { $entry['Id'] = $addArgs['id'] }
    $probe['PrivatePaths'] = @(@($probe['PrivatePaths']) | Where-Object { $_ }) + @($entry)
    $newRaw = $null
    try { $newRaw = [string](Get-RawTreePath -Config $probe -Path $p) }
    catch {
        # A crypt-names-failed message may name the folder: only one without a name is kept.
        $detail = ''
        if ([string]$_.Exception.Message -match '^crypt-names-failed: rclone cryptdecode exited with code \d+$') { $detail = ' (' + $_.Exception.Message + ')' }
        Write-GuiLog $cfg ('Working out the new place in PikPak of the encrypted folder at {0}/{1} failed{2}.' -f $mirrorRoot, $rawPath, $detail)
        throw (New-GuiException 'remote-failed' "The folder's place in PikPak couldn't be worked out, so it wasn't reconnected. Try again.")
    }
    $oldShown = $mirrorRoot + '/' + $rawPath
    $newShown = $mirrorRoot + '/' + $newRaw

    $moved = $false
    if (-not (Test-GuiSameRawPath $newRaw $rawPath)) {
        $from = Join-RemotePath $remote @($mirrorRoot, $rawPath)
        $to = Join-RemotePath $remote @($mirrorRoot, $newRaw)
        $log = Get-GuiMigrationLogFile -Ctx $Ctx -Label 'reconnect-encrypted'
        $taken = $false
        try { $taken = Test-MigrationPlace -Place $to -LogFile $log }
        catch {
            Write-GuiLog $cfg ('Checking {0} in PikPak before a reconnect failed: {1}' -f $to, $_.Exception.Message)
            throw (New-GuiException 'remote-failed' "PikPak couldn't be checked, so the folder wasn't reconnected. Try again.")
        }
        if ($taken) {
            throw (New-GuiException 'refused' ('PikPak already has a folder where this folder would go ({0}). Nothing was changed.' -f $newShown))
        }
        if ($isPreview) {
            $out = $dry
            $out['preview'] = @(@($out['preview']) | Where-Object { $null -ne $_ }) + @(('Would move the encrypted folder in PikPak from {0} to {1} (server-side; nothing is uploaded).' -f $oldShown, $newShown))
            $out['moved'] = $false
            $out['pikpak'] = $newShown
            return $out
        }
        # Never move the live data of a folder that is configured on this PC (as a delete checks before its purge).
        Assert-GuiNothingSyncedInside -Ctx $Ctx -RawPath $rawPath -Label $label -LogLabel 'reconnect-encrypted-check'
        Write-GuiLog $cfg ('Reconnecting: moving {0} to {1} in PikPak (log {2})' -f $from, $to, $log)
        $message = $null
        try {
            $message = Invoke-MigrationVerifiedMove -Name ('encrypted folder ' + $oldShown) -Key 'reconnect' -From $from -To $to `
                -FromMeasure $from -ToMeasure $to -Migration @{ Measured = @{} } -SaveState { } -LogFile $log
        }
        catch { $message = [string]$_.Exception.Message }
        if ($null -ne $message) {
            Write-GuiLog $cfg ('Reconnect move failed: ' + $message)
            # Moved but not verified: the folder is at its new place now, and the owner should look at it there.
            if ($message -like '* was moved but its size does not match *') {
                $message = $message + (' The folder now sits at {0} in PikPak; check it there before you try again.' -f $newShown)
            }
            throw (New-GuiException 'remote-failed' ("The folder couldn't be moved to its place in PikPak, so it wasn't reconnected: {0}" -f $message))
        }
        Write-GuiLog $cfg ('Reconnect: moved {0} to {1} in PikPak' -f $from, $to)
        $moved = $true
    }
    elseif ($isPreview) {
        $dry['moved'] = $false
        $dry['pikpak'] = $newShown
        return $dry
    }

    $addCtx = $Ctx.Clone()
    $addCtx.Args = $addArgs.Clone()
    try { $out = Invoke-GuiActionFoldersAdd -Ctx $addCtx }
    catch {
        $code = Get-GuiErrorCode $_.Exception
        if (-not $moved) { throw }
        # The move is done and stays done: a second Reconnect to the same PC folder finds it in place, no move.
        if ($null -eq $code) {
            # An unexpected error: logged like Invoke-GuiRequest does, and still told that the folder was moved.
            $where = ''
            if ($_.InvocationInfo) { $where = ' at ' + $_.InvocationInfo.PositionMessage.Replace("`r", ' ').Replace("`n", ' ') }
            Write-GuiLog $cfg ('Reconnect: the folder was moved to {0} in PikPak, but the entry was not saved: {1}{2}' -f $to, $_.Exception.Message, $where)
            throw (New-GuiException 'internal' ('Something went wrong in PikPak Sync. Details are in the log. The folder was already moved in PikPak to {0}; Reconnect again to finish.' -f $newShown))
        }
        Write-GuiLog $cfg ('Reconnect: the folder was moved to {0} in PikPak, but the entry was not saved ({1}).' -f $to, $code)
        throw (New-GuiException $code ('{0} The folder was already moved in PikPak to {1}; Reconnect again to finish.' -f (Get-GuiErrorMessage $_.Exception), $newShown))
    }
    if ($addCtx.ContainsKey('Warning') -and $addCtx.Warning) { $Ctx.Warning = $addCtx.Warning }
    $out['moved'] = $moved
    $out['pikpak'] = $newShown
    $out
}

function Get-GuiSchedule {
    param([Parameter(Mandatory)][hashtable]$Ctx, [hashtable]$Config)
    if ($null -eq $Config) { $Config = $Ctx.Config }
    $t = Get-GuiTaskInfo -TaskName 'PikPakMirror-Sync'
    $time = '20:00'; $logon = $true
    if ($Config.ContainsKey('SyncTime') -and -not [string]::IsNullOrWhiteSpace([string]$Config['SyncTime'])) { $time = [string]$Config['SyncTime'] }
    if ($Config.ContainsKey('SyncAtLogon') -and $null -ne $Config['SyncAtLogon']) { $logon = [bool]$Config['SyncAtLogon'] }
    @{ paused = -not ([bool]$t.Exists -and [bool]$t.Enabled); syncTime = $time; syncAtLogon = $logon; intervalMinutes = (Get-SyncIntervalMinutes -Config $Config); nextRun = $t.NextRun }
}

function Invoke-GuiActionScheduleGet {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    Get-GuiSchedule -Ctx $Ctx
}

function Invoke-GuiActionScheduleSet {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $preview = @()
    $isPreview = Test-GuiPreview $Ctx
    $raw = Get-RawMirrorConfig -Path $Ctx.ConfigPath
    $changed = $false
    $time = Get-GuiArg $Ctx 'syncTime'
    if ($null -ne $time -and [string]$time -ne [string]$raw['SyncTime']) { $raw['SyncTime'] = [string]$time; $changed = $true }
    $logon = Get-GuiArg $Ctx 'syncAtLogon'
    if ($null -ne $logon) {
        if ($logon -isnot [bool]) { throw (New-GuiException 'bad-request' 'syncAtLogon must be true or false.') }
        if (-not $raw.ContainsKey('SyncAtLogon') -or $raw['SyncAtLogon'] -ne $logon) { $raw['SyncAtLogon'] = $logon; $changed = $true }
    }
    $interval = Get-GuiArg $Ctx 'intervalMinutes'
    if ($null -ne $interval) {
        if (-not (Test-SyncIntervalMinutes $interval)) { throw (New-GuiException 'bad-request' 'intervalMinutes must be 0, 15, 30, 60, 180 or 360.') }
        if ((Get-SyncIntervalMinutes -Config $raw) -ne [int]$interval -or -not $raw.ContainsKey('SyncIntervalMinutes')) { $raw['SyncIntervalMinutes'] = [int]$interval; $changed = $true }
    }
    $effective = $Ctx.Config
    if ($changed) {
        Save-GuiConfig -Ctx $Ctx -Config $raw
        if ($isPreview) { $effective = (Test-GuiConfigCandidate -Config $raw -NextTo $Ctx.ConfigPath).Config }
        else { $effective = Get-MirrorConfig -Path $Ctx.ConfigPath }
        $cfgFull = [IO.Path]::GetFullPath($Ctx.ConfigPath)
        $step = Register-MirrorTasks -Config $effective -ConfigPath $cfgFull -RepoRoot $Ctx.RepoRoot -Kind Sync -WhatIf:$isPreview
        if ($isPreview) { $preview += ('Would save the sync schedule ({0}) to {1}' -f $(if ((Get-SyncIntervalMinutes -Config $effective) -eq 0) { 'once a day' } else { 'every ' + (Get-SyncIntervalMinutes -Config $effective) + ' minutes' }), $Ctx.ConfigPath); $preview += [string]$step.Message }
    }
    $paused = Get-GuiArg $Ctx 'paused'
    if ($null -ne $paused) {
        $null = Get-GuiExistingTask 'PikPakMirror-Sync'
        if ($isPreview) {
            if ([bool]$paused) { $preview += 'Would pause syncing (disable PikPakMirror-Sync).' } else { $preview += 'Would turn syncing back on (enable PikPakMirror-Sync).' }
        }
        else {
            Set-GuiTaskEnabled -TaskName 'PikPakMirror-Sync' -Enabled (-not [bool]$paused)
            if ((Get-GuiTaskInfo -TaskName 'PikPakMirror-Watch').Exists) {
                Set-GuiTaskEnabled -TaskName 'PikPakMirror-Watch' -Enabled (-not [bool]$paused)
            }
        }
    }
    $res = Get-GuiSchedule -Ctx $Ctx -Config $effective
    if ($isPreview) { $res['preview'] = $preview }
    $res
}

# ===== Actions: deleted files ==============================================================

# Said on the deleted-files screen when the config has an encrypted folder: those files are not listed.
$script:HoldingTrashNote = "Files deleted on this PC from an encrypted folder aren't listed here: they are in PikPak's trash, under scrambled names. Restore them from the trash in the PikPak app; the next sync brings them back to this PC."

function Invoke-GuiActionHoldingList {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $cfg = $Ctx.Config
    $entries = New-Object System.Collections.Generic.List[object]
    $lh = [string]$cfg.LocalHolding
    if ($lh -and (Test-Path -LiteralPath $lh -PathType Container)) {
        $base = $lh.TrimEnd('\').Length + 1
        foreach ($f in @(Get-ChildItem -LiteralPath $lh -Recurse -File -Force -ErrorAction SilentlyContinue)) {
            $entries.Add(@{ Path = $f.FullName.Substring($base).Replace('\', '/'); IsDir = $false; Size = [long]$f.Length })
        }
    }
    $items = @(ConvertTo-HoldingItems -Config $cfg -Source pc -Entries $entries.ToArray())

    $cloud = @()
    if (-not (Test-RcloneInstalled)) {
        $Ctx.Warning = "rclone isn't installed, so deleted files in PikPak can't be listed."
    }
    else {
        $root = ([string]$cfg.Remote) + ':' + ([string]$cfg.HoldingRoot)
        $r = Invoke-GuiRclone -RcloneArgs @('lsjson', '-R', '--files-only', $root)
        if ($r.ExitCode -eq 0) {
            $json = (@($r.Output) -join "`n")
            if (-not [string]::IsNullOrWhiteSpace($json)) { $cloud = @(ConvertTo-HoldingItems -Config $cfg -Source cloud -Entries @($json | ConvertFrom-Json)) }
        }
        elseif ($r.ExitCode -ne 3) {
            Write-GuiLog $cfg ('Listing {0} failed (exit {1}): {2}' -f $root, $r.ExitCode, (@($r.Errors) -join ' '))
            $Ctx.Warning = "Couldn't list the deleted files in PikPak; only the ones on this PC are shown."
        }
    }
    # Encrypted folders: a file deleted on the PC goes to PikPak's trash (under its scrambled name), not to a dated
    # folder, so the list cannot show it; the screen says so (the envelope's quiet note), after any other warning.
    if (@($cfg['PrivatePaths'] | Where-Object { $_ }).Count -gt 0) {
        $note = ([string]$Ctx['Warning'] + ' ' + $script:HoldingTrashNote).Trim()
        $Ctx.Warning = $note
    }
    $all = @($items) + @($cloud)
    , @($all | Sort-Object -Property @{ Expression = { $_.Date }; Descending = $true }, @{ Expression = { $_.Name }; Descending = $false })
}

function Copy-GuiCreateNew {
    # Copies to a free name, never overwriting: create-new semantics, one retry with the next free name.
    param([Parameter(Mandatory)][scriptblock]$Copy, [Parameter(Mandatory)][string]$RestoreTo)
    $exists = { param($x) Test-Path -LiteralPath $x }
    $dst = Get-RestoreTarget -Path $RestoreTo -Exists $exists
    $parent = Split-Path -Path $dst -Parent
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    try { & $Copy $dst }
    catch {
        # Most likely the name was taken in the meantime: once more with the next free name.
        $dst = Get-RestoreTarget -Path $RestoreTo -Exists $exists
        & $Copy $dst
    }
    $dst
}

function Invoke-GuiActionHoldingRestore {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $cfg = $Ctx.Config
    $item = Get-GuiArg $Ctx 'item'
    if ($item -isnot [hashtable]) { throw (New-GuiException 'bad-request' 'No file was given to restore.') }
    $source = [string]$item['Source']
    if ($source -ne 'pc' -and $source -ne 'cloud') { throw (New-GuiException 'bad-request' "That file can't be restored.") }
    # A missing Private counts as false. Files deleted from an encrypted folder are in PikPak's trash, never in a
    # dated folder, so only a pc item can be an encrypted folder's.
    $isPriv = $false
    if ($item.ContainsKey('Private') -and $null -ne $item['Private'] -and [bool]$item['Private']) { $isPriv = $true }
    if ($isPriv -and $source -eq 'cloud') { throw (New-GuiException 'bad-request' "That file can't be restored.") }
    # Re-derive every path from the config; the item only names date, folder and relative path.
    $rel = ([string]$item['RelPath']).Replace('\', '/')
    if ($source -eq 'pc' -and $isPriv) { $entryPath = '{0}/_private/{1}/{2}' -f $item['Date'], $item['Pair'], $rel }
    else { $entryPath = '{0}/{1}/{2}' -f $item['Date'], $item['Pair'], $rel }
    $entry = @{ Path = $entryPath; IsDir = $false; Size = $item['Size'] }
    $it = @(ConvertTo-HoldingItems -Config $cfg -Source $source -Entries @($entry)) | Select-Object -First 1
    # The canonical item must agree with what the caller claimed (a pair can never pass as an encrypted folder or back).
    if ($null -eq $it -or [bool]$it.Private -ne $isPriv) { throw (New-GuiException 'bad-request' "That file can't be restored.") }

    if ($source -eq 'pc') {
        if (-not (Test-Path -LiteralPath $it.HoldingPath -PathType Leaf)) { throw (New-GuiException 'not-found' ("{0} is no longer in the deleted files." -f $it.Name)) }
        if (Test-GuiPreview $Ctx) {
            return @{ restoredTo = $null; preview = @(('Would copy {0} back to {1}.' -f $it.HoldingPath, (Get-RestoreTarget -Path $it.RestoreTo -Exists { param($x) Test-Path -LiteralPath $x }))) }
        }
        $src = $it.HoldingPath
        $dst = Copy-GuiCreateNew -RestoreTo $it.RestoreTo -Copy { param($d) [IO.File]::Copy($src, $d, $false) }
        return @{ restoredTo = $dst }
    }

    $remote = ([string]$cfg.Remote) + ':' + $it.HoldingPath
    if (Test-GuiPreview $Ctx) {
        return @{ restoredTo = $null; preview = @(('Would download {0} to {1}.' -f $remote, (Get-RestoreTarget -Path $it.RestoreTo -Exists { param($x) Test-Path -LiteralPath $x }))) }
    }
    if (-not (Test-RcloneInstalled)) { throw (New-GuiException 'rclone-missing' (Get-GuiAccountErrorMessage 'rclone-missing')) }
    # Download next to the target under a temporary name, then move it into place without overwriting.
    $tmp = Join-Path (Split-Path -Path $it.RestoreTo -Parent) ('.pikpak-restore-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
    $r = Invoke-GuiRclone -RcloneArgs @('copyto', $remote, $tmp)
    if ($r.ExitCode -ne 0) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Write-GuiLog $cfg ('Restore of {0} failed (exit {1}): {2}' -f $remote, $r.ExitCode, (@($r.Errors) -join ' '))
        throw (New-GuiException 'network' ("Couldn't download {0} from PikPak. Check your internet connection and try again." -f $it.Name))
    }
    try { $dst = Copy-GuiCreateNew -RestoreTo $it.RestoreTo -Copy { param($d) [IO.File]::Move($tmp, $d) } }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    @{ restoredTo = $dst }
}

# ===== Actions: recovery key ========================================================================

function Invoke-GuiActionKeyShow {
    # Reveals the private remote's key from the rclone config. The result goes to the app only.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    if (-not (Test-RcloneInstalled)) { throw (New-GuiException 'rclone-missing' (Get-GuiAccountErrorMessage 'rclone-missing')) }
    $entry = Get-GuiRemoteEntry (Get-GuiRcloneConfigDump) ([string]$Ctx.Config.PrivateRemote)
    if ($null -eq $entry -or $null -eq $entry.PSObject.Properties['password'] -or [string]::IsNullOrEmpty([string]$entry.password)) {
        throw (New-GuiException 'not-found' 'There is no recovery key on this PC: encrypted folders are not set up.')
    }
    $reveal = {
        param([string]$Obscured)
        $r = Invoke-GuiRclone -RcloneArgs @('reveal', $Obscured)
        if ($r.ExitCode -ne 0) { throw (New-GuiException 'internal' "The recovery key couldn't be read from the rclone settings.") }
        (@($r.Output) -join '').Trim()
    }
    $pw = & $reveal ([string]$entry.password)
    $salt = ''
    if ($null -ne $entry.PSObject.Properties['password2'] -and -not [string]::IsNullOrEmpty([string]$entry.password2)) { $salt = & $reveal ([string]$entry.password2) }
    if ([string]::IsNullOrEmpty($salt)) { return @{ kind = 'single'; key = ($pw -replace '(.{5})(?=.)', '$1 ') } }
    @{ kind = 'pair'; password = $pw; salt = $salt }
}

# ===== Actions: first-time setup ====================================================================

function Invoke-GuiActionSetupNewkey {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    @{ key = (New-RecoveryKey) }
}

function Invoke-GuiActionSetupSignin {
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $email = ([string](Get-GuiArg $Ctx 'email' '')).Trim()
    $pw = [string](Get-GuiArg $Ctx 'password' '')
    $Ctx.Args['password'] = $null
    if ([string]::IsNullOrEmpty($email) -or [string]::IsNullOrEmpty($pw)) { throw (New-GuiException 'bad-request' 'Type your PikPak email and password.') }
    $remote = 'pikpak'
    if (Test-GuiPreview $Ctx) {
        $lines = @()
        if (-not (Test-RcloneInstalled)) { $lines += [string](Install-MirrorRclone -WhatIf).Message }
        $lines += ("Would create the rclone remote '{0}' for {1} and check it with rclone about." -f $remote, $email)
        $pw = $null
        return @{ email = $email; totalBytes = [long]6GB; usedBytes = [long]0; preset = 'free'; preview = $lines }
    }
    try {
        if (-not (Test-RcloneInstalled)) {
            try { $null = Install-MirrorRclone }
            catch { throw (New-GuiException 'rclone-missing' ("rclone couldn't be installed: {0}" -f $_.Exception.Message)) }
        }
        # An unreadable list must never look like "no remote": that would create the remote again.
        if (Test-RemoteListed -Listing (Get-GuiRemoteList) -Name $remote) {
            # Signing in again (signed out, or an earlier setup got this far): store the new password in the
            # real remote behind the name. Same account only: switching accounts is not supported.
            $target = Resolve-GuiRemoteTarget -Dump (Get-GuiRcloneConfigDump) -Remote $remote
            if ($null -eq $target) { throw (New-GuiException 'refused' ("The rclone remote '{0}' couldn't be read. Check it with: rclone config" -f $remote)) }
            if (-not [string]::IsNullOrEmpty($target.User) -and $target.User -ine $email) {
                throw (New-GuiException 'refused' ("This PC is already signed in to PikPak as {0}. Use that account, or remove the rclone remote '{1}' first." -f $target.User, $remote))
            }
            if (-not (Test-NativeArgumentSafe -Value $pw)) { throw (New-GuiException 'bad-request' (Get-UnsafePasswordMessage)) }
            $upArgs = @('config', 'update', $target.Name, 'user', $email, 'pass', $pw, '--obscure', '--non-interactive')
            try { $u = Invoke-RcloneCaptured -RcloneArgs $upArgs }
            finally { $upArgs = $null }
            if ($u.ExitCode -ne 0) {
                # The output may echo the settings; only the exit code is logged.
                Write-GuiLog $Ctx.Config ("rclone config update of remote '{0}' failed (exit {1})" -f $target.Name, $u.ExitCode)
                throw (New-GuiException 'internal' "PikPak Sync couldn't save the new password in rclone's settings. Try again.")
            }
        }
        else {
            try { $null = New-MirrorPikPakRemote -Name $remote -Email $email -Password $pw }
            catch {
                $m = [string]$_.Exception.Message
                if ($m -match "didn't accept") { throw (New-GuiException 'auth' "PikPak didn't accept that email and password.") }
                if ($m -match "Couldn't reach") { throw (New-GuiException 'network' "Couldn't reach PikPak. Check your internet connection and try again.") }
                throw (New-GuiException 'bad-request' $m)
            }
        }
    }
    finally { $pw = $null }
    $acct = Get-GuiAccountBytes -Remote $remote
    if ($acct.Error -eq 'auth') { throw (New-GuiException 'auth' "PikPak didn't accept that email and password.") }
    if ($acct.Error) { throw (New-GuiException ([string]$acct.Error) (Get-GuiAccountErrorMessage ([string]$acct.Error))) }
    Clear-GuiAboutCache $Ctx
    $total = [long]0; if ($null -ne $acct.TotalBytes) { $total = [long]$acct.TotalBytes }
    $used = [long]0; if ($null -ne $acct.UsedBytes) { $used = [long]$acct.UsedBytes }
    @{ email = $email; totalBytes = $total; usedBytes = $used; preset = (Get-BudgetPreset -TotalBytes $total).Name }
}

function New-GuiSetupConfig {
    # A new raw config from the shipped defaults, the chosen folders and the budget preset.
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Folders,
        [Parameter(Mandatory)][hashtable]$Preset,
        [Parameter(Mandatory)][string]$DriveRoot,
        [string]$Holding
    )
    if ([string]::IsNullOrWhiteSpace($Holding)) { $Holding = Join-Path $DriveRoot '.pikpak-holding' }
    $cfg = @{
        Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; HoldingRoot = 'PC-Holding'
        LocalHolding = $Holding; StateDir = '%LOCALAPPDATA%\PikPakMirror'; GlobalFiltersFile = 'filters.txt'
        HoldingDays = 30; MaxDeletePercent = 10; DailyBudgetGB = [int]$Preset.DailyBudgetGB; MonthlyBudgetGB = [int]$Preset.MonthlyBudgetGB
        QuotaWarnPercent = 90; StaleRunDays = 3; LogKeepDays = 60; BwLimit = '18:00,2M:off 23:00,off'
        SyncTime = '20:00'; SyncIntervalMinutes = 60; SyncAtLogon = $true
        PrivatePaths = @(); Pairs = @()
        # A new install starts on the folder-tree layout (a folder's PikPak place follows its path, so New-MirrorPair
        # below derives each Remote). Only a restore of an old-layout backup drops this again (New-GuiRestoreSetupConfig).
        Layout = 'tree'
    }
    $privTaken = @{ '_holding' = $true }
    foreach ($f in $Folders) {
        if ($f.Private) {
            $leaf = Split-Path -Path $f.Path -Leaf
            if ([string]::IsNullOrEmpty($leaf) -or $leaf -match '[\\/:*?"<>|]') { $leaf = $f.Path.Substring(0, 1).ToUpperInvariant() }
            $name = $leaf; $n = 2
            while ($privTaken.ContainsKey($name.ToLowerInvariant())) { $name = '{0} ({1})' -f $leaf, $n; $n++ }
            $privTaken[$name.ToLowerInvariant()] = $true
            $cfg['PrivatePaths'] = @($cfg['PrivatePaths']) + @(@{ Path = $f.Path; Name = $name })
        }
        else {
            $cfg['Pairs'] = @($cfg['Pairs']) + @(New-MirrorPair -Path $f.Path -Config $cfg)
        }
    }
    $cfg
}

function Invoke-GuiActionSetupFinish {
    # Runs the install from the setup screens. Every step that can fail on PikPak's side (rclone there,
    # account reachable, PC-Private empty, crypt remote created) runs BEFORE the config is written, so a
    # failure there leaves the PC as it was. A failing step stops the rest; the steps so far are reported.
    # When the config already exists, a real run is refused unless args.resume = true: then the config
    # write is skipped and the remaining idempotent steps (tasks, local folders, private
    # confirmation) run again with the existing config. Under preview every step runs with -WhatIf
    # and nothing is written or registered. args.restore (instead of folders) restores the folders and
    # settings of an earlier install (GuiBackup.ps1): no new key, the backup's filter rules, the missing folders
    # created where their drive exists (step 'Restored folders', also run on a resume), one backup push. The result
    # then has restored = @{ count; saved; driveMissing; pausedForKey; problems } for the screen to report.
    param([Parameter(Mandatory)][hashtable]$Ctx)
    $isPreview = Test-GuiPreview $Ctx
    $resume = $false
    if (-not $isPreview -and (Test-Path -LiteralPath $Ctx.ConfigPath)) {
        if ((Get-GuiArg $Ctx 'resume' $false) -ne $true) {
            throw (New-GuiException 'refused' 'PikPak Sync is already set up on this PC. If the setup stopped part-way, try again to finish the remaining steps.')
        }
        $resume = $true
    }
    $key = $null
    $cfgFull = [IO.Path]::GetFullPath($Ctx.ConfigPath)
    $steps = New-Object System.Collections.Generic.List[object]
    $preview = New-Object System.Collections.Generic.List[string]
    $state = @{ Config = $null; Failed = $false; Preset = $null; Raw = $null; Restored = $null }
    $savedText = ''
    $run = {
        param([string]$Name, [scriptblock]$Body)
        if ($state.Failed) { return }
        try {
            $res = & $Body
            $msg = ''; $done = -not $isPreview
            if ($res -is [string]) { $msg = $res }
            elseif ($null -ne $res) { $msg = [string]$res.Message; if (-not $isPreview) { $done = ([bool]$res.Done -or [bool]$res.Skipped) } }
            $steps.Add(@{ name = $Name; done = $done; message = $msg })
            if ($isPreview) { $preview.Add($msg) }
        }
        catch {
            $state.Failed = $true
            $steps.Add(@{ name = $Name; done = $false; message = (Remove-GuiSecretText (Get-GuiErrorMessage $_.Exception) @($key)) })
            Write-GuiLog $state.Config (Remove-GuiSecretText ('Setup step {0} failed: {1}' -f $Name, $_.Exception.Message) @($key))
        }
    }
    # Creates the folders of the config that are missing, on drives that exist (a restore onto a new PC or a wiped
    # disk). Idempotent, so it also runs on a resume. The summary for the result is left in $state.Restored.
    $restoredStep = {
        & $run 'Restored folders' {
            $made = New-GuiRestoredFolders -Config $state.Config -WhatIf:$isPreview
            $state.Restored = New-GuiRestoredSummary -Config $state.Config -Result $made -Saved $savedText
            $made
        }
    }
    # The idempotent part of the install: safe to run again on a resume.
    $installSteps = {
        & $run 'Scheduled syncing' { Register-MirrorTasks -Config $state.Config -ConfigPath $cfgFull -RepoRoot $Ctx.RepoRoot -EnableSchedule -WhatIf:$isPreview }
        & $run 'Local folders' { New-MirrorLocalFolders -Config $state.Config -WhatIf:$isPreview }
        & $run 'Encrypted folders confirmed' {
            if ($isPreview) { return 'Would record that you confirmed the encrypted folders.' }
            if (-not (Save-PrivateConfirmation -Config $state.Config)) { throw 'a sync is running; confirm the encrypted folders in Settings later.' }
            'Encrypted folders confirmed'
        }
    }

    if ($resume) {
        $Ctx.Args['recoveryKey'] = $null
        try { $state.Config = Get-MirrorConfig -Path $cfgFull }
        catch { throw (New-GuiException 'config-invalid' ("Your settings file couldn't be read: {0}" -f $_.Exception.Message)) }
        # Retry resends args.restore: only the date of the backup is read from it (the folders are already in the config).
        $again = Get-GuiArg $Ctx 'restore' $null
        if ($again -is [hashtable] -and $null -ne $again['saved']) { $savedText = [string]$again['saved'] }
        & $restoredStep
        & $installSteps
        $out = @{ steps = $steps.ToArray(); complete = (-not $state.Failed) }
        if ($null -ne $state.Restored) { $out['restored'] = $state.Restored }
        return $out
    }

    $restore = Get-GuiRestoreArg -Ctx $Ctx
    if ($null -ne $restore) { $savedText = [string]$restore.saved }
    $folders = @()
    foreach ($f in @(Get-GuiArg $Ctx 'folders' @())) {
        if ($f -isnot [hashtable]) { throw (New-GuiException 'bad-request' 'The folder list is not valid.') }
        $p = Get-GuiPathArg -Ctx @{ Args = $f } -Name 'path'
        $folders += [pscustomobject]@{ Path = $p; Private = [bool]$f['private'] }
    }
    if ($folders.Count -eq 0 -and $null -eq $restore) { throw (New-GuiException 'bad-request' 'Choose at least one folder to sync.') }
    $anyPrivate = (@($folders | Where-Object { $_.Private }).Count -gt 0)
    if ($anyPrivate) {
        $key = ConvertTo-RecoveryKey -Text ([string](Get-GuiArg $Ctx 'recoveryKey' ''))
        if ($null -eq $key) { throw (New-GuiException 'bad-request' 'Encrypted folders need the recovery key from the previous screen.') }
    }
    $Ctx.Args['recoveryKey'] = $null

    try {
        $presetName = [string](Get-GuiArg $Ctx 'preset' '')
        # 1. PikPak reachable (and the budget preset from the account size).
        & $run 'PikPak account' {
            if ($presetName -eq 'premium') { $state.Preset = Get-BudgetPreset -TotalBytes ([long]11GB) }
            elseif ($presetName -eq 'free' -or $isPreview) { $state.Preset = Get-BudgetPreset -TotalBytes ([long]6GB) }
            if ($isPreview) { return 'Would check the PikPak account with rclone about.' }
            if (-not (Test-RcloneInstalled)) { throw (Get-GuiAccountErrorMessage 'rclone-missing') }
            $acct = Get-GuiAccountBytes -Remote 'pikpak'
            if ($acct.Error) {
                Write-GuiLog $Ctx.Config ('Setup account check failed: ' + $acct.Detail)
                throw (Get-GuiAccountErrorMessage ([string]$acct.Error))
            }
            if ($null -eq $state.Preset) {
                $total = [long]6GB
                if ($null -ne $acct.TotalBytes) { $total = [long]$acct.TotalBytes }
                $state.Preset = Get-BudgetPreset -TotalBytes $total
            }
            ('PikPak account checked ({0} plan budgets)' -f $state.Preset.Name)
        }
        # 2. The new settings validate (nothing written yet).
        & $run 'Settings check' {
            if ($null -ne $restore) {
                $raw = New-GuiRestoreSetupConfig -Restore $restore -Preset $state.Preset -DriveRoot (Get-GuiBestDrive) `
                    -Holding ([string](Get-GuiArg $Ctx 'holding' ''))
            }
            else {
                $raw = New-GuiSetupConfig -Folders $folders -Preset $state.Preset -DriveRoot (Get-GuiBestDrive) `
                    -Holding ([string](Get-GuiArg $Ctx 'holding' ''))
            }
            $check = Test-GuiConfigCandidate -Config $raw -NextTo $cfgFull
            if (@($check.Errors).Count -gt 0) { throw (@($check.Errors) -join ' ') }
            $state.Raw = $raw
            $state.Config = $check.Config
            $names = @(@($raw.Pairs) | ForEach-Object { $_.Name }) + @(@($raw.PrivatePaths) | ForEach-Object { $_.Name + ' (encrypted)' })
            ('Settings checked; syncing: {0}' -f ($names -join ', '))
        }
        # 3. The private key: never replaces an existing one; New-MirrorPrivateRemote refuses when
        #    PC-Private already holds data.
        if ($anyPrivate) {
            & $run 'Recovery key' {
                if (-not $isPreview) {
                    if (Test-RemoteListed -Listing (Get-GuiRemoteList) -Name 'private') {
                        throw "This PC already has a recovery key (rclone remote 'private'); it was not replaced and nothing was saved."
                    }
                }
                New-MirrorPrivateRemote -Name 'private' -BaseRemote 'pikpak' -Password $key -Mode New -WhatIf:$isPreview
            }
        }
        if ($null -ne $restore -and @($restore.privatePaths).Count -gt 0) {
            & $run 'Recovery key' { Confirm-GuiRestoreKey -WhatIf:$isPreview }
        }
        # 4. The backup's filter rules: a local file only, written BEFORE the config so a failure here leaves
        #    no config (a Retry would take the resume path, skip this step and let the next sync upload a
        #    backup without the owner's rules). $state.Config already names GlobalFiltersFile from the check.
        if ($null -ne $restore) { & $run 'Filters' { Save-GuiRestoreFilters -Config $state.Config -Text $restore.globalFilters -WhatIf:$isPreview } }
        # 5. Only now the config file.
        & $run 'Settings' {
            if ($isPreview) { return ('Would write {0}' -f $cfgFull) }
            $dir = Split-Path -Path $cfgFull -Parent
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            $errs = @(Save-MirrorConfig -Path $cfgFull -Config $state.Raw)
            if ($errs.Count -gt 0) { throw ($errs -join ' ') }
            $state.Config = Get-MirrorConfig -Path $cfgFull
            ('Settings saved to {0}' -f $cfgFull)
        }
        # 6. The folders of the restored list that are missing are created (only where their drive exists).
        if ($null -ne $restore) { & $restoredStep }
        & $installSteps
        if ($null -ne $restore) {
            & $run 'Folder list backup' { Invoke-GuiRestoreBackupPush -ConfigPath $cfgFull -Config $state.Config -Now $Ctx.Now -WhatIf:$isPreview }
        }
    }
    finally { $key = $null }
    $res = @{ steps = $steps.ToArray(); complete = (-not $state.Failed) -and (-not $isPreview) }
    if ($null -ne $state.Restored) { $res['restored'] = $state.Restored }
    if ($isPreview) { $res['preview'] = $preview.ToArray() }
    $res
}
