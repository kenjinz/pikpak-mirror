# Keep both versions before a guarded bisync resync. Every path comes from the region's own filtered listing.

function Get-GuardedResyncListing {
    param([string]$Path, [hashtable]$Folder, [string]$FilterFile, [switch]$AllowMissing)
    $records = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
    $args1 = @('lsjson', $Path, '-R', '--filter-from', $FilterFile, '--ignore-case') +
        @(Get-RegionExcludeIfPresentArgs -Folder $Folder)
    $result = Invoke-RcloneOutput -Arguments $args1
    $json = (@($result.Output) -join "`n").Trim()
    if ($AllowMissing -and $result.ExitCode -eq 3 -and $json -match '^(?:\[\s*\]?)?$') {
        # Recursive lsjson can emit only "[" when the root is gone. Confirm the exact remote root
        # without recursion or region filters before treating it as empty.
        $root = Invoke-RcloneOutput -Arguments @('lsf', $Path, '--max-depth', '1')
        if ($root.ExitCode -eq 3 -and [string]::IsNullOrWhiteSpace((@($root.Output) -join "`n"))) {
            return , $records
        }
    }
    if ($null -eq $result -or $result.ExitCode -ne 0) { throw 'A folder listing failed.' }
    if ($json -match '^\[\s*\]$') { return , $records }
    if ($json -notmatch '(?s)^\[.*\]$') { throw 'A folder listing was incomplete.' }
    # Preserve RFC3339 nanoseconds and enumerate individual records on Windows PowerShell 5.1.
    Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
    $reader = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $reader.MaxJsonLength = [int]::MaxValue
    $items = $reader.DeserializeObject($json)
    foreach ($item in $items) {
        $name = [string]$item.Path
        if (-not $name -or $name -match '(^|/)\.{1,2}(/|$)|(^|/)[^/]*[. ](/|$)|(^/|/$|//)|[\\:<>|"*?\x00-\x1f]' -or
            $item.IsDir -isnot [bool] -or $records.ContainsKey($name)) {
            throw 'A folder listing contains an ambiguous path.'
        }
        $records.Add($name, $item)
    }
    return , $records
}

function Get-GuardedResyncModTime {
    param($Value)
    if ($Value -isnot [string] -or $Value -notmatch '^(?<date>\d{4}-\d{2}-\d{2}T\d\d:\d\d:\d\d)(?:\.(?<subsecond>\d{1,9}))?(?<zone>Z|[+-]\d\d:\d\d)$') {
        throw 'A file modification time could not be compared.'
    }
    $fraction = [int](([string]$Matches['subsecond']).PadRight(9, '0'))
    $stamp = [datetimeoffset]::MinValue
    if (-not [datetimeoffset]::TryParse(($Matches['date'] + $Matches['zone']), [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$stamp) -or $stamp.Year -le 1) {
        throw 'A file modification time could not be compared.'
    }
    ([decimal]$stamp.UtcDateTime.Ticks * 100) + $fraction
}

function Get-GuardedResyncWindow {
    param([hashtable]$Folder)
    # rclone v1.75.2 fs.GetModifyWindow uses the largest filesystem precision or configured duration.
    # ModTimeNotSupported (100 years) takes precedence and disables the modtime comparison entirely.
    $noModTime = [long]3153600000000000000
    $largest = [long]0
    foreach ($path in @($Folder.Local, $Folder.RemotePath)) {
        $result = Invoke-RcloneOutput -Arguments @('backend', 'features', $path)
        if ($null -eq $result -or $result.ExitCode -ne 0) { throw 'A backend modification time precision could not be read.' }
        $features = (@($result.Output) -join "`n") | ConvertFrom-Json -ErrorAction Stop
        $precision = $features.Precision
        if (($precision -isnot [long] -and $precision -isnot [int]) -or $precision -lt 1) {
            throw 'A backend modification time precision could not be read.'
        }
        if ($precision -eq $noModTime) { return @{ HasModTime = $false } }
        $largest = [Math]::Max($largest, [long]$precision)
    }

    $configured = [string]$env:RCLONE_MODIFY_WINDOW
    if (-not $configured) { $configured = '1ns' }
    $configured = $configured.Replace([char]0xb5, [char]'u').Replace([char]0x3bc, [char]'u')
    $units = @{ ns = 1; us = 1000; ms = 1000000; s = 1000000000; m = 60000000000; h = 3600000000000 }
    $nanoseconds = [decimal]0
    if ($configured -ne '0') {
        $parts = [regex]::Matches($configured, '\G((?:\d+(?:\.\d*)?|\.\d+))(ns|us|ms|s|m|h)')
        if ($parts.Count -eq 0 -or $parts[$parts.Count - 1].Index + $parts[$parts.Count - 1].Length -ne $configured.Length) {
            throw 'The modification time window could not be compared.'
        }
        foreach ($part in $parts) {
            $value = [decimal]::Parse($part.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
            $nanoseconds += [decimal]::Truncate($value * $units[$part.Groups[2].Value])
        }
    }
    if ($nanoseconds -gt [long]::MaxValue) { throw 'The modification time window could not be compared.' }
    if ($nanoseconds -eq $noModTime) { return @{ HasModTime = $false } }
    @{ HasModTime = $true; Nanoseconds = [Math]::Max($largest, [long]$nanoseconds) }
}

function Invoke-GuardedResync {
    param([hashtable]$Folder, [string]$FilterFile, [datetime]$Now)
    try {
        $left = Get-GuardedResyncListing -Path $Folder.Local -Folder $Folder -FilterFile $FilterFile
        $right = Get-GuardedResyncListing -Path $Folder.RemotePath -Folder $Folder -FilterFile $FilterFile -AllowMissing
        $reserved = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $conflicts = New-Object System.Collections.Generic.List[string]
        $ignored = @('RCLONE_TEST', (Get-DirectoryIdFileName), '.pikpak-encrypted.json', '.pikpak-sync.json')
        $window = $null
        $files = 0
        foreach ($name in @($left.Keys) + @($right.Keys)) {
            if (-not $reserved.Add($name)) { continue }
            $a = $null; $b = $null
            if ($left.ContainsKey($name)) { $a = $left[$name] }
            if ($right.ContainsKey($name)) { $b = $right[$name] }
            if ($null -ne $a -and $null -ne $b -and ($a.IsDir -ne $b.IsDir -or [string]$a.Path -cne [string]$b.Path)) {
                throw 'Files and folders have ambiguous names on the two sides.'
            }
            if (($null -ne $a -and $a.IsDir) -or ($null -ne $b -and $b.IsDir) -or $ignored -contains ($name -split '/')[-1]) { continue }
            $files++
            if ($null -eq $a -or $null -eq $b) { continue }
            if (($a.Size -isnot [long] -and $a.Size -isnot [int]) -or ($b.Size -isnot [long] -and $b.Size -isnot [int]) -or
                $a.Size -lt 0 -or $b.Size -lt 0) { throw 'A file size could not be compared.' }
            $different = $a.Size -ne $b.Size
            if (-not $different) {
                if ($null -eq $window) { $window = Get-GuardedResyncWindow -Folder $Folder }
                if ($window.HasModTime) {
                    $different = [Math]::Abs((Get-GuardedResyncModTime $a.ModTime) - (Get-GuardedResyncModTime $b.ModTime)) -ge $window.Nanoseconds
                }
            }
            if ($different) { $conflicts.Add($name) }
        }
        # A small folder can safely keep a few copies even though each one represents a large percentage.
        $overProportion = $conflicts.Count * 10 -gt $files -and ($files -ge 10 -or $conflicts.Count -gt 3)
        if ($conflicts.Count -gt 50 -or $overProportion) { throw 'Too many files differ between the two sides.' }

        $renames = [ordered]@{}
        $stamp = $Now.ToString('yyyy-MM-dd HHmm', [Globalization.CultureInfo]::InvariantCulture)
        foreach ($name in ($conflicts | Sort-Object)) {
            $extension = [IO.Path]::GetExtension($name)
            if ($extension -ceq ($name -split '/')[-1]) { $extension = '' }
            $stem = $name.Substring(0, $name.Length - $extension.Length)
            $suffix = " (PikPak $stamp)"
            $candidate = "$stem$suffix$extension"
            for ($n = 2; $reserved.Contains($candidate); $n++) { $candidate = "$stem$suffix $n$extension" }
            $leaf = ($candidate -split '/')[-1]
            if ([Text.Encoding]::UTF8.GetByteCount($leaf) -gt 255 -or
                ($Folder.Kind -eq 'private' -and [Text.Encoding]::UTF8.GetByteCount($leaf) -gt 143)) {
                throw 'A name for a preserved copy would be too long.'
            }
            $local = Join-Path $Folder.Local ($candidate.Replace('/', '\'))
            if ([IO.File]::Exists($local) -or [IO.Directory]::Exists($local)) { throw 'A preserved name is already occupied by an excluded item.' }
            $null = $reserved.Add($candidate)
            $renames[$name] = $candidate
        }
        foreach ($name in $renames.Keys) {
            $from = Join-RemoteChild -Base $Folder.RemotePath -Parts @($name)
            $to = Join-RemoteChild -Base $Folder.RemotePath -Parts @($renames[$name])
            $move = Invoke-RcloneOutput -Arguments @('moveto', $from, $to, '--immutable')
            if ($null -eq $move -or $move.ExitCode -ne 0) { throw 'A PikPak copy could not be renamed.' }
        }
        if ($renames.Count -gt 0) {
            $after = Get-GuardedResyncListing -Path $Folder.RemotePath -Folder $Folder -FilterFile $FilterFile
            foreach ($name in $renames.Keys) {
                $candidate = $renames[$name]
                if ($after.ContainsKey($name) -or -not $after.ContainsKey($candidate) -or $after[$candidate].IsDir -or
                    $after[$candidate].Size -ne $right[$name].Size) {
                    if (-not $after.ContainsKey($name) -and -not $after.ContainsKey($candidate)) {
                        # A custom filter may exclude the chosen name. Try to restore this copy without replacing
                        # anything that appeared at the original name.
                        $from = Join-RemoteChild -Base $Folder.RemotePath -Parts @($candidate)
                        $to = Join-RemoteChild -Base $Folder.RemotePath -Parts @($name)
                        $null = Invoke-RcloneOutput -Arguments @('moveto', $from, $to, '--immutable')
                    }
                    throw 'A renamed copy could not be verified in the sync filter.'
                }
            }
        }
        @{ Ok = $true }
    }
    catch {
        # Keep encrypted and local names out of the issue's reason.
        $message = [string]$_.Exception.Message
        if ($message -notmatch '^(A folder listing (failed|was incomplete|contains an ambiguous path)|A file (modification time|size) could not be compared|A backend modification time precision could not be read|The modification time window could not be compared|Files and folders have ambiguous names on the two sides|Too many files differ between the two sides|A name for a preserved copy would be too long|A preserved name is already occupied by an excluded item|A PikPak copy could not be renamed|A renamed copy could not be verified in the sync filter)\.$') {
            $message = 'The collision check could not finish.'
        }
        @{ Ok = $false; Reason = $message }
    }
}
