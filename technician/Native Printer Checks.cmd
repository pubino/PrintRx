@echo off
setlocal DisableDelayedExpansion
set "sysdir=%SystemRoot%\System32"
if exist "%SystemRoot%\Sysnative\sc.exe" set "sysdir=%SystemRoot%\Sysnative"
set "caseDir=%LOCALAPPDATA%\PrintDr\Incidents\Native-%RANDOM%-%RANDOM%-%RANDOM%"
mkdir "%caseDir%" || goto failed
set /a number=0
:capture
set /a number+=1
set "report=%caseDir%\sample-%number%.txt"
> "%report%" echo Native printer checks %date% %time%
>> "%report%" echo Print Spooler status and process ID
"%sysdir%\sc.exe" queryex Spooler >> "%report%" 2>&1
>> "%report%" echo RPC service status
"%sysdir%\sc.exe" query RpcSs >> "%report%" 2>&1
>> "%report%" echo Spooler startup setting
"%sysdir%\reg.exe" query "HKLM\SYSTEM\CurrentControlSet\Services\Spooler" /v Start >> "%report%" 2>&1
>> "%report%" echo USB print monitor driver registration
"%sysdir%\reg.exe" query "HKLM\SYSTEM\CurrentControlSet\Control\Print\Monitors\USB Monitor" /v Driver >> "%report%" 2>&1
>> "%report%" echo PrintService Admin log availability and record count
"%sysdir%\wevtutil.exe" gli "Microsoft-Windows-PrintService/Admin" >> "%report%" 2>&1
type "%report%"
echo Saved "%report%"
:menu
echo C  Capture again after a test
echo D  Inspect the printer in Device Manager
echo E  Inspect PrintService and System logs in Event Viewer
echo P  Open Printers and scanners
echo Q  Finish
"%sysdir%\choice.exe" /c CDEPQ /n /m "Choose C, D, E, P or Q: "
if errorlevel 5 exit /b 0
if errorlevel 4 goto printers
if errorlevel 3 goto events
if errorlevel 2 goto devices
if errorlevel 1 goto capture
goto failed
:printers
start "" ms-settings:printers
goto menu
:events
start "" "%sysdir%\mmc.exe" "%sysdir%\eventvwr.msc"
goto menu
:devices
start "" "%sysdir%\mmc.exe" "%sysdir%\devmgmt.msc"
goto menu
:failed
echo Native printer checks could not continue.
pause
exit /b 1
