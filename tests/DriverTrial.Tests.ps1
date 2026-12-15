# Exercise the signed worker against a single synthetic queue, including interrupted restores.
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot) 'technician/DriverTrial.ps1')
$count = 0
function Check($Value,$Label) { if (!$Value) { throw $Label }; $script:count++ }
function Reject($Operation,$Reason) {
    $message = ''
    try { & $Operation } catch { $message = $_.Exception.Message }
    Check ($message -like "*$Reason*") "Expected '$Reason', received '$message'"
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('print-driver-trial-' + [guid]::NewGuid())
$q = [pscustomobject]@{ Type='Local'; Name='Dept [Q]*'; PortName='USB002'; DriverName='Driver A' }
$test = @{ Jobs=0; DriverWrites=0; Paper='Letter'; FailTicket=$false; FailDriver=$false }
function Get-Printer { $q; [pscustomobject]@{ Type='Connection'; Name='Remote'; DriverName='Driver A'; PortName='Shared' } }
function Get-NativeDrivers { foreach ($n in 'Driver A','Driver B') { [pscustomobject]@{Name=$n} } }
function Get-PrintJob($PrinterObject) { if ($test.Jobs) { [pscustomobject]@{Id=9} } }
function Get-PrintConfiguration($PrinterObject) { [pscustomobject]@{PaperSize=$test.Paper; PrintTicketXML='<PrintTicket/>'} }
function Set-Printer($InputObject,$DriverName) {
    if ($InputObject -ne $q) { throw 'Wrong CIM instance' }
    $test.DriverWrites++
    $q.DriverName=$DriverName
    $test.Paper='A4'
    if ($test.FailDriver) { throw 'Synthetic late provider error' }
}
function Set-PrintConfiguration($PrinterObject,$PrintTicketXml) {
    if ($test.FailTicket) { throw 'Synthetic defaults failure' }
    if ($PrinterObject.DriverName -ne 'Driver A' -or $PrintTicketXml -cne '<PrintTicket/>') { throw 'Ticket applied to wrong driver' }
    $test.Paper='Letter'
}
function Inspect { Invoke-DriverTrial inspect $q.Name '' '' '' '' $root }
function SwitchB { Invoke-DriverTrial switch $q.Name 'Driver B' 'Driver A' $port '' $root }
function RestoreA { Invoke-DriverTrial restore $q.Name '' $q.DriverName $port $trial.TrialId $root }
try {
    # A portable dry run must return before reading Windows identity or creating rollback files.
    $preview = & (Join-Path (Split-Path $PSScriptRoot) 'technician/DriverTrial.ps1') -Action switch -QueueName $q.Name --dry-run
    Check ($preview -like 'Preview: switch*' -and !(Test-Path $root) -and !$test.DriverWrites) 'Documented double-dash preview performs zero writes'
    $view = Inspect
    $port = $view.PortKey
    Check ($view.Current -eq 'Driver A' -and $view.Candidates.Count -eq 1 -and $view.Candidates[0] -eq 'Driver B' -and !(Test-Path $root)) 'Read-only inspection of the literal local queue'
    Reject { Get-TrialQueue 'Remote' } 'local queue'
    Reject { Invoke-DriverTrial switch $q.Name 'Not installed' 'Driver A' $port '' $root } 'installed driver'
    Reject { Invoke-DriverTrial switch $q.Name 'Driver B' 'Stale' $port '' $root } 'changed'
    $test.Jobs=1
    Reject { SwitchB } 'print jobs'
    Check (!$test.DriverWrites -and !(Inspect).TrialId) 'Blocked selections leave no trial or binding change'
    $test.Jobs=0; $test.FailDriver=$true
    Reject { SwitchB } 'late provider error'
    $trial = Inspect
    Check ($trial.Current -eq 'Driver B' -and $trial.Original -eq 'Driver A' -and $trial.OriginalPaper -eq 'Letter' -and $trial.TrialId) 'Durable rollback survives a failure after rebinding'
    $test.FailDriver=$false
    Reject { Invoke-DriverTrial switch $q.Name 'Driver A' 'Driver B' $port '' $root } 'already has'
    Reject { Invoke-DriverTrial restore $q.Name '' 'Driver B' $port 'stale-trial' $root } 'no longer matches'
    $test.Jobs=1
    Reject { RestoreA } 'print jobs'
    $test.Jobs=0; $q.PortName='USB003'
    Reject { RestoreA } 'changed'
    $q.PortName='USB002'; $q.DriverName='Unrelated driver'
    Reject { RestoreA } 'no longer matches'
    $q.DriverName='Driver B'; $test.FailTicket=$true
    Reject { RestoreA } 'defaults failure'
    Check ((Inspect).TrialId -eq $trial.TrialId -and $q.DriverName -eq 'Driver A') 'Partial restore retains retry information'
    $test.FailTicket=$false
    RestoreA
    Check ($test.Paper -eq 'Letter' -and !(Inspect).TrialId -and $test.DriverWrites -eq 2) 'Retry restores defaults without rebinding twice'
    SwitchB
    $trial=Inspect
    RestoreA
    Check ($test.DriverWrites -eq 4 -and !(Inspect).TrialId) 'Another complete trial can start after recovery'
} finally { if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
if (!$count) { throw 'No driver checks ran' }
$count
