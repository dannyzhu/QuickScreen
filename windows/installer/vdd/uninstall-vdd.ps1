# QuickScreen Windows IddCx Virtual Display Driver (VDD) Uninstaller Helper
# Elevated helper invoked during uninstallation or manual driver removal.
#
# Exit codes:
#   0  - Driver removed or not present
#   1  - Failure (missing admin privileges or pnputil error)

[CmdletBinding()]
param(
    [switch]$Silent
)

$ErrorActionPreference = "Stop"

# Capture script directory at top-level script scope.
$script:ScriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($script:ScriptDir) -and (-not [string]::IsNullOrWhiteSpace($PSCommandPath))) {
    $script:ScriptDir = Split-Path -Parent $PSCommandPath
}
if ([string]::IsNullOrWhiteSpace($script:ScriptDir) -and $MyInvocation.MyCommand.Path) {
    $script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}

# Only the instance recorded after successful installation belongs to this copy.
$key = 'HKLM:\Software\QuickScreenVddOwnership'
if (-not (Test-Path -LiteralPath $key)) { exit 0 }
$record = Get-ItemProperty -LiteralPath $key
if ($record.OwnerPath -ne $script:ScriptDir -or -not $record.Instance -or
    $record.Package -notmatch '^oem[0-9]+\.inf$') { exit 0 }

$devices = @(Get-PnpDevice -Class Display -ErrorAction Stop | Where-Object {
    $_.InstanceId -eq $record.Instance -and $_.HardwareID -contains 'Root\MttVDD'
})
if ($devices.Count -ne 1) { exit 0 }
$inf = (Get-PnpDeviceProperty -InstanceId $record.Instance -KeyName 'DEVPKEY_Device_DriverInfPath').Data
if ($inf -ne $record.Package) { exit 0 }
& pnputil.exe /remove-device $record.Instance | Out-Null
if ($LASTEXITCODE -notin @(0, 3010)) { exit 1 }
if ($record.AddedPackage -eq 1) {
    # Windows refuses to delete a package still used by another device.
    & pnputil.exe /delete-driver $record.Package | Out-Null
    if ($LASTEXITCODE -notin @(0, 3010)) { exit 1 }
}
Remove-Item -LiteralPath $key
exit 0
