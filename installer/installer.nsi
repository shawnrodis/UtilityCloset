; Utility Closet — Flutter installer (NSIS 3.x)
; Requires administrator (the app itself needs elevation for SFC/registry work).
; Installs to %PROGRAMFILES%\UtilityCloset.
; Flutter build: exe + utility_closet_core.dll + flutter_windows.dll
; + plugin DLLs + data/ folder must all be installed together.
; Admin behaviour: installer is admin AND the Windows runner manifest
; is patched to requireAdministrator in the workflow (see
; .github/workflows/windows.yml) — same as the egui app, which got
; elevation from its embedded manifest, not from a runtime re-launch.

!define APP_NAME "Utility Closet"
!define APP_VERSION "1.2.6"
!define APP_PUBLISHER "Shawn Rodis"
!define APP_URL "https://github.com/shawnrodis/UtilityCloset"
; CI passes /DBUILD_STAMP=<commit>; local builds stamp "local".
!ifndef BUILD_STAMP
  !define BUILD_STAMP "local"
!endif

Name "${APP_NAME} ${APP_VERSION}"
; VERSIONINFO so the unsigned installer/uninstaller at least
; identify themselves (Defender false-positive hardening).
VIProductVersion "1.2.6.0"
VIAddVersionKey "CompanyName" "${APP_PUBLISHER}"
VIAddVersionKey "FileDescription" "${APP_NAME} Setup"
VIAddVersionKey "FileVersion" "${APP_VERSION}"
VIAddVersionKey "ProductName" "${APP_NAME}"
VIAddVersionKey "ProductVersion" "${APP_VERSION}"
VIAddVersionKey "LegalCopyright" "${APP_PUBLISHER}"
OutFile "UtilityCloset-Setup-v${APP_VERSION}.exe"
InstallDir "$PROGRAMFILES\UtilityCloset"
RequestExecutionLevel admin
ShowInstDetails show
; Solid LZMA: one compressed stream for the whole payload,
; smaller download than the default zlib.
SetCompressor /SOLID lzma

!include "MUI2.nsh"
!define MUI_ICON "..\assets\UtilityCloset4.ico"
!define MUI_UNICON "..\assets\UtilityCloset4.ico"
!define MUI_ABORTWARNING
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\utility_closet_flutter.exe"
!define MUI_FINISHPAGE_RUN_TEXT "Launch ${APP_NAME}"
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

Section "${APP_NAME}" SecApp
  SectionIn RO
  SetOutPath "$INSTDIR"
  ; Keep the previous exe until the new one is verified in
  ; place: if extraction is blocked/quarantined mid-install,
  ; restore it instead of leaving no app behind.
  IfFileExists "$INSTDIR\utility_closet_flutter.exe" 0 +2
    CopyFiles /SILENT "$INSTDIR\utility_closet_flutter.exe" "$INSTDIR\utility_closet_flutter.exe.old"
  File /r "staging\*.*"
  ; Verify the new exe is really there before dropping .old.
  ; If extraction left no exe, restore .old; if that copy
  ; fails too, KEEP .old (never delete the last copy).
  IfFileExists "$INSTDIR\utility_closet_flutter.exe" exe_ok 0
    IfFileExists "$INSTDIR\utility_closet_flutter.exe.old" 0 exe_done
      CopyFiles /SILENT "$INSTDIR\utility_closet_flutter.exe.old" "$INSTDIR\utility_closet_flutter.exe"
      IfFileExists "$INSTDIR\utility_closet_flutter.exe" exe_ok exe_done
  exe_ok:
    Delete "$INSTDIR\utility_closet_flutter.exe.old"
  exe_done:
  Delete "$INSTDIR\UtilityCloset.exe"
  ; Build marker / build stamp: version, compile date/time,
  ; and the CI commit (BUILD_STAMP, passed by the workflow).
  ; The update helper logs it as proof evidence but never
  ; rests proof on this stamp alone — a same-version
  ; reinstall of the same asset rewrites it byte-identically
  ; and must still land.
  FileOpen $0 "$INSTDIR\version.txt" w
  FileWrite $0 "${APP_VERSION} ${__DATE__} ${__TIME__} ${BUILD_STAMP}"
  FileClose $0
  WriteUninstaller "$INSTDIR\Uninstall.exe"

  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\UtilityCloset" "DisplayName" "${APP_NAME}"
  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\UtilityCloset" "DisplayVersion" "${APP_VERSION}"
  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\UtilityCloset" "Publisher" "${APP_PUBLISHER}"
  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\UtilityCloset" "URLInfoAbout" "${APP_URL}"
  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\UtilityCloset" "UninstallString" "$\"$INSTDIR\Uninstall.exe$\""
  WriteRegStr HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\UtilityCloset" "DisplayIcon" "$INSTDIR\utility_closet_flutter.exe"
  WriteRegDWORD HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\UtilityCloset" "EstimatedSize" 22000

  CreateDirectory "$SMPROGRAMS\${APP_NAME}"
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\${APP_NAME}.lnk" "$INSTDIR\utility_closet_flutter.exe" "" "$INSTDIR\utility_closet_flutter.exe" 0
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\Uninstall.lnk" "$INSTDIR\Uninstall.exe" "" "$INSTDIR\Uninstall.exe" 0
  Exec 'ie4uinit.exe -show'

  Delete "$SMPROGRAMS\The Utility Closet\*.lnk"
  RMDir "$SMPROGRAMS\The Utility Closet"
  Delete "$DESKTOP\The Utility Closet.lnk"
SectionEnd

Section "Desktop Icon" SecDesktop
  CreateShortcut "$DESKTOP\${APP_NAME}.lnk" "$INSTDIR\utility_closet_flutter.exe" "" "$INSTDIR\utility_closet_flutter.exe" 0
  Delete "$DESKTOP\The Utility Closet.lnk"
SectionEnd

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${SecApp} "Installs the application and adds Start Menu shortcuts."
  !insertmacro MUI_DESCRIPTION_TEXT ${SecDesktop} "Adds a Utility Closet icon to your desktop."
!insertmacro MUI_FUNCTION_DESCRIPTION_END

Section "Uninstall"
  Delete "$INSTDIR\utility_closet_flutter.exe"
  Delete "$INSTDIR\UtilityCloset.exe"
  Delete "$INSTDIR\utility_closet_core.dll"
  Delete "$INSTDIR\flutter_windows.dll"
  Delete "$INSTDIR\version.txt"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir /r "$INSTDIR\data"
  RMDir "$INSTDIR"

  DeleteRegKey HKLM "Software\Microsoft\Windows\CurrentVersion\Uninstall\UtilityCloset"

  Delete "$SMPROGRAMS\${APP_NAME}\${APP_NAME}.lnk"
  Delete "$SMPROGRAMS\${APP_NAME}\Uninstall.lnk"
  RMDir "$SMPROGRAMS\${APP_NAME}"
  Delete "$DESKTOP\${APP_NAME}.lnk"
  Delete "$SMSTARTUP\${APP_NAME}.lnk"
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "UtilityCloset"
  Delete "$SMPROGRAMS\The Utility Closet\*.lnk"
  RMDir "$SMPROGRAMS\The Utility Closet"
  Delete "$DESKTOP\The Utility Closet.lnk"
SectionEnd
