; OpenPath Windows offline installer template (generic, wrapper-agnostic).
; CI compiles this with pinned NSIS 3.10, appends the versioned trailer
; placeholder at EOF, and publishes OpenPath-Windows-Setup-Template.exe.
; Customization replaces only the trailer slot bytes; the template payload
; itself is never modified after compilation.
;
; Build-time overrides (pass with makensis -DKEY=VALUE):
;   REPO_ROOT            repo checkout root (defaults to ..\..)
;   BUILD_DIR            generated installer output and payload root
;   PAYLOAD_MANIFEST     built payload-manifest.json (defaults below)
;   EXTENSION_BUILD_DIR  firefox-extension build output root

Unicode true
ManifestDPIAware true
; A function nobody references is dead code: an unregistered page callback was
; exactly how the PIN prompt shipped broken (only warning 6010 noticed). Fail.
!pragma warning error 6010

!define PRODUCT_NAME "OpenPath"
!define PRODUCT_DESCRIPTION "Strict Internet Access Control - offline classroom installer"

!ifndef REPO_ROOT
    !define REPO_ROOT "..\.."
!endif
!ifndef BUILD_DIR
    !define BUILD_DIR "${REPO_ROOT}\windows\offline-installer\build"
!endif
!ifndef PAYLOAD_MANIFEST
    !define PAYLOAD_MANIFEST "${BUILD_DIR}\payload-manifest.json"
!endif
!ifndef EXTENSION_BUILD_DIR
    !define EXTENSION_BUILD_DIR "${REPO_ROOT}\firefox-extension\build"
!endif
!ifndef PAYLOADS_DIR
    !define PAYLOADS_DIR "${BUILD_DIR}\payloads"
!endif

; Phase 8e E2: FileFunc provides ${GetParameters}/${GetOptions} for the silent
; /DisableSmartAppControl opt-in.
!include "FileFunc.nsh"
!include "LogicLib.nsh"
!include "nsDialogs.nsh"

; The executable evidence lane reads a two-byte marker from %TEMP%. Keep the
; stage values stable and the exit value bounded to one byte; the marker must
; never contain configuration, command lines, or installer output.
!define OFFLINE_STATUS_SENTINEL 255
!define OFFLINE_STAGE_READ_TRAILER_START 10
!define OFFLINE_STAGE_READ_TRAILER_EXIT 11
!define OFFLINE_STAGE_READ_TRAILER_OK 12
!define OFFLINE_STAGE_READ_TRAILER_OUTPUT_PRESENT 13
!define OFFLINE_STAGE_READ_TRAILER_OUTPUT_MISSING 14
!define OFFLINE_STAGE_READ_TRAILER_MARKER_PRESENT 15
!define OFFLINE_STAGE_READ_TRAILER_MARKER_MISSING 16
!define OFFLINE_STAGE_EXTRACT_START 20
!define OFFLINE_STAGE_EXTRACT_OK 21
!define OFFLINE_STAGE_RUN_INSTALLER_START 30
!define OFFLINE_STAGE_RUN_INSTALLER_EXIT 31
!define OFFLINE_STATUS_EXEC_TIMEOUT 253
!define OFFLINE_STATUS_EXEC_ERROR 254
!define OFFLINE_STAGE_NATIVE_POWERSHELL_EXIT 5

Var NativePowerShellPath
Var SacPolicyState
Var DisableSmartAppControlFlag
Var SmartAppControlArgument
Var CommandLineParameters
Var SmartAppControlOptionValue
Var EnrollmentPinOptionValue
Var EnrollmentPinValue
Var EnrollmentPinErrorMessage
Var EnrollmentPinDialog
Var EnrollmentPinInputControl
Var EnrollmentPinErrorLabel
Var EnrollmentPinSchemaVersion
Var EnrollmentInstallArguments
Var EnrollmentPinExchangeExitCode
Var DeferredEnrollmentPinFilePath
Var EnrollmentPinFileState
Var EnrollmentPinExchangeOutcome
Var EnrollmentPinResolved
Var OfflineTrailerState
Var OfflineTrailerExitCode
Var InstallerFailureCode
Var InstallerFailurePhase
Var InstallerFailureMessage

Name "${PRODUCT_NAME}"
OutFile "${BUILD_DIR}\OpenPath-Windows-Setup.exe"
InstallDir "$TEMP\OpenPathOfflineSetup"
SetCompressor /SOLID lzma
RequestExecutionLevel admin

VIProductVersion "1.0.0.0"
VIAddVersionKey /LANG=1033 "ProductName" "${PRODUCT_NAME} Offline Installer Template"
VIAddVersionKey /LANG=1033 "FileDescription" "${PRODUCT_DESCRIPTION}"

Function .onInit
    InitPluginsDir
    StrCpy $INSTDIR "$PLUGINSDIR\OpenPathOfflineSetup"
    ; Leave only a bounded, non-sensitive stage marker for the executable
    ; evidence lane. Delete a marker left by an earlier failed attempt before
    ; this run starts so stale diagnostics cannot be mistaken for progress.
    Delete "$TEMP\OpenPathOfflineSetup-$EXEFILE-status.txt"
    Delete "$TEMP\OpenPathOfflineSetup-$EXEFILE-status-*.txt"
    Delete "$TEMP\OpenPathOfflineSetup-$EXEFILE-trailer-status.txt"
    Delete "$TEMP\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt"
    Delete "$TEMP\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt.code"
    Delete "$TEMP\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt.json"
    Delete "$TEMP\OpenPathOfflineSetup-$EXEFILE-installer-runtime.json"
    Delete "$INSTDIR\enrollment-pin-input.txt"
    Delete "$INSTDIR\deferred-enrollment-pin.txt"
    Delete "$INSTDIR\pin-exchange-result.json"
    Delete "$INSTDIR\offline-config-schema.txt"
    StrCpy $EnrollmentPinValue ""
    StrCpy $EnrollmentPinErrorMessage ""
    StrCpy $EnrollmentInstallArguments ""
    StrCpy $EnrollmentPinResolved ""
    StrCpy $OfflineTrailerState ""
    StrCpy $InstallerFailureCode ""
    StrCpy $InstallerFailurePhase ""
    StrCpy $InstallerFailureMessage ""
    Call ReadEnrollmentPinOption
    Call ResolveNativeWindowsPowerShell
FunctionEnd

Function ReadEnrollmentPinOption
    StrCpy $EnrollmentPinValue ""
    ClearErrors
    ${GetParameters} $CommandLineParameters
    IfErrors pin_option_done
    ${GetOptions} $CommandLineParameters "/Pin=" $EnrollmentPinOptionValue
    IfErrors pin_option_done
    StrCpy $EnrollmentPinValue $EnrollmentPinOptionValue
pin_option_done:
FunctionEnd

; The PIN prompt is a custom page placed before InstFiles. Sections run on a
; worker thread inside the InstFiles page, whose Back/Next buttons are disabled:
; an nsDialogs page created from a section is never shown and never returns, so
; never prompt from a section. Silent installs never show pages and take the PIN
; from /Pin= in HandleEnrollmentPinFlow.
Function EnrollmentPinPageCreate
    ; The installer window appears only with this page, and reading the trailer
    ; can take a minute on a slow machine: show a banner meanwhile.
    Banner::show /set 76 "Preparing the OpenPath installer..." "This can take a minute."
    Call ReadOfflineTrailer
    Banner::destroy
    ; A trailer failure is reported, with its exit code, by the ReadTrailer
    ; section; skip the page so the install proceeds to that failure.
    StrCmp $OfflineTrailerState "ok" 0 pin_page_skip
    Call ReadEnrollmentSchemaVersion
    StrCmp $EnrollmentPinSchemaVersion "2" 0 pin_page_skip
    nsDialogs::Create 1018
    Pop $EnrollmentPinDialog
    ${If} $EnrollmentPinDialog == error
        Abort
    ${EndIf}
    ${NSD_CreateLabel} 0 0 100% 24u "Enter the temporary classroom PIN (XXXX-XXXX) shown in the admin panel."
    Pop $0
    ${NSD_CreateText} 0 26u 100% 14u $EnrollmentPinValue
    Pop $EnrollmentPinInputControl
    ${NSD_CreateLabel} 0 46u 100% 36u $EnrollmentPinErrorMessage
    Pop $EnrollmentPinErrorLabel
    ${NSD_SetFocus} $EnrollmentPinInputControl
    nsDialogs::Show
    Return
pin_page_skip:
    Abort
FunctionEnd

Function EnrollmentPinPageLeave
    ; Abort in a leave callback keeps the user on the page to correct the PIN;
    ; Cancel stays enabled on the page.
    ${NSD_GetText} $EnrollmentPinInputControl $EnrollmentPinValue
    StrCmp $EnrollmentPinValue "" pin_leave_empty
    ${NSD_SetText} $EnrollmentPinErrorLabel "Verifying the PIN with the server..."
    GetDlgItem $R4 $HWNDPARENT 1
    EnableWindow $R4 0
    EnableWindow $EnrollmentPinInputControl 0
    Call RunEnrollmentPinExchange
    EnableWindow $EnrollmentPinInputControl 1
    EnableWindow $R4 1
    StrCmp $EnrollmentPinExchangeOutcome "ok" pin_leave_ok
    StrCmp $EnrollmentPinExchangeOutcome "invalid" pin_leave_invalid
    StrCmp $EnrollmentPinExchangeOutcome "offline" pin_leave_offline
    StrCmp $EnrollmentPinExchangeOutcome "exec_error" pin_leave_exec_error
    StrCpy $EnrollmentPinErrorMessage "The enrollment PIN could not be verified. Please try again."
    Goto pin_leave_stay

pin_leave_empty:
    StrCpy $EnrollmentPinErrorMessage "Enter the classroom PIN to continue."
    Goto pin_leave_stay

pin_leave_invalid:
    StrCpy $EnrollmentPinErrorMessage "Invalid or expired PIN. Enter a valid, active classroom PIN (XXXX-XXXX)."
    Goto pin_leave_stay

pin_leave_exec_error:
    StrCpy $EnrollmentPinErrorMessage "The enrollment PIN verifier could not start. Please try again."
    Goto pin_leave_stay

pin_leave_offline:
    MessageBox MB_YESNO|MB_ICONQUESTION|MB_DEFBUTTON1 "No se pudo contactar con el servidor. ¿Instalar ahora y completar el registro automáticamente cuando el equipo tenga internet (mientras el PIN siga vigente)?" IDNO pin_leave_offline_declined
    Call WriteDeferredEnrollmentPinFile
    StrCmp $EnrollmentPinFileState "ok" 0 pin_leave_file_error
    StrCpy $EnrollmentInstallArguments ' -DeferredEnrollmentPinPath "$INSTDIR\deferred-enrollment-pin.txt"'
    StrCpy $EnrollmentPinResolved "1"
    Return

pin_leave_offline_declined:
    StrCpy $EnrollmentPinErrorMessage "The server could not be reached. Check the network connection and try again."
    Goto pin_leave_stay

pin_leave_file_error:
    StrCpy $EnrollmentPinErrorMessage "The enrollment PIN could not be stored securely. Please try again."
    Goto pin_leave_stay

pin_leave_ok:
    StrCpy $EnrollmentInstallArguments ' -PinExchangeResultPath "$INSTDIR\pin-exchange-result.json"'
    StrCpy $EnrollmentPinResolved "1"
    Return

pin_leave_stay:
    ${NSD_SetText} $EnrollmentPinErrorLabel $EnrollmentPinErrorMessage
    Abort
FunctionEnd

Function WriteDeferredEnrollmentPinFile
    StrCpy $EnrollmentPinFileState "error"
    StrCpy $DeferredEnrollmentPinFilePath "$INSTDIR\deferred-enrollment-pin.txt"
    Delete "$DeferredEnrollmentPinFilePath"
    ClearErrors
    FileOpen $0 "$DeferredEnrollmentPinFilePath" w
    IfErrors pin_file_done
    FileWrite $0 "$EnrollmentPinValue"
    FileClose $0
    ; Restrict the transient PIN file to SYSTEM and Administrators (RestrictedRoot).
    ClearErrors
    ExecWait '"$SYSDIR\icacls.exe" "$DeferredEnrollmentPinFilePath" /inheritance:r /grant:r "*S-1-5-18:(F)" "*S-1-5-32-544:(F)"' $3
    StrCmp $3 "0" pin_file_protected
    Delete "$DeferredEnrollmentPinFilePath"
    Goto pin_file_done
pin_file_protected:
    StrCpy $EnrollmentPinFileState "ok"
pin_file_done:
FunctionEnd

Function ReadEnrollmentSchemaVersion
    StrCpy $EnrollmentPinSchemaVersion ""
    ClearErrors
    FileOpen $0 "$INSTDIR\offline-config-schema.txt" r
    IfErrors schema_version_done
    FileRead $0 $EnrollmentPinSchemaVersion
    FileClose $0
schema_version_done:
FunctionEnd

; Exchanges $EnrollmentPinValue. Sets $EnrollmentPinExchangeOutcome to ok,
; invalid, offline, local_error or exec_error; never prompts.
Function RunEnrollmentPinExchange
    Call WriteDeferredEnrollmentPinFile
    StrCmp $EnrollmentPinFileState "ok" 0 pin_exchange_file_error
    Delete "$INSTDIR\enrollment-pin-input.txt"
    Rename "$INSTDIR\deferred-enrollment-pin.txt" "$INSTDIR\enrollment-pin-input.txt"
    Delete "$INSTDIR\pin-exchange-result.json"
    ClearErrors
    ExecWait '"$NativePowerShellPath" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "$INSTDIR\scripts\Exchange-EnrollmentPin.ps1" -ConfigPath "$INSTDIR\offline-config.json" -PinPath "$INSTDIR\enrollment-pin-input.txt" -ResultPath "$INSTDIR\pin-exchange-result.json"' $EnrollmentPinExchangeExitCode
    IfErrors pin_exchange_exec_error
    Delete "$INSTDIR\enrollment-pin-input.txt"
    IfFileExists "$INSTDIR\pin-exchange-result.json" pin_exchange_ok
    StrCmp $EnrollmentPinExchangeExitCode "20" pin_exchange_invalid
    StrCmp $EnrollmentPinExchangeExitCode "30" pin_exchange_offline
    StrCpy $EnrollmentPinExchangeOutcome "local_error"
    Return
pin_exchange_ok:
    StrCpy $EnrollmentPinExchangeOutcome "ok"
    Return
pin_exchange_invalid:
    StrCpy $EnrollmentPinExchangeOutcome "invalid"
    Return
pin_exchange_offline:
    StrCpy $EnrollmentPinExchangeOutcome "offline"
    Return
pin_exchange_exec_error:
    Delete "$INSTDIR\enrollment-pin-input.txt"
    StrCpy $EnrollmentPinExchangeOutcome "exec_error"
    Return
pin_exchange_file_error:
    StrCpy $EnrollmentPinExchangeOutcome "local_error"
FunctionEnd

; Section-side PIN flow. Interactive installs resolved the PIN on the custom
; page already; this path serves silent installs (/S /Pin=XXXX-XXXX) and fails
; closed, without prompting, when an interactive install arrives without one.
Function HandleEnrollmentPinFlow
    StrCmp $EnrollmentPinResolved "1" pin_flow_done
    StrCpy $EnrollmentInstallArguments ""
    Call ReadEnrollmentSchemaVersion
    StrCmp $EnrollmentPinSchemaVersion "2" pin_flow_v2 pin_flow_done

pin_flow_v2:
    StrCmp $EnrollmentPinValue "" pin_missing pin_exchange_attempt

pin_missing:
    MessageBox MB_ICONSTOP|MB_OK "No classroom PIN was provided. Run the installer again and enter the PIN shown in the admin panel." /SD IDOK
    SetErrorLevel 11
    Abort

pin_exchange_attempt:
    Call RunEnrollmentPinExchange
    StrCmp $EnrollmentPinExchangeOutcome "ok" pin_exchange_ok
    StrCmp $EnrollmentPinExchangeOutcome "invalid" pin_exchange_invalid
    StrCmp $EnrollmentPinExchangeOutcome "offline" pin_exchange_offline
    Goto pin_exchange_local_error

pin_exchange_ok:
    StrCpy $EnrollmentInstallArguments ' -PinExchangeResultPath "$INSTDIR\pin-exchange-result.json"'
    Goto pin_flow_done

pin_exchange_invalid:
    MessageBox MB_ICONSTOP|MB_OK "Invalid or expired PIN. Run the installer again with a valid, active classroom PIN." /SD IDOK
    SetErrorLevel 21
    Abort

pin_exchange_local_error:
    MessageBox MB_ICONSTOP|MB_OK "The enrollment PIN could not be verified." /SD IDOK
    SetErrorLevel 23
    Abort

pin_exchange_offline:
    ; Silent installs defer enrollment until the network returns.
    Call WriteDeferredEnrollmentPinFile
    StrCmp $EnrollmentPinFileState "ok" 0 pin_deferred_file_error
    StrCpy $EnrollmentInstallArguments ' -DeferredEnrollmentPinPath "$INSTDIR\deferred-enrollment-pin.txt"'
    Goto pin_flow_done

pin_deferred_file_error:
    SetErrorLevel 24
    Abort

pin_flow_done:
FunctionEnd

Function ResolveNativeWindowsPowerShell
    ; NSIS 3.10 produces a 32-bit launcher. On x64 Windows, $SYSDIR is therefore
    ; redirected to SysWOW64. Detect the launcher context explicitly and use the
    ; Sysnative alias only when this process is actually running under WOW64.
    ; A same-bitness process keeps its native $SYSDIR path. Never search PATH or
    ; fall back to the redirected 32-bit shell.
    ; System.dll writes r0/r1 directly to NSIS $0/$1.
    System::Call 'kernel32::IsWow64Process(p -1, *i .r0)i .r1'
    StrCmp $1 "0" native_powershell_context_error
    StrCmp $0 "0" native_powershell_same_bitness
    StrCpy $NativePowerShellPath "$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
    Goto native_powershell_require_file
native_powershell_same_bitness:
    StrCpy $NativePowerShellPath "$SYSDIR\WindowsPowerShell\v1.0\powershell.exe"
native_powershell_require_file:
    ; Query the path through the same Win32 view as the launcher. NSIS
    ; IfFileExists does not reliably recognize the Sysnative virtual alias.
    System::Call 'kernel32::GetFileAttributesW(w "$NativePowerShellPath")i .r2'
    IntCmp $2 -1 native_powershell_missing native_powershell_require_regular_file native_powershell_require_regular_file
native_powershell_require_regular_file:
    IntOp $3 $2 & 0x10
    IntCmp $3 0 native_powershell_ready native_powershell_missing native_powershell_missing
native_powershell_context_error:
    Push "${OFFLINE_STAGE_NATIVE_POWERSHELL_EXIT}"
    Push "1"
    Call WriteOfflineStage
    DetailPrint "Could not determine the native Windows PowerShell process context"
    SetErrorLevel 12
    Abort
native_powershell_missing:
    Push "${OFFLINE_STAGE_NATIVE_POWERSHELL_EXIT}"
    Push "2"
    Call WriteOfflineStage
    DetailPrint "Native Windows PowerShell executable is unavailable"
    SetErrorLevel 12
    Abort
native_powershell_ready:
FunctionEnd

Function ResolveSmartAppControlDecision
    ; Phase 8e E2: Smart App Control (1 enforcement, 2 evaluation) can block
    ; the unsigned native host now or after Windows enforces it. The decision
    ; belongs to the administrator:
    ;   - /DisableSmartAppControl on the command line answers it without a
    ;     dialog (the only way a silent install passes the flag);
    ;   - otherwise a visible yes/no dialog asks; the default button is No;
    ;   - silent installs without the option never change SAC.
    ; The launcher is 32-bit, but HKLM\SYSTEM is not redirected under WOW64,
    ; so the policy key is read directly (no SetRegView).
    StrCpy $DisableSmartAppControlFlag "0"
    StrCpy $SmartAppControlArgument ""
    ReadRegDWORD $SacPolicyState HKLM "SYSTEM\CurrentControlSet\Control\CI\Policy" "VerifiedAndReputablePolicyState"
    IfErrors smart_app_control_done
    StrCmp $SacPolicyState "1" smart_app_control_needs_decision
    StrCmp $SacPolicyState "2" smart_app_control_needs_decision
    Goto smart_app_control_done
smart_app_control_needs_decision:
    ClearErrors
    ${GetParameters} $CommandLineParameters
    IfErrors smart_app_control_silent_check
    ClearErrors
    ${GetOptions} $CommandLineParameters "/DisableSmartAppControl" $SmartAppControlOptionValue
    IfErrors smart_app_control_silent_check
    StrCpy $DisableSmartAppControlFlag "1"
    Goto smart_app_control_apply
smart_app_control_silent_check:
    IfSilent smart_app_control_done
    MessageBox MB_YESNO|MB_ICONQUESTION|MB_DEFBUTTON2 "Smart App Control can block the unsigned OpenPath native host. Disable Smart App Control now? The machine loses SAC for all apps; students stay under the OpenPath AppLocker boundary, and Windows Security can turn it back on later." IDNO smart_app_control_done
    StrCpy $DisableSmartAppControlFlag "1"
smart_app_control_apply:
    StrCmp $DisableSmartAppControlFlag "1" 0 smart_app_control_done
    StrCpy $SmartAppControlArgument " -DisableSmartAppControl"
smart_app_control_done:
FunctionEnd

Function NormalizeOfflineStatusByte
    ; ExecWait normally returns a numeric process exit code, but it can return
    ; a string when Windows cannot start the child or the timeout is reached.
    ; Never pass those strings to FileWriteByte: NSIS would coerce them to an
    ; ambiguous zero byte. Reserve two values for these launch outcomes.
    Pop $R0
    StrCmp $R0 "" offline_status_exec_error
    StrCmp $R0 "error" offline_status_exec_error
    StrCmp $R0 "timeout" offline_status_exec_timeout
    Push $R0
    Return
offline_status_exec_error:
    Push "${OFFLINE_STATUS_EXEC_ERROR}"
    Return
offline_status_exec_timeout:
    Push "${OFFLINE_STATUS_EXEC_TIMEOUT}"
    Return
FunctionEnd

Function WriteOfflineStage
    ; Stack arguments are stage byte, then exit byte. FileWriteByte avoids any
    ; text encoding or locale ambiguity in this diagnostic-only marker.
    Pop $R0
    Pop $R1
    Push $R0
    Call NormalizeOfflineStatusByte
    Pop $R0
    FileOpen $R2 "$TEMP\OpenPathOfflineSetup-$EXEFILE-status.txt" w
    FileWriteByte $R2 $R1
    FileWriteByte $R2 $R0
    FileClose $R2
    FileOpen $R3 "$TEMP\OpenPathOfflineSetup-$EXEFILE-status-$R1.txt" w
    FileWriteByte $R3 $R1
    FileWriteByte $R3 $R0
    FileClose $R3
FunctionEnd

; Reads and validates the trailer once. Interactive installs run it from the
; PIN page (to learn the schema version before InstFiles); silent installs run
; it from the ReadTrailer section. Sets $OfflineTrailerState to ok, failed,
; exec_error or copy_error and never aborts: the section decides the outcome.
Function ReadOfflineTrailer
    StrCmp $OfflineTrailerState "" 0 trailer_done
    Push "${OFFLINE_STAGE_READ_TRAILER_START}"
    Push "${OFFLINE_STATUS_SENTINEL}"
    Call WriteOfflineStage

    ; The trailer reader runs before the complete package is extracted. Stage
    ; only its two local validation dependencies in the temporary root first.
    SetOutPath "$INSTDIR\lib\internal"
    File "/oname=CapabilityStorage.ps1" "${REPO_ROOT}\windows\lib\internal\CapabilityStorage.ps1"
    SetOutPath "$INSTDIR\lib\install"
    File "/oname=Installer.Offline.ps1" "${REPO_ROOT}\windows\lib\install\Installer.Offline.ps1"
    SetOutPath "$INSTDIR\scripts"
    File "/oname=Read-Trailer.ps1" "${REPO_ROOT}\windows\offline-installer\scripts\Read-Trailer.ps1"
    File "/oname=Exchange-EnrollmentPin.ps1" "${REPO_ROOT}\windows\offline-installer\scripts\Exchange-EnrollmentPin.ps1"

    ; Windows may deny a second reader while the running installer image is
    ; held open. Validate an exact byte-for-byte temporary copy of this same
    ; executable; it contains the same trailer and no second runtime.
    ClearErrors
    CopyFiles /SILENT "$EXEDIR\$EXEFILE" "$INSTDIR"
    IfErrors trailer_copy_error

    ; Validate the versioned trailer before extracting anything. A template
    ; that was never customized carries a placeholder slot and aborts here.
    ; Remove stale output before invoking the reader. A successful reader
    ; commits its validated configuration by creating this file.
    Delete "$INSTDIR\offline-config.json"
    Delete "$INSTDIR\offline-config-schema.txt"
    ClearErrors
    ExecWait '"$NativePowerShellPath" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "$INSTDIR\scripts\Read-Trailer.ps1" -ExecutablePath "$INSTDIR\$EXEFILE" -OutputConfigPath "$INSTDIR\offline-config.json" -StatusPath "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-trailer-status.txt" -SchemaVersionPath "$INSTDIR\offline-config-schema.txt"' $0
    IfErrors trailer_exec_error
    IfFileExists "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-trailer-status.txt" trailer_marker_present trailer_marker_missing
trailer_marker_missing:
    Push "${OFFLINE_STAGE_READ_TRAILER_MARKER_MISSING}"
    Push "0"
    Call WriteOfflineStage
    Goto trailer_output_check
trailer_marker_present:
    Push "${OFFLINE_STAGE_READ_TRAILER_MARKER_PRESENT}"
    Push "0"
    Call WriteOfflineStage
trailer_output_check:
    ; Publish only the bounded reader marker. Keep it private during reader
    ; execution so its final state can be captured even when validation fails.
    ClearErrors
    CopyFiles /SILENT "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-trailer-status.txt" "$TEMP"
    ClearErrors
    ; Branch before any evidence publication so the child result controls the
    ; installer outcome rather than a diagnostic copy operation.
    ; ExecWait exposes the child result through a user variable. Reject the
    ; documented launch-error sentinel, then require the canonical reader's
    ; output file. That file is written only after trailer, payload, and JSON
    ; validation, and this output-file commit is stable across NSIS numeric
    ; representations on the real Windows runtime.
    StrCmp $0 "" trailer_exec_error
    StrCmp $0 "error" trailer_exec_error
    IfFileExists "$INSTDIR\offline-config.json" trailer_output_present trailer_output_missing
trailer_output_missing:
    Push "${OFFLINE_STAGE_READ_TRAILER_OUTPUT_MISSING}"
    Push "0"
    Call WriteOfflineStage
    Goto trailer_failed
trailer_output_present:
    Push "${OFFLINE_STAGE_READ_TRAILER_OUTPUT_PRESENT}"
    Push "0"
    Call WriteOfflineStage
    Goto trailer_ok
trailer_failed:
    Push "${OFFLINE_STAGE_READ_TRAILER_EXIT}"
    Push $0
    Call WriteOfflineStage
    StrCpy $OfflineTrailerExitCode $0
    StrCpy $OfflineTrailerState "failed"
    Goto trailer_done
trailer_ok:
    Push "${OFFLINE_STAGE_READ_TRAILER_EXIT}"
    Push "0"
    Call WriteOfflineStage
    Push "${OFFLINE_STAGE_READ_TRAILER_OK}"
    Push "0"
    Call WriteOfflineStage
    ; The diagnostic is already a bounded two-byte marker in %TEMP%; it is
    ; never used to decide whether installation passes.
    StrCpy $OfflineTrailerState "ok"
    Goto trailer_done
trailer_exec_error:
    StrCpy $0 "${OFFLINE_STATUS_EXEC_ERROR}"
    Push "${OFFLINE_STAGE_READ_TRAILER_EXIT}"
    Push $0
    Call WriteOfflineStage
    StrCpy $OfflineTrailerState "exec_error"
    Goto trailer_done
trailer_copy_error:
    StrCpy $OfflineTrailerState "copy_error"
trailer_done:
FunctionEnd

Function ReadBoundedStatusToken
    ; Stack in (top first): filePath, allowedChars.
    ; Stack out: validated token (1..64 chars, trailing CR/LF stripped, every char
    ; matched against allowedChars via case-insensitive StrCmp), or "" on error.
    ; Never touches $1 (child installer exit code).
    Exch $R2 ; filePath
    Exch
    Exch $R3 ; allowedChars
    Push $R4
    Push $R5
    Push $R6
    Push $R7
    Push $R8
    Push $R9

    StrCpy $R9 ""
    IfFileExists "$R2" 0 read_token_done
    ClearErrors
    FileOpen $R4 "$R2" r
    IfErrors read_token_done
    FileRead $R4 $R5 65
    FileClose $R4
    ClearErrors

    read_token_trim_loop:
        StrCmp $R5 "" read_token_done
        StrCpy $R6 $R5 1 -1
        StrCmp $R6 "$\r" read_token_trim_chop
        StrCmp $R6 "$\n" read_token_trim_chop
        Goto read_token_len_check
    read_token_trim_chop:
        StrCpy $R5 $R5 -1
        Goto read_token_trim_loop

    read_token_len_check:
        StrLen $R6 $R5
        IntCmp $R6 1 read_token_len_min_ok read_token_done read_token_len_min_ok
    read_token_len_min_ok:
        IntCmp $R6 64 read_token_scan_init read_token_scan_init read_token_done

    read_token_scan_init:
        StrLen $R7 $R3
        StrCpy $R4 0
    read_token_outer_loop:
        IntCmp $R4 $R6 read_token_valid read_token_outer_body read_token_valid
    read_token_outer_body:
        StrCpy $R8 $R5 1 $R4
        StrCpy $R2 0
    read_token_inner_loop:
        IntCmp $R2 $R7 read_token_done read_token_inner_body read_token_done
    read_token_inner_body:
        StrCpy $R9 $R3 1 $R2
        StrCmp $R8 $R9 read_token_char_ok
        IntOp $R2 $R2 + 1
        Goto read_token_inner_loop
    read_token_char_ok:
        IntOp $R4 $R4 + 1
        Goto read_token_outer_loop

    read_token_valid:
        StrCpy $R9 $R5
        Goto read_token_finish

    read_token_done:
        StrCpy $R9 ""

    read_token_finish:
        StrCpy $R2 $R9
        Pop $R9
        Pop $R8
        Pop $R7
        Pop $R6
        Pop $R5
        Pop $R4
        Pop $R3
        Exch $R2
FunctionEnd

Function ResolveInstallerFailureMessage
    ; Reads only bounded status tokens (never free text) and never modifies $1,
    ; which carries the child installer exit code for SetErrorLevel.
    StrCpy $InstallerFailureCode ""
    StrCpy $InstallerFailurePhase ""
    StrCpy $InstallerFailureMessage ""

    Push "abcdefghijklmnopqrstuvwxyz0123456789-_"
    Push "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt.code"
    Call ReadBoundedStatusToken
    Pop $InstallerFailureCode

    Push "abcdefghijklmnopqrstuvwxyz0123456789-"
    Push "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt"
    Call ReadBoundedStatusToken
    Pop $InstallerFailurePhase

    failure_select_message:
    StrCmp $InstallerFailureCode "install_unsupported_app_control" failure_msg_unsupported
    StrCmp $InstallerFailureCode "firefox_unsupported_edition" failure_msg_firefox_edition
    StrCmp $InstallerFailurePhase "firefox-install" failure_msg_firefox
    StrCmp $InstallerFailurePhase "app-control" failure_msg_app_control
    StrCmp $InstallerFailurePhase "enrollment" failure_msg_enrollment
    StrCpy $R4 $InstallerFailurePhase 11
    StrCmp $R4 "enrollment-" failure_msg_enrollment
    StrCmp $InstallerFailurePhase "preflight" failure_msg_preflight
    StrCmp $InstallerFailurePhase "" failure_msg_generic_no_phase
    StrCpy $InstallerFailureMessage "OpenPath installation failed at phase $InstallerFailurePhase (exit code $1). Check C:\OpenPath\data\logs\openpath.log. Bounded diagnostics were preserved in the temporary diagnostics directory."
    Return
    failure_msg_unsupported:
    StrCpy $InstallerFailureMessage "This Windows edition cannot enforce application blocking. OpenPath was not installed and no changes were made."
    Return
    failure_msg_firefox_edition:
    StrCpy $InstallerFailureMessage "This computer has a Firefox edition that OpenPath does not support (ESR, Beta, Developer or Nightly). Replace it with the standard Firefox and run this installer again. OpenPath was not installed."
    Return
    failure_msg_firefox:
    StrCpy $InstallerFailureMessage "OpenPath needs Firefox, and it could not be installed from Mozilla. Check the internet connection, or install Firefox yourself, and run this installer again. OpenPath was not installed."
    Return
    failure_msg_app_control:
    StrCpy $InstallerFailureMessage "Application blocking setup failed. The installation was rolled back; this computer is NOT protected. Check C:\OpenPath\data\logs\openpath.log for details."
    Return
    failure_msg_enrollment:
    StrCpy $InstallerFailureMessage "Could not enroll this computer in the classroom. Check the network connection and classroom PIN, then try again. Check C:\OpenPath\data\logs\openpath.log for details."
    Return
    failure_msg_preflight:
    StrCpy $InstallerFailureMessage "This computer does not meet an installation prerequisite. Check C:\OpenPath\data\logs\openpath.log and the temporary diagnostics directory for details."
    Return
    failure_msg_generic_no_phase:
    StrCpy $InstallerFailureMessage "OpenPath installation failed (exit code $1). Check C:\OpenPath\data\logs\openpath.log. Bounded diagnostics were preserved in the temporary diagnostics directory."
    Return
FunctionEnd

Page custom EnrollmentPinPageCreate EnrollmentPinPageLeave
Page InstFiles
ShowInstDetails show

Section "ReadTrailer" SEC00
    Call ReadOfflineTrailer
    StrCmp $OfflineTrailerState "ok" read_trailer_ok
    StrCmp $OfflineTrailerState "failed" read_trailer_failed
    StrCmp $OfflineTrailerState "copy_error" read_trailer_copy_error
    SetErrorLevel 10
    Abort
read_trailer_failed:
    DetailPrint "Trailer validation failed with code $OfflineTrailerExitCode"
    SetErrorLevel 10
    Abort
read_trailer_copy_error:
    DetailPrint "Could not stage a private executable copy for trailer validation"
    SetErrorLevel 10
    Abort
read_trailer_ok:
    Call HandleEnrollmentPinFlow
SectionEnd

Section "ExtractAndVerify" SEC01
    Push "${OFFLINE_STAGE_EXTRACT_START}"
    Push "${OFFLINE_STATUS_SENTINEL}"
    Call WriteOfflineStage

    ; Keep the extracted package layout aligned with the offline manifest:
    ; Windows sources are rooted at $INSTDIR, runtime assets under runtime\,
    ; and extension release artifacts under their own named directories.
    ; The build directory contains inputs and outputs for this compilation and
    ; must never be copied into the installer payload.
    SetOutPath "$INSTDIR"
    File "/oname=Install-OpenPath.ps1" "${REPO_ROOT}\windows\Install-OpenPath.ps1"
    File /r /x "offline-installer\build" /x "tests" "${REPO_ROOT}\windows\*.*"
    File /oname=VERSION "${REPO_ROOT}\VERSION"
    File /oname=payload-manifest.json "${PAYLOAD_MANIFEST}"
    SetOutPath "$INSTDIR\runtime"
    File /r "${REPO_ROOT}\runtime\*.*"
    SetOutPath "$INSTDIR\payloads\acrylic"
    File /oname=Acrylic-Portable.zip "${PAYLOADS_DIR}\acrylic\Acrylic-Portable.zip"
    SetOutPath "$INSTDIR\firefox-release"
    File /nonfatal /a /r "${EXTENSION_BUILD_DIR}\firefox-release\*.*"
    SetOutPath "$INSTDIR"
    Push "${OFFLINE_STAGE_EXTRACT_OK}"
    Push "0"
    Call WriteOfflineStage
SectionEnd

Section "RunInstaller" SEC02
    Push "${OFFLINE_STAGE_RUN_INSTALLER_START}"
    Push "${OFFLINE_STATUS_SENTINEL}"
    Call WriteOfflineStage
    ; Phase 8e E2: ask about Smart App Control before the install starts. Only
    ; an explicit yes (or /DisableSmartAppControl on the command line) passes
    ; the flag to the child installer; silent installs never prompt.
    Call ResolveSmartAppControlDecision
    DetailPrint "Installing OpenPath. This can take a few minutes; do not turn off the computer."
    ClearErrors
    ExecWait '"$NativePowerShellPath" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "$INSTDIR\Install-OpenPath.ps1" -OfflineConfigPath "$INSTDIR\offline-config.json" -FailureStatusPath "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt" -RuntimeStatusPath "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-runtime.json" -WarningStatusPath "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-warning.txt"$EnrollmentInstallArguments -Unattended$SmartAppControlArgument' $1
    IfErrors installer_exec_error
    Push "${OFFLINE_STAGE_RUN_INSTALLER_EXIT}"
    Push $1
    Call WriteOfflineStage
    ; Keep only the bounded phase name for safe CI diagnostics. The child
    ; output, paths, and error text never leave the temporary evidence root.
    ; Most of these files exist only after a failure or a warning, and NSIS
    ; prints "Copy failed" for a missing source: copy only what was written.
    ClearErrors
    ${If} ${FileExists} "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-runtime.json"
        CopyFiles /SILENT "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-runtime.json" "$TEMP"
    ${EndIf}
    ${If} ${FileExists} "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt"
        CopyFiles /SILENT "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt" "$TEMP"
    ${EndIf}
    ${If} ${FileExists} "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt.code"
        CopyFiles /SILENT "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt.code" "$TEMP"
    ${EndIf}
    ${If} ${FileExists} "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt.json"
        CopyFiles /SILENT "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-failure-phase.txt.json" "$TEMP"
    ${EndIf}
    ${If} ${FileExists} "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-warning.txt"
        CopyFiles /SILENT "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-warning.txt" "$TEMP"
    ${EndIf}
    ClearErrors
    StrCmp $1 0 installer_done installer_check_pending
installer_check_pending:
    StrCmp $1 60 installer_pending installer_child_failed
installer_child_failed:
    Call ResolveInstallerFailureMessage
    MessageBox MB_ICONSTOP|MB_OK "$InstallerFailureMessage" /SD IDOK
    SetErrorLevel $1
    Abort
installer_exec_error:
    Push "${OFFLINE_STAGE_RUN_INSTALLER_EXIT}"
    Push "${OFFLINE_STATUS_EXEC_ERROR}"
    Call WriteOfflineStage
    SetErrorLevel 1
    MessageBox MB_ICONSTOP|MB_OK "OpenPath installation could not start. Bounded diagnostics were preserved in the temporary diagnostics directory." /SD IDOK
    Abort
installer_pending:
    ; Install-OpenPath.ps1 exits 60 when OpenPath is installed but enrollment was
    ; deferred (no connectivity): a success for the user. Silent callers still
    ; see 60 as the process exit code.
    MessageBox MB_ICONINFORMATION|MB_OK "OpenPath is installed. Classroom enrollment is pending: it completes automatically when this computer has internet access (while the PIN is still valid)." /SD IDOK
    SetErrorLevel 60
    Goto installer_done
installer_done:
    ; Success (or pending enrollment) only. The child writes a bounded warning code, never free text. A
    ; Windows edition/build that ignores AppLocker installs fine but leaves
    ; students unrestricted, so say so instead of a silent "Completed".
    IfFileExists "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-warning.txt" 0 installer_warning_done
    ClearErrors
    FileOpen $R2 "$INSTDIR\OpenPathOfflineSetup-$EXEFILE-installer-warning.txt" r
    IfErrors installer_warning_done
    FileRead $R2 $R3
    FileClose $R2
    ClearErrors
    StrCmp $R3 "appcontrol_edition_not_enforced" 0 installer_warning_done
    MessageBox MB_ICONEXCLAMATION|MB_OK "OpenPath is installed and web filtering is active, but this Windows does not enforce AppLocker: students can still open any program, including other browsers." /SD IDOK
installer_warning_done:
SectionEnd
