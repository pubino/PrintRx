#requires -version 5.1
# -TestApprovedPublisher, -TestImpostorPublisher and -TestPrinterConnection change certificate
# stores and printer sharing on the test PC and restore them on exit. Use an isolated Windows account.
param([switch] $TestApprovedPublisher, [switch] $TestImpostorPublisher, [switch] $TestPrinterConnection)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
Add-Type -AssemblyName PresentationFramework
$assembly = [Reflection.Assembly]::LoadFrom((Join-Path $root 'build\PrintRx.exe'))
$passed = 0
$skipped = [Collections.Generic.List[string]]::new()
$failures = [Collections.Generic.List[string]]::new()
# CI sets PRINTRX_TEST_CONTINUE=1 so one run reports every failed check. Errors that are not
# check failures still stop the suite.
$continueOnFailure = $env:PRINTRX_TEST_CONTINUE -eq '1'
function Check($Value, $Message) {
    # Print first: a cleanup error in an enclosing finally block replaces the thrown message.
    if (!$Value) {
        Write-Host "FAILED: $Message"
        if (!$continueOnFailure) { throw $Message }
        $script:failures.Add($Message)
        return
    }
    $script:passed++
}
function Skip($Message) { $script:skipped.Add($Message); Write-Warning "Skipped: $Message" }
$identityEku = '1.3.6.1.4.1.311.97.762448564.463778373.833833179.27142189'
function New-TestCertificate($Subject, [string[]]$Usages, $NotBefore, $NotAfter) {
    New-SelfSignedCertificate -Type Custom -Subject $Subject -CertStoreLocation Cert:\CurrentUser\My -KeyAlgorithm RSA -KeyLength 2048 `
        -KeyUsage DigitalSignature -KeySpec Signature -NotBefore $NotBefore -NotAfter $NotAfter `
        -TextExtension @("2.5.29.37={text}$($Usages -join ',')")
}
function Set-StoreCertificate($Name, $Location, $Certificate, [switch]$Remove) {
    $store = [Security.Cryptography.X509Certificates.X509Store]::new($Name, $Location)
    $store.Open('ReadWrite')
    try {
        $public = [Security.Cryptography.X509Certificates.X509Certificate2]::new($Certificate.RawData)
        if ($Remove) { $store.Remove($public) } else { $store.Add($public) }
    } finally { $store.Close() }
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
# GUI captures previously opened an interactive cmd.exe and stalled at its policy prompt.
$flags = [Reflection.BindingFlags]'Static, NonPublic'
# Only stable tags from this repository and a single matching hash may reach installation.
$updates = $assembly.GetType('PrintRx.Updates')
$tag = $updates.GetMethod('ParseRelease',$flags)
$prefix = 'https://github.com/pubino/PrintRx/releases/tag/v'
Check ($tag.Invoke($null,@(($prefix + '1.2.3'))) -eq [version]'1.2.3.0') 'Normalize stable release versions'
foreach ($bad in '1.2','1.2.3-rc1','1.2.3.4','1.2.3?other') {
    $rejected = $false
    try { $null = $tag.Invoke($null,@(($prefix + $bad))) } catch { $rejected = $_.Exception.GetBaseException() -is [IO.InvalidDataException] }
    Check $rejected "Reject unexpected tag $bad"
}
$digest = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  PrintRx.exe'
$hashCheck = $updates.GetMethod('CheckHash',$flags)
$hashCheck.Invoke($null,@($digest,[Text.Encoding]::ASCII.GetBytes('abc')))
foreach ($bad in $digest.Substring(1),"$digest
$digest",('0' * 64 + '  PrintRx.exe')) {
    $rejected = $false
    try { $hashCheck.Invoke($null,@($bad,[Text.Encoding]::ASCII.GetBytes('abc'))) } catch { $rejected = $_.Exception.GetBaseException() -is [IO.InvalidDataException] }
    Check $rejected 'Reject missing, duplicate or mismatched hashes'
}
$rejected = $false
try { $updates.GetMethod('Verify',$flags).Invoke($null,@($assembly.Location,$assembly.GetName().Version)) }
catch { $rejected = $_.Exception.GetBaseException().Message -like '*signature*' }
Check $rejected 'The updater refuses an unsigned CI build'
# A canceled call must stop before discovery, task scheduler access or writing to a worker.
$cancelledToken = [Threading.CancellationToken]::new($true)
$deadline = $assembly.GetType('PrintRx.ChatPrompts').GetConstructors([Reflection.BindingFlags]'Instance,NonPublic')[0].Invoke(@([timespan]::FromMilliseconds(5)))
try {
    Start-Sleep -Milliseconds 30
    $stopped = $false
    try { $null = $assembly.GetType('PrintRx.QueueInventory').GetMethod('ReadForRequest',$flags).Invoke($null,@($deadline)) }
    catch { $stopped = $_.Exception.GetBaseException() -is [OperationCanceledException] }
    Check $stopped 'Expired discovery has no independent twelve second budget'
} finally { $deadline.Dispose() }
$stopped = $false
try { $assembly.GetType('PrintRx.JobTrace').GetMethod('RunWorker',$flags,$null,[type[]]@([string],[string],[Action[PrintRx.TraceStep]],[Threading.CancellationToken]),$null).Invoke($null,@('missing-qa',$null,$null,$cancelledToken)) }
catch { $stopped = $_.Exception.GetBaseException() -is [OperationCanceledException] }
Check $stopped 'Canceled test page cannot start the print worker'
$workerType = $assembly.GetType('PrintRx.CaptureWorker')
Check ($null -ne $workerType) 'GUI capture requires a windowless worker'
$info = $workerType.GetMethod('StartInfo', $flags).Invoke($null, @($root.PSObject.BaseObject, $null))
Check ($info.CreateNoWindow -and !$info.UseShellExecute -and $info.RedirectStandardInput -and $info.RedirectStandardOutput -and $info.RedirectStandardError) 'Worker owns its input and cannot open a console'
Check ($info.FileName -like '*\powershell.exe' -and $info.Arguments -match '-NonInteractive') 'Worker launches Windows PowerShell directly'

function Wait-Panel($predicate) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (!(& $predicate)) {
        $window.Dispatcher.Invoke([action]{}, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
        Start-Sleep -Milliseconds 30
        if ($timer.Elapsed.TotalSeconds -gt 30) { throw 'Desktop operation timed out' }
    }
}
# Construct actual windows and inspect automation peers so a broken resource,
# inaccessible action, or staff-visible technician control fails the release build.
foreach ($admin in $false,$true) {
    $ui = [PrintRx.Desktop]::new($admin)
    $window = $ui.Window
    $window.Show()
    try {
        if (!$admin) { Wait-Panel { $window.FindName('StaffExport').IsEnabled } }
        $window.UpdateLayout()
        # QA can identify the running build even when several versions are installed.
        $version = $window.FindName('AppVersion')
        Check ($version.IsVisible -and $version.ActualWidth -gt 0 -and $version.Text -ceq ('v' + $assembly.GetName().Version.ToString(3))) 'Visible header version matches the running executable'
        $settings = $window.FindName('Settings')
        $peer = [Windows.Automation.Peers.ButtonAutomationPeer]::new($settings)
        Check ($peer.GetName() -eq 'Open printers') 'Settings accessible name'
        Check ($settings.IsVisible -and $settings.ActualHeight -ge 32) 'Usable settings action'
        Check ($window.FindName('Healthy').IsVisible -eq $admin) 'Role-specific capture visibility'
        Check ($window.FindName('Comparison').IsVisible -eq $admin) 'Saved comparison is available in technician mode'
        # Sharing Updates with Staff must never expose the technician-only tabs.
        $tabs = $window.FindName('TechTabs')
        $advancedPanel = $window.FindName('AdvancedPanel')
        $expectedTabs = if ($admin) { 'Diagnostics|Drivers|Compare cases|Updates|Advanced' } else { 'Diagnostics|Updates' }
        Check ((@($tabs.Items | Where-Object IsVisible | ForEach-Object Header) -join '|') -ceq $expectedTabs) 'Role-appropriate navigation includes Updates'
        Check ($tabs.IsVisible -and $tabs.SelectedIndex -eq 0) 'Both roles start on Diagnostics'
        $tabs.SelectedItem = $window.FindName('UpdatesTab')
        $window.UpdateLayout()
        Check ($window.FindName('CheckNow').IsVisible -and $window.FindName('AutoCheck').IsVisible) 'Both roles can configure updates'
        Check ($window.FindName('Queue').IsVisible -eq $admin) 'Updates keeps the shared printer picker visible only for technicians'
        $tabs.SelectedIndex = 0
        $window.UpdateLayout()
        Check ($advancedPanel.IsVisible -eq $admin -and $advancedPanel.IsEnabled -eq $admin) 'Advanced follows the active role'
        # Missing-queue incidents and privileged setup used to require leaving the GUI.
        Check ($window.FindName('Onset').IsVisible -eq $admin -and $window.FindName('Onset').Items.Count -eq 4 -and $window.FindName('Onset').SelectedItem -ceq 'None') 'Case onset can be selected in technician mode'
        foreach ($action in 'SetupAccess','RemoveAccess','NativeSample','Devices','Events') {
            Check ($window.FindName($action).IsEnabled -eq $admin) "Role enforcement for $action"
        }
        Check ($window.FindName('Repair').IsEnabled) 'Restart action availability'
        $role = if ($admin) { 'technician' } else { 'staff' }
        Save-View $window (Join-Path $root "build\$role.png")
        Check ($window.FindName('Service').IsVisible -and $window.FindName('PrintLog').IsVisible) 'Staff and technicians can read system status on opening'
        Check ($window.FindName('ChangePrintLog').IsVisible -eq $admin -and $window.FindName('ChangePrintLog').IsEnabled -eq $admin) 'Only technicians can configure print history'
        Check ($window.FindName('StaffExport').IsVisible -eq !$admin) 'Staff can save a status report'
        Check ($window.FindName('CopySid').IsVisible -eq !$admin -and $window.FindName('SidHint').IsVisible -eq !$admin) 'SID controls belong to Staff Diagnostics'
        if ($admin) {
            Check ($window.FindName('Service').Text -like 'Print Spooler: *' -and $window.FindName('PrintLog').Text -like 'Print Job History: *') 'Diagnostic fields have stable labels and values'
            # An empty incident must leave the case editable and never start a capture.
            $window.FindName('Incident').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
            Check ($window.FindName('Status').Text -like '*Choose when*' -and $window.FindName('Onset').IsEnabled) 'Incident requires an explicit onset or Unknown'
            Check ($window.FindName('Advanced').Content -ceq 'Console') 'Compact console label'
            $switch = $window.FindName('Role')
            $click = [Windows.Controls.Primitives.ButtonBase]::ClickEvent
            $switch.RaiseEvent([Windows.RoutedEventArgs]::new($click))
            Wait-Panel { $window.FindName('StaffExport').IsEnabled }
            $staffPicker = $window.FindName('StaffPrinter')
            Check ($window.FindName('StaffSendTest').IsVisible -and !$window.FindName('TracePanel').IsVisible) 'Preview places the test action in Staff diagnostics'
            Check ($window.FindName('StaffSendTest').IsEnabled -eq ($staffPicker.SelectedIndex -ge 0)) 'Preview enables sending when a printer is selected'
            Check ($window.FindName('StaffInventory').Text -match '^(Visible printers:|No printers found)') 'Preview finishes automatic discovery without a manual refresh'
            # Match the Staff layout without letting a preview copy the administrator token's SID.
            Check ($window.FindName('CopySid').IsVisible -and !$window.FindName('CopySid').IsEnabled) 'Preview shows the disabled Copy my SID button'
            $hint = $window.FindName('SidHint')
            Check ($hint.IsVisible -and $hint.Text -like '*Windows account*' -and $hint.Text -like '*IT*restart printing*') 'Staff guidance explains what the SID identifies and why IT needs it'
            Save-View $window (Join-Path $root 'build\staff-preview.png')
            Check ($switch.Content -eq 'Staff (preview)' -and !$window.FindName('Workbench').IsVisible -and !$window.FindName('Comparison').IsVisible) 'Elevated staff preview hides all technician tools'
            Check ($window.FindName('Service').IsVisible -and $window.FindName('StaffExport').IsEnabled) 'Preview retains staff diagnostics and export'
            Check (!$window.FindName('InstallDriver').IsEnabled -and !$advancedPanel.IsVisible -and !$advancedPanel.IsEnabled) 'Elevated Staff preview cannot install drivers or access Advanced'
            Check (!$window.FindName('DriverPanel').IsVisible -and !$window.FindName('ReadDrivers').IsEnabled -and !$window.FindName('RestoreDriver').IsEnabled) 'Staff preview cannot inspect or mutate a driver trial'
            Check (!$window.FindName('ChangePrintLog').IsVisible -and !$window.FindName('ChangePrintLog').IsEnabled) 'Elevated staff preview cannot configure print history'
            Check (!$window.FindName('Healthy').IsEnabled -and !$window.FindName('CompareBody').IsEnabled) 'Staff preview disables technician commands for Windows automation'
            $switch.RaiseEvent([Windows.RoutedEventArgs]::new($click))
            $window.UpdateLayout()
            Check ($switch.Content -eq 'Technician' -and $window.FindName('Workbench').IsVisible) 'Return to technician in the same elevated window'
            Check (!$window.FindName('Followup').IsVisible) 'Follow-up actions require saved evidence'
            Check ($window.FindName('Queue').Items.Count -gt 0) 'Missing-printer capture option'
            # A missing or newly selected queue must never offer a stale driver mutation.
            $tabs.SelectedItem = $window.FindName('DriverPanel')
            $queue = $window.FindName('Queue')
            # A late inventory used to silently bind whole-PC captures to the sole queue.
            $internal = [Reflection.BindingFlags]'Instance,NonPublic'
            $showQueues = $ui.GetType().GetMethod('ShowQueues',$internal)
            $showQueues.Invoke($ui,@([string[]]@('QA printer'),$false))
            $queue.SelectedIndex = 0
            $showQueues.Invoke($ui,@([string[]]@('QA printer'),$true))
            Check ($queue.SelectedIndex -eq 0) 'Discovery preserves an explicit whole PC choice'
            $counter = $ui.GetType().GetField('queueRefresh',$internal)
            $before = $counter.GetValue($ui)
            $window.FindName('Refresh').RaiseEvent([Windows.RoutedEventArgs]::new($click))
            Wait-Panel { $ui.GetType().GetField('queueLoad',$internal).GetValue($ui).IsCompleted }
            Check ($counter.GetValue($ui) -gt $before -and $queue.SelectedIndex -eq 0) 'Refresh re-reads the inventory without moving the selection'
            $showQueues.Invoke($ui,@([string[]]@('QA printer'),$false))
            $queue.SelectedIndex = 0
            $queue.SelectedIndex = 1
            $showQueues.Invoke($ui,@([string[]]@('Different printer'),$true))
            Check ($queue.SelectedItem -eq 'QA printer') 'A missing queue stays selected across refresh'
            $showQueues.Invoke($ui,@([string[]]@('QA printer'),$false))
            $queue.SelectedIndex = 0
            $window.UpdateLayout()
            Check ($window.FindName('InstallDriver').IsVisible -and $window.FindName('InstallDriver').IsEnabled) 'Technician can open the driver wizard before selecting a queue'
            Check (!$window.FindName('ReadDrivers').IsEnabled -and !$window.FindName('SwitchDriver').IsEnabled) 'Whole-PC cases have no driver target'
            $queue.SelectedIndex = 1
            $window.UpdateLayout()
            Check ($window.FindName('ReadDrivers').IsVisible -and $window.FindName('ReadDrivers').IsEnabled -and !$window.FindName('RestoreDriver').IsVisible) 'Selecting a queue enables inspection before any mutation'
            Check ($window.FindName('SendTest').IsVisible -and $window.FindName('SendTest').IsEnabled -and $queue.IsVisible) 'Drivers can test the selected queue in place'
            Save-View $window (Join-Path $root 'build\driver.png')
            # Updates used to collapse the printer row and shift the entire tab strip up.
            $tabTop = $tabs.TranslatePoint([Windows.Point]::new(0,0),$window).Y
            $tabs.SelectedItem = $window.FindName('UpdatesTab')
            $window.UpdateLayout()
            Check ($queue.IsVisible -and $queue.SelectedItem -eq 'QA printer') 'Updates shows the printer selected on Drivers'
            Check ($tabs.TranslatePoint([Windows.Point]::new(0,0),$window).Y -eq $tabTop) 'Switching to Updates keeps the tab strip in place'
            Save-View $window (Join-Path $root 'build\technician-updates.png')
            $tabs.SelectedItem = $advancedPanel
            $window.UpdateLayout()
            Check ($window.FindName('Advanced').IsVisible -and $window.FindName('SetupAccess').IsVisible) 'Advanced contains Console and staff access controls'
            Save-View $window (Join-Path $root 'build\advanced.png')
            $tabs.SelectedIndex = 0
            $window.UpdateLayout()
            Check ($queue.SelectedItem -eq 'QA printer' -and $window.FindName('SendTest').IsVisible) 'Diagnostics retains the queue selected on Drivers'
        }
    } finally { $window.Close() }
}
# Exercise the staff button without putting an interactive Windows consent prompt on a CI runner.
# Elevating a copy in a folder the staff account can write would let code running as staff
# replace the binary a technician approves. The build folder belongs to the runner account.
$ctor = [PrintRx.Desktop].GetConstructors([Reflection.BindingFlags]'Instance,NonPublic')[0]
$installDir = Join-Path $env:ProgramFiles 'PrintRx'
# Windows PowerShell wraps Join-Path output in PSObject, which MethodInfo.Invoke cannot convert.
$installed = [string](Join-Path $installDir 'PrintRx.exe')
$createdInstall = !(Test-Path -LiteralPath $installed)
function Invoke-RoleSwitch($cancel) {
    $observed = [Collections.Generic.List[Diagnostics.ProcessStartInfo]]::new()
    $launch = [Action[Diagnostics.ProcessStartInfo]]{
        param($request)
        $observed.Add($request)
        if ($cancel) { throw [ComponentModel.Win32Exception]::new(1223) }
    }.GetNewClosure()
    $ui = $ctor.Invoke(@($false,$false,$launch))
    $window = $ui.Window
    $window.Show()
    try {
        $window.FindName('Role').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
        return @{ Requests = @($observed); Visible = $window.IsVisible; Status = $window.FindName('Status').Text }
    } finally { if ($window.IsVisible) { $window.Close() } }
}
if ($createdInstall) {
    $result = Invoke-RoleSwitch $false
    Check ($result.Requests.Count -eq 0 -and $result.Visible -and $result.Status -like '*Program Files\PrintRx*') "Staff never elevates a copy outside an administrator-controlled folder ($($result.Requests.FileName))"
} else { Skip "An existing $installed hides the unprotected-copy refusal." }
try {
    if ($createdInstall) {
        $null = [IO.Directory]::CreateDirectory($installDir)
        Copy-Item -LiteralPath $assembly.Location -Destination $installed
    }
    foreach ($cancel in $false,$true) {
        $result = Invoke-RoleSwitch $cancel
        Check ($result.Requests.Count -eq 1 -and $result.Requests[0].Verb -eq 'runas' -and $result.Requests[0].UseShellExecute -and $result.Requests[0].FileName -eq $installed) 'Staff elevates the protected Program Files copy'
        Check ($result.Visible -eq $cancel) 'Staff closes only after a successful launch'
    }
    # Location alone is not enough: an IT folder under Program Files can still grant Users write access.
    $programType = $assembly.GetType('PrintRx.Program')
    $controlled = $programType.GetMethod('IsAdminControlled',$flags)
    $target = $programType.GetMethod('ElevationTarget',$flags)
    $open = [string](Join-Path $env:ProgramFiles ('PrintRx-QA-' + [guid]::NewGuid().ToString('N')))
    try {
        $null = [IO.Directory]::CreateDirectory($open)
        Copy-Item -LiteralPath $assembly.Location -Destination (Join-Path $open 'PrintRx.exe')
        $acl = Get-Acl -LiteralPath $open
        $users = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($users,'Modify','ContainerInherit,ObjectInherit','None','Allow'))
        Set-Acl -LiteralPath $open -AclObject $acl
        Check ($controlled.Invoke($null,@($installed))) 'The Program Files installation is administrator-controlled'
        Check (!$controlled.Invoke($null,@([string](Join-Path $open 'PrintRx.exe')))) 'A Program Files folder that grants Users write access is rejected'
        Check ($target.GetParameters().Count -eq 0 -and $target.Invoke($null,@()) -eq $installed) 'No caller can substitute an alternate elevation target'
        Check (!$updates.GetMethod('CanInstall',$flags).Invoke($null,@($installed,$false))) 'Staff cannot replace the installed IT copy'
    } finally { Remove-Item -LiteralPath $open -Recurse -Force -ErrorAction SilentlyContinue }
} finally {
    if ($createdInstall) { Remove-Item -LiteralPath $installDir -Recurse -Force -ErrorAction SilentlyContinue }
}
# Exercise the same bounded printer worker as Staff. An empty inventory is valid on a printerless PC.
$inventoryType = $assembly.GetType('PrintRx.QueueInventory')
$inventory = $inventoryType.GetMethod('Read',$flags).Invoke($null,@())
$instanceFlags = [Reflection.BindingFlags]'Instance,NonPublic'
$state = $inventoryType.GetField('State',$instanceFlags).GetValue($inventory)
Check ($state -eq 'OK') "Live staff queue worker completed ($state)"
# The technician list must keep machine queues even when the print system stalls, and add
# per-user connections it reports without duplicating a queue both sources list.
$merged = $inventoryType.GetMethod('Merge',$flags).Invoke($null,@([string[]]@('Local B','local a'),[string[]]@('\\srv\Front','LOCAL B','')))
Check ($merged.Count -eq 3 -and $merged -ccontains 'local a' -and $merged -ccontains 'Local B' -and $merged -ccontains '\\srv\Front') "Technician queue list merges both sources once ($($merged -join '; '))"
# Per-user printer connections come from the print system and have no entry under
# HKLM\...\Print\Printers, so the technician picker used to omit them. Staff inventory also
# used the server-side short name, which cannot address a connection for a test page.
if ($TestPrinterConnection) {
    $share = 'PrintRxQA' + [guid]::NewGuid().ToString('N').Substring(0,8)
    # Microsoft Print to PDF cannot be shared (0x80070bce), so share a temporary queue that uses
    # the inbox IPP class driver on the PORTPROMPT: port. It never sends a job anywhere.
    $hostQueue = $share + '-host'
    $connection = $null
    try {
        $driver = 'Microsoft IPP Class Driver'
        if (!(Get-PrinterDriver -Name $driver -ErrorAction SilentlyContinue)) { Add-PrinterDriver -Name $driver }
        Add-Printer -Name $hostQueue -DriverName $driver -PortName 'PORTPROMPT:' -Shared -ShareName $share
        # The print router rejects "localhost" as a server name, so connect through the computer name.
        Add-Printer -ConnectionName "\\$env:COMPUTERNAME\$share"
        $connection = @(Get-Printer | Where-Object { $_.Type -eq 'Connection' -and $_.Name -like "*\$hostQueue" })[0].Name
        if (!$connection) { throw 'Windows listed no connection after Add-Printer.' }
    } catch { Skip "Loopback printer connection unavailable: $($_.Exception.Message)" }
    try {
        if ($connection) {
            $read = $inventoryType.GetMethod('Read',$flags).Invoke($null,@())
            $names = @($inventoryType.GetField('Printers',$instanceFlags).GetValue($read) | ForEach-Object { $_.GetType().GetField('Name',$instanceFlags).GetValue($_) })
            Check ($names -contains $connection) "Printer inventory names the connection $connection ($($names -join '; '))"
            $tech = [PrintRx.Desktop]::new($true)
            $techWindow = $tech.Window
            $techWindow.Show()
            try {
                $timer = [Diagnostics.Stopwatch]::StartNew()
                while (@($techWindow.FindName('Queue').Items) -notcontains $connection -and $timer.Elapsed.TotalSeconds -lt 30) {
                    $techWindow.Dispatcher.Invoke([action]{}, [Windows.Threading.DispatcherPriority]::ApplicationIdle)
                    Start-Sleep -Milliseconds 50
                }
                Check (@($techWindow.FindName('Queue').Items) -contains $connection) "Technician printer list includes network connections ($(@($techWindow.FindName('Queue').Items) -join '; '))"
            } finally { $techWindow.Close() }
        }
    } finally {
        if ($connection) { Remove-Printer -Name $connection -ErrorAction SilentlyContinue }
        Remove-Printer -Name $hostQueue -ErrorAction SilentlyContinue
    }
}
$reportType = $assembly.GetType('PrintRx.StaffReport')
$staffReport = $reportType.GetMethod('ReadSystem',$flags).Invoke($null,@('Staff'))
$readingType = $assembly.GetType('PrintRx.PrinterReading')
$portMethod = $readingType.GetMethod('PortLabel',$flags)
Check ($portMethod.Invoke($null,@('USB001')) -ceq 'USB001' -and $portMethod.Invoke($null,@('private-print-host')) -match '^Other-[A-F0-9]{20}$') 'Staff reports retain USB ports and redact custom port names'
$serializer = [Runtime.Serialization.Json.DataContractJsonSerializer]::new($inventoryType)
$exportPath = [IO.Path]::GetTempFileName()
try {
    # After native consent, the chat response must omit the path and preserve existing files.
    $chatFile = [IO.Path]::ChangeExtension($exportPath,'private-name.json')
    $request = $assembly.GetType('PrintRx.ChatPrompts').GetConstructors($instanceFlags)[0].Invoke(@([timespan]::FromSeconds(30)))
    try {
        $save = $assembly.GetType('PrintRx.PrintTools').GetMethod('SaveStaffReport',$flags)
        $reply = $save.Invoke($null,@($chatFile,$request))
        $saved = [IO.File]::ReadAllText($chatFile) | ConvertFrom-Json
        Check ($saved.Mode -like 'Staff*' -and $saved.PrintSpooler -and $reply.saved -and ($reply | ConvertTo-Json) -notmatch 'private-name|PrinterName') 'MCP saves a fresh report and returns only metadata'
        $refused = $false
        try { $null = $save.Invoke($null,@($chatFile,$request)) } catch { $refused = $_.Exception.GetBaseException() -is [IO.InvalidDataException] }
        Check $refused 'MCP report cannot overwrite a previous export'
    } finally { $request.Dispose(); [IO.File]::Delete($chatFile) }
    # Windows runners can refuse loopback shares. Always exercise the real worker mapping,
    # serialization, technician picker, print destination and redacted export together.
    $network = [Activator]::CreateInstance($inventoryType,$true)
    $inventoryType.GetField('State',$instanceFlags).SetValue($network,'OK')
    $unc = '\\print-host\Front'
    $reading = $inventoryType.GetMethod('AddQueue',$instanceFlags).Invoke($network,@('Front',$unc))
    $readingType.GetField('Driver',$instanceFlags).SetValue($reading,'Example B')
    $readingType.GetField('QueuedJobs',$instanceFlags).SetValue($reading,3)
    $stream = [IO.MemoryStream]::new()
    try {
        $serializer.WriteObject($stream,$network)
        $stream.Position = 0
        $wire = $serializer.ReadObject($stream)
    } finally { $stream.Dispose() }
    $tech = [PrintRx.Desktop]::new($true)
    $window = $tech.Window
    $window.Show()
    $folder = [IO.Directory]::CreateDirectory((Join-Path $env:TEMP ([guid]::NewGuid().ToString('N')))).FullName
    try {
        Wait-Panel { $tech.GetType().GetField('queueLoad',$instanceFlags).GetValue($tech).IsCompleted }
        $apply = $tech.GetType().GetMethod('ApplyQueues',$instanceFlags)
        $apply.Invoke($tech,@([string[]]@('Local'),$wire))
        $queue = $window.FindName('Queue')
        $queue.SelectedItem = $unc
        Check ($queue.Items.Contains($unc) -and !$queue.Items.Contains('Front') -and $tech.GetType().GetMethod('TestDestination',$instanceFlags).Invoke($tech,@()) -ceq $unc) 'Network connections use their UNC path end to end'
        $apply.Invoke($tech,@([string[]]@('Local'),$wire))
        $driverMap = $tech.GetType().GetField('queueDrivers',$instanceFlags).GetValue($tech)
        Check ($queue.SelectedItem -ceq $unc -and $driverMap[$unc] -eq 'Example B') 'Driver and selected UNC address survive rediscovery'
        $after = $tech.GetType().GetField('report',$instanceFlags).GetValue($tech)
        $reportType.GetMethod('Export',$instanceFlags).Invoke($after,@($exportPath,$true))
        $raw = [IO.File]::ReadAllText($exportPath)
        $doc = $raw | ConvertFrom-Json
        $key = $readingType.GetMethod('Key',$flags).Invoke($null,@($unc))
        Check ($doc.InventoryUtc -and $doc.Queues[0].QueueKey -ceq $key -and $raw -notmatch 'print-host|Front') 'Network export retains the full-address key without private names'
        # Simulate a saved trial from an earlier process without modifying a real queue.
        $fullKey = $readingType.GetMethod('FullKey',$flags).Invoke($null,@($unc))
        $record = Join-Path $folder "$fullKey.json"
        [IO.File]::WriteAllText($record,'{"Alternative":"Example B","Ticket":"private-ticket"}')
        $warn = $tech.GetType().GetMethod('ShowTrialWarning',$instanceFlags)
        $warn.Invoke($tech,@($folder,[string[]]@($unc)))
        $window.UpdateLayout()
        Check ($window.FindName('TrialBanner').IsVisible -and $window.FindName('TrialWarning').Text -like '*Driver B active*' -and $window.FindName('TrialWarning').Text -notlike '*private-ticket*') 'Saved trial warns across tabs on fresh discovery'
        Save-View $window (Join-Path $root 'build\trial.png')
        Remove-Item -LiteralPath $record
        $warn.Invoke($tech,@($folder,[string[]]@($unc)))
        Check (!$window.FindName('TrialBanner').IsVisible) 'Restoring the original driver clears the banner'
        # Unknown job counts and disappearing queues cannot substantiate successful recovery.
        $reportType.GetMethod('SetInventory',$instanceFlags).Invoke($staffReport,@($network))
        $reportType.GetField('PrintSpooler',$instanceFlags).SetValue($staffReport,'Stopped')
        $reportType.GetField('PrintSpooler',$instanceFlags).SetValue($after,'Running')
        $row = $reportType.GetField('Queues',$instanceFlags).GetValue($after)[0]
        $readingType.GetField('QueuedJobs',$instanceFlags).SetValue($row,0)
        $compare = $reportType.GetMethod('Recovery',$instanceFlags)
        $summary = $compare.Invoke($after,@($staffReport))
        Check ($summary -like '*Stopped*Running*Waiting jobs: 3*0*') 'Restart verification compares both service and jobs'
        $readingType.GetField('QueuedJobs',$instanceFlags).SetValue($row,$null)
        Check ($compare.Invoke($after,@($staffReport)) -like '*unknown*') 'Unavailable counts remain unknown'
        $stamp = $window.FindName('LastRefresh').Text
        $inventoryType.GetField('State',$instanceFlags).SetValue($wire,'Timed out')
        $apply.Invoke($tech,@([string[]]@('Local'),$wire))
        Check ($stamp -notlike '*None*' -and $window.FindName('LastRefresh').Text.StartsWith($stamp) -and $window.FindName('LastRefresh').Text -like '*Timed out*') 'Failed discovery retains the last successful timestamp'
        Check ($compare.Invoke($after,@($staffReport)) -like '*lookup failed*') 'Missing inventory flags unverifiable recovery'
    } finally { $window.Close(); Remove-Item -LiteralPath $folder -Recurse -Force }
    # The UI needs a display name. Only an opaque queue key may leave the machine in an export.
    foreach ($fixture in 'OK','Access denied','Timed out') {
        $rows = if ($fixture -eq 'OK') { @{Name='private-printer-name';Reading=@{QueueKey='opaque-key';Status='Offline';Driver='Example';Port='USB001';QueuedJobs=0}} }
        $json = @{State=$fixture;Printers=@($rows | Where-Object { $_ })} | ConvertTo-Json -Depth 6
        $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($json))
        try { $data = $serializer.ReadObject($stream) } finally { $stream.Dispose() }
        $reportType.GetMethod('SetInventory',$instanceFlags).Invoke($staffReport,@($data))
        $reportType.GetMethod('Export',$instanceFlags).Invoke($staffReport,@($exportPath,$true))
        $saved = [IO.File]::ReadAllText($exportPath)
        $doc = $saved | ConvertFrom-Json
        Check ($doc.Mode -eq 'Staff' -and $doc.PrintSpooler -and $doc.OperationalLog -and $doc.Version -and $doc.CapturedUtc) 'Export identifies capture time, role, build, and independent system reads'
        if ($fixture -eq 'OK') {
            Check ($saved -notmatch 'private-printer-name' -and $doc.VisibleQueueCount -eq 1 -and $doc.Queues[0].QueueKey -eq 'opaque-key' -and $doc.Queues[0].QueuedJobs -eq 0) 'Report keeps measured zero jobs and omits private display names'
        } else {
            Check ($doc.QueueInventoryStatus -eq $fixture -and $null -eq $doc.VisibleQueueCount) 'Failed inventory retains its cause and never implies zero queues'
        }
    }
} finally { Remove-Item -LiteralPath $exportPath }
# Drive the rendered panel through the same selectors and button used on an endpoint.
$caseRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'PrintDr\Incidents'
$ids = @([guid]::NewGuid().ToString('N'), [guid]::NewGuid().ToString('N'))
$panelUi = [PrintRx.Desktop]::new($true)
$window = $panelUi.Window
# Direct PowerShell event dispatch lacks the WPF message loop's synchronization context.
$priorContext = [Threading.SynchronizationContext]::Current
[Threading.SynchronizationContext]::SetSynchronizationContext([Windows.Threading.DispatcherSynchronizationContext]::new($window.Dispatcher))
try {
    for ($i = 0; $i -lt 2; $i++) {
        $kind = @('healthy','incident')[$i]
        $paper = @('Letter','3x5')[$i]
        $folder = [IO.Directory]::CreateDirectory((Join-Path $caseRoot $ids[$i])).FullName
        [IO.File]::WriteAllText((Join-Path $folder 'case.json'), (@{Schema=1;Incident=$ids[$i];Kind=$kind} | ConvertTo-Json))
        $snap = @{Number=1;Capture=$kind;Snapshot=@{Utc='2026-12-14T12:34:56Z';Paper=@{State='OK';Rows=@(@{PaperSize=$paper})}}}
        [IO.File]::WriteAllText((Join-Path $folder "001-$kind.json"), ($snap | ConvertTo-Json -Depth 8))
    }
    $window.Show()
    # A UI-only preference would disappear on relaunch. Check the real channel independently
    # after both button actions and restore the runner's original setting even on failure.
    $channel = 'Microsoft-Windows-PrintService/Operational'
    $original = (Get-WinEvent -ListLog $channel).IsEnabled
    $click = [Windows.Controls.Primitives.ButtonBase]::ClickEvent
    try {
        foreach ($expected in (!$original),$original) {
            $change = $window.FindName('ChangePrintLog')
            $label = if ($expected) { 'Enable print log' } else { 'Disable print log' }
            Check ($change.Content -ceq $label) 'Log action names its desired state'
            # Both captions must stay in the action column as the window width changes.
            $window.Width = if ($expected) { $window.MinWidth } else { 820 }
            $window.UpdateLayout()
            $refresh = $window.FindName('Refresh')
            $position = $change.TranslatePoint([Windows.Point]::new(0,0),$refresh)
            Check ([math]::Abs($position.X) -le 1 -and [math]::Abs($position.X + $change.ActualWidth - $refresh.ActualWidth) -le 1 -and $position.Y -ge $refresh.ActualHeight) "$label aligns below Refresh status"
            $logLabel = $window.FindName('PrintLog')
            $center = $change.TranslatePoint([Windows.Point]::new(0,$change.ActualHeight/2),$logLabel)
            Check ([math]::Abs($center.Y - $logLabel.ActualHeight/2) -le 2) "$label shares the Print Job History row"
            $change.RaiseEvent([Windows.RoutedEventArgs]::new($click))
            Wait-Panel { $change.IsEnabled }
            Check ((Get-WinEvent -ListLog $channel).IsEnabled -eq $expected) 'Windows retained the requested setting'
            $state = if ($expected) { 'Enabled' } else { 'Disabled' }
            Check ($window.FindName('PrintLog').Text -clike "*: $state") 'Diagnostics reads back the saved channel state'
        }
        $window.Width = 740
        $window.FindName('Role').RaiseEvent([Windows.RoutedEventArgs]::new($click))
        $change.RaiseEvent([Windows.RoutedEventArgs]::new($click))
        Check ((Get-WinEvent -ListLog $channel).IsEnabled -eq $original) 'Even a programmatic preview click cannot change logging'
        $window.FindName('Role').RaiseEvent([Windows.RoutedEventArgs]::new($click))
    } finally {
        $restore = [Diagnostics.Eventing.Reader.EventLogConfiguration]::new($channel)
        try {
            if ($restore.IsEnabled -ne $original) { $restore.IsEnabled = $original; $restore.SaveChanges() }
        } finally { $restore.Dispose() }
    }
    # Reproduce the first-run Staff experience using the non-elevated constructor.
    # Synthetic inventories make zero, one, and multiple destinations deterministic.
    $staffUi = $ctor.Invoke(@($false,$false,[Action[Diagnostics.ProcessStartInfo]]{ throw 'Unexpected elevation' }))
    $staffWindow = $staffUi.Window
    $staffWindow.Show()
    try {
        Wait-Panel { $staffWindow.FindName('StaffExport').IsEnabled }
        # Use a capture delegate instead of overwriting the operator's clipboard.
        $sidButton = $staffWindow.FindName('CopySid')
        $copySid = $staffUi.GetType().GetMethod('CopyStaffSid',$instanceFlags)
        $captured = [Collections.Generic.List[string]]::new()
        $copySid.Invoke($staffUi,@([Action[string]]{ param($value) $captured.Add($value) }))
        $account = [Security.Principal.WindowsIdentity]::GetCurrent()
        try {
            Check ($sidButton.IsVisible -and $sidButton.IsEnabled -and $captured.Count -eq 1 -and $captured[0] -ceq $account.User.Value) 'Staff copy uses the exact current Windows token SID'
            Check (!$staffWindow.FindName('Status').Text.Contains($account.User.Value) -and !$staffWindow.FindName('SidFallback').IsVisible) 'Successful copying keeps the SID off screen'
            $copySid.Invoke($staffUi,@([Action[string]]{ throw 'Clipboard unavailable' }))
            $fallback = $staffWindow.FindName('SidFallback')
            Check ($fallback.IsVisible -and $fallback.IsReadOnly -and $fallback.Text -ceq $account.User.Value) 'Clipboard failure leaves a selectable SID'
            $copySid.Invoke($staffUi,@([Action[string]]{ param($value) $captured.Add($value) }))
            Check (!$fallback.IsVisible -and !$fallback.Text) 'Successful retry clears the fallback'
        } finally { $account.Dispose() }
        $staffWindow.FindName('Status').Visibility = 'Collapsed'
        # Exercise the first-run prompt without touching the operator's real preferences.
        $prefType = $assembly.GetType('PrintRx.UpdatePreferences')
        $newPref = $prefType.GetConstructors($instanceFlags)[0]
        $key = 'Software\PrintRx-QA-' + [guid]::NewGuid().ToString('N')
        $field = $staffUi.GetType().GetField('preferences',$instanceFlags)
        $start = $staffUi.GetType().GetMethod('CheckForUpdates',$instanceFlags)
        $check = $staffWindow.FindName('AutoCheck')
        $download = $staffWindow.FindName('AutoDownload')
        try {
            $field.SetValue($staffUi,$newPref.Invoke(@($key)))
            $start.Invoke($staffUi,@($false))
            $staffWindow.UpdateLayout()
            Check ($staffWindow.FindName('UpdateQuestion').IsVisible -and $check.IsChecked -and !$download.IsChecked) 'First launch asks before checking and defaults to checks only'
            Save-View $staffWindow (Join-Path $root 'build\first-launch.png')
            $next = $newPref.Invoke(@($key))
            Check (!$prefType.GetField('FirstLaunch',$instanceFlags).GetValue($next) -and $prefType.GetField('Check',$instanceFlags).GetValue($next)) 'Closing without an answer defaults to enabled on the next launch'
            $staffWindow.FindName('DeclineChecks').RaiseEvent([Windows.RoutedEventArgs]::new($click))
            $start.Invoke($staffUi,@($false))
            Check (!$check.IsChecked -and !$staffWindow.FindName('UpdateQuestion').IsVisible -and $staffWindow.FindName('CheckNow').IsEnabled) 'No disables automatic checks and keeps manual checks'
            $nav = $staffWindow.FindName('TechTabs')
            $nav.SelectedItem = $staffWindow.FindName('UpdatesTab')
            $staffWindow.UpdateLayout()
            Check ($download.IsEnabled -and $download.IsVisible -and !$download.IsChecked) 'Staff may choose downloads after a manual check'
            $download.IsChecked = $true
            $download.RaiseEvent([Windows.RoutedEventArgs]::new($click))
            $next = $newPref.Invoke(@($key))
            Check (!$prefType.GetField('Check',$instanceFlags).GetValue($next) -and $prefType.GetField('Download',$instanceFlags).GetValue($next)) 'Independent settings persist across launches'
            $check.IsChecked = $true
            $check.RaiseEvent([Windows.RoutedEventArgs]::new($click))
            $download.IsChecked = $false
            $download.RaiseEvent([Windows.RoutedEventArgs]::new($click))
            $staffWindow.UpdateLayout()
            Save-View $staffWindow (Join-Path $root 'build\preferences.png')
            [Microsoft.Win32.Registry]::SetValue("HKEY_CURRENT_USER\$key",'UpdatePreferences','unknown')
            $next = $newPref.Invoke(@($key))
            Check ($prefType.GetField('Check',$instanceFlags).GetValue($next) -and !$prefType.GetField('Download',$instanceFlags).GetValue($next)) 'An indeterminate preference cannot opt in to downloads'
            $nav.SelectedIndex = 0
        } finally { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($key,$false) }
        # Managed PCs must not contact GitHub, even on a manual check.
        $setting = $env:PRINTRX_UPDATES
        try {
            $env:PRINTRX_UPDATES = '0'
            $staffUi.GetType().GetMethod('CheckForUpdates',$instanceFlags).Invoke($staffUi,@($false))
            Check (!$staffWindow.FindName('UpdateBar').IsVisible -and !$staffWindow.FindName('UpdateQuestion').IsVisible -and !$check.IsEnabled -and !$download.IsEnabled -and !$staffWindow.FindName('CheckNow').IsEnabled) 'Managed startup suppresses checks, prompts and downloads'
            $staffWindow.FindName('CheckUpdates').RaiseEvent([Windows.RoutedEventArgs]::new($click))
            Check ($staffWindow.FindName('UpdateMessage').Text -like '*IT manages*') 'Version button explains management'
        } finally { $env:PRINTRX_UPDATES = $setting }
        $staffUi.GetType().GetMethod('RefreshUpdateControls',$instanceFlags).Invoke($staffUi,@())
        $offer = $staffUi.GetType().GetMethod('ShowRelease',$instanceFlags)
        $offer.Invoke($staffUi,@($assembly.GetName().Version,$true))
        Check (!$staffWindow.FindName('InstallUpdate').IsVisible) 'Never offer a reinstall'
        $offer.Invoke($staffUi,@([version]'99.0.0.0',$false))
        $staffWindow.UpdateLayout()
        Check ($staffWindow.FindName('InstallUpdate').IsVisible) 'Portable staff can choose a newer version'
        Save-View $staffWindow (Join-Path $root 'build\updates.png')
        $staffWindow.FindName('DismissUpdate').RaiseEvent([Windows.RoutedEventArgs]::new($click))
        Check (!$staffWindow.FindName('UpdateBar').IsVisible) 'Dismissal does not require installation'
        # Exercise the actual before/after refresh without touching the system service.
        $work = [Func[Threading.Tasks.Task[string]]]{ [Threading.Tasks.Task]::FromResult('Simulated restart') }
        $task = $staffUi.GetType().GetMethod('RunBusy',$instanceFlags).Invoke($staffUi,@('Checking',$work,$true,$true))
        Wait-Panel { $task.IsCompleted }
        $null = $task.GetAwaiter().GetResult()
        $staffWindow.UpdateLayout()
        Check ($staffWindow.FindName('Recovery').IsVisible -and $staffWindow.FindName('Recovery').Text -like '*Print Spooler*Waiting jobs*') 'Restart re-reads the printer inventory before showing a summary'
        Save-View $staffWindow (Join-Path $root 'build\recovery.png')
        $snapshot = $staffUi.GetType().GetField('report',$instanceFlags).GetValue($staffUi)
        foreach ($count in 0,1,2) {
            $printers = @(for ($i=0; $i -lt $count; $i++) { @{Name="Fixture $i";Reading=@{QueueKey="key-$i";Status='Ready'}} })
            $json = @{State='OK';Printers=$printers} | ConvertTo-Json -Depth 6
            $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($json))
            try { $data=$serializer.ReadObject($stream) } finally { $stream.Dispose() }
            $snapshot.GetType().GetMethod('SetInventory',$instanceFlags).Invoke($snapshot,@($data))
            $staffUi.GetType().GetMethod('ShowDiagnostics',$instanceFlags).Invoke($staffUi,(,[string]::Empty))
            $send=$staffWindow.FindName('StaffSendTest')
            Check ($staffWindow.FindName('StaffExport').IsVisible -and $staffWindow.FindName('StaffExport').IsEnabled) "Staff can save a report without a test with $count printers"
            Check ($send.IsVisible -and $send.IsEnabled -eq ($count -eq 1) -and !$staffWindow.FindName('TracePanel').IsVisible) "Staff test availability with $count printers"
        }
        $staffWindow.FindName('StaffPrinter').SelectedIndex=1
        Check $send.IsEnabled 'Choosing one of multiple printers enables the Staff test'
        $task=$staffUi.GetType().GetMethod('TracePage',$instanceFlags).Invoke($staffUi,@('missing-staff-qa-printer',$null,'Synthetic driver A'))
        Wait-Panel { $task.IsCompleted }
        $null=$task.GetAwaiter().GetResult()
        $staffWindow.FindName('StaffOutcome').SelectedIndex=3
        Check ($staffWindow.FindName('StaffTestResult').IsVisible -and !$staffWindow.FindName('TraceSteps').IsVisible) 'Staff records the page result without the technician timeline'
        $file=[IO.Path]::GetTempFileName()
        try {
            $snapshot.GetType().GetMethod('Export',$instanceFlags).Invoke($snapshot,@($file,$true))
            $saved=[IO.File]::ReadAllText($file) | ConvertFrom-Json
            Check ($saved.TestPage.DriverBeforeTest -eq 'Synthetic driver A') 'Report identifies the driver observed before the A/B test'
            Check ($saved.TestPage.PhysicalResult -eq 'No page observed' -and $saved.TestPage.Steps.Count -gt 0) 'Staff report includes test evidence and physical outcome'
        } finally { Remove-Item -LiteralPath $file }
    } finally { $staffWindow.Close() }
    # A history event for another printer, another job, or another failed document
    # must never turn this trace into a reported success or failure.
    $matchesEvent = $assembly.GetType('PrintRx.TestPage').GetMethod('Matches',$flags)
    foreach ($probe in @(
        @{Id=307; Fields=[string[]]@('42','redacted','user','pc','Queue A'); Want=$true},
        @{Id=307; Fields=[string[]]@('42','redacted','user','pc','Queue B'); Want=$false},
        @{Id=842; Fields=[string[]]@('41','processor','Queue A'); Want=$false},
        @{Id=842; Fields=[string[]]@('42','processor','QUEUE A'); Want=$true},
        @{Id=372; Fields=[string[]]@('other title','user','Queue A'); Want=$false},
        @{Id=372; Fields=[string[]]@('our title','user','Queue A'); Want=$true},
        @{Id=307; Fields=[string[]]@('42'); Want=$false}
    )) {
        Check ($matchesEvent.Invoke($null,@($probe.Id,$probe.Fields,'Queue A',42,'our title')) -eq $probe.Want) 'Correlate event by job, destination and event schema'
    }
    $window.FindName('Queue').SelectedIndex = 0
    Check (!$window.FindName('SendTest').IsEnabled) 'Whole PC selection cannot send a test job'
    # An open incident must survive navigation so later captures stay in the same case.
    $caseField = [PrintRx.Desktop].GetField('current',$instanceFlags)
    $openCase = $caseField.GetValue($panelUi)
    $openCase.GetType().GetField('Previous',$instanceFlags).SetValue($openCase,'001-incident')
    [PrintRx.Desktop].GetMethod('UpdateControls',$instanceFlags).Invoke($panelUi,@())
    $tabs = $window.FindName('TechTabs')
    $tabs.SelectedItem = $window.FindName('DriverPanel')
    $window.UpdateLayout()
    # Use a nonexistent queue so the test never sends to the runner's default printer.
    $testTask = [PrintRx.Desktop].GetMethod('TracePage',$instanceFlags).Invoke($panelUi,@('missing-synthetic-printer-654901',$null,'Synthetic driver B'))
    Wait-Panel { $testTask.IsCompleted }
    $null = $testTask.GetAwaiter().GetResult()
    $steps = $window.FindName('TraceSteps').Items
    Check ($steps.Count -gt 1 -and $steps[$steps.Count-1].State -eq 'Failed') 'Failed test page preserves the exact stage'
    Check ($window.FindName('TraceFinding').Text -like 'Printer driver:*' -and $window.FindName('SaveTrace').IsEnabled) 'Invalid printer yields an exportable driver-stage diagnosis'
    $pipeline = $window.FindName('TracePipeline').Items
    Check ($pipeline.Count -eq 8 -and $pipeline[1].State -eq 'Failed' -and $pipeline[7].State -eq 'Unobserved') 'Pipeline separates a failed driver from unobserved downstream stages'
    $trace = [PrintRx.Desktop].GetField('trace',$instanceFlags).GetValue($panelUi)
    # A failed open must offer a usable next step without tagging later unobserved stages.
    $tips = $window.FindName('NextChecks')
    $guide = $window.FindName('TraceGuidance')
    Check ($guide.IsVisible -and $tips.Items.Count -eq 1 -and $tips.Items[0].Key -eq 'Printer driver' -and $tips.Items[0].Value -like '*Open printers*') 'Missing printer displays inline driver guidance'
    # Switching pages must preserve the driver recorded at submission and actionable results.
    $tabs.SelectedIndex = 0
    $window.UpdateLayout()
    Check ($caseField.GetValue($panelUi) -eq $openCase -and $window.FindName('Followup').IsVisible) 'Returning to Diagnostics keeps the active case and follow-up actions'
    Check ($guide.IsVisible -and $window.FindName('TraceCaption').Text -like '*Synthetic driver B' -and !$window.FindName('Timeline').IsExpanded) 'Diagnosis is visible before opening the timeline'
    $window.FindName('Timeline').IsExpanded = $true
    $window.UpdateLayout()
    Check ($window.FindName('TraceSteps').IsVisible -and $window.FindName('TracePipeline').IsVisible) 'Job timeline exposes the stage evidence'
    $window.FindName('Timeline').IsExpanded = $false
    $guide.BringIntoView()
    $window.UpdateLayout()
    Save-View $window (Join-Path $root 'build\guidance.png')
    $window.FindName('TestOutcome').SelectedIndex = 3
    $tracePath = [IO.Path]::GetTempFileName()
    try {
        $trace.GetType().GetMethod('Export',$instanceFlags).Invoke($trace,@($tracePath,$true))
        $raw = [IO.File]::ReadAllText($tracePath)
        $savedTrace = $raw | ConvertFrom-Json
        Check ($raw -notlike '*missing-synthetic-printer*' -and $savedTrace.Steps.Count -eq $steps.Count -and $savedTrace.QueueKey -and $savedTrace.PhysicalResult -eq 'No page observed') 'Trace exports observations and the separate operator result using a queue key'
    } finally { Remove-Item -LiteralPath $tracePath }
    # A later inconclusive poll must not erase a recorded pause. A driver timeout
    # belongs to the pending stage, even if Windows never returned an error code.
    $stepCtor = [PrintRx.TraceStep].GetConstructors($instanceFlags)[0]
    $record = $trace.GetType().GetMethod('Record',$instanceFlags)
    foreach ($row in @(@('Queue','Blocked','Paused'),@('Queue','Unverified','Job lookup unavailable'),
                       @('Port handoff','Checking','Checking port'),@('Trace worker','Timed out','Check the queue'))) {
        $item = $stepCtor.Invoke(@([DateTime]::UtcNow.ToString('o'),$row[0],$row[1],$row[2]))
        $record.Invoke($trace,@($item))
    }
    $stages = $trace.GetType().GetMethod('Pipeline',$instanceFlags).Invoke($trace,@())
    Check ($stages[5].State -eq 'Blocked' -and $stages[7].State -eq 'Timed out') 'Pipeline preserves job blockers and attributes timeouts to the pending stage'
    # Multiple failing stages remain actionable together. A later port event resolves
    # a queue visibility gap but cannot confirm a physical sheet.
    $method = $trace.GetType().GetMethod('NextChecks',$instanceFlags)
    $checks = $method.Invoke($trace,@())
    Check ($checks.Count -eq 3 -and $checks[1].Key -eq 'Queue' -and $checks[1].Value -like '*paused*' -and $checks[2].Value -like '*before sending another page*') 'Driver, paused queue, and timeout each retain their next steps'
    $window.FindName('TraceSteps').ItemsSource.Clear()
    foreach ($row in @(@('Queue','Unverified','Job lookup unavailable'),@('Port handoff','Unverified','Missing event'))) {
        $record.Invoke($trace,@($stepCtor.Invoke(@([DateTime]::UtcNow.ToString('o'),$row[0],$row[1],$row[2]))))
    }
    $checks = $method.Invoke($trace,@())
    Check ($checks.Count -eq 2 -and $checks[0].Key -eq 'Queue observation' -and $checks[1].Key -eq 'Port observation') 'Missing observations offer checks without asserting failure'
    $record.Invoke($trace,@($stepCtor.Invoke(@([DateTime]::UtcNow.ToString('o'),'Port handoff','Observed','Event 307'))))
    $window.FindName('TestOutcome').SelectedIndex = 1
    Check (!$guide.IsVisible -and $tips.Items.Count -eq 0) 'Confirmed successful output removes stale advice'
    $window.FindName('TestOutcome').SelectedIndex = 3
    Check ($guide.IsVisible -and $tips.Items.Count -eq 1 -and $tips.Items[0].Value -like '*output tray*') 'Missing physical output after handoff gets a destination check'
    $panel = $window.FindName('Comparison')
    $tabs.SelectedItem = $panel
    $window.UpdateLayout()
    $body = $window.FindName('CompareBody')
    Wait-Panel { $body.IsEnabled }
    $left = $window.FindName('BaselineCase'); $right = $window.FindName('IncidentCase')
    $left.SelectedItem = @($left.Items | Where-Object { $_.ToString().EndsWith($ids[0].Substring(0,8)) })[0]
    $right.SelectedItem = @($right.Items | Where-Object { $_.ToString().EndsWith($ids[1].Substring(0,8)) })[0]
    $action = $window.FindName('Compare')
    Check $action.IsEnabled 'Selecting two cases enables comparison'
    $action.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Wait-Panel { $body.IsEnabled }
    $grid = $window.FindName('CompareRows')
    Check ($grid.IsVisible -and $grid.Items[0].Field -eq 'Default paper' -and $grid.Items[0].Incident -eq '3x5') 'GUI displays directional differences'
    Check ($window.FindName('CompareStatus').Text -like '*2026-12-14 12:34:56 UTC*') 'Report identifies the time of the selected captures'
    $window.UpdateLayout()
    Save-View $window (Join-Path $root 'build\comparison.png')
    # An active comparison and its export should survive a visit to the driver trial.
    $tabs.SelectedItem = $window.FindName('DriverPanel')
    $window.UpdateLayout()
    Check ($window.FindName('SaveTrace').IsVisible -and $window.FindName('TestOutcome').SelectedIndex -eq 3) 'Drivers retains the observed output and trace export'
    $tabs.SelectedItem = $panel
    $window.UpdateLayout()
    Check ($grid.IsVisible -and $right.SelectedIndex -ge 0 -and $left.SelectedIndex -ge 0) 'Returning to Compare cases preserves both captures and their findings'
    Check $window.FindName('ExportComparison').IsEnabled 'Displayed results enable export'
    $window.FindName('ClearComparison').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Check ($left.SelectedIndex -eq -1 -and $right.SelectedIndex -eq -1 -and !$grid.IsVisible -and !$action.IsEnabled -and !$window.FindName('ExportComparison').IsEnabled) 'Clear resets both selections and discards the exportable results'
    $left.SelectedItem = @($left.Items | Where-Object { $_.ToString().EndsWith($ids[0].Substring(0,8)) })[0]
    $right.SelectedItem = $left.SelectedItem
    Check (!$grid.IsVisible) 'Changing a source clears stale findings'
    $action.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Wait-Panel { $body.IsEnabled }
    Check (!$grid.IsVisible -and $window.FindName('CompareStatus').Text -like '*same case ID*') 'Same-case error stays in panel'
} finally {
    $window.Close()
    [Threading.SynchronizationContext]::SetSynchronizationContext($priorContext)
    foreach ($id in $ids) {
        $folder = Join-Path $caseRoot $id
        if (Test-Path $folder) { Remove-Item -LiteralPath $folder -Recurse -Force }
    }
}
# Verify the exact binary embeds the scripts the privilege-separated launcher uses.
foreach ($file in 'desktop/Capture.ps1','staff/Launch.cmd','technician/Probe.ps1','technician/Technician.ps1','Configure-PrintRepair.ps1') {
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
    # Permit only the verified capture certificates, and restore this test account on exit.
    $added = @()
    $oldPolicy = $env:PSExecutionPolicyPreference
    # The GitHub Windows host uses UTF-8 with a preamble. The first Yes must reach the worker intact.
    $oldInputEncoding = [Console]::InputEncoding
    [Console]::InputEncoding = [Text.UTF8Encoding]::new($true)
    if ($TestApprovedPublisher) {
        $store = [Security.Cryptography.X509Certificates.X509Store]::new('TrustedPublisher','CurrentUser')
        $store.Open('ReadWrite')
        foreach ($relative in 'desktop/Capture.ps1','technician/Probe.ps1','technician/Technician.ps1') {
            $sig = Get-AuthenticodeSignature -LiteralPath (Join-Path $root $relative)
            if ($sig.Status -ne 'Valid' -or !$sig.TimeStamperCertificate -or $sig.SignerCertificate.GetNameInfo('SimpleName',$false) -cne 'Princeton University') { throw "Invalid test publisher for $relative" }
            if (!$store.Certificates.Contains($sig.SignerCertificate) -and
                !(Test-Path "Cert:/LocalMachine/TrustedPublisher/$($sig.SignerCertificate.Thumbprint)") -and
                $added.Thumbprint -notcontains $sig.SignerCertificate.Thumbprint) {
                $added += $sig.SignerCertificate
            }
        }
    }
    $env:PRINTRX_CASE = $id
    $env:PRINTRX_PAPER = 'Letter'
    $env:PRINTRX_ONSET = 'WakeOrDock'
    $env:PRINTRX_PAGE = 'Untested'
    $env:PRINTRX_QUEUE = ''
    $env:PRINTRX_ACTION = 'healthy'
    $env:PRINTRX_PREVIOUS = ''
    $env:PRINTRX_STEP = '1'
    $preview = & (Join-Path $root 'desktop/Capture.ps1') --dry-run
    Check ($preview -like 'Preview:*' -and !(Test-Path -LiteralPath $dir)) 'Desktop preview performs zero writes'

    # A crash or forced close used to leave each extracted script kit in Program Files.
    # Extraction removes kits whose owner process has exited and keeps kits still in use,
    # folders that are still being created, and folders PrintRx did not name.
    $kitType = $assembly.GetType('PrintRx.Kit')
    $owner = '.printrx-kit-owner'
    $ended = Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') -ArgumentList '/d','/c','exit' -WindowStyle Hidden -PassThru
    $ended.WaitForExit()
    $self = Get-Process -Id $PID
    $fixtures = @{}
    foreach ($name in 'abandoned','legacy','active','fresh','unrelated','invalid','extra') {
        $folder = Join-Path $env:ProgramFiles ($(if ($name -eq 'unrelated') { 'PrintRx-keep-' } else { 'PrintRx-' }) + [guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($folder)
        [IO.File]::WriteAllText((Join-Path $folder 'Configure-PrintRepair.ps1'), '# synthetic kit file')
        if ($name -eq 'extra') { [IO.File]::WriteAllText((Join-Path $folder 'notes.txt'), 'retain') }
        if ($name -eq 'invalid') { [IO.File]::WriteAllText((Join-Path $folder $owner), 'invalid') }
        if ($name -in 'abandoned','extra') { [IO.File]::WriteAllText((Join-Path $folder $owner), "$($ended.Id) $($ended.StartTime.ToUniversalTime().Ticks)") }
        if ($name -eq 'active') { [IO.File]::WriteAllText((Join-Path $folder $owner), "$PID $($self.StartTime.ToUniversalTime().Ticks)") }
        if ($name -in 'legacy','unrelated','abandoned') { [IO.Directory]::SetCreationTimeUtc($folder, [datetime]::UtcNow.AddDays(-2)) }
        $fixtures[$name] = $folder
    }
    $ended.Dispose()
    # Use the GUI worker itself. Declining a locally restricted session must
    # produce no case, and accepting it must preserve the original policy evidence.
    $kit = $kitType.GetMethod('Extract', $flags).Invoke($null, @())
    try {
        try {
            Check (!(Test-Path -LiteralPath $fixtures.abandoned)) 'Extraction removes kits left by an interrupted session'
            Check ((Test-Path $fixtures.legacy) -and (Test-Path $fixtures.invalid) -and (Test-Path $fixtures.extra)) 'Unknown ownership or unrelated contents prevent deletion'
            Check ((Test-Path -LiteralPath $fixtures.active) -and (Test-Path -LiteralPath $fixtures.fresh) -and (Test-Path -LiteralPath $fixtures.unrelated)) 'Cleanup keeps kits in use, kits being created, and other folders'
            Check ((Get-Content -LiteralPath (Join-Path $kit $owner)) -eq "$PID $($self.StartTime.ToUniversalTime().Ticks)") 'Each kit records its owner process'
        } finally {
            foreach ($folder in $fixtures.Values) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
        }
        $worker = Join-Path $kit 'desktop\Capture.ps1'
        Check ([bool]((Get-Content -LiteralPath $worker -Stream Zone.Identifier) -match 'ZoneId=3')) 'Internet origin retained'
        $run = $workerType.GetMethod('Run', $flags)
        $env:PSExecutionPolicyPreference = 'Restricted'
        $questions = [Collections.Generic.List[string]]::new()
        $decline = [Func[string,bool]]{ param($q) $questions.Add($q); return $false }
        $cancelled = $false
        try { $run.Invoke($null, @($kit.PSObject.BaseObject, $null, $decline)) }
        catch {
            if ($_.Exception.GetBaseException() -isnot [OperationCanceledException]) { throw }
            $cancelled = $true
        }
        Check ($cancelled -and $questions.Count -eq 1 -and $questions[0] -like 'policy *') 'Restricted policy uses a GUI confirmation'
        Check (!(Test-Path -LiteralPath $dir)) 'Cancel leaves no case and performs no repair'
        $questions.Clear()
        $approvePolicy = [Func[string,bool]]{ param($q) $questions.Add($q); return ($q -like 'policy *') }
        if ($added.Count) {
            $cancelled = $false
            try { $run.Invoke($null, @($kit.PSObject.BaseObject, $null, $approvePolicy)) }
            catch {
                if ($_.Exception.GetBaseException() -isnot [OperationCanceledException]) { throw }
                $cancelled = $true
            }
            Check ($cancelled -and $questions[-1] -like 'publisher *' -and !(Test-Path $dir)) "Declining publisher trust stops before capture (cancelled=$cancelled, prompts=$($questions -join ', '), case=$(Test-Path $dir))"
            $questions.Clear()
        }
        $allowKnown = [Func[string,bool]]{
            param($q)
            $questions.Add($q)
            return ($q -like 'policy *' -or ($q -like 'publisher *' -and $added.Thumbprint -contains $q.Substring(10)))
        }
        # Timestamped scripts signed by another certificate can outlive its expiration.
        $trustFixtures = @{}
        if ($TestApprovedPublisher) {
            $past = (Get-Date).AddDays(-3); $expired = (Get-Date).AddDays(-1); $future = (Get-Date).AddDays(3)
            $trustFixtures.stale = New-TestCertificate 'CN=Princeton University' @('1.3.6.1.5.5.7.3.3',$identityEku) $past $expired
            $trustFixtures.current = New-TestCertificate 'CN=Princeton University' @('1.3.6.1.5.5.7.3.3',$identityEku) $past $future
            $trustFixtures.other = New-TestCertificate 'CN=Princeton University' @('1.3.6.1.5.5.7.3.3') $past $expired
            foreach ($cert in $trustFixtures.Values) {
                Set-StoreCertificate TrustedPublisher CurrentUser $cert
                Remove-Item -LiteralPath "Cert:\CurrentUser\My\$($cert.Thumbprint)"
            }
        }
        try {
            $run.Invoke($null, @($kit.PSObject.BaseObject, $null, $allowKnown))
            if ($TestApprovedPublisher) {
                $trusted = 'Cert:\CurrentUser\TrustedPublisher\'
                Check (Test-Path -LiteralPath ($trusted + $trustFixtures.stale.Thumbprint)) 'Approval preserves expired signing certificates for other scripts'
                Check ((Test-Path -LiteralPath ($trusted + $trustFixtures.current.Thumbprint)) -and (Test-Path -LiteralPath ($trusted + $trustFixtures.other.Thumbprint))) 'Approval keeps unexpired certificates and other identities'
                Check (@($added | Where-Object { !(Test-Path -LiteralPath ($trusted + $_.Thumbprint)) }).Count -eq 0) 'Certificates used by this release stay trusted even after they expire'
            }
        } finally {
            foreach ($cert in $trustFixtures.Values) { Set-StoreCertificate TrustedPublisher CurrentUser $cert -Remove }
        }
        Check ($questions.Count -eq (1 + $added.Count) -and $questions[0] -like 'policy *') 'Consent applies only to the capture process'
        Check ((Get-ExecutionPolicy) -eq 'Restricted') 'Parent policy stays restricted'
        if ($TestApprovedPublisher) {
            $env:PSExecutionPolicyPreference = 'AllSigned'
            $env:PRINTRX_STEP = '2'
            $env:PRINTRX_ACTION = 'selected-queue'
            $env:PRINTRX_QUEUE = 'PrintRx synthetic reappearing queue'
            $env:PRINTRX_PREVIOUS = '001-healthy'
            $questions.Clear()
            $run.Invoke($null, @($kit.PSObject.BaseObject, $null, $decline))
            Check ($questions.Count -eq 0 -and (Test-Path (Join-Path $dir '002-selected-queue.txt'))) 'Approved AllSigned follow-up needs no prompts'
        }
        if ($TestApprovedPublisher) {
            # Exercise both GUI configuration previews without changing the fixed restart task.
            $configSig = Get-AuthenticodeSignature -LiteralPath (Join-Path $kit 'Configure-PrintRepair.ps1')
            $signer = $configSig.SignerCertificate
            if (!$store.Certificates.Contains($signer) -and $added.Thumbprint -notcontains $signer.Thumbprint) { $added += $signer }
            $config = $assembly.GetType('PrintRx.TechnicianTools').GetMethod('Configure',$flags)
            $prompts = [Collections.Generic.List[string]]::new()
            $cancelChange = [Func[string,bool]]{ param($q) $prompts.Add($q); return $false }
            $null = $config.Invoke($null,@($kit.PSObject.BaseObject,$false,'S-1-5-21-1-2-3-1001',$allowKnown,$cancelChange))
            $null = $config.Invoke($null,@($kit.PSObject.BaseObject,$true,'',$allowKnown,$cancelChange))
            Check ($prompts.Count -eq 2 -and $prompts[0] -match 'S-1-5-21-1-2-3-1001' -and $prompts[1] -match 'Remove') 'Signed installer validates setup and removal before prompting for either change'
            $native = $assembly.GetType('PrintRx.TechnicianTools').GetMethod('NativeSample',$flags).Invoke($null,@($kit.PSObject.BaseObject))
            Check ($native -match 'USB print monitor' -and $native -match 'Print Spooler status') 'Native GUI worker uses the embedded kit without PowerShell'
        }
        if ($TestImpostorPublisher) {
            # A valid, timestamped signature from a trusted certificate that only borrows the
            # publisher name must never run. The second fixture also copies the verified identity
            # usage, so the issuing Microsoft Trusted Signing CA must be checked as well.
            $env:PSExecutionPolicyPreference = 'AllSigned'
            $env:PRINTRX_STEP = '9'
            $env:PRINTRX_ACTION = 'observation'
            $env:PRINTRX_PREVIOUS = ''
            $body = (Get-Content -Raw -LiteralPath (Join-Path $root 'desktop/Capture.ps1')) -replace '(?s)# SIG # Begin signature block.*$',''
            foreach ($usages in @('1.3.6.1.5.5.7.3.3'), @('1.3.6.1.5.5.7.3.3',$identityEku)) {
                $impostor = New-TestCertificate 'CN=Princeton University' $usages (Get-Date).AddDays(-1) (Get-Date).AddDays(2)
                try {
                    Set-StoreCertificate Root LocalMachine $impostor
                    Set-StoreCertificate TrustedPublisher LocalMachine $impostor
                    [IO.File]::WriteAllText($worker, $body)
                    $null = Set-AuthenticodeSignature -LiteralPath $worker -Certificate $impostor -HashAlgorithm SHA256 -TimestampServer 'http://timestamp.digicert.com'
                    $fixture = Get-AuthenticodeSignature -LiteralPath $worker
                    if ($fixture.Status -ne 'Valid' -or !$fixture.TimeStamperCertificate) { throw "Impostor fixture is not a valid timestamped signature ($($fixture.Status))." }
                    $questions.Clear()
                    $reason = ''
                    try { $run.Invoke($null, @($kit.PSObject.BaseObject, $null, $allowKnown)) }
                    catch { $reason = $_.Exception.GetBaseException().Message }
                    Check ($reason -like '*could not verify*Capture.ps1*' -and $questions.Count -eq 0) "A trusted look-alike signer is rejected before any prompt ($($usages -join ', '): $reason)"
                    $reason = ''
                    # The release script is unsigned, so lift the AllSigned capture policy while it runs.
                    $policy = $env:PSExecutionPolicyPreference
                    $env:PSExecutionPolicyPreference = 'Bypass'
                    try { $null = & (Join-Path $root 'scripts/Test-ReleaseSignature.ps1') -File $worker } catch { $reason = $_.Exception.Message }
                    finally { $env:PSExecutionPolicyPreference = $policy }
                    Check ($reason -like '*Unexpected publisher*') "Release verification rejects the look-alike signer ($reason)"
                } finally {
                    Set-StoreCertificate Root LocalMachine $impostor -Remove
                    Set-StoreCertificate TrustedPublisher LocalMachine $impostor -Remove
                    Set-StoreCertificate TrustedPublisher CurrentUser $impostor -Remove
                    Remove-Item -LiteralPath "Cert:\CurrentUser\My\$($impostor.Thumbprint)" -ErrorAction SilentlyContinue
                }
            }
            Check (!(Test-Path -LiteralPath (Join-Path $dir '009-observation.json'))) 'No look-alike capture ran'
        }
        # Damage only the test extraction and verify the error reaches the desktop before execution.
        [IO.File]::AppendAllText($worker, '# altered')
        $env:PSExecutionPolicyPreference = 'AllSigned'
        $reason = ''
        try { $run.Invoke($null, @($kit.PSObject.BaseObject, $null, $decline)) }
        catch { $reason = $_.Exception.GetBaseException().Message }
        Check ($reason -like '*could not verify*Capture.ps1*') 'Invalid signatures return an actionable error'
    } finally {
        $kitType.GetMethod('Release', $flags).Invoke($null, @($kit.PSObject.BaseObject))
        Check (!(Test-Path -LiteralPath $kit)) 'Releasing a kit removes its extracted scripts'
    }
    $case = Get-Content -Raw -LiteralPath (Join-Path $dir 'case.json') | ConvertFrom-Json
    $sample = Get-Content -Raw -LiteralPath (Join-Path $dir '001-healthy.json') | ConvertFrom-Json
    Check ($case.Onset -eq 'None') 'A healthy case never records a stale fault onset'
    Check ($case.OriginalPolicy -eq 'Restricted') 'Case records the policy before consent'
    Check ($case.Kind -eq 'healthy' -and $sample.Capture -eq 'healthy') 'Known-good case metadata'
    Check ($sample.Snapshot.Service.State -eq 'OK') 'Live Windows service probe'
    Check (Test-Path -LiteralPath (Join-Path $dir '001-healthy.txt')) 'Readable findings'
} finally {
    [Console]::InputEncoding = $oldInputEncoding
    Remove-Item Env:PRINTRX_ONSET -ErrorAction SilentlyContinue
    $env:PSExecutionPolicyPreference = $oldPolicy
    if ($store) {
        try { foreach ($cert in $added) { $store.Remove($cert) } } finally { $store.Close() }
    }
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
if ($failures.Count) { throw "$($failures.Count) desktop checks failed: $($failures -join ' | ')" }
if (!$passed) { throw 'No desktop checks ran' }
foreach ($reason in $skipped) { Write-Output "Skipped: $reason" }
Write-Output "$passed Windows desktop checks passed, $($skipped.Count) skipped."
