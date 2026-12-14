#requires -version 5.1
[CmdletBinding()]
param(
    [Alias('dry-run')][switch] $DryRun,
    [Parameter(ValueFromRemainingArguments)][ValidateSet('--dry-run')][string[]] $Options
)

function Invoke-Probe($Section, $QueueName, $QueueInfo) {
    $timeout = if ($Section -eq 'Restart') { 60 } else { 20 }
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = if ($env:OS -eq 'Windows_NT') {
        Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    } else { (Get-Command pwsh -CommandType Application -ErrorAction Stop).Source }
    $info.Arguments = '-NoLogo -NoProfile -NonInteractive -File "' +
        (Join-Path $PSScriptRoot 'Probe.ps1') + '" -Section ' + $Section
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $info.EnvironmentVariables['PRINTDR_QUEUE'] = [string]$QueueName
    $info.EnvironmentVariables['PRINTDR_PORT'] = [string]$QueueInfo.Port
    $info.EnvironmentVariables['PRINTDR_DRIVER'] = [string]$QueueInfo.Driver

    $proc = [Diagnostics.Process]::new()
    $proc.StartInfo = $info
    try {
        $null = $proc.Start()
        $output = $proc.StandardOutput.ReadToEndAsync()
        $errors = $proc.StandardError.ReadToEndAsync()
        if (!$proc.WaitForExit(1000 * $timeout)) {
            $proc.Kill()
            return @{ State = 'Timeout'; Rows = @(); Seconds = $timeout }
        }
        if ($proc.ExitCode -ne 0) {
            return @{ State = 'Unavailable'; Rows = @(); ExitCode = $proc.ExitCode }
        }
        $result = ConvertFrom-Json -InputObject ($output.GetAwaiter().GetResult()) -ErrorAction Stop
        if ($result.State -notin 'OK','Unavailable') { throw 'Invalid probe response' }
        $result
    } catch {
        @{ State = 'Unavailable'; Rows = @(); Reason = $_.Exception.GetType().Name }
    } finally { $proc.Dispose() }
}

function Select-Queue {
    $inventory = Invoke-Probe 'Inventory'
    if ($inventory.State -ne 'OK' -or !$inventory.Rows.Count) {
        Write-Host "Live queue list $($inventory.State), $($inventory.Rows.Count) visible. Checking registered queues."
        $inventory = Invoke-Probe 'RegisteredQueues'
    }
    $rows = @($inventory.Rows | Sort-Object Name)
    if ($inventory.State -ne 'OK' -or !$rows.Count) {
        Write-Host "Queue list $($inventory.State), $($rows.Count) visible. Continuing with PC-level evidence."
        return
    }
    for ($i = 0; $i -lt $rows.Count; $i++) {
        Write-Host ("{0,3}  {1}  [{2}]" -f ($i + 1), $rows[$i].Name, $rows[$i].PortName)
    }
    do {
        $answer = Read-Host 'Affected printer number, or Enter for a missing printer'
        if (!$answer) { return }
        $index = 0
        if ([int]::TryParse($answer, [ref]$index) -and $index -ge 1 -and $index -le $rows.Count) {
            return $rows[$index - 1].Name
        }
    } while ($true)
}

function Read-Snapshot($QueueName) {
    $data = [ordered]@{ Utc = [datetime]::UtcNow.ToString('o') }
    $sections = @('Registration','Service','System','Devices','SignedDrivers','SpoolFiles','PrintAdmin','PrintOperational','CrashEvents','ServiceEvents','DeviceEvents','WakeEvents')
    if ($QueueName) { $sections = @('Queue','QueueFlags','Jobs','Paper','Driver','Port') + $sections }
    foreach ($section in $sections) {
        Write-Host "  $section" -NoNewline
        if ($section -in 'Driver','Port' -and !$data.Queue.Rows.Found) {
            $data[$section] = @{ State = 'NoQueueMapping'; Rows = @() }
        } else {
            $q = if ($data.Queue.Rows) { $data.Queue.Rows[0] }
            $data[$section] = Invoke-Probe $section $QueueName $q
        }
        Write-Host "  $($data[$section].State)"
    }
    [pscustomobject]$data
}

function Get-Findings($Now, $Before, $Paper, $Page, $Label) {
    $s = $Now.Service.Rows | Select-Object -First 1
    $q = $Now.Queue.Rows | Select-Object -First 1
    $jobs = $Now.Jobs.Rows | Select-Object -First 1
    $size = $Now.Paper.Rows.PaperSize
    if ($s) {
        "Spooler $($s.State), startup $($s.Mode), PID $($s.ProcessId), exit code $($s.ExitCode)."
        if ($s.State -ne 'Running') { 'Service failure or transition. Check ServiceEvents and CrashEvents for this time.' }
    }
    if ($q.Found) {
        "Queue $($q.Key) uses $($q.Driver) on $($q.Port). Windows status $($q.Status), work offline $($q.WorkOffline)."
        if ($q.WorkOffline -or $q.Status -eq 7) { 'Queue reports offline. Check Use Printer Offline and compare the port with Devices before changing the driver.' }
        if ($q.QueuesOnPort -gt 1) { "$($q.QueuesOnPort) queues share the port. Confirm which queue the application submitted to." }
        if ($Now.Port.State -eq 'OK' -and !$Now.Port.Rows.Found) { 'Configured port was absent from the port inventory. Inspect the queue binding in Print Management.' }
        if ($Now.Driver.State -eq 'OK' -and !$Now.Driver.Rows.Found) { 'Configured driver was absent from the driver inventory. Verify the registered driver package.' }
    } elseif ($q) { 'The selected queue is missing. Check the queue registration and USB device inventory.' }
    $flags = [string]$Now.QueueFlags.Rows.Flags
    if ($flags -match 'Paused|Paper|Jam|Door|Intervention|Toner') {
        "Queue flags $flags. Check queue pause controls and the physical printer display."
    }
    if (!$q -and $Now.Queue -and $Now.Registration.Rows) {
        $registered = $Now.Registration.Rows[0]
        "The live queue probe was $($Now.Queue.State). Windows still has a registration on $($registered.Port) using $($registered.Driver). Check service and crash evidence."
    }
    if ($q -and !$q.Found -and $Now.Registration.Rows) {
        'The queue is registered in Windows but absent from the live provider. Inspect spooler and driver events before reinstalling.'
    }
    if ($jobs) { "$($jobs.Count) queued jobs. Compare oldest job IDs, timestamps and progress at the next capture." }
    if ($size) {
        "Queue paper size $size (technician context)."
        if ($Paper -in 'Letter','A4','Legal' -and $size -notin $Paper,("NorthAmerica" + $Paper),("ISO" + $Paper)) {
            "Expected $Paper. Compare the reported size with Printing Defaults, the staff user's preferences, and the app's page setup."
        }
    }
    $matched = @($Now.Devices.Rows | Where-Object { $q.PnpKey -and $_.Key -eq $q.PnpKey })
    if ($matched.Count -and ($matched[0].Problem -gt 0 -or $matched[0].Present -eq $false)) {
        "Matched printer node has problem code $($matched[0].Problem), present $($matched[0].Present). Inspect that device in Device Manager."
    } elseif ($Now.Devices.State -eq 'OK' -and $q.Port -match '^USB' -and
        !@($Now.Devices.Rows | Where-Object { $_.UsbPrintNode -and $_.Present }).Count) {
        'No present USB printing node was observed on this PC. Compare a direct USB connection and capture again.'
    }
    $keys = @($matched | ForEach-Object { $_.Key })
    $pnpEvent = $Now.DeviceEvents.Rows.Events | Where-Object {
        @($_.DeviceKeys | Where-Object { $keys -contains $_ }).Count -gt 0
    } | Select-Object -First 1
    if ($pnpEvent) { "Kernel-PnP warning/error for the matched node at $($pnpEvent.Utc), System record $($pnpEvent.Record). Compare with the time printing stopped." }
    $wake = $Now.WakeEvents.Rows.Events | Select-Object -First 1
    if ($wake) { "Last observed wake in the 24-hour window: $($wake.Utc). Compare with the onset of the fault." }
    $termination = $Now.ServiceEvents.Rows.Events | Where-Object Id -in 7031,7034 | Select-Object -First 1
    if ($termination) { "Unexpected spooler termination at $($termination.Utc), System record $($termination.Record). Look for a matching Application Error and faulting module." }
    foreach ($entry in @($Now.CrashEvents.Rows.Events | Select-Object -First 1)) {
        if ($entry) { "Print process crash at $($entry.Utc), module $($entry.Module), Application record $($entry.Record). Compare with incident time and driver version." }
    }
    foreach ($entry in @($Now.PrintAdmin.Rows.Events | Where-Object { $_.MentionsQueue -and $_.Id -eq 372 } | Select-Object -First 1)) {
        if ($entry) { "Print failure mentioning this queue at $($entry.Utc). Check PrintService/Admin record $($entry.Record), Win32 code $($entry.Win32Code)." }
    }
    if ($Now.PrintOperational.State -eq 'OK' -and $Now.PrintOperational.Rows.Enabled -contains $false) {
        'PrintService/Operational was disabled. Historical job-completion events are unavailable from that channel.'
    }
    if ($Before) {
        'Comparison with the previous capture:'
        foreach ($spec in @('Service.State','Service.ProcessId','Queue.Port','Queue.Driver','Queue.WorkOffline','QueueFlags.Flags','Jobs.Count','Paper.PaperSize','SpoolFiles.FileCount')) {
            $group,$field = $spec.Split('.')
            $old = $Before.$group.Rows | Select-Object -First 1
            $new = $Now.$group.Rows | Select-Object -First 1
            if ($null -ne $old.$field -and $null -ne $new.$field) { "  $spec  $($old.$field) -> $($new.$field)" }
        }
        if ($jobs.Count -gt 0 -and $Before.Jobs.Rows -and $Before.Jobs.Rows[0].Count -gt 0) {
            $first = $jobs.OldestJobs[0]
            $last = $Before.Jobs.Rows[0].OldestJobs | Select-Object -First 1
            if ($last -and $first.Id -eq $last.Id -and $first.SubmittedUtc -eq $last.SubmittedUtc) {
                "Job $($first.Id) is still at the front. Check its status and the printer display before resubmitting."
            }
        }
    }
    if ($Page) { "Physical page check: $Page." }
    if ($Label -eq 'after-restart' -and $Page -eq 'PrintedCorrectly' -and $s.State -eq 'Running' -and $Before.Service.Rows) {
        $prior = $Before.Service.Rows[0]
        if ($prior.State -ne 'Running' -or $prior.ProcessId -ne $s.ProcessId) {
            'Printing resumed with a different or newly started spooler instance. The restart recovered this incident. Use crash, driver and USB evidence to investigate recurrence.'
        }
    }
    if ($Page -eq 'NoPage' -and $s.State -eq 'Running') {
        'The service is running and the page did not arrive. If a job remains, inspect the head job, queue flags and USB node. If the queue drained, confirm the app selected this queue and check the printer display.'
    }
    if ($Page -eq 'WrongPaper') { 'A page reached the printer. Compare the application page setup and staff printing preferences with the captured queue default.' }
    foreach ($field in $Now.PSObject.Properties) {
        if ($field.Name -ne 'Utc' -and $field.Value.State -ne 'OK') { "$($field.Name) evidence: $($field.Value.State). See the snapshot for details." }
    }
}

function Save-Json($Path, $Object) {
    $json = ConvertTo-Json -InputObject $Object -Depth 12
    $temp = "$Path.tmp"
    [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temp, $Path)
}

function Save-Capture($Dir, $Number, $Label, $Snapshot, $Before, $Paper, $Page) {
    $stem = Join-Path $Dir ('{0:D3}-{1}' -f $Number,$Label)
    Save-Json "$stem.json" @{ Number = $Number; Capture = $Label; PhysicalPage = $Page; Snapshot = $Snapshot }
    $lines = @(Get-Findings $Snapshot $Before $Paper $Page $Label)
    $lines | Set-Content -LiteralPath "$stem.txt" -Encoding UTF8 -ErrorAction Stop
    $lines | ForEach-Object { Write-Host $_ }
}

function New-PrintCase($CaseRoot, $Queue, $Paper, $Trigger, $Id, $Kind = 'Incident') {
    $dir = Join-Path $CaseRoot $id
    $null = [IO.Directory]::CreateDirectory($dir)

    Save-Json (Join-Path $dir 'case.json') ([ordered]@{
        Schema = 1; Incident = $id; Kind = $Kind; ExpectedPaper = $paper; Onset = $trigger
        QueueSelected = [bool]$queue; OriginalPolicy = $env:PRINTDR_INITIAL_POLICY
        OriginalScopes = $env:PRINTDR_INITIAL_SCOPES
        EffectivePolicy = [string](Get-ExecutionPolicy)
        PolicyScopes = @(Get-ExecutionPolicy -List | ForEach-Object { @{ Scope = [string]$_.Scope; Policy = [string]$_.ExecutionPolicy } })
        PowerShell = [string]$PSVersionTable.PSVersion
    })
    return $dir
}

function Invoke-Incident($CaseRoot = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'PrintDr\Incidents')) {
    $queue = Select-Queue
    $paper = switch (Read-Host 'Expected paper: 1 Letter, 2 A4, 3 Legal, Enter other/unknown') {
        '1' { 'Letter' } '2' { 'A4' } '3' { 'Legal' } default { 'Unspecified' }
    }
    $trigger = switch (Read-Host 'Fault first noticed: 1 after wake/docking, 2 during printing, Enter unknown') {
        '1' { 'WakeOrDock' } '2' { 'DuringPrinting' } default { 'Unknown' }
    }
    $id = [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
    $dir = New-PrintCase $CaseRoot $queue $paper $trigger $id
    Write-Host "Case folder: $dir"
    $number = 1
    $latest = Read-Snapshot $queue
    Save-Capture $dir $number 'baseline' $latest $null $paper
    while ($true) {
        if (!$queue) { Write-Host '[S] Select the printer if its queue has reappeared' }
        $choice = Read-Host '[C] Capture again  [R] Restart and compare  [Z] Save ZIP and finish  [Enter] Finish case'
        if (!$choice) { Write-Host "Case saved in $dir"; return }
        if ($choice -eq 'S' -and !$queue) {
            $queue = Select-Queue
            if ($queue) {
                $latest = Read-Snapshot $queue
                Save-Capture $dir (++$number) 'selected-queue' $latest $null $paper
            }
            continue
        }
        if ($choice -eq 'Z') {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [IO.Compression.ZipFile]::CreateFromDirectory($dir, "$dir.zip")
            Write-Host "Case ZIP: $dir.zip"
            return
        }
        if ($choice -notin 'C','R') { continue }
        $label = 'observation'
        if ($choice -eq 'R') {
            Write-Host 'Restart interrupts all printing on this PC. Pending pages may resume or repeat.'
            if ((Read-Host 'Type RESTART to collect a fresh baseline and restart the Spooler') -ne 'RESTART') { continue }
            $before = Read-Snapshot $queue
            Save-Capture $dir (++$number) 'before-restart' $before $latest $paper
            $latest = $before
            $prefix = Join-Path $dir ('{0:D3}-restart' -f (++$number))
            Save-Json "$prefix-request.json" @{ RequestedUtc = [datetime]::UtcNow.ToString('o') }
            $action = Invoke-Probe 'Restart'
            Save-Json "$prefix-result.json" @{ FinishedUtc = [datetime]::UtcNow.ToString('o'); Result = $action }
            Write-Host "Restart request: $($action.State) $($action.Rows.ObservedState)."
            $label = 'after-restart'
        }
        Write-Host 'Check for the waiting page first. If the queue is empty, try one page from the staff app.'
        $page = switch (Read-Host 'Result: 1 printed correctly, 2 wrong paper, 3 no page, Enter untested') {
            '1' { 'PrintedCorrectly' } '2' { 'WrongPaper' } '3' { 'NoPage' } default { 'Untested' }
        }
        $new = Read-Snapshot $queue
        Save-Capture $dir (++$number) $label $new $latest $paper $page
        $latest = $new
    }
}

function Invoke-Technician {
    $ErrorActionPreference = 'Stop'
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run Printer Technician.cmd as administrator.'
    }
    $setup = Join-Path (Split-Path $PSScriptRoot) 'Configure-PrintRepair.ps1'
    while ($true) {
        Write-Host 'PRINTER HELP - TECHNICIAN'
        switch (Read-Host '[1] Diagnose a printer  [2] Set up staff restart  [3] Remove staff restart  [Enter] Exit') {
            '1' { Invoke-Incident }
            '2' {
                $sid = Read-Host 'SID from whoami /user in the staff session (Enter to cancel)'
                if ($sid) {
                    & $setup -OperatorSid $sid -WhatIf
                    if ((Read-Host 'Apply this staff access? Type YES') -eq 'YES') { & $setup -OperatorSid $sid }
                }
            }
            '3' {
                & $setup -Remove -WhatIf
                if ((Read-Host 'Remove the staff restart task? Type REMOVE') -eq 'REMOVE') { & $setup -Remove }
            }
            '' { return }
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if ($DryRun -or $Options -contains '--dry-run') {
        Write-Output 'Preview: select a queue, inspect printer, USB, service and event evidence, then save a local case. Restart and staff access changes require separate confirmation.'
        return
    }
    Invoke-Technician
}
