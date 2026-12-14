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

# SIG # Begin signature block
# MIIxIwYJKoZIhvcNAQcCoIIxFDCCMRACAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCDL70srIUlRZNA7
# OSGepH8xIr++pmAl/ad4ZIjr9KZSS6CCFYQwggayMIIEmqADAgECAhMzAA9KQJ3K
# iTAm7rTNAAAAD0pAMA0GCSqGSIb3DQEBDAUAMFoxCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJ
# RCBWZXJpZmllZCBDUyBBT0MgQ0EgMDMwHhcNMjYxMjEyMjE0OTAwWhcNMjYxMjE1
# MjE0OTAwWjB0MQswCQYDVQQGEwJVUzETMBEGA1UECBMKTmV3IEplcnNleTESMBAG
# A1UEBxMJUHJpbmNldG9uMR0wGwYDVQQKExRQcmluY2V0b24gVW5pdmVyc2l0eTEd
# MBsGA1UEAxMUUHJpbmNldG9uIFVuaXZlcnNpdHkwggGiMA0GCSqGSIb3DQEBAQUA
# A4IBjwAwggGKAoIBgQDRwAtk6Mk8ba56+4XIZXQm2F0GxzWHCGaT2ld4hjYA4Oqy
# vMF731NoOxXhPJFyYlMN5lspqDxXotCkWv6pM6fqWt9ec9G1OWe4z8EgseRPZ5gF
# ZPHwOUo3cCbP321S0jmPl5rciejEqUdTIUukzsiP94HaQ9j3RuEtpBUv2h1uyt1r
# xVDMZK+4Mikv5TTnyFnYwkaqsFZ9xpIY3znXL9N0sun8b0tn+1Lsb/ELyH2SYeqI
# NC0ZRts6BLSuMDMmSXT6AhIyn9tq2lPGG59aAHiCs2RBRYL5YA2jW50vBWL8GJtf
# EY/ESHn9gSfHhbxM0FV6z042Q9qBGkk1CDzMiS/0fISmzShZfxSkL2QoTyl6He6O
# 0QRioJ3CbPa8dgkYiYZ7gPN1/ksAp8epZtG+Sp0Gp4maNxaoxYXFURsEW3PVvpRi
# VhxD6IT70jXoZy3aTQC0342pkNxAeB+bGarNkZpFpBNXahgtaYl2ISzDiAX77oee
# BzUcFmwQJfYEijTYJ/kCAwEAAaOCAdUwggHRMAwGA1UdEwEB/wQCMAAwDgYDVR0P
# AQH/BAQDAgeAMDwGA1UdJQQ1MDMGCisGAQQBgjdhAQAGCCsGAQUFBwMDBhsrBgEE
# AYI3YYLryJU0gd2S5EWDjc2RW4z40C0wHQYDVR0OBBYEFH5rV+PpfwH6hsx5wM9T
# u5Dm86YSMB8GA1UdIwQYMBaAFKRDDH92WqWF5z6NKA8MF6JFaXDGMGcGA1UdHwRg
# MF4wXKBaoFiGVmh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY3JsL01p
# Y3Jvc29mdCUyMElEJTIwVmVyaWZpZWQlMjBDUyUyMEFPQyUyMENBJTIwMDMuY3Js
# MHQGCCsGAQUFBwEBBGgwZjBkBggrBgEFBQcwAoZYaHR0cDovL3d3dy5taWNyb3Nv
# ZnQuY29tL3BraW9wcy9jZXJ0cy9NaWNyb3NvZnQlMjBJRCUyMFZlcmlmaWVkJTIw
# Q1MlMjBBT0MlMjBDQSUyMDAzLmNydDBUBgNVHSAETTBLMEkGBFUdIAAwQTA/Bggr
# BgEFBQcCARYzaHR0cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9Eb2NzL1Jl
# cG9zaXRvcnkuaHRtMA0GCSqGSIb3DQEBDAUAA4ICAQCPM0w/Lqyheib2567cXtYu
# eXqzphOSIFt1rUNsTpf2cJchpKRYiR5oB9TbTwkOxZA77acvesKgj0+MydJ3Klb3
# fsnoyiJ62X89axA+Xwrx8itL8Qg+u9fdOORrUc4hvDqCMVGtGiBm82P7cuteHyhF
# om4l8oM7O0C3bOoTVtDbOLfY1wk4jrRblTdFwROMjEz+EUvIMW656PkZFQvSxhN7
# 60mm5BweeaO1Bms1r3lQOImYrXthbmDZo/W6PGfgKT7q5ZRkiupPqh/GUdBeEoR7
# seP9foTEFEeej5uqfwFs4fjfYMBRY87D9CwXidpEqeTDdYJ9ZRz4r8ohiHorcljj
# bNGhcdAPPFs1eJzGK0ZYz7u6greyJYN+dRq4uhSEyOruuTlYv3GqOLWAIsfTVk70
# NzX2Hk7wcw8CaOdFgr3RmrOpKIXQqGrxBv7kv1kArlYJoTcxvGX6dUOdae1r3Dok
# W64l6ZqKKsa47pW5yk44+i2oM9DI2M8LquGineKcS+9eIL575nw55qoBC3ZAuc17
# 2nA6EycYJkGlDPdnvNTo+LU0hIBGcI+oQ6aWZ9FBdxSY9wlHq5EBB5h7LhMOWlI7
# KSiPJ2maFPpmFYqckB+EG/v04TdjOJR0Wv32vHeHTI3UnLPE2snyhFoAOg+lQ22y
# oJZX5Z4P/2CUNWa9ViV20TCCBygwggUQoAMCAQICEzMAAAAYDeuRVamKAJgAAAAA
# ABgwDQYJKoZIhvcNAQEMBQAwYzELMAkGA1UEBhMCVVMxHjAcBgNVBAoTFU1pY3Jv
# c29mdCBDb3Jwb3JhdGlvbjE0MDIGA1UEAxMrTWljcm9zb2Z0IElEIFZlcmlmaWVk
# IENvZGUgU2lnbmluZyBQQ0EgMjAyMTAeFw0yNjAzMjYxODExMzJaFw0zMTAzMjYx
# ODExMzJaMFoxCzAJBgNVBAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9y
# YXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJRCBWZXJpZmllZCBDUyBBT0MgQ0Eg
# MDMwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQDIgNpgNFaiif2VWeWP
# 5I6PnFXxJ/lB37fJR55GCvR7GLZBMkBijbiKVwgpBI3xM5nf484znH/qncJ+OCq6
# y3jgnQW+R8Zd7U+7LjlrmcskalzSQ0ghMxEpnBW8/HHs2V8ZJzQk6HP+SDsbvsL7
# LdlH/eO2l4mknhDBwr0Z/Q966TvEth5b8kCxj1vqiV4YNthLGRqZR9u2fK/yBMWu
# 83p6O4uo2Edg++gEew5IL7vnnnKFqmSh/R9vPJy3WF1YcZewAUx8sXZNUnx3ZhVg
# 59l2LpitPiwzE6FMqIsqaEvVe3MzuFd2a/uWDZH6VbDyUiRK78mIg1DQYA9zDEyy
# BFcNI+nxVSzglvL6u7PRuNqgcV3sf6ELxw89ysQM/Z4R1hRFWXRpyOWKKAKtfBHT
# k0UnNiPcxmLMMYs8jeUjOidfVPjTIry/UVwnwxdlkK85cZfBEMYZ/DBNOwdomP45
# 9Y1n8izKkbhsa+p4lw+cQVxATBFx9ggR79HhryT7HDmpPLvkJvBZ4wW4CW32UT2S
# MyDe28nIOU3m+hfHlVeKcLBQcym5VoRDjIcCVI7uqgGW2PNME0cfei8zCwCy6HCs
# ssJWFS7eg/YbFhnATJcyWfMrkNuAbMfMN8Npg8crS6jVVowyD0GG5zdgi+uQVcSK
# /638mA1xEYK3pnIoQgO09uuDBwIDAQABo4IB3DCCAdgwDgYDVR0PAQH/BAQDAgGG
# MBAGCSsGAQQBgjcVAQQDAgEAMB0GA1UdDgQWBBSkQwx/dlqlhec+jSgPDBeiRWlw
# xjBUBgNVHSAETTBLMEkGBFUdIAAwQTA/BggrBgEFBQcCARYzaHR0cDovL3d3dy5t
# aWNyb3NvZnQuY29tL3BraW9wcy9Eb2NzL1JlcG9zaXRvcnkuaHRtMBkGCSsGAQQB
# gjcUAgQMHgoAUwB1AGIAQwBBMBIGA1UdEwEB/wQIMAYBAf8CAQAwHwYDVR0jBBgw
# FoAU2UEpsA8PY2zvadf1zSmepEhqMOYwcAYDVR0fBGkwZzBloGOgYYZfaHR0cDov
# L3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwSUQlMjBW
# ZXJpZmllZCUyMENvZGUlMjBTaWduaW5nJTIwUENBJTIwMjAyMS5jcmwwfQYIKwYB
# BQUHAQEEcTBvMG0GCCsGAQUFBzAChmFodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20v
# cGtpb3BzL2NlcnRzL01pY3Jvc29mdCUyMElEJTIwVmVyaWZpZWQlMjBDb2RlJTIw
# U2lnbmluZyUyMFBDQSUyMDIwMjEuY3J0MA0GCSqGSIb3DQEBDAUAA4ICAQBxxyBW
# +X6mhdRiSwD9PMMWcGUAnx5/QUwnNvZdFGEX+4DRDIr9WCh4C87wHtw+lg1D3uzK
# 10DstPX0LFLBFAC3vWMYX4ImXwoLhoR0xlN8mUdorJ3bgnpCJWuI1531Z1rCwPuU
# rSkBxfOIGDk3p2ECb3Ho/xHi5PRSR/OUrWuQHwXiaXMTuXu3IRLezwVkZpFmNwYR
# D57R9Nx2F/yM7tzOY0Hh0hGCaYEK38/6FrS0SXadXWyDUCfn5XOGACRjUCnHx+JQ
# UG0f4SHD+iblpAI0gl+ZHnVmdXXxHTZeTa0CYCIhFxKP2922s0g6zLmeiV13LWUm
# tt/UF7TrWXpMi2/0UNniaDoH7rnPGRV5xVX8uXy4sZii4aswzqPM7Y7+mzcranqZ
# 8EjZk5gjLhQ3A2sZaprlOu8CaRmyfcIiVH7zVfgAvm81MWXFziAf7my7QOvnyEFP
# Gddq8MSfPtfRyw/Uq3uH6KpoaJNIfPYH6fceZSi53Rat1A9grExq3ROjhhSpTcch
# uBItAMNVPxoKNbUm+iR/X3XkL+9WQginjyHe+hXLclY8vAGXFD1p40PqMIpAYsmE
# JBFKW9df4//1N5oQDr/FY9IBJl/oSS979i5rtT7NZz9KvYraCPRBGs0QCy+sWvgQ
# a0coM70QJVLeVwmSxUO/0od0w9Qry7bSLrxGoDCCB54wggWGoAMCAQICEzMAAAAH
# h6M0o3uljhwAAAAAAAcwDQYJKoZIhvcNAQEMBQAwdzELMAkGA1UEBhMCVVMxHjAc
# BgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjFIMEYGA1UEAxM/TWljcm9zb2Z0
# IElkZW50aXR5IFZlcmlmaWNhdGlvbiBSb290IENlcnRpZmljYXRlIEF1dGhvcml0
# eSAyMDIwMB4XDTIxMDQwMTIwMDUyMFoXDTM2MDQwMTIwMTUyMFowYzELMAkGA1UE
# BhMCVVMxHjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjE0MDIGA1UEAxMr
# TWljcm9zb2Z0IElEIFZlcmlmaWVkIENvZGUgU2lnbmluZyBQQ0EgMjAyMTCCAiIw
# DQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBALLwwK8ZiCji3VR6TElsaQhVCbRS
# /3pK+MHrJSj3Zxd3KU3rlfL3qrZilYKJNqztA9OQacr1AwoNcHbKBLbsQAhBnIB3
# 4zxf52bDpIO3NJlfIaTE/xrweLoQ71lzCHkD7A4As1Bs076Iu+mA6cQzsYYH/Cbl
# 1icwQ6C65rU4V9NQhNUwgrx9rGQ//h890Q8JdjLLw0nV+ayQ2Fbkd242o9kH82RZ
# sH3HEyqjAB5a8+Ae2nPIPc8sZU6ZE7iRrRZywRmrKDp5+TcmJX9MRff241UaOBs4
# NmHOyke8oU1TYrkxh+YeHgfWo5tTgkoSMoayqoDpHOLJs+qG8Tvh8SnifW2Jj3+i
# i11TS8/FGngEaNAWrbyfNrC69oKpRQXY9bGH6jn9NEJv9weFxhTwyvx9OJLXmRGb
# AUXN1U9nf4lXezky6Uh/cgjkVd6CGUAf0K+Jw+GE/5VpIVbcNr9rNE50Sbmy/4RT
# CEGvOq3GhjITbCa4crCzTTHgYYjHs1NbOc6brH+eKpWLtr+bGecy9CrwQyx7S/Bf
# YJ+ozst7+yZtG2wR461uckFu0t+gCwLdN0A6cFtSRtR8bvxVFyWwTtgMMFRuBa3v
# mUOTnfKLsLefRaQcVTgRnzeLzdpt32cdYKp+dhr2ogc+qM6K4CBI5/j4VFyC4QFe
# UP2YAidLtvpXRRo3AgMBAAGjggI1MIICMTAOBgNVHQ8BAf8EBAMCAYYwEAYJKwYB
# BAGCNxUBBAMCAQAwHQYDVR0OBBYEFNlBKbAPD2Ns72nX9c0pnqRIajDmMFQGA1Ud
# IARNMEswSQYEVR0gADBBMD8GCCsGAQUFBwIBFjNodHRwOi8vd3d3Lm1pY3Jvc29m
# dC5jb20vcGtpb3BzL0RvY3MvUmVwb3NpdG9yeS5odG0wGQYJKwYBBAGCNxQCBAwe
# CgBTAHUAYgBDAEEwDwYDVR0TAQH/BAUwAwEB/zAfBgNVHSMEGDAWgBTIftJqhSob
# yhmYBAcnz1AQT2ioojCBhAYDVR0fBH0wezB5oHegdYZzaHR0cDovL3d3dy5taWNy
# b3NvZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwSWRlbnRpdHklMjBWZXJp
# ZmljYXRpb24lMjBSb290JTIwQ2VydGlmaWNhdGUlMjBBdXRob3JpdHklMjAyMDIw
# LmNybDCBwwYIKwYBBQUHAQEEgbYwgbMwgYEGCCsGAQUFBzAChnVodHRwOi8vd3d3
# Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2NlcnRzL01pY3Jvc29mdCUyMElkZW50aXR5
# JTIwVmVyaWZpY2F0aW9uJTIwUm9vdCUyMENlcnRpZmljYXRlJTIwQXV0aG9yaXR5
# JTIwMjAyMC5jcnQwLQYIKwYBBQUHMAGGIWh0dHA6Ly9vbmVvY3NwLm1pY3Jvc29m
# dC5jb20vb2NzcDANBgkqhkiG9w0BAQwFAAOCAgEAfyUqnv7Uq+rdZgrbVyNMul5s
# kONbhls5fccPlmIbzi+OwVdPQ4H55v7VOInnmezQEeW4LqK0wja+fBznANbXLB0K
# rdMCbHQpbLvG6UA/Xv2pfpVIE1CRFfNF4XKO8XYEa3oW8oVH+KZHgIQRIwAbyFKQ
# 9iyj4aOWeAzwk+f9E5StNp5T8FG7/VEURIVWArbAzPt9ThVN3w1fAZkF7+YU9kbq
# 1bCR2YD+MtunSQ1Rft6XG7b4e0ejRA7mB2IoX5hNh3UEauY0byxNRG+fT2MCEhQl
# 9g2i2fs6VOG19CNep7SquKaBjhWmirYyANb0RJSLWjinMLXNOAga10n8i9jqeprz
# SMU5ODmrMCJE12xS/NWShg/tuLjAsKP6SzYZ+1Ry358ZTFcx0FS/mx2vSoU8s8HR
# vy+rnXqyUJ9HBqS0DErVLjQwK8VtsBdekBmdTbQVoCgPCqr+PDPB3xajYnzevs7e
# idBsM71PINK2BoE2UfMwxCCX3mccFgx6UsQeRSdVVVNSyALQe6PT12418xon2iDG
# E81OGCreLzDcMAZnrUAx4XQLUz6ZTl65yPUiOh3k7Yww94lDf+8oG2oZmDh5O1Qe
# 38E+M3vhKwmzIeoB1dVLlz4i3IpaDcR+iuGjH2TdaC1ZOmBXiCRKJLj4DT2uhJ04
# ji+tHD6n58vhavFIrmcxghr1MIIa8QIBATBxMFoxCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJ
# RCBWZXJpZmllZCBDUyBBT0MgQ0EgMDMCEzMAD0pAncqJMCbutM0AAAAPSkAwDQYJ
# YIZIAWUDBAIBBQCggcIwGQYJKoZIhvcNAQkDMQwGCisGAQQBgjcCAQQwHAYKKwYB
# BAGCNwIBCzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIGrDsoPWwyNr
# 9wQZMQlK0W/xOR/nFe5NMKJXGTTraoooMFYGCisGAQQBgjcCAQwxSDBGoBqAGABQ
# AHIAaQBuAHQAZQBuAGkAYwBpAGEAbqEogCZodHRwczovL2dpdGh1Yi5jb20vcHVi
# aW5vL3ByaW50ZW5pY2lhbjANBgkqhkiG9w0BAQEFAASCAYAy2I3XJzZFJ/3wN6Ju
# wF6+t54859ASIP8nwndxlxzZmITLq0Ol0OMJW4RIJGk59y3PzRxRHtjIEwQaJ+f1
# hV7Q0AB46UmC22LycsklMql8Mx/IaR7mybvDjweogU77il0gQwm2/1aZR3i1muK3
# 1T0zXwlUslYC7fk8O1xDTs7rTAsF9IxuD1+csykrC0zZxn+FAAU9TzX/IyyELtr8
# S2+yZwX8my5mXogdvfWlH2XQyetl8QrrzXY4Vza+0cx4mydN5gOZbHGdBd/RJ4tt
# aRxaUyEjB0daNYTpv1Zg13CVNG2pFzw+3epRIIcLmzOgsy4XzCH0B394PFsSCPUG
# WBV5mRRmHZmyDhB4UQi/e7Mn4Z+AF4D5aotGDrgVQROj/jNjnfoG/vVtgkmnq84Z
# A7la0m3NH21wO/Nhe26GmaOu67f79T1Uu/PcKKd3N3yb0q7XpCPPXwBJZflJJ8B4
# v+z49XMgH9FjSdN/leLORFXuWDM8l3P118YBBhQI5QPQi66hghgQMIIYDAYKKwYB
# BAGCNwMDATGCF/wwghf4BgkqhkiG9w0BBwKgghfpMIIX5QIBAzEPMA0GCWCGSAFl
# AwQCAQUAMIIBYgYLKoZIhvcNAQkQAQSgggFRBIIBTTCCAUkCAQEGCisGAQQBhFkK
# AwEwMTANBglghkgBZQMEAgEFAAQgvsiGEnrk3U+/n0vUEwduN50O1KWvG6lsOinT
# 6wJBXDUCBmsgMNED5hgTMjAyNjEyMTQxODE1MDEuMjgzWjAEgAIB9KCB4aSB3jCB
# 2zELMAkGA1UEBhMCVVMxEzARBgNVBAgTCldhc2hpbmd0b24xEDAOBgNVBAcTB1Jl
# ZG1vbmQxHjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjElMCMGA1UECxMc
# TWljcm9zb2Z0IEFtZXJpY2EgT3BlcmF0aW9uczEnMCUGA1UECxMeblNoaWVsZCBU
# U1MgRVNOOjdEMDAtMDVFMC1EOTQ3MTUwMwYDVQQDEyxNaWNyb3NvZnQgUHVibGlj
# IFJTQSBUaW1lIFN0YW1waW5nIEF1dGhvcml0eaCCDyEwggeCMIIFaqADAgECAhMz
# AAAABeXPD/9mLsmHAAAAAAAFMA0GCSqGSIb3DQEBDAUAMHcxCzAJBgNVBAYTAlVT
# MR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xSDBGBgNVBAMTP01pY3Jv
# c29mdCBJZGVudGl0eSBWZXJpZmljYXRpb24gUm9vdCBDZXJ0aWZpY2F0ZSBBdXRo
# b3JpdHkgMjAyMDAeFw0yMDExMTkyMDMyMzFaFw0zNTExMTkyMDQyMzFaMGExCzAJ
# BgNVBAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNV
# BAMTKU1pY3Jvc29mdCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwMIIC
# IjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAnnznUmP94MWfBX1jtQYioxwe
# 1+eXM9ETBb1lRkd3kcFdcG9/sqtDlwxKoVIcaqDb+omFio5DHC4RBcbyQHjXCwMk
# /l3TOYtgoBjxnG/eViS4sOx8y4gSq8Zg49REAf5huXhIkQRKe3Qxs8Sgp02KHAzn
# Ea/Ssah8nWo5hJM1xznkRsFPu6rfDHeZeG1Wa1wISvlkpOQooTULFm809Z0ZYlQ8
# Lp7i5F9YciFlyAKwn6yjN/kR4fkquUWfGmMopNq/B8U/pdoZkZZQbxNlqJOiBGgC
# Wpx69uKqKhTPVi3gVErnc/qi+dR8A2MiAz0kN0nh7SqINGbmw5OIRC0EsZ31WF3U
# xp3GgZwetEKxLms73KG/Z+MkeuaVDQQheangOEMGJ4pQZH55ngI0Tdy1bi69INBV
# 5Kn2HVJo9XxRYR/JPGAaM6xGl57Ei95HUw9NV/uC3yFjrhc087qLJQawSC3xzY/E
# XzsT4I7sDbxOmM2rl4uKK6eEpurRduOQ2hTkmG1hSuWYBunFGNv21Kt4N20AKmbe
# uSnGnsBCd2cjRKG79+TX+sTehawOoxfeOO/jR7wo3liwkGdzPJYHgnJ54UxbckF9
# 14AqHOiEV7xTnD1a69w/UTxwjEugpIPMIIE67SFZ2PMo27xjlLAHWW3l1CEAFjLN
# Hd3EQ79PUr8FUXetXr0CAwEAAaOCAhswggIXMA4GA1UdDwEB/wQEAwIBhjAQBgkr
# BgEEAYI3FQEEAwIBADAdBgNVHQ4EFgQUa2koOjUvSGNAz3vYr0npPtk92yEwVAYD
# VR0gBE0wSzBJBgRVHSAAMEEwPwYIKwYBBQUHAgEWM2h0dHA6Ly93d3cubWljcm9z
# b2Z0LmNvbS9wa2lvcHMvRG9jcy9SZXBvc2l0b3J5Lmh0bTATBgNVHSUEDDAKBggr
# BgEFBQcDCDAZBgkrBgEEAYI3FAIEDB4KAFMAdQBiAEMAQTAPBgNVHRMBAf8EBTAD
# AQH/MB8GA1UdIwQYMBaAFMh+0mqFKhvKGZgEByfPUBBPaKiiMIGEBgNVHR8EfTB7
# MHmgd6B1hnNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2NybC9NaWNy
# b3NvZnQlMjBJZGVudGl0eSUyMFZlcmlmaWNhdGlvbiUyMFJvb3QlMjBDZXJ0aWZp
# Y2F0ZSUyMEF1dGhvcml0eSUyMDIwMjAuY3JsMIGUBggrBgEFBQcBAQSBhzCBhDCB
# gQYIKwYBBQUHMAKGdWh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY2Vy
# dHMvTWljcm9zb2Z0JTIwSWRlbnRpdHklMjBWZXJpZmljYXRpb24lMjBSb290JTIw
# Q2VydGlmaWNhdGUlMjBBdXRob3JpdHklMjAyMDIwLmNydDANBgkqhkiG9w0BAQwF
# AAOCAgEAX4h2x35ttVoVdedMeGj6TuHYRJklFaW4sTQ5r+k77iB79cSLNe+GzRjv
# 4pVjJviceW6AF6ycWoEYR0LYhaa0ozJLU5Yi+LCmcrdovkl53DNt4EXs87KDogYb
# 9eGEndSpZ5ZM74LNvVzY0/nPISHz0Xva71QjD4h+8z2XMOZzY7YQ0Psw+etyNZ1C
# esufU211rLslLKsO8F2aBs2cIo1k+aHOhrw9xw6JCWONNboZ497mwYW5EfN0W3zL
# 5s3ad4Xtm7yFM7Ujrhc0aqy3xL7D5FR2J7x9cLWMq7eb0oYioXhqV2tgFqbKHeDi
# ck+P8tHYIFovIP7YG4ZkJWag1H91KlELGWi3SLv10o4KGag42pswjybTi4toQcC/
# irAodDW8HNtX+cbz0sMptFJK+KObAnDFHEsukxD+7jFfEV9Hh/+CSxKRsmnuiovC
# WIOb+H7DRon9TlxydiFhvu88o0w35JkNbJxTk4MhF/KgaXn0GxdH8elEa2Imq45g
# aa8D+mTm8LWVydt4ytxYP/bqjN49D9NZ81coE6aQWm88TwIf4R4YZbOpMKN0Cyej
# aPNN41LGXHeCUMYmBx3PkP8ADHD1J2Cr/6tjuOOCztfp+o9Nc+ZoIAkpUcA/X2gS
# MkgHAPUvIdtoSAHEUKiBhI6JQivRepyvWcl+JYbYbBh7pmgAXVswggeXMIIFf6AD
# AgECAhMzAAAAXyrk+CNFvBpJAAAAAABfMA0GCSqGSIb3DQEBDAUAMGExCzAJBgNV
# BAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMT
# KU1pY3Jvc29mdCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwMB4XDTI2
# MDkxNzE4NTcyNVoXDTI3MDkxNDE4NTcyNVowgdsxCzAJBgNVBAYTAlVTMRMwEQYD
# VQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNy
# b3NvZnQgQ29ycG9yYXRpb24xJTAjBgNVBAsTHE1pY3Jvc29mdCBBbWVyaWNhIE9w
# ZXJhdGlvbnMxJzAlBgNVBAsTHm5TaGllbGQgVFNTIEVTTjo3RDAwLTA1RTAtRDk0
# NzE1MDMGA1UEAxMsTWljcm9zb2Z0IFB1YmxpYyBSU0EgVGltZSBTdGFtcGluZyBB
# dXRob3JpdHkwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQDnVJfDXnS7
# N1UNpKD3LzU3QoXX76YDBak2lFCAXysRz01aKzCEq0qBF6uH4+NdIduLAiqVm9fi
# 7pXBEN02Y2jagFF+J4TEatM3DnqRosIHfXBW/IEy3kvGLiGQhzbUST6mgDNT0SFG
# CxSvsxglAspwEvTsYZff88Z1Kss1OSDFpTP/ahm9yZLh/yqqhUE5SHbaJrtAUkc9
# Q5rXaajEabN7bwW734nG2jyQsRn0az0rYJNisvGzopI/XRbCOi4CPZ9KCofY86hv
# d66KDMvCmaPpiH4p0m7Q1gE1+gQFMktXuQ/HkehleRJ/9jPeH0b1dA0Vw2JtOq2m
# RHw+l2Ngx1Em+egRVr/y+t9zmxu5ismRV5n0fXodVQYOwMdY+8ufUxLExODhN3cm
# /pjm2cCeX/IfGJAWUTXNb9zZ8p9i8P5lxJ4oRi9ROanfX9tnRXymYQ4P0gveAQJv
# trpwaGwxm+nODpZQ2lbroLAv+bkxcsTOszSok2dhQXVGRpDwhi4ZjN0k9/TqLQK7
# 914SyJktuGQJxkbdZWP8m4GNhCIqXw4rCqz/9BrCfs5zLFTVxYvcnfvHo+1roLIq
# vFnauuIUEyAgMkckgMniTA+Ke+WRQNvAueOjSGzRKaL3Td6YN0b0gf+9cbM9KIUi
# 96H7myDd6JdhuSWR8dhk4zmZE/mwToZdXQIDAQABo4IByzCCAccwHQYDVR0OBBYE
# FFKHTw3RLnp4xXmi9vYKgO/8OVrcMB8GA1UdIwQYMBaAFGtpKDo1L0hjQM972K9J
# 6T7ZPdshMGwGA1UdHwRlMGMwYaBfoF2GW2h0dHA6Ly93d3cubWljcm9zb2Z0LmNv
# bS9wa2lvcHMvY3JsL01pY3Jvc29mdCUyMFB1YmxpYyUyMFJTQSUyMFRpbWVzdGFt
# cGluZyUyMENBJTIwMjAyMC5jcmwweQYIKwYBBQUHAQEEbTBrMGkGCCsGAQUFBzAC
# hl1odHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2NlcnRzL01pY3Jvc29m
# dCUyMFB1YmxpYyUyMFJTQSUyMFRpbWVzdGFtcGluZyUyMENBJTIwMjAyMC5jcnQw
# DAYDVR0TAQH/BAIwADAWBgNVHSUBAf8EDDAKBggrBgEFBQcDCDAOBgNVHQ8BAf8E
# BAMCB4AwZgYDVR0gBF8wXTBRBgwrBgEEAYI3TIN9AQEwQTA/BggrBgEFBQcCARYz
# aHR0cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9Eb2NzL1JlcG9zaXRvcnku
# aHRtMAgGBmeBDAEEAjANBgkqhkiG9w0BAQwFAAOCAgEAMaJXDO66NeEKKad9MWk1
# RCgFCQbQDV9aXj8riioUKHr8kr7Fl0DjYY0aghnlBvGWzhwxMMd8QIev4DlnMhn0
# Bk4O8eQ+u9MBu0rfB1rKQO9tYsL4s/RJmncel5qpff34xKiOyWb4CiqmrBAHTFrM
# Gtn95LYCFqgo1d3RyguEn0SfDOE7T8LsWAYb64tZLmoFDvvrq+mC4SNt+02K9Tmh
# 2j1heU+49uaEdEnAFyFlIVss1X/0l1x7qcPN0bnX2juw4nDMAhIsNOWFc3Z7Mfg2
# pEikVij07aq+M1d80Oiimoeh6DQGgM9px2i6IlOtngXYXJhLWXBBatjUJLfrbO6S
# EVZ6UGI6TwcLF/Jcs+eSsooh3Eh6ARUfP/YjNyHFBVz2OTZ36ZRl1Q9IbJphkEAZ
# hhj9d1Xn/sbq8Ldahnh25xOgJLOEjiTenxOV+eyAxpK5Db8yvK5tfvDqO8/HT41e
# Fi5L1E5zLZKC3zjqr7MDOFYzZoVqnCZ/9oa9Qi0+OIRx02QR/BOEYuGU7an40UMD
# x5YBfr1UI2KAYBSF7L08UmRtiy1ssTEZMsQkHaaZY+mVJ1A2OIo/XMTmT2XFbJ2o
# /1SzC+9gxx71CaEvV1mhTJ7tjQG4PNScBo+gomN7ckP27R1gNNR3GqLsPQVlsjhD
# SOXgLkv1S0bB8qouEx0VwyMxggdCMIIHPgIBATB4MGExCzAJBgNVBAYTAlVTMR4w
# HAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29m
# dCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwAhMzAAAAXyrk+CNFvBpJ
# AAAAAABfMA0GCWCGSAFlAwQCAQUAoIIEmzARBgsqhkiG9w0BCRACDzECBQAwGgYJ
# KoZIhvcNAQkDMQ0GCyqGSIb3DQEJEAEEMBwGCSqGSIb3DQEJBTEPFw0yNjEyMTQx
# ODE1MDFaMC8GCSqGSIb3DQEJBDEiBCArLPb0glxSAHEfWzC5cn3k4INmvYl4o6eE
# fDY3x1AjdDCBuQYLKoZIhvcNAQkQAi8xgakwgaYwgaMwgaAEIGz2CX6rV/SA4NKF
# JPRKsLdQXmycedbifzBeUsdbLiXDMHwwZaRjMGExCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29mdCBQ
# dWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwAhMzAAAAXyrk+CNFvBpJAAAA
# AABfMIIDXQYLKoZIhvcNAQkQAhIxggNMMIIDSKGCA0QwggNAMIICKAIBATCCAQmh
# geGkgd4wgdsxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYD
# VQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJTAj
# BgNVBAsTHE1pY3Jvc29mdCBBbWVyaWNhIE9wZXJhdGlvbnMxJzAlBgNVBAsTHm5T
# aGllbGQgVFNTIEVTTjo3RDAwLTA1RTAtRDk0NzE1MDMGA1UEAxMsTWljcm9zb2Z0
# IFB1YmxpYyBSU0EgVGltZSBTdGFtcGluZyBBdXRob3JpdHmiIwoBATAHBgUrDgMC
# GgMVAHEJOt7wvLuYy68AiPJTS+6G8uxvoGcwZaRjMGExCzAJBgNVBAYTAlVTMR4w
# HAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29m
# dCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwMA0GCSqGSIb3DQEBCwUA
# AgUA7sqvVDAiGA8yMDI2MTIxNDE4MDkyNFoYDzIwMjYxMjE1MTgwOTI0WjBzMDkG
# CisGAQQBhFkKBAExKzApMAoCBQDuyq9UAgEAMAYCAQACATgwBwIBAAICEjEwCgIF
# AO7MANQCAQAwNgYKKwYBBAGEWQoEAjEoMCYwDAYKKwYBBAGEWQoDAqAKMAgCAQAC
# AwehIKEKMAgCAQACAwGGoDANBgkqhkiG9w0BAQsFAAOCAQEAGVr7yltjhwz+U3y3
# sZIWitK5Z/dHiLEHmnG1Ab3nT/Cv2no4g20flahEixOnZTxv3VlTR3eA78ZIHR+U
# Onwmi0HdGOrzHYACipaMv4OidzbJE49QTbKvoO/dKZeWMKau8b0zIvbyT5bykiqr
# mIhdsq0xV/8s+DGSCA9vI98hi45u8GDtj9xUqYIM3mD0RPE629oA62f9Jm7DbpTV
# Nq1/3E093LlyfYf5jFx0S5hKLDq5aPklNn1rgatmrn604bu87sp5JBm7tpYE+wSd
# l/oZNWoJaPOeZUHZ8hqcfix96VPOgvyC1vlgzcmUYeaknHimHAIWS6BqjERniDhC
# outw5zANBgkqhkiG9w0BAQEFAASCAgAPEtduU2XrMXA28byawd1pF2PqI6VoD02M
# McvIpOyM/O17bIa2uxo1Uv4cYV2tXIenvdf0rmVzw1U3360EVOfdImULkz0+OKvo
# 8xHlGIuP8a8Khutyc+hxlCwOecwaEa1WhpvpAa6wTHxbHiisIcpTHKD0DYaJx1lM
# 75cGWJdd3wdHLWvbO81XRoPjArEKXl+/HKVNlf7kIgnoXIX9zO2EVTxkG/FJRZQU
# NdSX54phBeeWLgd7VcpYpEgZ/1w6pOBERVBO/VsZ9M3+52OssaTTLLFMk/x6Yoax
# SG5u4y6Ro+4u3zFUEZxZPy/BMnSwnBslpMdvEVTYNhJdFttPTwrbWrq9Btnv0dd+
# XpvJ94Drmch0kcQMdkILul7jL4xlWXn2uGBXBwSJnobyftqe8wxDbToXKKAm5OH4
# YUvkFxEaCcXICKOHQjSG87BkvGDthoSXWYRdmqpF7BPyWbnxbGe4ucUIys4Tn8Gw
# lFf3Bj7DCJ9ItxbOj5oWLz00HiBER+vNOQipL6PvRdrAs6hwtvkAWXgfPDLGIUJg
# WUUk/tdlWFRINFJ01V7HmgE4505sOohlrHBVCmQwSKLw9g6B+yh7oNqeYfj2ZLOO
# 6eVg2g3FO9geUFvL4LGyhJqcczyVIQAG6hFl8HXTKlVc6GXrjm2On9UFmU+/vxkU
# paSANEEKqw==
# SIG # End signature block
