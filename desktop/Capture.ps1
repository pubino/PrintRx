#requires -version 5.1
#requires -RunAsAdministrator
[CmdletBinding()]
param(
    [Alias('dry-run')][switch] $DryRun,
    [Parameter(ValueFromRemainingArguments)][ValidateSet('--dry-run')][string[]] $Options
)
$ErrorActionPreference = 'Stop'
if ($DryRun -or $Options -contains '--dry-run') {
    Write-Output 'Preview: collect a case snapshot. A confirmed restart saves this snapshot before requesting a service restart.'
    return
}
. (Join-Path $PSScriptRoot '..\technician\Technician.ps1')

# Only fixed verbs and generated case identifiers cross the desktop boundary.
$id = $env:PRINTENICIAN_CASE
if ($id -cnotmatch '^[a-f0-9]{32}$') { throw 'Invalid case identifier.' }
$step = [int]$env:PRINTENICIAN_STEP
$previous = $env:PRINTENICIAN_PREVIOUS
$verb = $env:PRINTENICIAN_ACTION
if ($verb -notin 'healthy','incident','observation','before-restart','after-restart' -or $step -lt 1) { throw 'Invalid capture request.' }
$paper = $env:PRINTENICIAN_PAPER
$page = $env:PRINTENICIAN_PAGE
if ($paper -notin 'Unspecified','Letter','A4','Legal' -or $page -notin 'Untested','PrintedCorrectly','WrongPaper','NoPage') { throw 'Invalid paper selection.' }
$queue = $env:PRINTENICIAN_QUEUE
$root = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'PrintDr\Incidents'
$dir = Join-Path $root $id
if (!(Test-Path -LiteralPath (Join-Path $dir 'case.json'))) {
    $null = New-PrintCase $root $queue $paper 'Unknown' $id $verb
}
$before = $null
if ($previous) {
    if ($previous -cnotmatch '^[0-9]{3,10}-(healthy|incident|observation|before-restart|after-restart)$') { throw 'Invalid comparison capture.' }
    $before = (Get-Content -Raw -LiteralPath (Join-Path $dir "$previous.json") | ConvertFrom-Json).Snapshot
}
$snapshot = Read-Snapshot $queue
Save-Capture $dir $step $verb $snapshot $before $paper $page
if ($verb -eq 'before-restart') {
    $prefix = Join-Path $dir ('{0:D3}-restart' -f $step)
    Save-Json "$prefix-request.json" @{ RequestedUtc = [datetime]::UtcNow.ToString('o') }
    $result = Invoke-Probe 'Restart'
    Save-Json "$prefix-result.json" @{ FinishedUtc = [datetime]::UtcNow.ToString('o'); Result = $result }
    $summary = if ($result.State -eq 'OK' -and $result.Rows.ObservedState -contains 'Running') {
        'Printing service is running. Check for a waiting page before sending another.'
    } else { "Windows could not confirm the restart ($($result.State)). Check the service state in the next capture." }
    Add-Content -LiteralPath (Join-Path $dir ('{0:D3}-before-restart.txt' -f $step)) -Value $summary
}
