Unicode true
ManifestDPIAware true
ManifestSupportedOS all
SetCompressor /SOLID lzma
SetCompressorDictSize 32

!ifndef APP_VERSION
  !error "APP_VERSION must be defined"
!endif
!ifndef STAGE_DIR
  !error "STAGE_DIR must be defined"
!endif
!ifndef OUT_FILE
  !error "OUT_FILE must be defined"
!endif
!ifndef ASSETS_DIR
  !define ASSETS_DIR "assets"
!endif
!ifndef APP_VERSION_QUAD
  !define APP_VERSION_QUAD "${APP_VERSION}.0"
!endif

!define APP_NAME "Bloody OBS"
!define APP_SLUG "Bloody-OBS"
!define APP_EXE "bloody-obs.exe"
!define APP_PUBLISHER "Bloody OBS"
!define REG_APP_KEY "Software\Bloody-OBS"
!define REG_UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\Bloody-OBS"
!define REG_APP_PATHS_KEY "Software\Microsoft\Windows\CurrentVersion\App Paths\bloody-obs.exe"
!define REG_VCAM_INPROC_KEY "Software\Classes\CLSID\{C5A1D5B0-ACA1-42A8-8931-5948F7E112D7}\InprocServer32"

!define MULTIUSER_EXECUTIONLEVEL Highest
!define MULTIUSER_MUI
!define MULTIUSER_INSTALLMODE_COMMANDLINE
!define MULTIUSER_USE_PROGRAMFILES64
!define MULTIUSER_INSTALLMODE_INSTDIR "${APP_SLUG}"
!define MULTIUSER_INSTALLMODE_DEFAULT_REGISTRY_KEY "${REG_APP_KEY}"
!define MULTIUSER_INSTALLMODE_DEFAULT_REGISTRY_VALUENAME "InstallMode"
!define MULTIUSER_INSTALLMODE_INSTDIR_REGISTRY_KEY "${REG_APP_KEY}"
!define MULTIUSER_INSTALLMODE_INSTDIR_REGISTRY_VALUENAME "InstallDir"

!include "MultiUser.nsh"
!include "MUI2.nsh"
!include "x64.nsh"
!include "WinVer.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"
!include "Sections.nsh"

Name "${APP_NAME} ${APP_VERSION}"
OutFile "${OUT_FILE}"
BrandingText "${APP_NAME} ${APP_VERSION}"
ShowInstDetails show
ShowUninstDetails show

VIProductVersion "${APP_VERSION_QUAD}"
VIFileVersion "${APP_VERSION_QUAD}"

!define MUI_ABORTWARNING
!define MUI_ICON "${ASSETS_DIR}\bloody-obs.ico"
!define MUI_UNICON "${ASSETS_DIR}\bloody-obs.ico"
!define MUI_HEADERIMAGE
!define MUI_HEADERIMAGE_RIGHT
!define MUI_HEADERIMAGE_BITMAP "${ASSETS_DIR}\wizard_header.bmp"
!define MUI_HEADERIMAGE_UNBITMAP "${ASSETS_DIR}\wizard_header.bmp"
!define MUI_WELCOMEFINISHPAGE_BITMAP "${ASSETS_DIR}\wizard_welcome.bmp"
!define MUI_UNWELCOMEFINISHPAGE_BITMAP "${ASSETS_DIR}\wizard_welcome.bmp"
!define MUI_FINISHPAGE_RUN
!define MUI_FINISHPAGE_RUN_FUNCTION LaunchBloodyObs

!insertmacro MUI_PAGE_WELCOME
!define MULTIUSER_PAGE_CUSTOMFUNCTION_LEAVE RestoreCommandLineInstallDir
!insertmacro MULTIUSER_PAGE_INSTALLMODE
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_UNPAGE_FINISH

!insertmacro MUI_LANGUAGE "English"
!insertmacro MUI_LANGUAGE "Russian"

VIAddVersionKey /LANG=${LANG_ENGLISH} "ProductName" "${APP_NAME}"
VIAddVersionKey /LANG=${LANG_ENGLISH} "CompanyName" "${APP_PUBLISHER}"
VIAddVersionKey /LANG=${LANG_ENGLISH} "FileDescription" "${APP_NAME} Setup"
VIAddVersionKey /LANG=${LANG_ENGLISH} "FileVersion" "${APP_VERSION_QUAD}"
VIAddVersionKey /LANG=${LANG_ENGLISH} "ProductVersion" "${APP_VERSION}"
VIAddVersionKey /LANG=${LANG_ENGLISH} "LegalCopyright" "${APP_PUBLISHER}"
VIAddVersionKey /LANG=${LANG_ENGLISH} "OriginalFilename" "Bloody-OBS-Setup-${APP_VERSION}-x64.exe"

VIAddVersionKey /LANG=${LANG_RUSSIAN} "ProductName" "${APP_NAME}"
VIAddVersionKey /LANG=${LANG_RUSSIAN} "CompanyName" "${APP_PUBLISHER}"
VIAddVersionKey /LANG=${LANG_RUSSIAN} "FileDescription" "Установщик ${APP_NAME}"
VIAddVersionKey /LANG=${LANG_RUSSIAN} "FileVersion" "${APP_VERSION_QUAD}"
VIAddVersionKey /LANG=${LANG_RUSSIAN} "ProductVersion" "${APP_VERSION}"
VIAddVersionKey /LANG=${LANG_RUSSIAN} "LegalCopyright" "${APP_PUBLISHER}"
VIAddVersionKey /LANG=${LANG_RUSSIAN} "OriginalFilename" "Bloody-OBS-Setup-${APP_VERSION}-x64.exe"

LangString SEC_CORE_NAME ${LANG_ENGLISH} "Bloody OBS (required)"
LangString SEC_CORE_NAME ${LANG_RUSSIAN} "Bloody OBS (обязательно)"

LangString SEC_CORE_DESC ${LANG_ENGLISH} "Core Bloody OBS application, runtime manifest, and uninstaller."
LangString SEC_CORE_DESC ${LANG_RUSSIAN} "Основное приложение Bloody OBS, манифест и деинсталлятор."

LangString SEC_DESKTOP_NAME ${LANG_ENGLISH} "Desktop Shortcut"
LangString SEC_DESKTOP_NAME ${LANG_RUSSIAN} "Ярлык на рабочем столе"

LangString SEC_DESKTOP_DESC ${LANG_ENGLISH} "Create a Bloody OBS shortcut on the desktop."
LangString SEC_DESKTOP_DESC ${LANG_RUSSIAN} "Создать ярлык Bloody OBS на рабочем столе."

LangString MSG_X64_REQUIRED ${LANG_ENGLISH} "Bloody OBS requires 64-bit Windows 10 or Windows 11."
LangString MSG_X64_REQUIRED ${LANG_RUSSIAN} "Для работы Bloody OBS требуется 64-разрядная Windows 10 или Windows 11."

LangString MSG_WIN10_REQUIRED ${LANG_ENGLISH} "Bloody OBS requires Windows 10 (64-bit) or later."
LangString MSG_WIN10_REQUIRED ${LANG_RUSSIAN} "Для работы Bloody OBS требуется Windows 10 (64-бит) или новее."

LangString MSG_APP_RUNNING ${LANG_ENGLISH} "Bloody OBS is currently running. Close it and select Retry to continue, or Cancel to abort."
LangString MSG_APP_RUNNING ${LANG_RUSSIAN} "Bloody OBS сейчас запущен. Закройте программу и нажмите «Повтор», либо «Отмена» для выхода."

LangString MSG_VCAM_LOCKED ${LANG_ENGLISH} "The Virtual Camera filter is currently in use by another application (such as Discord, Zoom, or a browser). Close that application and select Retry, or Cancel to abort."
LangString MSG_VCAM_LOCKED ${LANG_RUSSIAN} "Фильтр виртуальной камеры используется другим приложением (например, Discord, Zoom или браузером). Закройте его и нажмите «Повтор», либо «Отмена» для выхода."

!if /FileExists "${STAGE_DIR}\plugins\bloody_vcam_dshow.dll"
LangString SEC_VCAM_NAME ${LANG_ENGLISH} "Virtual Camera (DirectShow)"
LangString SEC_VCAM_NAME ${LANG_RUSSIAN} "Виртуальная камера (DirectShow)"

LangString SEC_VCAM_DESC ${LANG_ENGLISH} "Install and register the Bloody-OBS Virtual Camera filter for Discord, Zoom, browsers, and conferencing apps."
LangString SEC_VCAM_DESC ${LANG_RUSSIAN} "Установить и зарегистрировать фильтр виртуальной камеры Bloody-OBS для Discord, Zoom, браузеров и видеозвонков."

LangString MSG_VCAM_REG_FAILED ${LANG_ENGLISH} "Bloody OBS was installed, but Virtual Camera registration returned an error. You can register plugins\bloody_vcam_dshow.dll manually with regsvr32."
LangString MSG_VCAM_REG_FAILED ${LANG_RUSSIAN} "Bloody OBS установлен, но регистрация виртуальной камеры завершилась с ошибкой. Зарегистрировать plugins\bloody_vcam_dshow.dll можно вручную через regsvr32."
!endif

LangString MSG_REMOVE_USER_DATA ${LANG_ENGLISH} "Also remove your Bloody OBS profiles, scene collections, settings, and browser cache?$\r$\n$\r$\nSelect No to keep your data for future installations."
LangString MSG_REMOVE_USER_DATA ${LANG_RUSSIAN} "Удалить также профили, коллекции сцен, настройки и кеш браузера Bloody OBS?$\r$\n$\r$\nВыберите «Нет», чтобы сохранить данные для следующих установок."

LangString SHORTCUT_UNINSTALL ${LANG_ENGLISH} "Uninstall Bloody OBS"
LangString SHORTCUT_UNINSTALL ${LANG_RUSSIAN} "Удалить Bloody OBS"

Var CommandLineInstallDir
Var UninstOwnsShared

Function .onInit
  SetRegView 64
  ${IfNot} ${RunningX64}
    ${IfNot} ${Silent}
      MessageBox MB_OK|MB_ICONSTOP "$(MSG_X64_REQUIRED)"
    ${EndIf}
    SetErrorLevel 216
    Abort
  ${EndIf}
  ${IfNot} ${AtLeastWin10}
    ${IfNot} ${Silent}
      MessageBox MB_OK|MB_ICONSTOP "$(MSG_WIN10_REQUIRED)"
    ${EndIf}
    SetErrorLevel 1150
    Abort
  ${EndIf}
  StrCpy $CommandLineInstallDir $INSTDIR
  !insertmacro MULTIUSER_INIT
  ${If} $CommandLineInstallDir != ""
    StrCpy $INSTDIR $CommandLineInstallDir
  ${EndIf}
FunctionEnd

Function RestoreCommandLineInstallDir
  ${If} $CommandLineInstallDir != ""
    StrCpy $INSTDIR $CommandLineInstallDir
  ${EndIf}
FunctionEnd

Function un.onInit
  SetRegView 64
  StrCpy $R0 $INSTDIR
  !insertmacro MULTIUSER_UNINIT
  StrCpy $R1 ""
  ${UnStrStr} $R1 $MultiUser.Parameters "/AllUsers"
  StrCpy $R2 ""
  ${UnStrStr} $R2 $MultiUser.Parameters "/CurrentUser"
  ${If} $R1 == ""
  ${AndIf} $R2 == ""
  ${AndIf} $R0 != ""
    ReadRegStr $R3 HKCU "${REG_APP_KEY}" "InstallDir"
    ${If} $R3 == $R0
      Call un.MultiUser.InstallMode.CurrentUser
    ${Else}
      ReadRegStr $R3 HKLM "${REG_APP_KEY}" "InstallDir"
      ${If} $R3 == $R0
        Call un.MultiUser.InstallMode.AllUsers
      ${EndIf}
    ${EndIf}
  ${EndIf}
  ${If} $R0 != ""
    StrCpy $INSTDIR $R0
  ${EndIf}
  ReadRegStr $R3 SHCTX "${REG_APP_KEY}" "InstallDir"
  ${If} $R3 == ""
  ${OrIf} $R3 == $INSTDIR
    StrCpy $UninstOwnsShared "1"
  ${Else}
    StrCpy $UninstOwnsShared "0"
  ${EndIf}
FunctionEnd

Function EnsureAppClosed
  retry_app_check:
  StrCpy $2 ""
  ${DisableX64FSRedirection}
  nsExec::ExecToStack '"$SYSDIR\tasklist.exe" /FI "IMAGENAME eq ${APP_EXE}" /NH /FO CSV'
  Pop $0
  Pop $1
  ${EnableX64FSRedirection}
  ${If} $0 == 0
    ${StrStr} $2 $1 "${APP_EXE}"
  ${EndIf}
  ${If} $2 == ""
  ${AndIf} ${FileExists} "$INSTDIR\${APP_EXE}"
    ClearErrors
    FileOpen $3 "$INSTDIR\${APP_EXE}" a
    ${If} ${Errors}
      StrCpy $2 "locked"
    ${Else}
      FileClose $3
    ${EndIf}
  ${EndIf}
  ${If} $2 != ""
    ${If} ${Silent}
      SetErrorLevel 32
      Abort
    ${EndIf}
    MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(MSG_APP_RUNNING)" IDRETRY retry_app_check
    SetErrorLevel 32
    Abort
  ${EndIf}
FunctionEnd

Function un.EnsureAppClosed
  un_retry_app_check:
  StrCpy $2 ""
  ${DisableX64FSRedirection}
  nsExec::ExecToStack '"$SYSDIR\tasklist.exe" /FI "IMAGENAME eq ${APP_EXE}" /NH /FO CSV'
  Pop $0
  Pop $1
  ${EnableX64FSRedirection}
  ${If} $0 == 0
    ${UnStrStr} $2 $1 "${APP_EXE}"
  ${EndIf}
  ${If} $2 == ""
  ${AndIf} ${FileExists} "$INSTDIR\${APP_EXE}"
    ClearErrors
    FileOpen $3 "$INSTDIR\${APP_EXE}" a
    ${If} ${Errors}
      StrCpy $2 "locked"
    ${Else}
      FileClose $3
    ${EndIf}
  ${EndIf}
  ${If} $2 != ""
    ${If} ${Silent}
      SetErrorLevel 32
      Abort
    ${EndIf}
    MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(MSG_APP_RUNNING)" IDRETRY un_retry_app_check
    SetErrorLevel 32
    Abort
  ${EndIf}
FunctionEnd

!if /FileExists "${STAGE_DIR}\plugins\bloody_vcam_dshow.dll"
Function EnsureVcamUnlocked
  retry_vcam_check:
  ${If} ${FileExists} "$INSTDIR\plugins\bloody_vcam_dshow.dll"
    ClearErrors
    FileOpen $3 "$INSTDIR\plugins\bloody_vcam_dshow.dll" a
    ${If} ${Errors}
      ${If} ${Silent}
        SetErrorLevel 32
        Abort
      ${EndIf}
      MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(MSG_VCAM_LOCKED)" IDRETRY retry_vcam_check
      SetErrorLevel 32
      Abort
    ${Else}
      FileClose $3
    ${EndIf}
  ${EndIf}
FunctionEnd
!endif

Function un.EnsureVcamUnlocked
  un_retry_vcam_check:
  ${If} ${FileExists} "$INSTDIR\plugins\bloody_vcam_dshow.dll"
    ClearErrors
    FileOpen $3 "$INSTDIR\plugins\bloody_vcam_dshow.dll" a
    ${If} ${Errors}
      ${If} ${Silent}
        SetErrorLevel 32
        Abort
      ${EndIf}
      MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(MSG_VCAM_LOCKED)" IDRETRY un_retry_vcam_check
      SetErrorLevel 32
      Abort
    ${Else}
      FileClose $3
    ${EndIf}
  ${EndIf}
FunctionEnd

Function LaunchBloodyObs
  SetOutPath "$INSTDIR"
  ${If} $MultiUser.Privileges == "Admin"
    Exec '"$WINDIR\explorer.exe" "$INSTDIR\${APP_EXE}"'
  ${Else}
    Exec '"$INSTDIR\${APP_EXE}"'
  ${EndIf}
FunctionEnd

Section "$(SEC_CORE_NAME)" SecCore
  SectionIn RO
  Call EnsureInstallReady

  SetOutPath "$INSTDIR"
  SetOverwrite on
  File "${STAGE_DIR}\${APP_EXE}"
  File "${STAGE_DIR}\${APP_EXE}.manifest"
  File "${ASSETS_DIR}\bloody-obs.ico"

  !if /FileExists "${STAGE_DIR}\bloody_servo_bridge.dll"
    File "${STAGE_DIR}\bloody_servo_bridge.dll"
  !else
    Delete "$INSTDIR\bloody_servo_bridge.dll"
  !endif

  !if /FileExists "${STAGE_DIR}\extra_plugins_install.nsh"
    !include "${STAGE_DIR}\extra_plugins_install.nsh"
  !endif

  WriteUninstaller "$INSTDIR\uninstall.exe"

  CreateDirectory "$SMPROGRAMS\${APP_NAME}"
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\${APP_NAME}.lnk" "$INSTDIR\${APP_EXE}" "" "$INSTDIR\bloody-obs.ico" 0
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\$(SHORTCUT_UNINSTALL).lnk" "$INSTDIR\uninstall.exe" "/$MultiUser.InstallMode" "$INSTDIR\bloody-obs.ico" 0

  WriteRegStr SHCTX "${REG_APP_KEY}" "InstallDir" "$INSTDIR"
  WriteRegStr SHCTX "${REG_APP_KEY}" "InstallMode" "$MultiUser.InstallMode"
  WriteRegStr SHCTX "${REG_APP_KEY}" "Version" "${APP_VERSION}"

  WriteRegStr SHCTX "${REG_APP_PATHS_KEY}" "" "$INSTDIR\${APP_EXE}"
  WriteRegStr SHCTX "${REG_APP_PATHS_KEY}" "Path" "$INSTDIR"

  WriteRegStr SHCTX "${REG_UNINSTALL_KEY}" "DisplayName" "${APP_NAME}"
  WriteRegStr SHCTX "${REG_UNINSTALL_KEY}" "DisplayVersion" "${APP_VERSION}"
  WriteRegStr SHCTX "${REG_UNINSTALL_KEY}" "Publisher" "${APP_PUBLISHER}"
  WriteRegStr SHCTX "${REG_UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\bloody-obs.ico"
  WriteRegStr SHCTX "${REG_UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr SHCTX "${REG_UNINSTALL_KEY}" "UninstallString" '"$INSTDIR\uninstall.exe" /$MultiUser.InstallMode'
  WriteRegStr SHCTX "${REG_UNINSTALL_KEY}" "QuietUninstallString" '"$INSTDIR\uninstall.exe" /$MultiUser.InstallMode /S'
  WriteRegDWORD SHCTX "${REG_UNINSTALL_KEY}" "NoModify" 1
  WriteRegDWORD SHCTX "${REG_UNINSTALL_KEY}" "NoRepair" 1
SectionEnd

!if /FileExists "${STAGE_DIR}\plugins\bloody_vcam_dshow.dll"
Section "$(SEC_VCAM_NAME)" SecVcam
  SetOutPath "$INSTDIR\plugins"
  SetOverwrite on
  File "${STAGE_DIR}\plugins\bloody_vcam_dshow.dll"

  ${DisableX64FSRedirection}
  ${If} $MultiUser.InstallMode == "AllUsers"
    nsExec::ExecToLog '"$SYSDIR\regsvr32.exe" /s "$INSTDIR\plugins\bloody_vcam_dshow.dll"'
  ${Else}
    nsExec::ExecToLog '"$SYSDIR\regsvr32.exe" /s /n /i:user "$INSTDIR\plugins\bloody_vcam_dshow.dll"'
  ${EndIf}
  Pop $0
  ${EnableX64FSRedirection}

  ${If} $0 != 0
    DetailPrint "$(MSG_VCAM_REG_FAILED)"
    ${If} ${Silent}
      SetErrorLevel 5
    ${Else}
      MessageBox MB_OK|MB_ICONEXCLAMATION "$(MSG_VCAM_REG_FAILED)"
    ${EndIf}
  ${EndIf}
  SetOutPath "$INSTDIR"
SectionEnd
!endif

Section "$(SEC_DESKTOP_NAME)" SecDesktop
  SetOutPath "$INSTDIR"
  CreateShortcut "$DESKTOP\${APP_NAME}.lnk" "$INSTDIR\${APP_EXE}" "" "$INSTDIR\bloody-obs.ico" 0
SectionEnd

Section -FinishRegistry
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD SHCTX "${REG_UNINSTALL_KEY}" "EstimatedSize" "$0"
SectionEnd

Function EnsureInstallReady
  Call EnsureAppClosed
  !if /FileExists "${STAGE_DIR}\plugins\bloody_vcam_dshow.dll"
    ${If} ${SectionIsSelected} ${SecVcam}
      Call EnsureVcamUnlocked
    ${EndIf}
  !endif
FunctionEnd

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${SecCore} "$(SEC_CORE_DESC)"
  !if /FileExists "${STAGE_DIR}\plugins\bloody_vcam_dshow.dll"
    !insertmacro MUI_DESCRIPTION_TEXT ${SecVcam} "$(SEC_VCAM_DESC)"
  !endif
  !insertmacro MUI_DESCRIPTION_TEXT ${SecDesktop} "$(SEC_DESKTOP_DESC)"
!insertmacro MUI_FUNCTION_DESCRIPTION_END

Section "Uninstall"
  Call un.EnsureAppClosed
  Call un.EnsureVcamUnlocked

  ${If} ${FileExists} "$INSTDIR\plugins\bloody_vcam_dshow.dll"
    ReadRegStr $0 SHCTX "${REG_VCAM_INPROC_KEY}" ""
    ${If} $0 == "$INSTDIR\plugins\bloody_vcam_dshow.dll"
      ${DisableX64FSRedirection}
      ${If} $MultiUser.InstallMode == "AllUsers"
        nsExec::ExecToLog '"$SYSDIR\regsvr32.exe" /s /u "$INSTDIR\plugins\bloody_vcam_dshow.dll"'
      ${Else}
        nsExec::ExecToLog '"$SYSDIR\regsvr32.exe" /s /u /n /i:user "$INSTDIR\plugins\bloody_vcam_dshow.dll"'
      ${EndIf}
      Pop $0
      ${EnableX64FSRedirection}
    ${EndIf}
    Delete "$INSTDIR\plugins\bloody_vcam_dshow.dll"
  ${EndIf}

  !if /FileExists "${STAGE_DIR}\extra_plugins_uninstall.nsh"
    !include "${STAGE_DIR}\extra_plugins_uninstall.nsh"
  !endif

  Delete "$INSTDIR\${APP_EXE}"
  Delete "$INSTDIR\${APP_EXE}.manifest"
  Delete "$INSTDIR\bloody-obs.ico"
  Delete "$INSTDIR\bloody_servo_bridge.dll"
  Delete "$INSTDIR\uninstall.exe"
  RMDir "$INSTDIR\plugins"
  RMDir "$INSTDIR"

  ${If} $UninstOwnsShared == "1"
    Delete "$SMPROGRAMS\${APP_NAME}\${APP_NAME}.lnk"
    Delete "$SMPROGRAMS\${APP_NAME}\$(SHORTCUT_UNINSTALL).lnk"
    RMDir "$SMPROGRAMS\${APP_NAME}"
    Delete "$DESKTOP\${APP_NAME}.lnk"

    DeleteRegKey SHCTX "${REG_UNINSTALL_KEY}"
    DeleteRegKey SHCTX "${REG_APP_PATHS_KEY}"
    DeleteRegKey SHCTX "${REG_APP_KEY}"
  ${EndIf}

  SetShellVarContext current
  StrCpy $0 ""
  ${UnStrStr} $0 $MultiUser.Parameters "/REMOVEUSERDATA"
  ${If} $0 != ""
    ${If} $PROFILE != ""
      RMDir /r "$PROFILE\.bloody-obs"
    ${EndIf}
    ${If} $LOCALAPPDATA != ""
      RMDir /r "$LOCALAPPDATA\bloody-obs-webview2"
    ${EndIf}
  ${ElseIfNot} ${Silent}
  ${AndIf} $UninstOwnsShared == "1"
    StrCpy $1 ""
    ${If} $PROFILE != ""
    ${AndIf} ${FileExists} "$PROFILE\.bloody-obs\*.*"
      StrCpy $1 "1"
    ${EndIf}
    ${If} $LOCALAPPDATA != ""
    ${AndIf} ${FileExists} "$LOCALAPPDATA\bloody-obs-webview2\*.*"
      StrCpy $1 "1"
    ${EndIf}
    ${If} $1 == "1"
      MessageBox MB_YESNO|MB_ICONQUESTION|MB_DEFBUTTON2 "$(MSG_REMOVE_USER_DATA)" IDNO skip_user_data
      ${If} $PROFILE != ""
        RMDir /r "$PROFILE\.bloody-obs"
      ${EndIf}
      ${If} $LOCALAPPDATA != ""
        RMDir /r "$LOCALAPPDATA\bloody-obs-webview2"
      ${EndIf}
      skip_user_data:
    ${EndIf}
  ${EndIf}
SectionEnd
