# Dot-source this file to load all library functions:  . "$PSScriptRoot\lib\_load.ps1"
# Later tasks append their lib files to the list below.
$__libDir = $PSScriptRoot
foreach ($__name in @('Config.ps1', 'Filters.ps1', 'RcloneArgs.ps1', 'Tree.ps1', 'IdFile.ps1', 'Reconcile.ps1', 'Migration.ps1','State.ps1', 'Runtime.ps1', 'Marker.ps1', 'MarkerRecovery.ps1', 'RunStatus.ps1', 'Activity.ps1', 'Collisions.ps1', 'Run.ps1', 'Targeted.ps1', 'Inventory.ps1', 'Watch.ps1', 'Convert.ps1', 'Status.ps1', 'Setup.ps1', 'InstallSteps.ps1', 'ConfigWriter.ps1', 'Backup.ps1', 'Gui.ps1', 'GuiActions.ps1', 'GuiBackup.ps1')) {
    $__file = Join-Path $__libDir $__name
    if (Test-Path -LiteralPath $__file) { . $__file }
}
Remove-Variable -Name __libDir, __name, __file -ErrorAction SilentlyContinue -WhatIf:$false
