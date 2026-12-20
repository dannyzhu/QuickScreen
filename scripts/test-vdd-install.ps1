# Run the actual installer decision logic with simulated PnP and no system writes.
$ErrorActionPreference = 'Stop'
$path = Join-Path $PSScriptRoot '../windows/installer/vdd/install-vdd.ps1'
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
if ($parseErrors) { throw $parseErrors[0] }
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -in @('Join-SafePath','Find-DriverInf','Resolve-VddArch','Initialize-VddApi','Get-MttDevices','Select-VddRepairTarget','Get-VddBinding','Get-VddProblem','Repair-VddDevice','Invoke-VddInstallation','Wait-VddReady')) {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}
$script:ScriptDir = Split-Path -Parent $path
Initialize-VddApi  # compile P/Invoke signatures only
foreach ($item in @(@(0xAA64,'arm64'),@(0x8664,'x64'))) {
    $arch = Resolve-VddArch $item[0]
    $inf = Find-DriverInf -Arch $arch
    if (!$inf -or $arch -ne $item[1] -or $inf.Directory.Name -ne $arch) {
        throw "Wrong driver for machine $($item[0])"
    }
    Write-Host "PASS bundled $arch driver selection"
}
function Test-VddInstalled { return $script:ready }
function Write-Log($Message) { }
function Start-Sleep { }
function Get-PnpDevice {
    param([switch]$PresentOnly)
    @($script:devices | Where-Object { !$PresentOnly -or $_.Present })
}
function Get-PnpDeviceProperty {
    param($InstanceId,$KeyName)
    if ($KeyName -ne 'DEVPKEY_Device_DriverInfPath') { throw 'Unexpected property read' }
    $index = if ($InstanceId -eq 'ROOT\DISPLAY\0000') { 0 } else { 1 }
    return [pscustomobject]@{ Data=$script:infs[$index] }
}
function Get-WindowsDriver { }
function Ensure-VddSettingsAndRegistry { }
function Find-NefconExe { return 'mock' }
function Start-Process {
    $script:ops += 'create'
    if ($script:partial) {
        $script:devices += [pscustomobject]@{
            HardwareID=@('ROOT\MTTVDD'); InstanceId='ROOT\DISPLAY\0000'
            Present=$true; ConfigManagerErrorCode=28
        }
        return [pscustomobject]@{ExitCode=1}
    }
    $script:ready = $true
    return [pscustomobject]@{ExitCode=0}
}
function Install-RootDeviceNative { throw 'Duplicate adapter creation' }
function Enable-PnpDevice {
    param($InstanceId,$Confirm)
    if ($InstanceId -ne 'ROOT\DISPLAY\0000') { throw 'Wrong adapter' }
    $script:ops += 'enable'
    $script:ready = $true
}
function Invoke-VddPnpUtil {
    param([string[]]$Arguments)
    $script:ops += $Arguments[0]
    if ($Arguments[0] -eq '/restart-device' -and $Arguments[1] -ne 'ROOT\DISPLAY\0000') { throw 'Wrong adapter' }
    $script:ready = !$script:stuck
    return 0
}
function Get-OwnedVddInstance { return $script:owner }
function Install-ExistingVdd {
    param($InfPath,$Instance)
    if ($Instance -ne 'ROOT\DISPLAY\0000') { throw 'Bound the wrong instance' }
    $script:ops += 'bind-one'
    $script:ready = !$script:stuck
    return 0
}
function Save-VddOwnership { $script:ops += 'record' }
function Test-Case($Label,$Code,$Expected,$Result=0,[switch]$Offline,[int[]]$OtherCodes=@(),[switch]$Owned,[switch]$DuplicateRow,[switch]$Stuck,[switch]$Active,[switch]$NoRepair,[switch]$Partial,[string[]]$DriverInfs=@('oem1.inf','oem1.inf')) {
    $script:infs = $DriverInfs
    $script:partial = $Partial.IsPresent
    $script:ready = $Active.IsPresent
    $script:stuck = $Stuck.IsPresent
    $script:ops = @()
    $script:devices = @([pscustomobject]@{
        HardwareID=@('PCI\VEN_15AD&DEV_0405'); FriendlyName='VMware SVGA 3D'
        InstanceId='PCI\OTHER'; Present=$true; ConfigManagerErrorCode=0
    })
    if ($null -ne $Code) {
        $script:devices += [pscustomobject]@{
            HardwareID=@('ROOT\MTTVDD'); InstanceId='ROOT\DISPLAY\0000'
            Present=!$Offline; ConfigManagerErrorCode=$Code
        }
    }
    $script:owner = if ($Owned) { 'ROOT\DISPLAY\0000' } else { $null }
    if ($DuplicateRow) { $script:devices += $script:devices[-1] }
    $index = 1
    foreach ($other in $OtherCodes) {
        $script:devices += [pscustomobject]@{
            HardwareID=@('ROOT\MTTVDD'); InstanceId=('ROOT\DISPLAY\{0:0000}' -f $index)
            Present=$true; ConfigManagerErrorCode=$other
        }
        $index++
    }
    $rc = 0
    try {
        $testArch = if ($Label -match 'on ARM') { 'arm64' } else { 'x64' }
        $driverFile = Find-DriverInf -Arch $testArch
        $rc = Invoke-VddInstallation -InfFile $driverFile -HostArch $testArch -Repair:(!$NoRepair)
    } catch {
        if ($Result -isnot [string] -or $_.Exception.Message -notmatch $Result) { throw }
        $rc = $Result
    }
    if ($rc -ne $Result -or ($script:ops -join ',') -ne $Expected) {
        throw "$Label expected $Expected ($Result), got $script:ops ($rc)"
    }
    Write-Host "PASS $Label"
}
Test-Case 'fresh install' $null 'create,record'
Test-Case 'installer registered a device before failing' $null 'create,bind-one,record' -Partial
Test-Case 'unknown problem left untouched' 99 '' '99'
Test-Case 'incomplete device still unavailable' 28 'bind-one' '28' -Stuck
Test-Case 'offline record does not block installation' 45 'create,record' -Offline
Test-Case 'active driver stays untouched' 0 '' -Active
Test-Case 'disabled instance enabled in place' 22 'enable'
Test-Case 'passive setup preserves disabled device' 22 '' '22' -NoRepair
Test-Case 'incomplete device repaired in place' 28 'bind-one'
Test-Case 'restart failed device' 10 '/restart-device'
Test-Case 'PnP ready but pipe absent' 0 '/restart-device'
Test-Case 'reboot pending' 14 '' 3010
Test-Case 'different records for same device' 22 'enable' -DuplicateRow
Test-Case 'repair one unbound instance on ARM' 28 'bind-one' -OtherCodes 28,28
Test-Case 'prefer single started adapter' 0 '/restart-device' -OtherCodes 28
Test-Case 'prefer recorded owner' 10 '/restart-device' -OtherCodes 10 -Owned
Test-Case 'do not enable multiple disabled devices' 22 '' '22' -OtherCodes 22
Test-Case 'passive install preserves duplicates' 28 '' '多个' -OtherCodes 28 -NoRepair
Test-Case 'reboot required with duplicates' 14 '' 3010 -OtherCodes 28
Test-Case 'unresolved distinct instances report problem codes' 43 '' '43' -OtherCodes 10
Test-Case 'repair incomplete device alongside disabled device' 28 'bind-one' -OtherCodes 22
Test-Case 'signature rejection' 52 '' '52'
Test-Case 'control pipe never started' 10 '/restart-device' '10' -Stuck

Test-Case 'on ARM two empty root devices stay unbound after failed repair' 0 'bind-one' '仍未绑定' -OtherCodes 0 -DriverInfs '','' -Stuck
Test-Case 'two PnP OK root devices without driver bindings on ARM' 'CM_PROB_NONE' 'bind-one' -OtherCodes 0 -DriverInfs '',''
Test-Case 'two PnP OK root devices with one driver on ARM' 0 '/restart-device' -OtherCodes 0 -DriverInfs 'oem1.inf',''
Test-Case 'two PnP OK devices using same package on ARM' 0 '/restart-device' -OtherCodes 0
Test-Case 'two PnP OK devices using different packages' 0 '' '多个' -OtherCodes 0 -DriverInfs 'oem1.inf','oem2.inf'

# Replay the real SetupAPI error in the staging path, never invoke a host executable.
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -in @('Invoke-VddPnpUtil','Install-ExistingVdd','Install-RootDeviceNative')) {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}
function Start-VddPnpUtil([string[]]$Arguments) {
    if ($Arguments[0] -ne '/add-driver' -or $Arguments.Count -ne 2) { throw 'Unexpected driver action' }
    $script:ops += 'stage'
    return $script:stageError
}
$script:stageError = -536870333
Test-Case 'repair on ARM with publisher rejected' 'CM_PROB_NONE' 'stage' '发布者.*0xE0000243' -OtherCodes 0 -DriverInfs '',''
Test-Case 'fresh install on ARM with publisher rejected' $null 'stage' '发布者.*0xE0000243'
$script:stageError = -2146762487
Test-Case 'untrusted root on ARM' 28 'stage' '0x800B0109'
