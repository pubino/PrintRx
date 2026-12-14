#requires -version 5.1
param([switch] $TestApprovedPublisher)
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
    # Model an endpoint with the publisher approved, including noninteractive
    # child processes. Trust only validated leaf certificates for this test.
    $added = @()
    if ($TestApprovedPublisher) {
        $store = [Security.Cryptography.X509Certificates.X509Store]::new('TrustedPublisher','CurrentUser')
        $store.Open('ReadWrite')
        foreach ($relative in 'Configure-PrintRepair.ps1','desktop/Capture.ps1','staff/PrinterHelp.ps1','technician/Probe.ps1','technician/Technician.ps1') {
            $sig = Get-AuthenticodeSignature -LiteralPath (Join-Path $root $relative)
            if ($sig.Status -ne 'Valid' -or !$sig.TimeStamperCertificate -or $sig.SignerCertificate.GetNameInfo('SimpleName',$false) -cne 'Princeton University') { throw "Invalid test publisher for $relative" }
            if (!$store.Certificates.Contains($sig.SignerCertificate)) {
                $store.Add($sig.SignerCertificate)
                $added += $sig.SignerCertificate
            }
        }
    }
    $env:PRINTENICIAN_CASE = $id
    $env:PRINTENICIAN_PAPER = 'Letter'
    $env:PRINTENICIAN_PAGE = 'Untested'
    $env:PRINTENICIAN_QUEUE = ''
    $env:PRINTENICIAN_ACTION = 'healthy'
    $env:PRINTENICIAN_PREVIOUS = ''
    $env:PRINTENICIAN_STEP = '1'
    $preview = & (Join-Path $root 'desktop/Capture.ps1') --dry-run
    Check ($preview -like 'Preview:*' -and !(Test-Path -LiteralPath $dir)) 'Desktop preview performs zero writes'

    # Run the same embedded batch entry point used by the GUI. Only approve the
    # fixed, freshly compiled test resources, preserving the endpoint policy.
    $flags = [Reflection.BindingFlags]::Static -bor [Reflection.BindingFlags]::NonPublic
    $kit = $assembly.GetType('Printenician.Kit').GetMethod('Extract', $flags).Invoke($null, @())
    try {
        $worker = Join-Path $kit 'desktop\Capture.ps1'
        Check ([bool]((Get-Content -LiteralPath $worker -Stream Zone.Identifier) -match 'ZoneId=3')) 'Internet origin retained'
        $start = [Diagnostics.ProcessStartInfo]::new((Join-Path ([Environment]::SystemDirectory) 'cmd.exe'), '/d /c "desktop\Capture.cmd"')
        if ($TestApprovedPublisher) { $start.EnvironmentVariables['PSExecutionPolicyPreference'] = 'AllSigned' }
        $start.WorkingDirectory = $kit
        $start.UseShellExecute = $false
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $child = [Diagnostics.Process]::Start($start)
        $output = $child.StandardOutput.ReadToEndAsync()
        $errors = $child.StandardError.ReadToEndAsync()
        try {
            if (!$TestApprovedPublisher -and (Get-ExecutionPolicy) -eq 'Restricted') { $child.StandardInput.WriteLine('Y') }
            $child.StandardInput.Close()
            if (!$child.WaitForExit(180000)) { $child.Kill(); throw 'Packaged capture timed out' }
            if ($child.ExitCode) { throw ("Packaged capture exited {0}. {1} {2}" -f $child.ExitCode, $output.Result, $errors.Result) }
        } finally { $child.Dispose() }
    } finally { Remove-Item -LiteralPath $kit -Recurse -Force }
    $case = Get-Content -Raw -LiteralPath (Join-Path $dir 'case.json') | ConvertFrom-Json
    $sample = Get-Content -Raw -LiteralPath (Join-Path $dir '001-healthy.json') | ConvertFrom-Json
    Check ($case.Kind -eq 'healthy' -and $sample.Capture -eq 'healthy') 'Known-good case metadata'
    Check ($sample.Snapshot.Service.State -eq 'OK') 'Live Windows service probe'
    Check (Test-Path -LiteralPath (Join-Path $dir '001-healthy.txt')) 'Readable findings'
} finally {
    if ($store) {
        try { foreach ($cert in $added) { $store.Remove($cert) } } finally { $store.Close() }
    }
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
if (!$passed) { throw 'No desktop checks ran' }
Write-Output "$passed Windows desktop checks passed, 0 skipped."
