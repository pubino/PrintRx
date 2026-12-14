#requires -version 5.1
# All printer names, user names and document titles used here are synthetic.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$probeFile = Join-Path $root 'technician/Probe.ps1'
. (Join-Path $root 'technician/Technician.ps1')
$checks = [Collections.Generic.List[string]]::new()
$originalQueue = $env:PRINTDR_QUEUE
function Check($Condition, $Description) {
    if (!$Condition) { throw $Description }
    $checks.Add($Description)
}
function Write-Host($Object, [switch]$NoNewline) {}
function OkRow($Row) { [pscustomobject]@{ State = 'OK'; Rows = @($Row) } }

$tempDir = Join-Path ([IO.Path]::GetTempPath()) ('printdr-fixture-' + [guid]::NewGuid())
$null = [IO.Directory]::CreateDirectory($tempDir)
try {
    $preview = & (Join-Path $root 'technician/Technician.ps1') --dry-run
    Check ($preview -like 'Preview:*') 'Dry run returns before creating an incident or opening the admin menu'
    $preview = & $probeFile -Section Restart --dry-run
    Check ($preview -eq 'Would run the Restart probe.') 'Restart preview returns without service control'
    # Execute the same policy decision code cmd.exe passes to PowerShell.
    # Restricted must be recoverable without changing a registry-backed scope.
    $batch = Get-Content -LiteralPath (Join-Path $root 'staff/Launch.cmd')
    $fragments = @($batch | Where-Object { $_ -match '^ "(.*?)"(?: \^)?$' } | ForEach-Object { $_.Trim().TrimEnd('^').TrimEnd().Trim('"') })
    $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseInput(($fragments -join ' '), [ref]$null, [ref]$errors)
    Check ($fragments.Count -ge 10 -and !$errors.Count) 'Launcher command must parse before a script can load'
    $policyFile = Join-Path $tempDir 'policy.ps1'
    $first = [array]::FindIndex([string[]]$fragments, [Predicate[string]]{ param($line) $line.StartsWith('$managed =') })
    $last = [array]::FindIndex([string[]]$fragments, [Predicate[string]]{ param($line) $line.StartsWith("Write-Host ('Effective session policy") })
    if ($first -lt 0 -or $last -le $first) { throw 'Missing policy preflight in launcher' }
    $fragments[$first..($last - 1)] | Set-Content -LiteralPath $policyFile
    Add-Content -LiteralPath $policyFile -Value 'exit 0'
    & {
        function Read-Host { $reply }
        function Get-ExecutionPolicy { $tracker.Effective }
        function Set-ExecutionPolicy($Scope, $ExecutionPolicy, [switch]$Force) {
            Check ($Scope -eq 'Process' -and $ExecutionPolicy -eq 'RemoteSigned') 'Policy change must be process-only RemoteSigned'
            $tracker.Effective = $ExecutionPolicy
        }
        function Get-Content { if ($mark) { 'ZoneId=3' } }
        function Get-AuthenticodeSignature { @{ Status = $signature } }
        function Unblock-File($LiteralPath) { $tracker.Unblocked = $LiteralPath }
        $files = @($probeFile)
        foreach ($case in @(
            @('Restricted','Undefined','Y', $false,$false,'NotSigned', 'RemoteSigned','ok'),
            @('Restricted','Undefined','N', $false,$false,'NotSigned', 'Restricted','cancel'),
            @('Restricted','Restricted','Y', $true,$false,'NotSigned', 'Restricted','blocked'),
            @('AllSigned','Undefined','Y', $true,$false,'NotSigned', 'AllSigned','blocked'),
            @('AllSigned','AllSigned','Y', $true,$false,'Valid', 'AllSigned','ok'),
            @('RemoteSigned','Undefined','UNBLOCK', $true,$true,'NotSigned','RemoteSigned','unblock'),
            # Noninteractive workers cannot answer Unrestricted's downloaded-file warning.
            @('Unrestricted','Undefined','UNBLOCK', $true,$true,'NotSigned','Unrestricted','unblock'),
            @('Unrestricted','Undefined','N', $true,$true,'NotSigned','Unrestricted','cancel'),
            @('RemoteSigned','Undefined','N', $true,$true,'NotSigned','RemoteSigned','cancel'),
            @('RemoteSigned','RemoteSigned','UNBLOCK', $true,$true,'NotSigned','RemoteSigned','blocked'),
            @('RemoteSigned','Undefined','UNBLOCK', $false,$true,'NotSigned','RemoteSigned','blocked'),
            @('RemoteSigned','Undefined','UNBLOCK', $true,$true,'HashMismatch','RemoteSigned','blocked')
        )) {
            $policy,$groupPolicy,$reply,$tech,$mark,$signature,$expectedPolicy,$expected = $case
            $scopes = @([pscustomobject]@{ Scope = 'MachinePolicy'; ExecutionPolicy = $groupPolicy })
            $tracker = @{ Effective = $policy; Unblocked = $null }
            try {
                & $policyFile
                $actual = if ($LASTEXITCODE -eq 2) { 'cancel' } elseif ($tracker.Unblocked) { 'unblock' } else { 'ok' }
            } catch { $actual = 'blocked' }
            Check ($actual -eq $expected -and $tracker.Effective -eq $expectedPolicy) "Policy decision $policy/$groupPolicy/$expected, got $actual"
            Check (!$tracker.Unblocked -or $tracker.Unblocked -ceq $probeFile) 'Unblock only an enumerated kit file'
        }
    }

    # Real worker projections must not serialize user, document, serial or raw event text.
    & {
        $env:PRINTDR_QUEUE = 'PRIVATE_QUEUE'
        function Get-PrintJob {
            [pscustomobject]@{ Id = 4; JobStatus = 'Error'; DocumentName = 'PRIVATE_TITLE'; UserName = 'PRIVATE_USER'
                Size = 1024; TotalPages = 1; SubmittedTime = [datetime]::Now }
        }
        . $probeFile -Section Jobs
        $jobs = Read-Section
        Check ($jobs.Count -eq 1 -and $jobs.OldestJobs[0].Id -eq 4) 'Real job projection preserves evidence'
        Check ((ConvertTo-Json $jobs -Depth 6) -notmatch 'PRIVATE') 'Job fields exclude titles and owners'
        function Get-CimInstance {
            [pscustomobject]@{ Name = 'PRIVATE_QUEUE'; PortName = '\\PRIVATE_SERVER\PRIVATE_PORT'; PNPDeviceID = 'USB\PRIVATE_SERIAL'
                DriverName = 'Synthetic driver'; PrinterStatus = 7; WorkOffline = $true }
        }
        . $probeFile -Section Queue
        $queue = Read-Section
        Check ($queue.Found -and $queue.Port -like 'Other-*' -and $queue.PnpKey) 'Queue and device correlations survive redaction'
        Check ((ConvertTo-Json $queue) -notmatch 'PRIVATE') 'Queue and nonstandard port names stay out of files'
        function Get-WinEvent($ListLog, $FilterHashtable, $MaxEvents) {
            if ($ListLog) { return @{ IsEnabled = $true } }
            [pscustomobject]@{ ProviderName = 'Microsoft-Windows-PrintService'; Id = 372; Level = 2; RecordId = 44
                TimeCreated = [datetime]::Now; Message = 'PRIVATE_TITLE failed for PRIVATE_USER'
                Properties = @('PRIVATE_TITLE','PRIVATE_USER','PRIVATE_QUEUE',0,0,0,0,0,0,1801 | ForEach-Object { @{ Value = $_ } }) }
        }
        . $probeFile -Section PrintAdmin
        $events = Read-Section
        Check ($events.Events[0].MentionsQueue -and $events.Events[0].Win32Code -eq '1801') 'Event evidence retains target correlation and error code'
        Check ((ConvertTo-Json $events -Depth 5) -notmatch 'PRIVATE') 'Private event payload is excluded'
    }

    # Run the real child-process transport against a local fixture, including a
    # non-English name with shell metacharacters and a worker that never answers.
    & {
        $transport = Join-Path $tempDir 'transport'
        $null = [IO.Directory]::CreateDirectory($transport)
        $client = Join-Path $transport 'Technician.ps1'
        Copy-Item -LiteralPath (Join-Path $root 'technician/Technician.ps1') -Destination $client
        . $client
        $worker = Join-Path $transport 'Probe.ps1'
        @'
param($Section)
if ($Section -eq 'Devices') { Start-Sleep -Seconds 50 }
if ($Section -eq 'Port') { exit 7 }
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::WriteLine((ConvertTo-Json @{ State = 'OK'; Rows = @(@{ Mirror = $env:PRINTDR_QUEUE }) } -Depth 3 -Compress))
'@ | Set-Content -LiteralPath $worker -Encoding UTF8
        $name = 'Test & (USB) $printer ' + [char]0x03A9
        $read = Invoke-Probe 'Queue' $name
        Check ($read.State -eq 'OK' -and $read.Rows[0].Mirror -ceq $name) 'Literal UTF-8 queue names survive real worker transport'
        $failed = Invoke-Probe 'Port'
        Check ($failed.State -eq 'Unavailable' -and $failed.ExitCode -eq 7) 'Worker process failure is recorded'
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $hung = Invoke-Probe 'Devices'
        Check ($hung.State -eq 'Timeout' -and $timer.Elapsed.TotalSeconds -lt 40) 'Hung provider cannot hold a case open indefinitely'
        Remove-Item -LiteralPath $transport -Recurse -Force
    }

    # Exercise ordinary entry flow with virtual sensors, including two interventions
    # in one case, a separate case, baseline persistence, and the human print result.
    & {
        function Get-ExecutionPolicy([switch]$List) {
            if ($List) { return @{ Scope = 'Process'; ExecutionPolicy = 'RemoteSigned' } }
            'RemoteSigned'
        }
        $state = @{ Restarts = 0; Captures = 0 }
        function Invoke-Probe($Section, $QueueName, $QueueInfo) {
            switch ($Section) {
                'Inventory' { return @{ State = 'Timeout'; Rows = @() } }
                'RegisteredQueues' { return OkRow ([pscustomobject]@{ Name = 'PRIVATE_QUEUE'; PortName = 'USB001' }) }
                'Queue' { return OkRow ([pscustomobject]@{ Found = $true; Key = 'Q1'; Port = 'USB001'; Driver = 'Driver'; Status = 7; WorkOffline = $true; QueuesOnPort = 2 }) }
                'Service' { $state.Captures++; return OkRow ([pscustomobject]@{ State = 'Running'; Mode = 'Auto'; ProcessId = 4 + $state.Restarts }) }
                'Jobs' { return OkRow ([pscustomobject]@{ Count = 1; OldestJobs = @(@{ Id = 4; SubmittedUtc = 'synthetic time' }) }) }
                'Paper' { return OkRow ([pscustomobject]@{ PaperSize = 'Index3x5' }) }
                'PrintOperational' { return OkRow ([pscustomobject]@{ Enabled = $false; Events = @() }) }
                'Devices' { return @{ State = 'Timeout'; Rows = @() } }
                'Restart' {
                    $latestRequest = Get-ChildItem $tempDir -Recurse -Filter '*-request.json' | Sort-Object Name | Select-Object -Last 1
                    Check ($null -ne $latestRequest) 'Restart must follow saved action intent'
                    $previous = [int]$latestRequest.Name.Substring(0,3) - 1
                    $path = Join-Path $latestRequest.DirectoryName ('{0:D3}-before-restart.json' -f $previous)
                    Check (Test-Path -LiteralPath $path) 'Fresh snapshot must be durable before every restart'
                    $state.Restarts++
                    return @{ State = 'Unavailable'; Reason = 'SyntheticFailure'; Rows = @() }
                }
                default { return @{ State = 'OK'; Rows = @() } }
            }
        }
        function Read-Host { $answers.Dequeue() }
        $answers = [Collections.Generic.Queue[string]]::new([string[]]@('1','1','1','R','no','C','3','R','RESTART','3','R','RESTART','2','Z'))
        Invoke-Incident $tempDir
        Check ($answers.Count -eq 0 -and $state.Restarts -eq 2 -and $state.Captures -eq 6) 'Reusable menu and explicit restart consent'
        $caseDir = (Get-ChildItem $tempDir -Directory)[0]
        $after = Get-ChildItem $caseDir.FullName -Filter '*-after-restart.txt' | Sort-Object Name
        $text = Get-Content -LiteralPath $after[0].FullName -Raw
        Check ($text -match 'Expected Letter' -and $text -match 'still at the front' -and $text -match 'Devices evidence: Timeout' -and $text -match 'page did not arrive') 'Actionable findings survive partial collection'
        Check ($text -match 'Service.ProcessId  4 -> 5' -and $text -match 'disabled') 'Compare service instances and distinguish disabled channels'
        $json = Get-Content -LiteralPath (Join-Path $caseDir.FullName '008-after-restart.json') -Raw | ConvertFrom-Json
        Check ($json.PhysicalPage -eq 'WrongPaper') 'Persist the observed page result'
        Check (Test-Path -LiteralPath ($caseDir.FullName + '.zip')) 'Case ZIP is available locally'
        $saved = Get-ChildItem $caseDir.FullName -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }
        Check (($saved -join '') -notmatch 'PRIVATE_') 'Private picker data is absent from the complete case'
        $answers = [Collections.Generic.Queue[string]]::new([string[]]@('','','',''))
        Invoke-Incident $tempDir
        Check (@(Get-ChildItem $tempDir -Directory).Count -eq 2 -and $state.Restarts -eq 2) 'Case-only capture works without a queue and preserves the first case'
    }
} finally {
    $env:PRINTDR_QUEUE = $originalQueue
    Remove-Item -LiteralPath $tempDir -Recurse -Force
}
if (!$checks.Count) { throw 'No technician checks ran' }
$checks.Count
