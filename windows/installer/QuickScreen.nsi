; QuickScreen Windows x64 NSIS Installer Script (Modern UI 2)
; Compiled via makensis with:
;   makensis -DAPP_VERSION=1.0.24 -DSTAGE_DIR=/path/to/stage -DOUT_FILE=/path/to/Setup.exe -DICON_FILE=/path/to/icon.ico QuickScreen.nsi

Unicode true

!ifndef APP_ARCH
  !define APP_ARCH "x64"
!endif
!ifndef APP_VERSION
  !define APP_VERSION "1.0.23"
!endif
!ifndef STAGE_DIR
  !define STAGE_DIR "..\..\dist\stage-windows"
!endif
!ifndef OUT_FILE
  !define OUT_FILE "..\..\dist\QuickScreen-Windows-${APP_VERSION}-x64-Setup.exe"
!endif
!ifndef ICON_FILE
  !define ICON_FILE "..\resources\icon.ico"
!endif

!define APP_NAME "QuickScreen"
!define APP_PUBLISHER "QuickScreen Open Source"
!define APP_EXE "QuickScreen.exe"
!define AIRPLAY_EXE "quickscreen-airplay.exe"
!macro RequireReceiverFile FILE
  !if ! /FileExists "${STAGE_DIR}\${FILE}"
    !error "Incomplete receiver package: ${FILE}"
  !endif
!macroend
!insertmacro RequireReceiverFile "${AIRPLAY_EXE}"
!insertmacro RequireReceiverFile "libmpv-2.dll"
!insertmacro RequireReceiverFile "vulkan-1.dll"
!insertmacro RequireReceiverFile "Qsengine.dll"
!insertmacro RequireReceiverFile "OpenSource.txt"
!insertmacro RequireReceiverFile "vdd\driver\MttVDD-LICENSE.txt"
!insertmacro RequireReceiverFile "vdd\driver\nefcon-LICENSE.txt"

; Negotiated media ports vary by session. Restrict these rules to the
; installed programs on the same subnet, never the public network profile.
!macro ReceiverFirewall OP
  !insertmacro ReceiverRule ${OP} "QuickScreen Receiver TCP" "${APP_EXE}" TCP
  !insertmacro ReceiverRule ${OP} "QuickScreen Receiver UDP" "${APP_EXE}" UDP
  !insertmacro ReceiverRule ${OP} "QuickScreen AirPlay TCP" "${AIRPLAY_EXE}" TCP
  !insertmacro ReceiverRule ${OP} "QuickScreen AirPlay UDP" "${AIRPLAY_EXE}" UDP
!macroend
!macro ReceiverRule OP RULE EXE PROTOCOL
  nsExec::ExecToLog 'netsh advfirewall firewall delete rule name="${RULE}" program="$INSTDIR\${EXE}"'
  Pop $0
  !if "${OP}" == "add"
    nsExec::ExecToLog 'netsh advfirewall firewall add rule name="${RULE}" dir=in action=allow protocol=${PROTOCOL} localport=1024-65535 remoteip=localsubnet program="$INSTDIR\${EXE}" enable=yes profile=private,domain'
    Pop $0
  !endif
!macroend
!define APP_REG_KEY "Software\QuickScreen"
!define UNINSTALL_REG_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\QuickScreen"

!include "MUI2.nsh"
!include "x64.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"

; NSIS runs under WOW64. Use the native PowerShell for driver tools and the
; same registry view as SetRegView 64, including installs via the Start menu.
!define NATIVE_PS "$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe"

Name "${APP_NAME} ${APP_VERSION}"
OutFile "${OUT_FILE}"
InstallDir "$PROGRAMFILES64\${APP_NAME}"
InstallDirRegKey HKLM "${APP_REG_KEY}" "InstallDir"
RequestExecutionLevel admin
SetCompressor /SOLID lzma
ShowInstDetails show
ShowUninstDetails show

; Version Info embedded in Setup.exe
VIProductVersion "${APP_VERSION}.0"
VIAddVersionKey "ProductName" "${APP_NAME}"
VIAddVersionKey "CompanyName" "${APP_PUBLISHER}"
VIAddVersionKey "FileDescription" "${APP_NAME} Windows ${APP_ARCH} Installer"
VIAddVersionKey "FileVersion" "${APP_VERSION}.0"
VIAddVersionKey "ProductVersion" "${APP_VERSION}"
VIAddVersionKey "LegalCopyright" "Copyright 2026 QuickScreen Contributors. See OpenSource.txt"

; Modern UI 2 Configuration
!define MUI_ABORTWARNING
!define MUI_ICON "${ICON_FILE}"
!define MUI_UNICON "${ICON_FILE}"
!define MUI_COMPONENTSPAGE_SMALLDESC
!define MUI_FINISHPAGE_RUN "$INSTDIR\${APP_EXE}"
!define MUI_FINISHPAGE_RUN_TEXT "立即启动 ${APP_NAME}"

; Installer Pages
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH

; Uninstaller Pages
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

; Languages (Simplified Chinese primary, English fallback)
!insertmacro MUI_LANGUAGE "SimpChinese"
!insertmacro MUI_LANGUAGE "English"

Function .onInit
  ${IfNot} ${RunningX64}
    MessageBox MB_OK|MB_ICONSTOP "QuickScreen 仅支持 64 位 Windows 10 (2004+) / Windows 11 系统。"
    Abort
  ${EndIf}
  !if "${APP_ARCH}" == "arm64"
    ${IfNot} ${IsNativeARM64}
      MessageBox MB_OK|MB_ICONSTOP "此安装包适用于 ARM64 版 Windows。请在 Intel 或 AMD 电脑上使用 x64 版本。"
      Abort
    ${EndIf}
  !endif
  SetRegView 64
  SetShellVarContext all
FunctionEnd

Function un.onInit
  SetRegView 64
  SetShellVarContext all
FunctionEnd

Section "QuickScreen 主程序与防火墙配置（必需）" SecCore
  SectionIn RO

  ; In-app updates wait for their own parent. Do not terminate other sessions.
  ${GetParameters} $0
  ClearErrors
  ${GetOptions} $0 "/QSUPDATE" $1
  ${If} ${Errors}
    nsExec::ExecToLog 'taskkill /F /IM "${APP_EXE}"'
    Pop $0
  ${EndIf}

  SetOutPath "$INSTDIR"
  File /r "${STAGE_DIR}\*.*"

  ; Write install directory and Add/Remove Programs metadata
  WriteRegStr HKLM "${APP_REG_KEY}" "InstallDir" "$INSTDIR"
  WriteRegStr HKLM "${APP_REG_KEY}" "Version" "${APP_VERSION}"

  WriteRegStr HKLM "${UNINSTALL_REG_KEY}" "DisplayName" "${APP_NAME}"
  WriteRegStr HKLM "${UNINSTALL_REG_KEY}" "DisplayVersion" "${APP_VERSION}"
  WriteRegStr HKLM "${UNINSTALL_REG_KEY}" "Publisher" "${APP_PUBLISHER}"
  WriteRegStr HKLM "${UNINSTALL_REG_KEY}" "DisplayIcon" "$INSTDIR\${APP_EXE},0"
  WriteRegStr HKLM "${UNINSTALL_REG_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKLM "${UNINSTALL_REG_KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegStr HKLM "${UNINSTALL_REG_KEY}" "QuietUninstallString" '"$INSTDIR\Uninstall.exe" /S'
  WriteRegDWORD HKLM "${UNINSTALL_REG_KEY}" "NoModify" 1
  WriteRegDWORD HKLM "${UNINSTALL_REG_KEY}" "NoRepair" 1

  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD HKLM "${UNINSTALL_REG_KEY}" "EstimatedSize" "$0"

  WriteUninstaller "$INSTDIR\Uninstall.exe"

  ; Start Menu Shortcuts
  CreateDirectory "$SMPROGRAMS\${APP_NAME}"
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\${APP_NAME}.lnk" "$INSTDIR\${APP_EXE}" "" "$INSTDIR\${APP_EXE}" 0
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\安装虚拟副屏驱动 (IddCx).lnk" "powershell.exe" '-NoProfile -ExecutionPolicy Bypass -File "$INSTDIR\vdd\install-vdd.ps1"' "$INSTDIR\${APP_EXE}" 0
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\卸载 ${APP_NAME}.lnk" "$INSTDIR\Uninstall.exe" "" "$INSTDIR\Uninstall.exe" 0

  !insertmacro ReceiverFirewall add
  DetailPrint "正在为专用和域网络配置局域网投屏规则…"
  nsExec::ExecToLog 'netsh advfirewall firewall delete rule name="QuickScreen Direct Control (TCP 9870)"'
  Pop $0
  nsExec::ExecToLog 'netsh advfirewall firewall delete rule name="QuickScreen Direct Media (UDP 9871)"'
  Pop $0
  nsExec::ExecToLog 'netsh advfirewall firewall delete rule name="QuickScreen mDNS Discovery (UDP 5353)"'
  Pop $0

  nsExec::ExecToLog 'netsh advfirewall firewall add rule name="QuickScreen Direct Control (TCP 9870)" dir=in action=allow protocol=TCP localport=9870 program="$INSTDIR\${APP_EXE}" enable=yes profile=private,domain'
  Pop $0
  nsExec::ExecToLog 'netsh advfirewall firewall add rule name="QuickScreen Direct Media (UDP 9871)" dir=in action=allow protocol=UDP localport=9871 program="$INSTDIR\${APP_EXE}" enable=yes profile=private,domain'
  Pop $0
  nsExec::ExecToLog 'netsh advfirewall firewall add rule name="QuickScreen mDNS Discovery (UDP 5353)" dir=in action=allow protocol=UDP localport=5353 program="$INSTDIR\${APP_EXE}" enable=yes profile=private,domain'
  Pop $0
SectionEnd

Section "创建桌面快捷方式" SecDesktop
  CreateShortcut "$DESKTOP\${APP_NAME}.lnk" "$INSTDIR\${APP_EXE}" "" "$INSTDIR\${APP_EXE}" 0
SectionEnd

Section /o "安装虚拟副屏驱动 (IddCx · 用于无线扩展副屏)" SecVdd
  DetailPrint "正在检查并安装 IddCx 虚拟副屏驱动..."
  nsExec::ExecToLog '"${NATIVE_PS}" -NoProfile -ExecutionPolicy Bypass -File "$INSTDIR\vdd\install-vdd.ps1" -Silent'
  Pop $0
  ${If} $0 == 0
    DetailPrint "IddCx 虚拟副屏驱动已就绪。"
  ${ElseIf} $0 == 3010
    SetRebootFlag true
    DetailPrint "请重启 Windows 后使用虚拟副屏。"
  ${ElseIf} $0 == 2
    DetailPrint "未检测到随包内置的 .inf 驱动包；安装完成后可在 QuickScreen 内按引导一键安装（镜像与应用窗口模式免驱可用）。"
  ${Else}
    DetailPrint "虚拟副屏驱动安装返回代码 $0，请在 QuickScreen 的扩展副屏中点击「安装或修复」。"
  ${EndIf}
SectionEnd

; Component descriptions
!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${SecCore} "安装 QuickScreen 原生桌面客户端（MyGo GPU 界面 + Rust 投屏引擎 Qsengine.dll）、虚拟副屏辅助脚本，并自动放行局域网发现与投屏端口（含同子网接收、DLNA 与 AirPlay，仅限专用和域网络）。"
  !insertmacro MUI_DESCRIPTION_TEXT ${SecDesktop} "在桌面创建 QuickScreen 快捷方式。"
  !insertmacro MUI_DESCRIPTION_TEXT ${SecVdd} "可选：注册开源已签名 IddCx 虚拟显示器驱动以启用无线扩展副屏。不安装此组件仍可正常使用镜像屏幕与单个应用窗口共享。"
!insertmacro MUI_FUNCTION_DESCRIPTION_END

Section "Uninstall"
  ; Terminate any running app instance
  nsExec::ExecToLog 'taskkill /F /IM "${APP_EXE}"'
  Pop $0

  !insertmacro ReceiverFirewall delete
  DetailPrint "正在移除 Windows 防火墙规则..."
  nsExec::ExecToLog 'netsh advfirewall firewall delete rule name="QuickScreen Direct Control (TCP 9870)"'
  Pop $0
  nsExec::ExecToLog 'netsh advfirewall firewall delete rule name="QuickScreen Direct Media (UDP 9871)"'
  Pop $0
  nsExec::ExecToLog 'netsh advfirewall firewall delete rule name="QuickScreen mDNS Discovery (UDP 5353)"'
  Pop $0

  ; Best-effort removal of QuickScreen VDD driver if installed
  SetRegView 64
  ReadRegStr $1 HKLM "Software\QuickScreenVddOwnership" "Instance"
  ${If} $1 != ""
  ${AndIf} ${FileExists} "$INSTDIR\vdd\uninstall-vdd.ps1"
    DetailPrint "正在检查并清理虚拟副屏驱动..."
    nsExec::ExecToLog '"${NATIVE_PS}" -NoProfile -ExecutionPolicy Bypass -File "$INSTDIR\vdd\uninstall-vdd.ps1" -Silent'
    Pop $0
  ${EndIf}

  SetRegView lastused
  ; Remove shortcuts
  Delete "$DESKTOP\${APP_NAME}.lnk"
  Delete "$SMPROGRAMS\${APP_NAME}\${APP_NAME}.lnk"
  Delete "$SMPROGRAMS\${APP_NAME}\安装虚拟副屏驱动 (IddCx).lnk"
  Delete "$SMPROGRAMS\${APP_NAME}\卸载 ${APP_NAME}.lnk"
  RMDir "$SMPROGRAMS\${APP_NAME}"

  ; Delete only files shipped in this build. Preserve non-empty directories.
  !include "${PAYLOAD_CLEANUP}"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"

  ; Clean up registry keys
  DeleteRegKey HKLM "${UNINSTALL_REG_KEY}"
  DeleteRegKey HKLM "${APP_REG_KEY}"
SectionEnd
