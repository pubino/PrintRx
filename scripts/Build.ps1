#requires -version 5.1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$out = Join-Path $root 'build'
$null = [IO.Directory]::CreateDirectory($out)
$framework = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
$referenceDir = Join-Path ${env:ProgramFiles(x86)} 'Reference Assemblies\Microsoft\Framework\.NETFramework\v4.8'
$refs = @(foreach ($name in 'PresentationCore','PresentationFramework','WindowsBase','System.Printing','ReachFramework') {
    '/reference:' + (Join-Path $referenceDir "$name.dll")
})
$refs += @('/reference:System.Drawing.dll','/reference:System.Xml.Linq.dll','/reference:System.Runtime.Serialization.dll','/reference:System.IO.Compression.dll','/reference:System.Xaml.dll','/reference:System.ServiceProcess.dll','/reference:Microsoft.CSharp.dll','/reference:System.IO.Compression.FileSystem.dll')
$files = 'Configure-PrintRepair.ps1','Printer Technician.cmd','staff/Launch.cmd','staff/PrinterHelp.ps1','staff/Printer Help.cmd',
    'technician/Probe.ps1','technician/Technician.ps1','technician/Native Printer Checks.cmd','desktop/Capture.ps1'
$resources = @(foreach ($file in $files) { '/resource:' + (Join-Path $root $file) + ',kit/' + $file })
$resources += '/resource:' + (Join-Path $root 'desktop/Window.xaml') + ',Window.xaml'
$resources += '/resource:' + (Join-Path $root 'desktop/CaptureHost.txt') + ',CaptureHost.txt'
& (Join-Path $framework 'csc.exe') /nologo /target:winexe /platform:anycpu /optimize+ /warnaserror+ "/lib:$referenceDir" @refs @resources "/out:$out\Printenician.exe" (Join-Path $root 'desktop/Desktop.cs') (Join-Path $root 'desktop/CaptureWorker.cs') (Join-Path $root 'desktop/CaseComparison.cs') (Join-Path $root 'desktop/ComparisonPanel.cs') (Join-Path $root 'desktop/StaffReport.cs') (Join-Path $root 'desktop/TestPage.cs') (Join-Path $root 'desktop/JobTrace.cs')
if ($LASTEXITCODE -ne 0) { throw "Desktop compile failed ($LASTEXITCODE)" }
