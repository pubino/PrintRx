@echo off
setlocal DisableDelayedExpansion
set "root=%~dp0.."
set "app=%root%\Printenician.exe"
if exist "%app%" goto app
set "app=%~dp0Printenician.exe"
if exist "%app%" goto app
set "app=%root%\build\Printenician.exe"
if exist "%app%" goto app
if exist "%root%\scripts\Build.cmd" (
    call "%root%\scripts\Build.cmd" || exit /b 1
    goto app
)
echo Script-only kit. For the full console, place Printenician.exe beside the launcher.
set "PRINTDR_STAFF_DIR=%~dp0"
set "PRINTDR_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "PRINTDR_PS=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
"%PRINTDR_PS%" -NoLogo -NoProfile -Command ^
 "$ErrorActionPreference = 'Stop'; try {" ^
 "$tech = $env:PRINTDR_MODE -eq 'Technician';" ^
 "$staff = $env:PRINTDR_STAFF_DIR; $root = Split-Path ($staff.TrimEnd('\'));" ^
 "$entry = Join-Path $staff 'PrinterHelp.ps1'; $files = @($entry);" ^
 "if ($tech) {" ^
 "    $entry = Join-Path $root 'technician\Technician.ps1';" ^
 "    $files += @($entry, (Join-Path $root 'technician\Probe.ps1'), (Join-Path $root 'Configure-PrintRepair.ps1'));" ^
 "};" ^
 "$policy = Get-ExecutionPolicy; $env:PRINTDR_INITIAL_POLICY = [string]$policy;" ^
 "$scopes = @(Get-ExecutionPolicy -List);" ^
 "$env:PRINTDR_INITIAL_SCOPES = ($scopes | ForEach-Object { [string]$_.Scope + '=' + [string]$_.ExecutionPolicy }) -join ', ';" ^
 "Write-Host ('Windows PowerShell policy: ' + $policy);" ^
 "if ($tech) { $scopes | Format-Table -AutoSize | Out-Host };" ^
 "if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {" ^
 "    throw 'Application control restricts this session. Ask endpoint IT for an approved deployment.';" ^
 "};" ^
 "if ($tech -and !([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {" ^
 "    throw 'Right-click Printer Technician.cmd and choose Run as administrator.';" ^
 "};" ^
 "$managed = @($scopes | Where-Object { $_.Scope -in 'MachinePolicy','UserPolicy' -and $_.ExecutionPolicy -ne 'Undefined' }).Count -gt 0;" ^
 "if ($policy -eq 'Restricted') {" ^
 "    if ($managed) { throw 'Managed policy prohibits scripts. Use the native printer checks or ask endpoint IT to authorize the pilot.' };" ^
 "    $sessionPolicy = if ($scopes.ExecutionPolicy -contains 'AllSigned') { 'AllSigned' } else { 'RemoteSigned' };" ^
 "    if ((Read-Host ('Scripts are restricted locally. Use ' + $sessionPolicy + ' for this session only? Type Y')) -ne 'Y') { exit 2 };" ^
 "    Set-ExecutionPolicy -Scope Process -ExecutionPolicy $sessionPolicy -Force;" ^
 "    $policy = Get-ExecutionPolicy;" ^
 "    if ($policy -ne $sessionPolicy) { throw 'Session policy could not be applied. Contact endpoint IT.' };" ^
 "};" ^
 "foreach ($file in $files) {" ^
 "    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw ('Missing kit file: ' + $file) };" ^
 "    if ($policy -notin 'AllSigned','RemoteSigned','Unrestricted') { continue };" ^
 "    $zone = @(Get-Content -LiteralPath $file -Stream Zone.Identifier -ErrorAction SilentlyContinue);" ^
 "    $remote = [bool]($zone -match '^ZoneId=[34]$');" ^
 "    if ($policy -ne 'AllSigned' -and !$remote) { continue };" ^
 "    $sig = (Get-AuthenticodeSignature -LiteralPath $file).Status;" ^
 "    if ($sig -eq 'Valid') { continue };" ^
 "    if ($policy -eq 'AllSigned' -or $sig -ne 'NotSigned') { throw ('An approved publisher signature is required for ' + $file) };" ^
 "    if (!$tech -or $managed) { throw ('Downloaded script needs endpoint IT review or signing: ' + $file) };" ^
 "    Write-Host ('Downloaded, unsigned file: ' + $file);" ^
 "    if ((Read-Host 'After verifying this file and its source, type UNBLOCK to clear its download mark') -ne 'UNBLOCK') { exit 2 };" ^
 "    Unblock-File -LiteralPath $file;" ^
 "};" ^
 "Write-Host ('Effective session policy: ' + (Get-ExecutionPolicy)); & $entry; if (!$?) { exit 1 }; exit 0" ^
 "} catch { Write-Host $_.Exception.Message; exit 1 }"
set "PRINTDR_RESULT=%errorlevel%"
if not "%PRINTDR_RESULT%"=="0" echo Printer Help did not complete. Review the message above.
if "%PRINTDR_MODE%"=="Technician" if "%PRINTDR_RESULT%"=="1" echo For built-in checks without PowerShell, open Native Printer Checks.cmd in the technician folder.
pause
exit /b %PRINTDR_RESULT%

:app
if /i "%PRINTDR_MODE%"=="Technician" (
    start "" /b /wait "%app%" --console technician
) else (
    start "" /b /wait "%app%" --console staff
)
exit /b %errorlevel%
