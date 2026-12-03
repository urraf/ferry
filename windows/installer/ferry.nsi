; Ferry for Windows: installer (NSIS 3, MUI2). Built by windows/build.sh:
;   makensis -DARCH=x64|arm64 -DSRCDIR=<dir with Ferry.exe> -DOUTFILE=<setup.exe> installer/ferry.nsi
;
; Per-machine install into Program Files (UAC prompt). Adds Windows Firewall rules so phones and
; Macs can reach Ferry on every network profile (including "Public"), Start menu / optional Desktop
; shortcuts, Explorer "Send to" + right-click "Send with Ferry", and optional Start with Windows.

Unicode true
ManifestDPIAware true
SetCompressor /SOLID lzma

!ifndef ARCH
  !define ARCH x64
!endif
!ifndef SRCDIR
  !error "SRCDIR (folder containing the published Ferry.exe) must be defined"
!endif
!ifndef OUTFILE
  !define OUTFILE "Ferry-setup.exe"
!endif
!ifndef VERSION
  !define VERSION "1.1.0"
!endif

!define APPNAME "Ferry"
!define PUBLISHER "Ferry"
!define UNINSTKEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\Ferry"
!define RUNKEY "Software\Microsoft\Windows\CurrentVersion\Run"
!define FWRULE "Ferry"

!include "MUI2.nsh"
!include "LogicLib.nsh"
!include "x64.nsh"
!include "FileFunc.nsh"

Name "${APPNAME}"
Caption "${APPNAME} ${VERSION} Setup"
OutFile "${OUTFILE}"
InstallDir "$PROGRAMFILES64\${APPNAME}"
InstallDirRegKey HKLM "${UNINSTKEY}" "InstallLocation"
RequestExecutionLevel admin
BrandingText "${APPNAME} ${VERSION} (${ARCH})"

VIProductVersion "${VERSION}.0"
VIAddVersionKey "ProductName" "${APPNAME}"
VIAddVersionKey "FileDescription" "${APPNAME} Setup"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "${PUBLISHER}"

!define MUI_ICON "..\Ferry.App\Assets\ferry.ico"
!define MUI_UNICON "..\Ferry.App\Assets\ferry.ico"
!define MUI_WELCOMEFINISHPAGE_BITMAP "nsis-welcome.bmp"
!define MUI_UNWELCOMEFINISHPAGE_BITMAP "nsis-welcome.bmp"
!define MUI_HEADERIMAGE
!define MUI_HEADERIMAGE_RIGHT
!define MUI_HEADERIMAGE_BITMAP "nsis-header.bmp"
!define MUI_HEADERIMAGE_UNBITMAP "nsis-header.bmp"
!define MUI_ABORTWARNING
!define MUI_COMPONENTSPAGE_NODESC

!define MUI_WELCOMEPAGE_TITLE "Welcome to ${APPNAME}"
!define MUI_WELCOMEPAGE_TEXT "Ferry sends files, folders, text and links between this PC, your phone and your Mac over Wi-Fi or a hotspot, like AirDrop. No internet or account is needed.$\r$\n$\r$\nSetup will install ${APPNAME} ${VERSION} and allow it through Windows Firewall so nearby devices can send to this PC.$\r$\n$\r$\nClick Next to continue."
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN
!define MUI_FINISHPAGE_RUN_TEXT "Launch Ferry"
!define MUI_FINISHPAGE_RUN_FUNCTION LaunchFerry
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "English"

; ------------------------------------------------------------------ helpers

!macro CloseFerry
  ; Ferry keeps running in the tray; close it so Ferry.exe can be replaced / removed.
  nsExec::Exec '"$SYSDIR\taskkill.exe" /IM Ferry.exe /F'
  Pop $0
  Sleep 500
!macroend

!macro RemoveFirewallRules
  nsExec::Exec '"$SYSDIR\netsh.exe" advfirewall firewall delete rule name="${FWRULE}"'
  Pop $0
!macroend

Function .onInit
  ${If} "${ARCH}" == "arm64"
    ${IfNot} ${IsNativeARM64}
      MessageBox MB_ICONSTOP "This is the Ferry installer for ARM64 Windows. Please use Ferry-1.1-windows-setup.exe on this PC."
      Abort
    ${EndIf}
  ${Else}
    ${IfNot} ${RunningX64}
      MessageBox MB_ICONSTOP "Ferry needs 64-bit Windows 10 or 11."
      Abort
    ${EndIf}
  ${EndIf}
  SetRegView 64
  SetShellVarContext all
FunctionEnd

Function LaunchFerry
  ; Setup runs elevated; start Ferry through Explorer so it runs as the normal (non-admin) user,
  ; otherwise drag and drop from Explorer into the window would be blocked.
  Exec '"$WINDIR\explorer.exe" "$INSTDIR\Ferry.exe"'
FunctionEnd

; ------------------------------------------------------------------ sections

Section "Ferry (required)" SecCore
  SectionIn RO
  !insertmacro CloseFerry
  SetOutPath "$INSTDIR"
  File "${SRCDIR}\Ferry.exe"

  ; Windows Firewall: allow Ferry.exe in on every profile (Domain, Private, Public), TCP and UDP.
  ; TCP 47000 = transfers, UDP 47001 = discovery beacon, UDP 5353 = mDNS. Rules are per-program, so
  ; the fallback port Ferry picks when 47000 is busy is covered too.
  !insertmacro RemoveFirewallRules
  DetailPrint "Adding Windows Firewall rules..."
  nsExec::ExecToLog '"$SYSDIR\netsh.exe" advfirewall firewall add rule name="${FWRULE}" dir=in action=allow program="$INSTDIR\Ferry.exe" enable=yes profile=any protocol=TCP description="Ferry: receive files from nearby devices"'
  Pop $0
  nsExec::ExecToLog '"$SYSDIR\netsh.exe" advfirewall firewall add rule name="${FWRULE}" dir=in action=allow program="$INSTDIR\Ferry.exe" enable=yes profile=any protocol=UDP description="Ferry: find nearby devices"'
  Pop $0

  ; Start menu (all users)
  CreateShortCut "$SMPROGRAMS\Ferry.lnk" "$INSTDIR\Ferry.exe" "" "$INSTDIR\Ferry.exe" 0 SW_SHOWNORMAL "" "Send files to nearby devices"

  ; Uninstaller + Apps & features entry
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  WriteRegStr HKLM "${UNINSTKEY}" "DisplayName" "${APPNAME}"
  WriteRegStr HKLM "${UNINSTKEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKLM "${UNINSTKEY}" "Publisher" "${PUBLISHER}"
  WriteRegStr HKLM "${UNINSTKEY}" "DisplayIcon" "$INSTDIR\Ferry.exe,0"
  WriteRegStr HKLM "${UNINSTKEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKLM "${UNINSTKEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegStr HKLM "${UNINSTKEY}" "QuietUninstallString" '"$INSTDIR\Uninstall.exe" /S'
  WriteRegDWORD HKLM "${UNINSTKEY}" "NoModify" 1
  WriteRegDWORD HKLM "${UNINSTKEY}" "NoRepair" 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD HKLM "${UNINSTKEY}" "EstimatedSize" "$0"
SectionEnd

Section "Send with Ferry in Explorer (right-click and Send to)" SecExplorer
  ; Right-click "Send with Ferry" on files and folders. Explorer starts one Ferry.exe per selected
  ; item; each forwards to the running Ferry, which collects them (700 ms window) into one
  ; "Send N files to..." chooser. MultiSelectModel=Player lifts Explorer's 15-item limit.
  WriteRegStr HKLM "Software\Classes\*\shell\Ferry" "MUIVerb" "Send with Ferry"
  WriteRegStr HKLM "Software\Classes\*\shell\Ferry" "Icon" '"$INSTDIR\Ferry.exe",0'
  WriteRegStr HKLM "Software\Classes\*\shell\Ferry" "MultiSelectModel" "Player"
  WriteRegStr HKLM "Software\Classes\*\shell\Ferry\command" "" '"$INSTDIR\Ferry.exe" --send "%1"'
  WriteRegStr HKLM "Software\Classes\Directory\shell\Ferry" "MUIVerb" "Send with Ferry"
  WriteRegStr HKLM "Software\Classes\Directory\shell\Ferry" "Icon" '"$INSTDIR\Ferry.exe",0'
  WriteRegStr HKLM "Software\Classes\Directory\shell\Ferry" "MultiSelectModel" "Player"
  WriteRegStr HKLM "Software\Classes\Directory\shell\Ferry\command" "" '"$INSTDIR\Ferry.exe" --send "%1"'

  ; "Send to > Ferry" (SendTo is per user: added for the user running Setup).
  SetShellVarContext current
  CreateShortCut "$SENDTO\Ferry.lnk" "$INSTDIR\Ferry.exe" "--send" "$INSTDIR\Ferry.exe" 0 SW_SHOWNORMAL "" "Send with Ferry"
  SetShellVarContext all
SectionEnd

Section "Desktop shortcut" SecDesktop
  CreateShortCut "$DESKTOP\Ferry.lnk" "$INSTDIR\Ferry.exe" "" "$INSTDIR\Ferry.exe" 0 SW_SHOWNORMAL "" "Send files to nearby devices"
SectionEnd

Section "Start Ferry with Windows (in the tray)" SecStartup
  ; Same value Ferry's own Settings toggle writes (HKCU, so per user).
  WriteRegStr HKCU "${RUNKEY}" "Ferry" '"$INSTDIR\Ferry.exe" --background'
SectionEnd

; ------------------------------------------------------------------ uninstaller

Function un.onInit
  SetRegView 64
  SetShellVarContext all
FunctionEnd

Section "Uninstall"
  !insertmacro CloseFerry
  !insertmacro RemoveFirewallRules

  Delete "$INSTDIR\Ferry.exe"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"

  Delete "$SMPROGRAMS\Ferry.lnk"
  Delete "$DESKTOP\Ferry.lnk"
  SetShellVarContext current
  Delete "$SENDTO\Ferry.lnk"
  Delete "$DESKTOP\Ferry.lnk"
  SetShellVarContext all

  DeleteRegKey HKLM "Software\Classes\*\shell\Ferry"
  DeleteRegKey HKLM "Software\Classes\Directory\shell\Ferry"
  DeleteRegValue HKCU "${RUNKEY}" "Ferry"
  DeleteRegKey HKLM "${UNINSTKEY}"
  ; Received files (Downloads\Ferry) and settings (%APPDATA%\Ferry) are left in place.
SectionEnd
