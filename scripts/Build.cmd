@echo off
setlocal EnableExtensions DisableDelayedExpansion
pushd "%~dp0.." || exit /b 1
set "framework=%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319"
set "refs=%ProgramFiles(x86)%\Reference Assemblies\Microsoft\Framework\.NETFramework\v4.8"
if not exist "%refs%\PresentationFramework.dll" set "refs=%framework%\WPF"
if not exist "build\" mkdir build || exit /b 1
set "candidate=build\PrintRx-%RANDOM%-%RANDOM%-%RANDOM%.exe"
"%framework%\csc.exe" /nologo /target:winexe /platform:anycpu /optimize+ /warnaserror+ /utf8output ^
 /lib:"%refs%" /reference:PresentationCore.dll,PresentationFramework.dll,WindowsBase.dll,System.Printing.dll,ReachFramework.dll ^
 /reference:System.Net.Http.dll,System.Web.Extensions.dll,System.Drawing.dll,System.Xml.Linq.dll,System.Runtime.Serialization.dll,System.IO.Compression.dll,System.Xaml.dll,System.ServiceProcess.dll,Microsoft.CSharp.dll,System.IO.Compression.FileSystem.dll ^
 /resource:LICENSE,LICENSE /resource:Configure-PrintRepair.ps1,kit/Configure-PrintRepair.ps1 ^
 "/resource:Printer Technician.cmd,kit/Printer Technician.cmd" ^
 /resource:staff/Launch.cmd,kit/staff/Launch.cmd /resource:staff/PrinterHelp.ps1,kit/staff/PrinterHelp.ps1 ^
 "/resource:staff/Printer Help.cmd,kit/staff/Printer Help.cmd" ^
 /resource:technician/DriverTrial.ps1,kit/technician/DriverTrial.ps1 ^
 /resource:technician/Probe.ps1,kit/technician/Probe.ps1 /resource:technician/Technician.ps1,kit/technician/Technician.ps1 ^
 "/resource:technician/Native Printer Checks.cmd,kit/technician/Native Printer Checks.cmd" ^
 /resource:desktop/Capture.ps1,kit/desktop/Capture.ps1 /resource:desktop/Window.xaml,Window.xaml ^
 /resource:scripts/Test-ReleaseSignature.ps1,ReleaseVerifier.txt /resource:desktop/CaptureHost.txt,CaptureHost.txt /out:"%candidate%" desktop\*.cs
if errorlevel 1 exit /b 1
move /y "%candidate%" build\PrintRx.exe >nul || exit /b 1
popd
exit /b 0
