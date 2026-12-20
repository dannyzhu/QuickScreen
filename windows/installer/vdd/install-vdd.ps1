# QuickScreen Windows IddCx Virtual Display Driver (VDD) Installer Helper
# Elevated helper invoked by NSIS setup or QuickScreen's "安装或修复虚拟副屏驱动" button.
# Supports both Windows 10/11 x64 and Windows 11 ARM64 via bundled signed MttVDD + nefcon packages.
#
# Exit codes:
#   0    - Driver installed / already present and verified
#   3010 - Driver installed; Windows reboot recommended
#   1    - General failure (missing admin privileges, nefcon/pnputil error, etc.)
#   2    - Bundled signed IddCx driver package (.inf) not found

[CmdletBinding()]
param(
    [string]$DriverDir = "",
    [switch]$Repair,
    [switch]$Silent
)

$ErrorActionPreference = "Stop"

# Capture script directory at top-level script scope (NEVER use $MyInvocation.MyCommand.Path inside a function!).
$script:ScriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($script:ScriptDir) -and (-not [string]::IsNullOrWhiteSpace($PSCommandPath))) {
    $script:ScriptDir = Split-Path -Parent $PSCommandPath
}
if ([string]::IsNullOrWhiteSpace($script:ScriptDir) -and $MyInvocation.MyCommand.Path) {
    $script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}

$LogFile = Join-Path $env:TEMP "quickscreen-vdd-install.log"
"" | Set-Content -Path $LogFile -Encoding UTF8 -ErrorAction SilentlyContinue

function Write-Log([string]$Message) {
    $line = "[$(Get-Date -Format 'HH:mm:ss')] $Message"
    Add-Content -Path $LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    if (-not $Silent) {
        Write-Host "[QuickScreen VDD] $Message"
    }
}

function Fail-Install([string]$Message, [int]$Code = 1) {
    Write-Log "ERROR: $Message"
    if (-not $Silent) {
        Write-Error $Message
    }
    exit $Code
}

function Join-SafePath([string]$Base, [string]$Child) {
    if ([string]::IsNullOrWhiteSpace($Base) -or [string]::IsNullOrWhiteSpace($Child)) {
        return $null
    }
    return Join-Path -Path $Base -ChildPath $Child
}

function Get-HostOsArch {
    # Use the guest OS architecture even if QuickScreen itself runs under x64 emulation.
    if (-not ('QuickScreenMachine' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class QuickScreenMachine {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool IsWow64Process2(IntPtr process, out ushort guest, out ushort native);
}
'@
    }
    [uint16]$guest = 0
    [uint16]$native = 0
    if (![QuickScreenMachine]::IsWow64Process2([IntPtr]::new(-1), [ref]$guest, [ref]$native)) {
        throw '无法确认 Windows 架构，已停止驱动安装。'
    }
    return Resolve-VddArch $native
}

function Resolve-VddArch([uint16]$NativeMachine) {
    switch ([int]$NativeMachine) {
        0xAA64 { return 'arm64' }
        0x8664 { return 'x64' }
        default { throw "不支持的 Windows 架构 $NativeMachine。" }
    }
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-VddInstalled {
    # Match the client's readiness probe, including when no monitor is active.
    if (-not ('QuickScreenPipeProbe' -as [type])) {
        Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class QuickScreenPipeProbe {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool WaitNamedPipe(string name, uint timeout);
}
'@
    }
    foreach ($name in @('MTTVirtualDisplayPipe','QuickScreenVddControl')) {
        if ([QuickScreenPipeProbe]::WaitNamedPipe("\\.\pipe\$name", 150)) { return $true }
    }
    return $false
}

function Find-DriverInf([string]$ExplicitDir, [string]$Arch) {
    $searchDirs = @()
    if (-not [string]::IsNullOrWhiteSpace($ExplicitDir)) {
        $explicitArch = Join-SafePath $ExplicitDir $Arch
        if ($explicitArch) { $searchDirs += $explicitArch }
        $searchDirs += $ExplicitDir
    }
    if (-not [string]::IsNullOrWhiteSpace($script:ScriptDir)) {
        $driverRoot = Join-SafePath $script:ScriptDir "driver"
        if ($driverRoot) {
            $archDir = Join-SafePath $driverRoot $Arch
            if ($archDir) { $searchDirs += $archDir }
            $searchDirs += $driverRoot
        }
        $directArch = Join-SafePath $script:ScriptDir $Arch
        if ($directArch) { $searchDirs += $directArch }
        $searchDirs += $script:ScriptDir
    }

    foreach ($dir in $searchDirs) {
        if (-not [string]::IsNullOrWhiteSpace($dir) -and (Test-Path $dir)) {
            # Restrict the elevated installer to the matching MttVDD package.
            $inf = Get-Item -LiteralPath (Join-Path $dir 'MttVDD.inf') -ErrorAction SilentlyContinue
            if ($null -ne $inf) {
                $section = if ($Arch -eq 'arm64') { 'NTARM64' } else { 'NTamd64' }
                if ((Get-Content -LiteralPath $inf.FullName -Raw) -match ("(?im)^\[Standard\." + $section + "\]")) {
                    return $inf
                }
            }
        }
    }
    return $null
}

function Find-NefconExe([string]$DriverFolder, [string]$Arch) {
    $candidates = @()
    foreach ($name in @("nefconw.exe", "nefconc.exe")) {
        $p1 = Join-SafePath $DriverFolder $name
        if ($p1) { $candidates += $p1 }
        if (-not [string]::IsNullOrWhiteSpace($script:ScriptDir)) {
            $p2 = Join-SafePath $script:ScriptDir "driver\$Arch\$name"
            if ($p2) { $candidates += $p2 }
            $p3 = Join-SafePath $script:ScriptDir "driver\$name"
            if ($p3) { $candidates += $p3 }
            $p4 = Join-SafePath $script:ScriptDir $name
            if ($p4) { $candidates += $p4 }
        }
    }
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and (Test-Path $c)) {
            return $c
        }
    }
    return $null
}

function Ensure-VddSettingsAndRegistry([string]$DriverFolder) {
    $targetConfigDir = "C:\VirtualDisplayDriver"
    if (-not (Test-Path $targetConfigDir)) {
        New-Item -ItemType Directory -Path $targetConfigDir -Force | Out-Null
    }
    $srcXml = Join-SafePath $DriverFolder "vdd_settings.xml"
    $dstXml = Join-SafePath $targetConfigDir "vdd_settings.xml"
    if ($srcXml -and $dstXml -and (Test-Path $srcXml) -and (-not (Test-Path $dstXml))) {
        Copy-Item -Path $srcXml -Destination $dstXml -Force
        Write-Log "Copied default vdd_settings.xml (count=0) to $dstXml"
    }

    $regPath = "HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver"
    if (-not (Test-Path $regPath)) {
        New-Item -Path $regPath -Force | Out-Null
    }
    if ((Get-ItemProperty -Path $regPath -Name VDDPATH -ErrorAction SilentlyContinue).VDDPATH) { return }
    New-ItemProperty -Path $regPath -Name "VDDPATH" -Value $targetConfigDir -PropertyType String | Out-Null
    Write-Log "Configured HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver VDDPATH=$targetConfigDir"
}

function Initialize-VddApi {
    if ("QuickScreenNativeVddInstaller" -as [type]) { return }
    $csharp = @"
using System;
using System.Runtime.InteropServices;

public static class QuickScreenNativeVddInstaller {
    private const uint SPDRP_HARDWAREID = 0x00000001;
    private const uint DICD_GENERATE_ID = 0x00000001;
    private const uint DIF_REGISTERDEVICE = 0x00000019;

    [StructLayout(LayoutKind.Sequential)]
    private struct SP_DEVINFO_DATA {
        public uint cbSize;
        public Guid ClassGuid;
        public uint DevInst;
        public IntPtr Reserved;
    }

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid classGuid, IntPtr hwndParent);

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool SetupDiCreateDeviceInfoW(
        IntPtr deviceInfoSet,
        string deviceName,
        ref Guid classGuid,
        string deviceDescription,
        IntPtr hwndParent,
        uint creationFlags,
        ref SP_DEVINFO_DATA deviceInfoData);

    [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool SetupDiSetDeviceRegistryPropertyW(
        IntPtr deviceInfoSet,
        ref SP_DEVINFO_DATA deviceInfoData,
        uint property,
        byte[] propertyBuffer,
        uint propertyBufferSize);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiCallClassInstaller(
        uint installFunction,
        IntPtr deviceInfoSet,
        ref SP_DEVINFO_DATA deviceInfoData);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiDestroyDeviceInfoList(IntPtr deviceInfoSet);

    [DllImport("setupapi.dll", EntryPoint = "SetupDiCreateDeviceInfoList", SetLastError = true)]
    private static extern IntPtr CreateUnfilteredList(IntPtr classGuid, IntPtr hwndParent);

    [DllImport("setupapi.dll", SetLastError = true, ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern bool SetupDiOpenDeviceInfoW(IntPtr set, string instance, IntPtr parent,
        uint flags, ref SP_DEVINFO_DATA device);

    [DllImport("newdev.dll", SetLastError = true, ExactSpelling = true)]
    private static extern bool DiInstallDevice(IntPtr parent, IntPtr set, ref SP_DEVINFO_DATA device,
        IntPtr driver, uint flags, out bool reboot);

    private static int Bind(IntPtr set, ref SP_DEVINFO_DATA device) {
        bool reboot;
        // Use the best matching staged package for this device only.
        if (!DiInstallDevice(IntPtr.Zero, set, ref device, IntPtr.Zero, 0, out reboot)) {
            return Marshal.GetLastWin32Error();
        }
        return reboot ? 3010 : 0;
    }

    public static int BindExisting(string instance) {
        IntPtr set = CreateUnfilteredList(IntPtr.Zero, IntPtr.Zero);
        if (set == IntPtr.Zero || set == new IntPtr(-1)) return Marshal.GetLastWin32Error();
        try {
            SP_DEVINFO_DATA device = new SP_DEVINFO_DATA();
            device.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA));
            if (!SetupDiOpenDeviceInfoW(set, instance, IntPtr.Zero, 0, ref device)) {
                return Marshal.GetLastWin32Error();
            }
            return Bind(set, ref device);
        } finally {
            SetupDiDestroyDeviceInfoList(set);
        }
    }

    public static int Install(string hardwareId, string classGuidStr) {
        Guid classGuid = new Guid(classGuidStr);
        IntPtr devInfoSet = SetupDiCreateDeviceInfoList(ref classGuid, IntPtr.Zero);
        if (devInfoSet == IntPtr.Zero || devInfoSet == new IntPtr(-1)) {
            return Marshal.GetLastWin32Error();
        }
        try {
            SP_DEVINFO_DATA devInfo = new SP_DEVINFO_DATA();
            devInfo.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA));
            if (!SetupDiCreateDeviceInfoW(devInfoSet, "Display", ref classGuid, null, IntPtr.Zero, DICD_GENERATE_ID, ref devInfo)) {
                return Marshal.GetLastWin32Error();
            }
            byte[] hwBytes = System.Text.Encoding.Unicode.GetBytes(hardwareId + "\0\0");
            if (!SetupDiSetDeviceRegistryPropertyW(devInfoSet, ref devInfo, SPDRP_HARDWAREID, hwBytes, (uint)hwBytes.Length)) {
                return Marshal.GetLastWin32Error();
            }
            if (!SetupDiCallClassInstaller(DIF_REGISTERDEVICE, devInfoSet, ref devInfo)) {
                return Marshal.GetLastWin32Error();
            }
            return Bind(devInfoSet, ref devInfo);
        } finally {
            SetupDiDestroyDeviceInfoList(devInfoSet);
        }
    }
}
"@
    Add-Type -TypeDefinition $csharp -Language CSharp
}

function Install-RootDeviceNative([string]$InfPath, [string]$HardwareId, [string]$ClassGuidStr) {
    Initialize-VddApi
    $stageRc = Invoke-VddPnpUtil -Arguments @('/add-driver', $InfPath)
    $rc = [QuickScreenNativeVddInstaller]::Install($HardwareId, $ClassGuidStr)
    if ($rc -eq 0) { return $stageRc }
    return $rc
}

function Install-ExistingVdd([string]$InfPath, [string]$Instance) {
    Initialize-VddApi
    # /install would update all matching instances, including unrelated ones.
    $stageRc = Invoke-VddPnpUtil -Arguments @('/add-driver', $InfPath)
    $rc = [QuickScreenNativeVddInstaller]::BindExisting($Instance)
    if ($rc -notin @(0,3010)) {
        $hex = '0x{0:X8}' -f $rc
        throw "无法绑定虚拟显示器驱动（Windows 错误 $hex）。请检查系统安装日志 setupapi.dev.log。"
    }
    if ($rc -eq 0) { return $stageRc }
    return $rc
}

function Get-MttDevices([switch]$PresentOnly) {
    # A failed installation may have no Display class yet. Never identify by friendly name.
    Get-PnpDevice -PresentOnly:$PresentOnly -ErrorAction Stop | Where-Object {
        $_.HardwareID -contains 'Root\MttVDD' -or $_.HardwareID -contains 'MttVDD'
    }
}

function Get-VddBinding($Device) {
    # A root devnode can report CM_PROB_NONE without any associated driver.
    $inf = Get-PnpDeviceProperty -InstanceId $Device.InstanceId -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction Stop
    return ([string]$inf.Data).Trim().ToLowerInvariant()
}

function Get-VddProblem($Device) {
    if ([string]$Device.ConfigManagerErrorCode -eq 'CM_PROB_NONE') { return 0 }
    if ($null -ne $Device.ConfigManagerErrorCode -and $Device.ConfigManagerErrorCode -isnot [string]) {
        return [int]$Device.ConfigManagerErrorCode
    }
    $p = Get-PnpDeviceProperty -InstanceId $Device.InstanceId -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction Stop
    if ($null -eq $p.Data) { throw '无法读取虚拟显示器状态，请在设备管理器中检查。' }
    return [int]$p.Data
}

function Start-VddPnpUtil([string[]]$Arguments) {
    $output = & "$env:SystemRoot\System32\pnputil.exe" @Arguments 2>&1
    $rc = $LASTEXITCODE
    foreach ($line in $output) { Write-Log "pnputil: $line" }
    return $rc
}

function Invoke-VddPnpUtil([string[]]$Arguments) {
    $rc = Start-VddPnpUtil -Arguments $Arguments
    if ($rc -notin @(0,3010)) {
        $hex = '0x{0:X8}' -f [int]$rc
        # Let Windows enforce its driver trust policy. A valid Authenticode
        # signature alone doesn't guarantee that Code Integrity accepts it.
        if ($hex -in @('0xE0000243','0xE0000242','0x800B0109')) {
            throw "Windows 未信任驱动发布者或证书链（$hex）。请使用符合系统签名策略的驱动。镜像和窗口共享无需驱动。"
        }
        throw "Windows 驱动操作 $($Arguments[0]) 失败（$hex）。请检查 setupapi.dev.log 中的 MttVDD 记录。"
    }
    return $rc
}

function Wait-VddReady([int]$Attempts = 20) {
    for ($i = 0; $i -lt $Attempts; $i++) {
        if (Test-VddInstalled) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Repair-VddDevice($Device, $InfFile, [switch]$Repair) {
    $problem = Get-VddProblem $Device
    Write-Log "Existing MttVDD, PnP code $problem."
    if ($problem -eq 14) { return 3010 }
    if ($problem -eq 52) { throw 'Windows 无法验证虚拟显示器驱动签名（代码 52）。请使用系统认可的签名驱动。' }
    if (Wait-VddReady -Attempts 4) { return 0 }
    if (!$Repair) {
        throw "已有虚拟显示器（设备代码 $problem）。请在 QuickScreen 扩展副屏中点击「安装或修复」。"
    }
    # Only the explicit in-app action repairs an existing device. Never take
    # ownership of a pre-existing instance, delete it or force a driver downgrade.
    $instance = $Device.InstanceId
    if ($problem -eq 22) {
        Write-Log 'Enabling the existing MttVDD instance.'
        Enable-PnpDevice -InstanceId $instance -Confirm:$false -ErrorAction Stop
    } elseif ($problem -in @(1,18,28,31,39) -or ($problem -eq 0 -and !(Get-VddBinding $Device))) {
        Write-Log "Binding the driver to existing instance $instance."
        if (!(Get-VddBinding $Device)) {
            Ensure-VddSettingsAndRegistry -DriverFolder $InfFile.DirectoryName
        }
        $rc = Install-ExistingVdd -InfPath $InfFile.FullName -Instance $instance
        if ($rc -eq 3010) { return 3010 }
    } elseif ($problem -in @(0,10,37,43)) {
        Write-Log 'Restarting the existing MttVDD instance.'
        $rc = Invoke-VddPnpUtil -Arguments @('/restart-device', $instance)
        if ($rc -eq 3010) { return 3010 }
    } else {
        throw "虚拟显示器异常（设备代码 $problem）。请在设备管理器中检查 Virtual Display Driver。"
    }
    if (Wait-VddReady) { return 0 }
    $current = @(Get-MttDevices -PresentOnly | Where-Object { $_.InstanceId -eq $instance })
    if ($current.Count -eq 1) {
        $problem = Get-VddProblem $current[0]
        if ($problem -eq 14) { return 3010 }
        if (!(Get-VddBinding $current[0])) {
            throw "Windows 仍未绑定虚拟显示器驱动（设备代码 $problem）。请检查 setupapi.dev.log 中的 MttVDD 记录。"
        }
    }
    throw "驱动控制通道未就绪（设备代码 $problem）。请重启 Windows 后刷新状态，若仍失败请检查设备管理器。"
}

function Save-VddOwnership($Before, $InstalledPackages) {
    $added = @(Get-MttDevices -PresentOnly | Where-Object {
        $_.HardwareID -contains 'Root\MttVDD' -and $_.InstanceId -notin $Before.InstanceId
    })
    if ($added.Count -ne 1) { return }
    $instance = $added[0].InstanceId
    $inf = (Get-PnpDeviceProperty -InstanceId $instance -KeyName 'DEVPKEY_Device_DriverInfPath').Data
    if ($inf -notmatch '^oem[0-9]+\.inf$') { return }
    $key = 'HKLM:\Software\QuickScreenVddOwnership'
    New-Item -Path $key -Force | Out-Null
    Set-ItemProperty -Path $key -Name Instance -Value $instance
    Set-ItemProperty -Path $key -Name Package -Value $inf
    Set-ItemProperty -Path $key -Name AddedPackage -Value ([int]($inf -notin $InstalledPackages))
    Set-ItemProperty -Path $key -Name OwnerPath -Value $script:ScriptDir
}

function Get-OwnedVddInstance {
    $record = Get-ItemProperty -LiteralPath 'HKLM:\Software\QuickScreenVddOwnership' -ErrorAction SilentlyContinue
    if ($record -and $record.OwnerPath -eq $script:ScriptDir) { return $record.Instance }
}

function Select-VddRepairTarget($Devices, [switch]$Repair) {
    if ($Devices.Count -eq 1) { return $Devices[0] }
    $codes = @($Devices | ForEach-Object { Get-VddProblem $_ })
    $detail = "检测到多个 MttVDD 实例（设备代码 $($codes -join '、')）。"
    Write-Log $detail
    if (!$Repair) { throw "$detail 请在扩展副屏中点击「安装或修复」。" }

    $owner = Get-OwnedVddInstance
    if (14 -in $codes) {
        return ($Devices | Where-Object { (Get-VddProblem $_) -eq 14 } | Select-Object -First 1)
    }
    $bound = @()
    $packages = @()
    $unbound = @()
    foreach ($d in $Devices) {
        if ($owner -and $d.InstanceId -eq $owner) { return $d }
        $code = Get-VddProblem $d
        if ($d.InstanceId -notmatch '^ROOT\\DISPLAY\\[0-9]+$') {
            throw "$detail 实例来源不一致，未修改任何设备。"
        }
        if ($code -eq 0) {
            $inf = Get-VddBinding $d
            if ($inf) {
                $bound += $d
                $packages += $inf
                continue
            }
        }
        if ($code -in @(0,1,28)) { $unbound += $d }
    }
    # Duplicate roots pointing to the same package are equivalent for recovery.
    # Restart at most one. Different packages must not be treated as duplicates.
    if ($bound.Count -eq 1) { return $bound[0] }
    if ($bound.Count -gt 1) {
        if (@($packages | Sort-Object -Unique).Count -eq 1 -and $packages[0] -match '^oem[0-9]+\.inf$') {
            return $bound[0]
        }
        throw "$detail 各实例使用的驱动包不同，未修改任何设备。"
    }
    # Repeated incomplete installs can leave multiple unconfigured root adapters.
    # Bind one already-present instance. Never create, claim or remove a sibling.
    if ($unbound.Count -gt 0 -and @($codes | Where-Object { $_ -notin @(0,1,22,28) }).Count -eq 0) {
        return $unbound[0]
    }
    throw "$detail 无法确定修复目标，未修改任何设备。请提供这些设备代码。"
}

function Invoke-VddInstallation($InfFile, [string]$HostArch, [switch]$Repair) {
    if (Test-VddInstalled) { return 0 }
    $before = @(Get-MttDevices)
    $present = @(Get-MttDevices -PresentOnly | Sort-Object -Property InstanceId -Unique)
    if ($present.Count -gt 0) {
        $target = Select-VddRepairTarget -Devices $present -Repair:$Repair
        return Repair-VddDevice $target $InfFile -Repair:$Repair
    }

    # Only absent devices may be created. Keep offline IDs in the ownership exclusion list.
    $installedPackages = @(Get-WindowsDriver -Online -ErrorAction Stop | ForEach-Object { $_.Driver })
    $driverFolder = $InfFile.DirectoryName
    Ensure-VddSettingsAndRegistry -DriverFolder $driverFolder
    $nefconExe = Find-NefconExe -DriverFolder $driverFolder -Arch $HostArch
    $hwId = 'Root\MttVDD'
    $installRc = -1
    if ($null -ne $nefconExe -and $HostArch -eq 'x64') {
        $argsList = @('install', ('"{0}"' -f $InfFile.FullName), $hwId)
        $proc = Start-Process -FilePath $nefconExe -ArgumentList $argsList -Wait -PassThru -WindowStyle Hidden
        $installRc = $proc.ExitCode
        Write-Log "nefcon install exited with code $installRc"
    }
    if ($installRc -notin @(0,3010)) {
        # nefcon can register a device and then fail to bind the driver.
        $partial = @(Get-MttDevices -PresentOnly)
        if ($partial.Count -gt 1) { throw '检测到多个虚拟显示器，已停止重复安装。' }
        if ($partial.Count -eq 1) {
            $installRc = Repair-VddDevice $partial[0] $InfFile -Repair
        } else {
            $installRc = Install-RootDeviceNative -InfPath $InfFile.FullName -HardwareId $hwId -ClassGuidStr '4D36E968-E325-11CE-BFC1-08002BE10318'
        }
    }
    if ($installRc -notin @(0,3010)) { throw "驱动安装失败（架构 $HostArch，退出码 $installRc）。" }
    if ($installRc -ne 3010 -and !(Wait-VddReady)) {
        $added = @(Get-MttDevices -PresentOnly)
        if ($added.Count -ne 1) { throw '安装后没有找到唯一的虚拟显示器，请检查设备管理器。' }
        $installRc = Repair-VddDevice $added[0] $InfFile -Repair
    }
    Save-VddOwnership $before $installedPackages
    return $installRc
}

try {
    if (!(Test-IsAdministrator)) { throw '安装虚拟副屏驱动需要管理员权限 (UAC)。' }
    $hostArch = Get-HostOsArch
    Write-Log "Windows host architecture: $hostArch"
    $infFile = Find-DriverInf -ExplicitDir $DriverDir -Arch $hostArch
    if ($null -eq $infFile) {
        Fail-Install "未找到内置的 $hostArch 驱动包 (vdd\driver\$hostArch\MttVDD.inf)。" 2
    }
    $guard = [System.Threading.Mutex]::new($false, 'Global\QuickScreenVddInstallation')
    try {
        try { $acquired = $guard.WaitOne(0) }
        catch [System.Threading.AbandonedMutexException] { $acquired = $true }
        if (!$acquired) { throw '虚拟显示器驱动正在安装，请等待完成后刷新状态。' }
        $rc = Invoke-VddInstallation -InfFile $infFile -HostArch $hostArch -Repair:$Repair
    } finally {
        if ($acquired) { $guard.ReleaseMutex() }
        $guard.Dispose()
    }
    if ($rc -eq 3010) { Write-Log '驱动需要重启 Windows 后才能使用。' }
    else { Write-Log 'Driver control pipe is ready.' }
    exit $rc
} catch {
    Fail-Install $_.Exception.Message 1
}
