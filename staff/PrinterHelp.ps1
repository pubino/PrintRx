#requires -version 5.1
function Get-RepairOutcome($Task, $PreviousRun, $ServiceStatus) {
    # Task Scheduler can briefly return the previous run's successful result.
    if ($Task.LastRunTime -eq $PreviousRun -or $Task.State -in 2, 4 -or
        $Task.LastTaskResult -in 267009, 267045) { return 'Pending' }
    if ($Task.State -eq 3 -and $Task.LastTaskResult -eq 0 -and
        $ServiceStatus -eq 'Running') { return 'Running' }
    return 'Failed'
}

function Invoke-PrinterHelp {
    $ErrorActionPreference = 'Stop'
    Write-Host 'PRINTER HELP'
    Write-Host '1  Open Printers & scanners to check my print queue'
    Write-Host '2  Restart printing on this PC (set up by IT)'
    Write-Host 'Press Enter to close.'
    $choice = Read-Host 'Choose 1 or 2'
    if ($choice -eq '1') {
        Write-Host 'Select your USB printer and open its queue. If your document is stuck,'
        Write-Host 'cancel just that document. Once it disappears, try one page.'
        Start-Process 'ms-settings:printers'
        return
    }
    if ($choice -ne '2') { return }
    Write-Host 'This briefly interrupts every printer on this PC. A pending job may print'
    Write-Host 'when printing resumes. Wait for any active printout to finish.'
    if ((Read-Host 'Restart printing now? Type Y to continue') -ne 'Y') { return }

    $name = 'PrintDr-RestartSpooler'
    try {
        $scheduler = New-Object -ComObject Schedule.Service
        $scheduler.Connect()
        $folder = $scheduler.GetFolder('\')
        $task = $folder.GetTask($name)
        $previousRun = $task.LastRunTime
        $null = $task.Run($null)
    } catch {
        Write-Host 'The restart is unavailable. Ask IT to check Printer Help setup and access on this PC.'
        return
    }
    Write-Host 'Waiting for the printing service...'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Seconds 1
        $task = $folder.GetTask($name)
        $status = (Get-Service -Name Spooler -ErrorAction Stop).Status
        $outcome = Get-RepairOutcome $task $previousRun $status
        if ($outcome -eq 'Running') {
            Write-Host 'The printing service is running again. Check the printer for your waiting job.'
            Write-Host 'If the queue is empty, print one page on the expected paper size.'
            Write-Host 'If nothing prints or the printer still says Offline, tell IT the time and printer model.'
            return
        }
        if ($outcome -eq 'Failed') {
            Write-Host "The restart did not finish successfully (task result $($task.LastTaskResult), service $status)."
            Write-Host 'Give IT this message and the time it happened.'
            return
        }
    } while ($clock.Elapsed.TotalSeconds -lt 125)
    Write-Host 'Windows did not confirm the restart. Tell IT the time and whether a page came out.'
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-PrinterHelp } catch {
        Write-Host 'Windows could not check printing. Tell IT which step you reached and the time.'
        exit 1
    }
}
