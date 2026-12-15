#requires -version 5.1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. (Join-Path $root 'staff/PrinterHelp.ps1')

$passed = & (Join-Path $PSScriptRoot 'Technician.Tests.ps1')
$passed += & (Join-Path $PSScriptRoot 'Comparison.Tests.ps1')
$passed += & (Join-Path $PSScriptRoot 'DriverTrial.Tests.ps1')
function Assert-Equal($Actual, $Expected, $Label) {
    if ($Actual -ne $Expected) { throw "$Label expected '$Expected', got '$Actual'." }
    $script:passed++
}

foreach ($file in Get-ChildItem -Path $root -Filter '*.ps1' -Recurse) {
    $syntaxErrors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$syntaxErrors)
    Assert-Equal $syntaxErrors.Count 0 "Parse $($file.Name) $syntaxErrors"
}

# Exercise the actual action text stored in the scheduled task against synthetic services.
$tokens = $null
$null = [Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $root 'Configure-PrintRepair.ps1'), [ref]$tokens, [ref]$null)
$action = @($tokens | Where-Object { $_.Value -like '-NoLogo -NoProfile -NonInteractive -Command *' })
Assert-Equal $action.Count 1 'Fixed task action'
$command = $action[0].Value.Split('"')[1]
function Restart-Service($Name, $ErrorAction) {
    if ($Name -cne 'Spooler' -or $ErrorAction -cne 'Stop') { throw 'Unexpected service command' }
    $counter.Restarts++
    if ($rejectRestart) { throw 'Synthetic access denial' }
}
function Get-Service($Name, $ErrorAction) {
    if ($Name -cne 'Spooler') { throw 'Unexpected service read' }
    [pscustomobject]@{ Status = $serviceStatus }
}
# A child script scope turns the fixed action's explicit exit into LASTEXITCODE.
$tempAction = Join-Path ([IO.Path]::GetTempPath()) ("printdr-test-" + [guid]::NewGuid() + ".ps1")
try {
    Set-Content -LiteralPath $tempAction -Value $command
    foreach ($case in @(
        @{ Status = 'Running'; Reject = $false; Expected = 0 }
        @{ Status = 'Stopped'; Reject = $false; Expected = 1 }
        @{ Status = 'Running'; Reject = $true; Expected = 1 }
    )) {
        $counter = [pscustomobject]@{ Restarts = 0 }
        $serviceStatus = $case.Status
        $rejectRestart = $case.Reject
        & $tempAction
        Assert-Equal $LASTEXITCODE $case.Expected 'Service action exit code'
        Assert-Equal $counter.Restarts 1 'Single scoped restart attempt'
    }
} finally {
    Remove-Item -LiteralPath $tempAction -ErrorAction SilentlyContinue
}

# A stale success, a queued request, and a service still stopped must never
# tell the operator that the restart completed.
foreach ($case in @(
    @(10, 3, 0, 'Running', 'Pending'),
    @(11, 2, 0, 'Running', 'Pending'),
    @(11, 4, 0, 'Running', 'Pending'),
    @(11, 3, 267009, 'Running', 'Pending'),
    @(11, 3, 267045, 'Running', 'Pending'),
    @(11, 3, 1, 'Running', 'Failed'),
    @(11, 3, 0, 'Stopped', 'Failed'),
    @(11, 3, 0, 'Running', 'Running')
)) {
    $task = [pscustomobject]@{ LastRunTime = $case[0]; State = $case[1]; LastTaskResult = $case[2] }
    Assert-Equal (Get-RepairOutcome $task 10 $case[3]) $case[4] 'Staff result'
}

# Staff can open the queue or decline repair without contacting Task Scheduler.
function Read-Host($Prompt) { $answers.Dequeue() }
function Start-Process($FilePath) { $observed.Settings = $FilePath }
function New-Object($ComObject) {
    $observed.TaskConnections++
    throw 'Simulated missing scheduler access'
}
function Write-Host($Object) { $observed.Messages.Add([string]$Object) }
foreach ($case in @(
    @{ Inputs = @('1'); Settings = 'ms-settings:printers'; Connections = 0 }
    @{ Inputs = @('2', 'N'); Settings = ''; Connections = 0 }
    @{ Inputs = @(''); Settings = ''; Connections = 0 }
    @{ Inputs = @('2', 'Y'); Settings = ''; Connections = 1 }
)) {
    $answers = [Collections.Generic.Queue[string]]::new([string[]]$case.Inputs)
    $observed = @{
        Settings = ''
        TaskConnections = 0
        Messages = [Collections.Generic.List[string]]::new()
    }
    Invoke-PrinterHelp
    Assert-Equal $observed.Settings $case.Settings 'Settings selection'
    Assert-Equal $observed.TaskConnections $case.Connections 'Explicit restart consent'
    if ($case.Connections -gt 0) {
        Assert-Equal ($observed.Messages[-1] -like '*Ask IT*') $true 'Setup failure handoff'
    }
}

Write-Output "$passed checks passed, 0 skipped."
# The simulated failed repair sets LASTEXITCODE even when its assertion passes.
exit 0
