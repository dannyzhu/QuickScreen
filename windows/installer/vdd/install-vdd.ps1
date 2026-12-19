# QuickScreen Windows IddCx Virtual Display Driver (VDD) Installer Helper
# Elevated helper invoked by NSIS setup or QuickScreen's "一键安装虚拟副屏驱动" button.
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
    # Detects the true Windows OS architecture even when invoked inside an x64-emulated PowerShell process on Windows 11 ARM64.
    $candidates = @(
        ([Environment]::GetEnvironmentVariable("PROCESSOR_ARCHITECTURE", "Machine")),
        $env:PROCESSOR_ARCHITEW6432,
        $env:PROCESSOR_ARCHITECTURE
    )
    foreach ($val in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            $upper = $val.Trim().ToUpperInvariant()
            if ($upper -match "ARM64|AARCH64") {
                return "arm64"
            }
        }
    }
    try {
        $sysArm32 = Join-SafePath $env:SystemRoot "SysArm32"
        if ($sysArm32 -and (Test-Path $sysArm32)) {
            return "arm64"
        }
    } catch {}
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
        if ($os -and "$($os.OSArchitecture)" -match "ARM") {
            return "arm64"
        }
    } catch {}
    return "x64"
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-VddInstalled {
    # 1. Check live named control pipes (active even when virtual monitor count = 0)
    $pipes = @("MTTVirtualDisplayPipe", "QuickScreenVddControl")
    foreach ($p in $pipes) {
        try {
            if ([System.IO.Directory]::GetFiles("\\.\pipe\", $p).Length -gt 0) {
                return $true
            }
        } catch {
            if (Test-Path "\\.\pipe\$p" -ErrorAction SilentlyContinue) {
                return $true
            }
        }
    }

    # 2. Check PnP display adapters with healthy Status == OK
    try {
        $devices = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue
        foreach ($dev in $devices) {
            if ($dev.Status -ne "OK") {
                continue
            }
            $name = "$($dev.FriendlyName) $($dev.InstanceId)".ToLowerInvariant()
            if (
                $name.Contains("quickscreenvdd") -or
                $name.Contains("virtual-display-driver") -or
                $name.Contains("virtual display driver") -or
                $name.Contains("mttvdd") -or
                $name.Contains("iddsampledriver")
            ) {
                return $true
            }
        }
    } catch {
        # Fallback for environments without Get-PnpDevice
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
            # Search non-recursively first so the exact matching architecture directory wins.
            $inf = Get-ChildItem -Path $dir -Filter "*.inf" -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match "(mttvdd|vdd|idd|virtual|quickscreen)" } |
                Select-Object -First 1
            if ($null -eq $inf) {
                $inf = Get-ChildItem -Path $dir -Filter "*.inf" -ErrorAction SilentlyContinue |
                    Select-Object -First 1
            }
            if ($null -ne $inf) {
                return $inf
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
    New-ItemProperty -Path $regPath -Name "VDDPATH" -Value $targetConfigDir -PropertyType String -Force | Out-Null
    Write-Log "Configured HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver VDDPATH=$targetConfigDir"
}

function Import-CatalogCertificates([string]$DriverFolder) {
    # Import any explicit .cer files first
    $cerFiles = Get-ChildItem -Path $DriverFolder -Filter "*.cer" -ErrorAction SilentlyContinue
    foreach ($cer in $cerFiles) {
        Write-Log "Importing certificate file: $($cer.Name)"
        & certutil.exe -addstore -f TrustedPublisher $cer.FullName 2>&1 | Out-Null
    }

    # Extract embedded SignPath X.509 signing certificates from MttVDD.cat so Windows trusts it silently
    $catFile = Get-ChildItem -Path $DriverFolder -Filter "*.cat" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $catFile) {
        try {
            $catBytes = [System.IO.File]::ReadAllBytes($catFile.FullName)
            $certs = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2Collection
            $certs.Import($catBytes)
            $tmpCertDir = Join-Path $env:TEMP "quickscreen-vdd-certs"
            New-Item -ItemType Directory -Path $tmpCertDir -Force | Out-Null
            foreach ($cert in $certs) {
                $cerOut = Join-Path $tmpCertDir "$($cert.Thumbprint).cer"
                [System.IO.File]::WriteAllBytes(
                    $cerOut,
                    $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)
                )
                try {
                    Import-Certificate -FilePath $cerOut -CertStoreLocation "Cert:\LocalMachine\TrustedPublisher" -ErrorAction Stop | Out-Null
                } catch {
                    & certutil.exe -addstore -f TrustedPublisher $cerOut 2>&1 | Out-Null
                }
                Write-Log "Trusted catalog publisher cert: $($cert.Subject) ($($cert.Thumbprint))"
            }
            Remove-Item -Path $tmpCertDir -Recurse -Force -ErrorAction SilentlyContinue
        } catch {
            Write-Log "Warning: could not extract catalog certificates from $($catFile.Name): $_"
        }
    }
}

function Install-RootDeviceNative([string]$InfPath, [string]$HardwareId, [string]$ClassGuidStr) {
    # Native SetupAPI + newdev.dll installer running directly inside the host-architecture PowerShell process.
    # Avoids ERROR_IN_WOW64 on Windows 11 ARM64 when x64 nefconw.exe cannot invoke SetupDi/UpdateDriver.
    Write-Log "Falling back to native SetupAPI + UpdateDriverForPlugAndPlayDevicesW for $HardwareId"

    # Stage the signed INF into Windows Driver Store first
    $pnpOut = & pnputil.exe /add-driver "$InfPath" /install 2>&1
    foreach ($line in $pnpOut) {
        Write-Log "pnputil: $line"
    }

    $csharp = @"
using System;
using System.Runtime.InteropServices;

public static class QuickScreenNativeVddInstaller {
    private const uint SPDRP_HARDWAREID = 0x00000001;
    private const uint DICD_GENERATE_ID = 0x00000001;
    private const uint DIF_REGISTERDEVICE = 0x00000019;
    private const uint INSTALLFLAG_FORCE = 0x00000001;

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

    [DllImport("newdev.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool UpdateDriverForPlugAndPlayDevicesW(
        IntPtr hwndParent,
        string hardwareId,
        string fullInfPath,
        uint installFlags,
        out bool rebootRequired);

    public static int Install(string infPath, string hardwareId, string classGuidStr) {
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
            bool reboot = false;
            if (!UpdateDriverForPlugAndPlayDevicesW(IntPtr.Zero, hardwareId, infPath, INSTALLFLAG_FORCE, out reboot)) {
                return Marshal.GetLastWin32Error();
            }
            return reboot ? 3010 : 0;
        } finally {
            SetupDiDestroyDeviceInfoList(devInfoSet);
        }
    }
}
"@
    if (-not ("QuickScreenNativeVddInstaller" -as [type])) {
        Add-Type -TypeDefinition $csharp -Language CSharp
    }
    return [QuickScreenNativeVddInstaller]::Install($InfPath, $HardwareId, $ClassGuidStr)
}

try {
    if (-not (Test-IsAdministrator)) {
        Fail-Install "安装虚拟副屏驱动需要管理员权限 (UAC)。" 1
    }

    $hostArch = Get-HostOsArch
    Write-Log "Detected Windows host OS architecture: $hostArch (scriptDir=$($script:ScriptDir))"

    if (Test-VddInstalled) {
        Write-Log "IddCx Virtual Display Driver is already installed and active."
        exit 0
    }

    $infFile = Find-DriverInf -ExplicitDir $DriverDir -Arch $hostArch
    if ($null -eq $infFile) {
        Fail-Install "未找到内置的 $hostArch 架构 IddCx 虚拟副屏驱动包 (vdd\driver\$hostArch\MttVDD.inf)。" 2
    }

    $driverFolder = $infFile.DirectoryName
    Write-Log "Found signed $hostArch driver package: $($infFile.FullName)"

    Ensure-VddSettingsAndRegistry -DriverFolder $driverFolder
    Import-CatalogCertificates -DriverFolder $driverFolder

    $nefconExe = Find-NefconExe -DriverFolder $driverFolder -Arch $hostArch
    $hwId = "Root\MttVDD"
    $displayClassGuid = "4D36E968-E325-11CE-BFC1-08002BE10318"
    # Never claim or remove pre-existing adapters, including disabled ones.
    $before = @(Get-PnpDevice -Class Display -ErrorAction Stop)
    if ($before | Where-Object { $_.HardwareID -contains $hwId }) {
        Fail-Install "已有同型号设备，请先检查驱动状态。" 1
    }
    $installedPackages = @(Get-WindowsDriver -Online -ErrorAction Stop | ForEach-Object { $_.Driver })
    $installRc = -1

    if ($null -ne $nefconExe -and $hostArch -eq "x64") {
        Write-Log "Using nefcon at $nefconExe to install $hwId"

        $proc = Start-Process -FilePath $nefconExe `
            -ArgumentList "install", "`"$($infFile.FullName)`"", "`"$hwId`"" `
            -Wait -PassThru -WindowStyle Hidden
        $installRc = $proc.ExitCode
        Write-Log "nefcon install exited with code $installRc"
    }

    if ($installRc -ne 0 -and $installRc -ne 3010) {
        $installRc = Install-RootDeviceNative -InfPath $infFile.FullName -HardwareId $hwId -ClassGuidStr $displayClassGuid
        Write-Log "Native SetupAPI install exited with code $installRc"
    }

    if ($installRc -ne 0 -and $installRc -ne 3010) {
        Fail-Install "虚拟副屏驱动安装失败（架构 $hostArch，退出码 $installRc）。" 1
    }

    # Wait up to 8 seconds for Windows UMDF/IddCx to bring up the adapter and control pipe
    for ($i = 0; $i -lt 16; $i++) {
        if (Test-VddInstalled) {
            $added = @(Get-PnpDevice -Class Display -ErrorAction Stop | Where-Object {
                $_.HardwareID -contains $hwId -and $_.InstanceId -notin $before.InstanceId
            })
            if ($added.Count -ne 1) { Start-Sleep -Milliseconds 500; continue }
            $instance = $added[0].InstanceId
            $inf = (Get-PnpDeviceProperty -InstanceId $instance -KeyName 'DEVPKEY_Device_DriverInfPath').Data
            if ($inf -notmatch '^oem[0-9]+\.inf$') { continue }
            $key = 'HKLM:\Software\QuickScreenVddOwnership'
            New-Item -Path $key -Force | Out-Null
            Set-ItemProperty -Path $key -Name Instance -Value $instance
            Set-ItemProperty -Path $key -Name Package -Value $inf
            Set-ItemProperty -Path $key -Name AddedPackage -Value ([int]($inf -notin $installedPackages))
            Set-ItemProperty -Path $key -Name OwnerPath -Value $script:ScriptDir
            Write-Log "IddCx Virtual Display Driver installed and verified successfully."
            exit $installRc
        }
        Start-Sleep -Milliseconds 500
    }

    Write-Log "Driver registered (exit code $installRc); awaiting device activation."
    exit $installRc
} catch {
    Fail-Install "安装过程发生异常：$($_.Exception.Message)" 1
}
