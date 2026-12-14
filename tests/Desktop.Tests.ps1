#requires -version 5.1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
Add-Type -AssemblyName PresentationFramework
$assembly = [Reflection.Assembly]::LoadFrom((Join-Path $root 'build\Printenician.exe'))
$passed = 0
function Check($Value, $Message) {
    if (!$Value) { throw $Message }
    $script:passed++
}
function Save-View($window, $file) {
    $view = $window.Content
    $bitmap = [Windows.Media.Imaging.RenderTargetBitmap]::new(
        [int][math]::Ceiling($view.ActualWidth), [int][math]::Ceiling($view.ActualHeight), 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($view)
    $encoder = [Windows.Media.Imaging.PngBitmapEncoder]::new()
    $encoder.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [IO.File]::Create($file)
    try { $encoder.Save($stream) } finally { $stream.Dispose() }
}
# Construct actual windows and inspect automation peers so a broken resource,
# inaccessible action, or staff-visible technician control fails the release build.
foreach ($admin in $false,$true) {
    $ui = [Printenician.Desktop]::new($admin)
    $window = $ui.Window
    $window.Show()
    try {
        $window.UpdateLayout()
        $settings = $window.FindName('Settings')
        $peer = [Windows.Automation.Peers.ButtonAutomationPeer]::new($settings)
        Check ($peer.GetName() -eq 'Open printers') 'Settings accessible name'
        Check ($settings.IsVisible -and $settings.ActualHeight -ge 32) 'Usable settings action'
        Check ($window.FindName('Healthy').IsVisible -eq $admin) 'Role-specific capture visibility'
        Check ($window.FindName('Repair').IsEnabled) 'Restart action availability'
        $role = if ($admin) { 'technician' } else { 'staff' }
        Save-View $window (Join-Path $root "build\$role.png")
        if ($admin) {
            Check (!$window.FindName('Followup').IsVisible) 'Follow-up actions require saved evidence'
            Check ($window.FindName('Queue').Items.Count -gt 0) 'Missing-printer capture option'
        }
    } finally { $window.Close() }
}
# Verify the exact binary embeds the scripts the privilege-separated launcher uses.
foreach ($file in 'desktop/Capture.cmd','desktop/Capture.ps1','staff/Launch.cmd','technician/Probe.ps1','technician/Technician.ps1','Configure-PrintRepair.ps1') {
    $source = [IO.File]::ReadAllBytes((Join-Path $root $file))
    $stream = $assembly.GetManifestResourceStream("kit/$file")
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { Check ([Convert]::ToBase64String($sha.ComputeHash($source)) -ceq [Convert]::ToBase64String($sha.ComputeHash($stream))) "Embedded $file" }
        finally { $sha.Dispose() }
    } finally { $stream.Dispose() }
}
# Exercise the real capture entry point against the runner's printer subsystem.
# This path reads service state and writes only to a new local test case.
$id = [guid]::NewGuid().ToString('N')
$dir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) "PrintDr\Incidents\$id"
try {
    $env:PRINTENICIAN_CASE = $id
    $env:PRINTENICIAN_PAPER = 'Letter'
    $env:PRINTENICIAN_PAGE = 'Untested'
    $env:PRINTENICIAN_QUEUE = ''
    $env:PRINTENICIAN_ACTION = 'healthy'
    $env:PRINTENICIAN_PREVIOUS = ''
    $env:PRINTENICIAN_STEP = '1'
    & (Join-Path $root 'desktop/Capture.ps1')
    $case = Get-Content -Raw -LiteralPath (Join-Path $dir 'case.json') | ConvertFrom-Json
    $sample = Get-Content -Raw -LiteralPath (Join-Path $dir '001-healthy.json') | ConvertFrom-Json
    Check ($case.Kind -eq 'healthy' -and $sample.Capture -eq 'healthy') 'Known-good case metadata'
    Check ($sample.Snapshot.Service.State -eq 'OK') 'Live Windows service probe'
    Check (Test-Path -LiteralPath (Join-Path $dir '001-healthy.txt')) 'Readable findings'
} finally {
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
if (!$passed) { throw 'No desktop checks ran' }
Write-Output "$passed Windows desktop checks passed, 0 skipped."
