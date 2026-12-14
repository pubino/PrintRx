#requires -version 5.1
#requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Install')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Install')]
    [ValidatePattern('^S-1-(5-21-\d+-\d+-\d+-\d+|12-1-\d+-\d+-\d+-\d+)$')]
    [string] $OperatorSid,

    [Parameter(Mandatory, ParameterSetName = 'Remove')]
    [switch] $Remove,

    [Alias('dry-run')]
    [switch] $DryRun,

    [Parameter(ValueFromRemainingArguments)][ValidateSet('--dry-run')][string[]] $Options
)

$ErrorActionPreference = 'Stop'
if ($Options -contains '--dry-run') { $DryRun = $true }
$name = 'PrintDr-RestartSpooler'
$source = 'PrintDr.ManualPilot.v1'
$scheduler = New-Object -ComObject Schedule.Service
$scheduler.Connect()
$folder = $scheduler.GetFolder('\')
$existing = $null
try {
    $existing = $folder.GetTask($name)
} catch {
    # Ignore only HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND).
    if ($_.Exception.GetBaseException().HResult -ne -2147024894) { throw }
}
if ($existing -and $existing.Definition.RegistrationInfo.Source -ne $source) {
    throw "Another task uses the name $name. Have IT inspect it before proceeding."
}
if ($Remove) {
    if ($existing -and !$DryRun -and $PSCmdlet.ShouldProcess($name, 'Remove pilot task')) {
        $folder.DeleteTask($name, 0)
    }
    return
}

# Validate before constructing an ACE. Use a SID obtained from the pilot user's session.
$sid = [System.Security.Principal.SecurityIdentifier]::new($OperatorSid).Value
$sddl = "O:BAG:SYD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;$sid)"
$task = $scheduler.NewTask(0)
$task.RegistrationInfo.Source = $source
$task.RegistrationInfo.Description = 'Restarts the local Print Spooler on request.'
$task.Principal.UserId = 'S-1-5-18'
$task.Principal.LogonType = 5 # Service account
$task.Settings.AllowDemandStart = $true
$task.Settings.DisallowStartIfOnBatteries = $false
$task.Settings.StopIfGoingOnBatteries = $false
$task.Settings.MultipleInstances = 2 # Ignore a second request while running
$task.Settings.ExecutionTimeLimit = 'PT2M'

# Keep the entire action inside the protected task definition. Nothing is loaded
# from the pilot folder, and the caller cannot supply arguments to this command.
$systemDir = [Environment]::SystemDirectory
$action = $task.Actions.Create(0)
$action.Path = Join-Path $systemDir 'WindowsPowerShell\v1.0\powershell.exe'
$action.WorkingDirectory = $systemDir
$action.Arguments = '-NoLogo -NoProfile -NonInteractive -Command "try { Restart-Service -Name Spooler -ErrorAction Stop; if ((Get-Service -Name Spooler -ErrorAction Stop).Status -eq ''Running'') { exit 0 } } catch { exit 1 }; exit 1"'

if ($DryRun) {
    Write-Output "Dry run. Would configure $name for the specified SID."
    return
}
if ($PSCmdlet.ShouldProcess($name, 'Register on-demand spooler restart')) {
    # Separate create and update flags so a conflicting creation fails.
    $flag = if ($existing) { 4 } else { 2 }
    $null = $folder.RegisterTaskDefinition($name, $task, $flag, 'S-1-5-18', $null, 5, $sddl)
    Write-Output "Configured $name. Test from the pilot user's ordinary Windows session."
}
