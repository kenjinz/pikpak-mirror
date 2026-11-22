# rclone filter rule generation. Windows PowerShell 5.1 compatible. Requires Config.ps1 (ConvertTo-PrefixKey).

function ConvertTo-RcloneFilterPath {
    # Relative Windows path -> rclone filter path: forward slashes, leading '/', glob metacharacters escaped.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RelativePath)

    $p = $RelativePath.Replace('\', '/').Trim('/')
    $p = [regex]::Replace($p, '([\[\]{}*?])', '\$1')
    '/' + $p
}

function New-RegionFilterRules {
    # The rclone filter rules of a sync region (a Get-SyncRegions item): a '- <path>/**' exclude for each entry
    # nested in it that another region (or nobody) syncs, FIRST (rclone applies the first matching rule, so no
    # global '+' rule can re-include it), then the global rules (blank lines and '#' comments skipped). An
    # exclude is its PC path (PcRel); when it has an EncLeaf (an encrypted folder inside a plain region) the
    # same folder under its encrypted name on the PikPak side is excluded too: '- <parent of PcRel>/<EncLeaf>/**'.
    # Never a partial rule set: throws 'crypt-names-failed: ...' when the region has a CryptError, or when a plain
    # region excludes an encrypted entry (Encrypted) for which no EncLeaf is known (a missing rule would let
    # the encrypted folder sync readable, or its encrypted copy come down). -ExcludesOnly: the exclude rules alone,
    # without the global rules. Emitted unrolled; callers wrap in @().
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Region,
        [Parameter(Mandatory)][string]$GlobalRulesPath,
        [switch]$ExcludesOnly
    )

    if (-not [string]::IsNullOrEmpty([string]$Region['CryptError'])) { throw [string]$Region['CryptError'] }
    $rules = New-Object System.Collections.Generic.List[string]
    foreach ($x in @($Region['Excludes']) | Where-Object { $_ }) {
        $rel = [string]$x.PcRel
        if ($Region['Kind'] -eq 'pair' -and [bool]$x.Encrypted -and [string]::IsNullOrEmpty([string]$x.EncLeaf)) {
            throw ("crypt-names-failed: no encrypted name for '{0}'" -f $rel)
        }
        $rules.Add('- ' + (ConvertTo-RcloneFilterPath -RelativePath $rel) + '/**')
        if (-not [string]::IsNullOrEmpty([string]$x.EncLeaf)) {
            $cut = $rel.LastIndexOf('\')
            $parent = ''
            if ($cut -ge 0) { $parent = $rel.Substring(0, $cut) + '\' }
            $rules.Add('- ' + (ConvertTo-RcloneFilterPath -RelativePath ($parent + [string]$x.EncLeaf)) + '/**')
        }
    }
    if (-not $ExcludesOnly) { foreach ($t in @(Get-GlobalFilterRules -GlobalRulesPath $GlobalRulesPath)) { $rules.Add($t) } }
    $rules.ToArray()
}

function Get-GlobalFilterRules {
    # The global rules file without blank lines and '#' comments, each line trimmed. Emitted unrolled.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$GlobalRulesPath)
    foreach ($line in [IO.File]::ReadAllLines($GlobalRulesPath)) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        $t
    }
}

function Get-TextHash {
    # SHA256 (lowercase hex) of the lines joined with LF, UTF-8 encoded.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Lines)

    $bytes = [Text.Encoding]::UTF8.GetBytes(($Lines -join "`n"))
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($bytes) } finally { $sha.Dispose() }
    (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}
