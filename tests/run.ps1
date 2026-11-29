param([string]$Filter)
$ErrorActionPreference = 'Stop'
$savedLocal = $env:LOCALAPPDATA
$tempParent = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName
$isoRoot = Join-Path $tempParent ('pikpak-tests-' + [guid]::NewGuid().ToString('N'))
$scratchCreated = $false
$code = 1
try {
    $null = New-Item -ItemType Directory -Path $isoRoot
    $scratchCreated = $true
    $localAppData = Join-Path $isoRoot 'Local'
    $null = New-Item -ItemType Directory -Path $localAppData
    $env:LOCALAPPDATA = $localAppData
    Import-Module Pester -RequiredVersion 5.7.1
    $params = @{ Path = $PSScriptRoot; Output = 'Detailed'; PassThru = $true }
    if ($Filter) { $params.FullNameFilter = "*$Filter*" }
    $result = Invoke-Pester @params
    if ($result.FailedCount -eq 0 -and $result.Result -ne 'Failed') { $code = 0 }
}
finally {
    $env:LOCALAPPDATA = $savedLocal
    if ($scratchCreated) {
        try {
            if (Test-Path -LiteralPath $isoRoot -ErrorAction Stop) {
                $scratch = Get-Item -LiteralPath $isoRoot -Force -ErrorAction Stop
                $separators = [char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
                if (-not $scratch.PSIsContainer -or
                    -not [string]::Equals($scratch.Parent.FullName.TrimEnd($separators), $tempParent.TrimEnd($separators), [StringComparison]::OrdinalIgnoreCase) -or
                    ($scratch.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw 'The scratch path is no longer a directory directly under the test temp parent.'
                }
                Remove-Item -LiteralPath $scratch.FullName -Recurse -Force -ErrorAction Stop
            }
        }
        catch { Write-Warning "Test scratch not removed: $isoRoot ($($_.Exception.Message))" }
    }
}
exit $code
