#requires -version 5.1
param(
    [Parameter(Mandatory)]
    [ValidateSet('Inventory','RegisteredQueues','Registration','Queue','QueueFlags','Service','System','Jobs','Driver','SignedDrivers','Paper','Port','Devices','SpoolFiles','PrintAdmin','PrintOperational','ServiceEvents','DeviceEvents','WakeEvents','CrashEvents','Restart')]
    [string] $Section,
    [Alias('dry-run')][switch] $DryRun,
    [Parameter(ValueFromRemainingArguments)][ValidateSet('--dry-run')][string[]] $Options
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'

function Get-Key([string]$Value) {
    if (!$Value) { return }
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Value.ToUpperInvariant())
        ([BitConverter]::ToString($hash.ComputeHash($bytes))).Replace('-', '').Substring(0, 20)
    } finally { $hash.Dispose() }
}

function Get-PortLabel($Port) {
    if ($Port -match '^(USB|DOT4_|LPT|COM)\d+:?$') { return $Port }
    if ($Port) { return "Other-$(Get-Key $Port)" }
}

function Read-Events {
    $filter = @{ StartTime = (Get-Date).AddHours(-24) }
    switch ($Section) {
        'PrintAdmin'       { $filter.LogName = 'Microsoft-Windows-PrintService/Admin' }
        'PrintOperational' { $filter.LogName = 'Microsoft-Windows-PrintService/Operational' }
        'ServiceEvents'    {
            $filter.LogName = 'System'
            $filter.ProviderName = 'Service Control Manager'
            $filter.Id = 7000,7001,7009,7011,7023,7024,7031,7034,7036
            $display = (Get-Service -Name Spooler).DisplayName
        }
        'DeviceEvents' {
            $filter.LogName = 'System'
            $filter.ProviderName = 'Microsoft-Windows-Kernel-PnP'
            $filter.Level = 1,2,3
        }
        'WakeEvents' {
            $filter.LogName = 'System'
            $filter.ProviderName = 'Microsoft-Windows-Power-Troubleshooter'
            $filter.Id = 1
        }
        'CrashEvents' {
            $filter.LogName = 'Application'
            $filter.ProviderName = 'Application Error'
            $filter.Id = 1000
        }
    }
    if (!(Get-WinEvent -ListLog $filter.LogName).IsEnabled) {
        return @{ Enabled = $false; Events = @() }
    }
    try {
        $records = @(Get-WinEvent -FilterHashtable $filter -MaxEvents 200)
    } catch {
        if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw }
        $records = @()
    }
    $rows = @(foreach ($entry in $records) {
        $values = @($entry.Properties | ForEach-Object { [string]$_.Value })
        if ($Section -eq 'ServiceEvents' -and $values -notcontains $display -and $values -notcontains 'Spooler') { continue }
        if ($Section -eq 'CrashEvents' -and $values[0] -notin 'spoolsv.exe','PrintIsolationHost.exe') { continue }
        $row = [ordered]@{
            Utc = $entry.TimeCreated.ToUniversalTime().ToString('o')
            Provider = $entry.ProviderName; Id = $entry.Id; Record = $entry.RecordId; Level = $entry.Level
            MentionsQueue = [bool]($env:PRINTDR_QUEUE -and $values -contains $env:PRINTDR_QUEUE)
        }
        if ($Section -eq 'DeviceEvents') {
            $row.DeviceKeys = @(foreach ($v in $values) {
                if ($v -match '^(USBPRINT|USB|SWD)\\') { Get-Key $v }
            })
        }
        if ($Section -eq 'CrashEvents') {
            $row.Process = $values[0]
            if ($values[3] -match '^[\w.-]+\.(dll|exe)$') { $row.Module = $values[3] }
        }
        if ($Section -eq 'PrintAdmin' -and $entry.Id -eq 372 -and $values[9] -match '^\d{1,10}$') {
            $row.Win32Code = $values[9]
        }
        [pscustomobject]$row
    })
    @{ Enabled = $true; Hours = 24; RecordsScanned = $records.Count; AtScanLimit = $records.Count -eq 200; Events = $rows }
}

function Read-Section {
    switch ($Section) {
        'Inventory' {
            # The picker consumes these names in memory. They never enter a case file.
            @(Get-CimInstance Win32_Printer | Select-Object Name,PortName)
        }
        { $_ -in 'RegisteredQueues','Registration' } {
            $keys = @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Print\Printers')
            foreach ($key in $keys) {
                if ($Section -eq 'RegisteredQueues') {
                    [pscustomobject]@{ Name = $key.PSChildName; PortName = $key.GetValue('Port') }
                } elseif (!$env:PRINTDR_QUEUE -or $key.PSChildName -eq $env:PRINTDR_QUEUE) {
                    @{ Key = Get-Key $key.PSChildName; Driver = $key.GetValue('Printer Driver')
                       Port = Get-PortLabel ($key.GetValue('Port')); Processor = $key.GetValue('Print Processor') }
                }
            }
        }
        'Queue' {
            $queues = @(Get-CimInstance Win32_Printer)
            $q = $queues | Where-Object Name -eq $env:PRINTDR_QUEUE | Select-Object -First 1
            if (!$q) { return @{ Found = $false; VisibleQueueCount = $queues.Count } }
            @{
                Found = $true; Key = Get-Key $q.Name; Port = Get-PortLabel $q.PortName
                Driver = $q.DriverName; Processor = $q.PrintProcessor; WorkOffline = $q.WorkOffline
                Status = $q.PrinterStatus; ExtendedStatus = $q.ExtendedPrinterStatus
                DetectedErrorState = $q.DetectedErrorState; PnpKey = Get-Key $q.PNPDeviceID
                QueuesOnPort = @($queues | Where-Object PortName -eq $q.PortName).Count
                VisibleQueueCount = $queues.Count
            }
        }
        'QueueFlags' {
            $q = Get-Printer | Where-Object Name -eq $env:PRINTDR_QUEUE | Select-Object -First 1
            @{ Found = [bool]$q; Flags = [string]$q.PrinterStatus }
        }
        'Jobs' {
            $jobs = @(Get-PrintJob -PrinterName $env:PRINTDR_QUEUE)
            $rows = @(foreach ($job in ($jobs | Sort-Object SubmittedTime | Select-Object -First 100)) {
                @{ Id = $job.Id; Status = [string]$job.JobStatus; Pages = $job.TotalPages
                   SizeBytes = $job.Size; SubmittedUtc = if ($job.SubmittedTime) { $job.SubmittedTime.ToUniversalTime().ToString('o') } }
            })
            @{ Count = $jobs.Count; OldestJobs = $rows }
        }
        'Driver' {
            $driver = Get-PrinterDriver | Where-Object Name -eq $env:PRINTDR_DRIVER | Select-Object -First 1
            if (!$driver) { return @{ Found = $false } }
            @{ Found = $true; Name = $driver.Name; Manufacturer = $driver.Manufacturer
               Environment = $driver.PrinterEnvironment; ModelMajor = $driver.MajorVersion
               DriverVersion = [string]$driver.DriverVersion; Inf = [IO.Path]::GetFileName($driver.InfPath) }
        }
        'SignedDrivers' {
            $drivers = Get-CimInstance Win32_PnPSignedDriver -Filter "DeviceClass='PRINTER' OR DeviceClass='PRINTQUEUE'"
            foreach ($d in $drivers) {
                @{ DeviceKey = Get-Key $d.DeviceID; Provider = $d.DriverProviderName; Version = $d.DriverVersion
                   Inf = [IO.Path]::GetFileName($d.InfName); Signed = $d.IsSigned
                   Date = if ($d.DriverDate) { $d.DriverDate.ToString('yyyy-MM-dd') } }
            }
        }
        'Port' {
            $port = Get-PrinterPort | Where-Object { (Get-PortLabel $_.Name) -eq $env:PRINTDR_PORT } | Select-Object -First 1
            if (!$port) { return @{ Found = $false } }
            @{ Found = $true; Monitor = $port.PortMonitor; Type = [string]$port.Description }
        }
        'Paper' {
            $config = Get-PrintConfiguration -PrinterName $env:PRINTDR_QUEUE
            @{ PaperSize = [string]$config.PaperSize; Duplex = [string]$config.DuplexingMode; Color = $config.Color }
        }
        'Service' {
            $s = Get-CimInstance Win32_Service -Filter "Name='Spooler'"
            if (!$s) { throw 'Missing service' }
            @{ State = $s.State; Mode = $s.StartMode; ProcessId = $s.ProcessId; ExitCode = $s.ExitCode
               ServiceExitCode = $s.ServiceSpecificExitCode }
        }
        'System' {
            $os = Get-CimInstance Win32_OperatingSystem
            @{ OS = $os.Caption; Version = $os.Version; Build = $os.BuildNumber
               Arch = $os.OSArchitecture; BootUtc = $os.LastBootUpTime.ToUniversalTime().ToString('o') }
        }
        'Devices' {
            # Inspect visible print nodes and the physical USB printing stack.
            # Queue and USB nodes can be different devices. Preserve the scope of a match.
            $devices = Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Printer' OR PNPClass='PrintQueue' OR Service='usbprint' OR Service='ippusb' OR PNPDeviceID LIKE 'USBPRINT%'"
            foreach ($d in $devices) {
                $id = $d.PNPDeviceID
                $vidPid = if ($id -match 'VID_[0-9A-F]{4}&PID_[0-9A-F]{4}') { $Matches[0] }
                @{ Key = Get-Key $id; Class = $d.PNPClass; Service = $d.Service; Present = $d.Present
                   Problem = $d.ConfigManagerErrorCode; Status = $d.Status; VidPid = $vidPid
                   UsbPrintNode = ($id -like 'USBPRINT\*' -or $d.Service -in 'usbprint','ippusb') }
            }
        }
        'SpoolFiles' {
            $dir = Join-Path ([Environment]::SystemDirectory) 'spool\PRINTERS'
            $files = @(Get-ChildItem -LiteralPath $dir -File | Where-Object Extension -in '.spl','.shd')
            $oldest = $files | Sort-Object LastWriteTimeUtc | Select-Object -First 1
            @{ FileCount = $files.Count; TotalBytes = ($files | Measure-Object Length -Sum).Sum
               OldestWriteUtc = if ($oldest) { $oldest.LastWriteTimeUtc.ToString('o') } }
        }
        'Restart' {
            Restart-Service -Name Spooler -ErrorAction Stop
            @{ ObservedState = [string](Get-Service -Name Spooler).Status }
        }
        default { Read-Events }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if ($DryRun -or $Options -contains '--dry-run') {
        Write-Output "Would run the $Section probe."
        return
    }
    # Always return a small plain-data envelope. Native exception text can contain PII.
    try { $result = @{ State = 'OK'; Rows = @(Read-Section) } } catch {
        $result = @{ State = 'Unavailable'; Rows = @(); Reason = $_.Exception.GetType().Name
            HResult = $_.Exception.HResult; Category = [string]$_.CategoryInfo.Category }
    }
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    [Console]::WriteLine((ConvertTo-Json -InputObject $result -Depth 8 -Compress))
}
