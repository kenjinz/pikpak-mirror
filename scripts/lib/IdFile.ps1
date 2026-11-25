# Per-directory ID file: a small hidden file (.pikpak-id) in every mirrored directory, so a moved folder can be recognised.
# Body is exactly {"id":"<GUID>","kind":"pair|private","set":true|false}: no paths, no spaces.

$script:DirectoryIdFileName = '.pikpak-id'

function Get-DirectoryIdFileName { $script:DirectoryIdFileName }

function ConvertFrom-DirectoryIdText {
    # @{ Id; Kind; Set } from the text of an ID file, or $null when it is empty, not JSON, or its id is not a GUID.
    # Id is lower-cased (IDs are compared ordinally everywhere). Kind is 'pair' or 'private' exactly, else $null.
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    try { $j = $Text | ConvertFrom-Json -ErrorAction Stop }
    catch { return $null }
    if ($null -eq $j) { return $null }
    $idProp = $j.PSObject.Properties['id']
    if ($null -eq $idProp -or $null -eq $idProp.Value) { return $null }
    $id = [string]$idProp.Value
    if (-not (Test-FolderId $id)) { return $null }
    $kind = $null
    $kindProp = $j.PSObject.Properties['kind']
    # Only the two kinds there are; anything else reads as unknown (callers treat a $null Kind as unknown).
    if ($null -ne $kindProp -and $kindProp.Value -is [string] -and ($kindProp.Value -ceq 'pair' -or $kindProp.Value -ceq 'private')) {
        $kind = [string]$kindProp.Value
    }
    $set = $false
    $setProp = $j.PSObject.Properties['set']
    if ($null -ne $setProp -and $setProp.Value -is [bool]) { $set = [bool]$setProp.Value }
    @{ Id = $id.ToLowerInvariant(); Kind = $kind; Set = $set }
}

function Read-DirectoryId {
    # @{ Id; Kind; Set }, or $null when the file is missing, unreadable, not JSON, or its id is not a GUID.
    param([Parameter(Mandatory)][string]$Path)
    $file = Join-Path $Path $script:DirectoryIdFileName
    try {
        if (-not [IO.File]::Exists($file)) { return $null }
        $text = [IO.File]::ReadAllText($file, (New-Object Text.UTF8Encoding $false))
    }
    catch { return $null }
    ConvertFrom-DirectoryIdText -Text $text
}

function Write-DirectoryId {
    # $true when it wrote; $false when the file already held exactly this body (only Hidden is re-set). The ID is
    # written lower-cased.
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('pair', 'private')][string]$Kind,
        [Parameter(Mandatory)][bool]$Set
    )
    if (-not (Test-FolderId $Id)) { throw ("'{0}' is not a valid ID." -f $Id) }
    $Id = $Id.ToLowerInvariant()
    $setText = 'false'
    if ($Set) { $setText = 'true' }
    # Built as a string: ConvertTo-Json spaces differently in Windows PowerShell 5.1.
    $text = '{"id":"' + $Id + '","kind":"' + $Kind + '","set":' + $setText + '}'
    $file = Join-Path $Path $script:DirectoryIdFileName
    $enc = New-Object Text.UTF8Encoding $false

    if ([IO.File]::Exists($file)) {
        $current = $null
        try { $current = [IO.File]::ReadAllText($file, $enc) } catch { $current = $null }
        if ($current -ceq $text) {
            [IO.File]::SetAttributes($file, ([IO.File]::GetAttributes($file) -bor [IO.FileAttributes]::Hidden))
            return $false
        }
    }

    # Written to <file>.tmp first, then moved over the ID file: a crash never leaves a half-written one.
    $tmp = $file + '.tmp'
    try {
        if ([IO.File]::Exists($tmp)) { [IO.File]::SetAttributes($tmp, [IO.FileAttributes]::Normal); [IO.File]::Delete($tmp) }
        [IO.File]::WriteAllText($tmp, $text, $enc)
        if ([IO.File]::Exists($file)) {
            [IO.File]::SetAttributes($file, [IO.FileAttributes]::Normal)
            [IO.File]::Replace($tmp, $file, [NullString]::Value)
        }
        else { [IO.File]::Move($tmp, $file) }
    }
    finally {
        if ([IO.File]::Exists($tmp)) { try { [IO.File]::Delete($tmp) } catch { } }
    }
    [IO.File]::SetAttributes($file, [IO.FileAttributes]::Hidden)
    $true
}
