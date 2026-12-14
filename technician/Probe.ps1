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

# SIG # Begin signature block
# MIIxJgYJKoZIhvcNAQcCoIIxFzCCMRMCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCDltbLSahdrtarM
# mmoRuyrIO/aGHyuih2A8VFNLNW0NraCCFYQwggayMIIEmqADAgECAhMzAA9KQJ3K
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
# ji+tHD6n58vhavFIrmcxghr4MIIa9AIBATBxMFoxCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJ
# RCBWZXJpZmllZCBDUyBBT0MgQ0EgMDMCEzMAD0pAncqJMCbutM0AAAAPSkAwDQYJ
# YIZIAWUDBAIBBQCggcIwGQYJKoZIhvcNAQkDMQwGCisGAQQBgjcCAQQwHAYKKwYB
# BAGCNwIBCzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIPgoX8v2m83M
# M9z1fwcZLi0WNEW4v/nsieK98ks8bI2IMFYGCisGAQQBgjcCAQwxSDBGoBqAGABQ
# AHIAaQBuAHQAZQBuAGkAYwBpAGEAbqEogCZodHRwczovL2dpdGh1Yi5jb20vcHVi
# aW5vL3ByaW50ZW5pY2lhbjANBgkqhkiG9w0BAQEFAASCAYArUcfe72bnS2SLa2u2
# 8jylGy2/yb2fEckpJB9b+AwtQXyrVgEBut8UGo/fnfOrPu+6Kt860g4liRNNgNbd
# LOB3yrf8tl9yGEit2OIG1svW1ceFkk7nC07xfeMagye67YIquAfgF++EeFze/DGK
# mrDPsu/4Bvo+Ib1SgWaspNOQDwACJiikLTY74Y/z2/4jXotcHxanAMbwpNlV7zHB
# 5HBTM5BHYpgu6hHyBgnz6tnGlvPbel0LkqWRyLeQHTRh+NH/YDrYcY9QwaNkVtb0
# 1tfrBWOKYE3zC098BTpH8UsGr2A6n1U3aZSs1SrrU8sLEdQ326Ovha3/C25UaFQi
# hFnWRMIAihOohDdIZpQ2gSmF2Xzm3FKVg++5w5rhBGvGo84DfDFyOkrMqhGluuPV
# l26wUCg+7btaICmgXvqtf4bT0loDD67XsOJfq/oNpVa2gCp6YfMZbmzhw1T9eiQ5
# Ytp00RjAoH2hMK9gdFkoeACutMOQ/eBN6HR65jxbq6+SLaehghgTMIIYDwYKKwYB
# BAGCNwMDATGCF/8wghf7BgkqhkiG9w0BBwKgghfsMIIX6AIBAzEPMA0GCWCGSAFl
# AwQCAQUAMIIBYgYLKoZIhvcNAQkQAQSgggFRBIIBTTCCAUkCAQEGCisGAQQBhFkK
# AwEwMTANBglghkgBZQMEAgEFAAQgsG6as4eECuq+j6DzgPY8BrFVBeI3z5u4SUgt
# HI5w2pECBmsgE8OMphgTMjAyNjEyMTQxODE1MDAuNTczWjAEgAIB9KCB4aSB3jCB
# 2zELMAkGA1UEBhMCVVMxEzARBgNVBAgTCldhc2hpbmd0b24xEDAOBgNVBAcTB1Jl
# ZG1vbmQxHjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjElMCMGA1UECxMc
# TWljcm9zb2Z0IEFtZXJpY2EgT3BlcmF0aW9uczEnMCUGA1UECxMeblNoaWVsZCBU
# U1MgRVNOOkE1MDAtMDVFMC1EOTQ3MTUwMwYDVQQDEyxNaWNyb3NvZnQgUHVibGlj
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
# AgECAhMzAAAAYHIGJIpKBbjZAAAAAABgMA0GCSqGSIb3DQEBDAUAMGExCzAJBgNV
# BAYTAlVTMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMT
# KU1pY3Jvc29mdCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwMB4XDTI2
# MDkxNzE4NTcyN1oXDTI3MDkxNDE4NTcyN1owgdsxCzAJBgNVBAYTAlVTMRMwEQYD
# VQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNy
# b3NvZnQgQ29ycG9yYXRpb24xJTAjBgNVBAsTHE1pY3Jvc29mdCBBbWVyaWNhIE9w
# ZXJhdGlvbnMxJzAlBgNVBAsTHm5TaGllbGQgVFNTIEVTTjpBNTAwLTA1RTAtRDk0
# NzE1MDMGA1UEAxMsTWljcm9zb2Z0IFB1YmxpYyBSU0EgVGltZSBTdGFtcGluZyBB
# dXRob3JpdHkwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQCaE2NLwFPH
# ivpDfMeASpyJR/YkExXCIhEJXza+XHOY1hGkA6ao2ad71PwUkWBnp707PqB7OFEH
# 4XwXj1KLqcH76xP65J0WzFdOUXyufOYEF5+L9niiFkra3EJXSc1wzDuEgJO8QSo2
# ArhmWlyFdWvxyFj7FQsrJFRqs1cYjvJpuC+I9amZgH5b8ageWd9Xot3lqdg3IfhR
# I5NJVVAD/Uilf70bg7vS52a97Sc1dMwdpmq1y25Pv6ItqWnoAPZRaSDRT+jO8vVl
# U8Zjdciqmg/hEg5TZIn5D2/wgDd5l4g20AicErzwL7sAW9/J2qu7o++A7JnCbvvw
# kCat8EID4WM5jh/J9qKDWUlzXX/2xH4vrsFsteuPGZubow2DGMn3ov0uPJVUpFbj
# kxsTChZ9inGRJns3lXP3Tz9ri2iDJdiqGmNybNR3BhB9e8pJdkwQXnFQYp5/N+FZ
# x845ERvqd9QoxNc0ggoRA9RWtKnTjAp/2pA7WyToq2gQ/XhkTWEjYHyQsCmkb/8J
# YoPMoxQJNQ3LPxMZ5L8zBnyxPlq3ifwZhOPfUtO9rj1g1OKEkAsFJmJzJGfuLwTc
# 1AbkuGVTpFOco0YJWcx0gr9QVfFOVZhBAXew3cXNGlJebmTUM9qOI5Cor38YMQUW
# c4KijuiQsKGqfpUekuS4i1BA8G49scji3wIDAQABo4IByzCCAccwHQYDVR0OBBYE
# FIhUKHRhUAQ7Ewm4gt6So7de2mpiMB8GA1UdIwQYMBaAFGtpKDo1L0hjQM972K9J
# 6T7ZPdshMGwGA1UdHwRlMGMwYaBfoF2GW2h0dHA6Ly93d3cubWljcm9zb2Z0LmNv
# bS9wa2lvcHMvY3JsL01pY3Jvc29mdCUyMFB1YmxpYyUyMFJTQSUyMFRpbWVzdGFt
# cGluZyUyMENBJTIwMjAyMC5jcmwweQYIKwYBBQUHAQEEbTBrMGkGCCsGAQUFBzAC
# hl1odHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2NlcnRzL01pY3Jvc29m
# dCUyMFB1YmxpYyUyMFJTQSUyMFRpbWVzdGFtcGluZyUyMENBJTIwMjAyMC5jcnQw
# DAYDVR0TAQH/BAIwADAWBgNVHSUBAf8EDDAKBggrBgEFBQcDCDAOBgNVHQ8BAf8E
# BAMCB4AwZgYDVR0gBF8wXTBRBgwrBgEEAYI3TIN9AQEwQTA/BggrBgEFBQcCARYz
# aHR0cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9Eb2NzL1JlcG9zaXRvcnku
# aHRtMAgGBmeBDAEEAjANBgkqhkiG9w0BAQwFAAOCAgEAV4vmfykFNJc9GbTl2Jxu
# b4K5oulwAz+QKHvLEpujstjXFiHDnIhr96U5YuOmFVa58aCecRcGqrja4YM84DMV
# EUe4GXDyHbsLGW6ixMxzGzwSuz2uBBvs2Cccc259zOavuXOft2QhOcvBijiXXbFu
# SSPZXALUvR5i1uEkSOypuBedo4fUCs49v+vGpe2dqsS4O9mIEzBs2XsuRBeVOYNK
# OHwCcXlXw4Ka8B5LPsMwbfMO3GYVt/NXQGx4lZPPVmInNNe84JUaHSwILSb7FUHG
# mf58TySy2QohU7wPgxmsC32uhAVgf8Aqjd2dOOurzxS4DvqqlFpmGvT7N/aIXSAo
# AcGAZg82c9nvcgdBEkxCJ9IKr8yhZBrfw7ex9pwNHa+DG8Nn6N+jstAVeD4IKAfa
# HPodl+F8PxKdN72YBgdj9ExoeFH36MnSqVu8WMdoQEXeKwCpaimxMlZUMw8TLjuH
# A4h+QDIv1zj9xwiXNLScUdErGE3ng5fU39s3BnHBtIcuhftj5VJ1YR+n/CudtSh8
# jkrKFqB7iBk4xle3fdzHFUUYGtOSqk27E2sBha/22Ex91IRC8ZV6UCAvJ50yNCRX
# 97xQP+Vrs3nx1Z3Nw2VcVt81F78WHOx/hKtbUiWXIW5cjYaxnJdjUoeEKcAaTyni
# 13gki4MhW2rpGgFeECXSABYxggdFMIIHQQIBATB4MGExCzAJBgNVBAYTAlVTMR4w
# HAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29m
# dCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwAhMzAAAAYHIGJIpKBbjZ
# AAAAAABgMA0GCWCGSAFlAwQCAQUAoIIEnjARBgsqhkiG9w0BCRACDzECBQAwGgYJ
# KoZIhvcNAQkDMQ0GCyqGSIb3DQEJEAEEMBwGCSqGSIb3DQEJBTEPFw0yNjEyMTQx
# ODE1MDBaMC8GCSqGSIb3DQEJBDEiBCBWX8tyto3v9Fj4sLWfv/KCImB5QwIrA1os
# fuutX+gXLzCBuQYLKoZIhvcNAQkQAi8xgakwgaYwgaMwgaAEIDfLjLnwvS54utKq
# PKxmcYlH7Orna0xc019MpXpStgKzMHwwZaRjMGExCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29mdCBQ
# dWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwAhMzAAAAYHIGJIpKBbjZAAAA
# AABgMIIDYAYLKoZIhvcNAQkQAhIxggNPMIIDS6GCA0cwggNDMIICKwIBATCCAQmh
# geGkgd4wgdsxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYD
# VQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJTAj
# BgNVBAsTHE1pY3Jvc29mdCBBbWVyaWNhIE9wZXJhdGlvbnMxJzAlBgNVBAsTHm5T
# aGllbGQgVFNTIEVTTjpBNTAwLTA1RTAtRDk0NzE1MDMGA1UEAxMsTWljcm9zb2Z0
# IFB1YmxpYyBSU0EgVGltZSBTdGFtcGluZyBBdXRob3JpdHmiIwoBATAHBgUrDgMC
# GgMVAJe/M8jCvUlk8+ItY60JUWKjdUI3oGcwZaRjMGExCzAJBgNVBAYTAlVTMR4w
# HAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29m
# dCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwMA0GCSqGSIb3DQEBCwUA
# AgUA7sqSRjAiGA8yMDI2MTIxNDE2MDUyNloYDzIwMjYxMjE1MTYwNTI2WjB2MDwG
# CisGAQQBhFkKBAExLjAsMAoCBQDuypJGAgEAMAkCAQACAScCAf8wBwIBAAICEp0w
# CgIFAO7L48YCAQAwNgYKKwYBBAGEWQoEAjEoMCYwDAYKKwYBBAGEWQoDAqAKMAgC
# AQACAwehIKEKMAgCAQACAwGGoDANBgkqhkiG9w0BAQsFAAOCAQEAVIUpM2sah7Rb
# czDdgV4ycaNZ2mi2+gU3hZmXHiBoUU4FIi0hZ7mKLwPhtKJMTPwwZzQLboqrKIeF
# Ui+WZ4O33Uv6dYHdu6WeJIlFiYU3LDrBTBHatEykJbooyybqXRJgoVnMeOClu1jB
# U5uMEnI8q3Njxi6nJXBkMaVVcJ/gy4EUdOFMhVXvtfCFlLZber71x8GuYUuad/Pl
# H1s+5DO3vp1vQ83uH2RsYiOoc/7qcWmegPuYZuJ6Drj43+D5HbP23OcShw/erdDL
# OpynvfZl+zgOwLO+I9IS9gLRrI/om5aQtUU5AidZ+6qj85dKS+mdZ+YiK3Pr8lMG
# aJpgwgS86DANBgkqhkiG9w0BAQEFAASCAgB6vCA/w2kHRWEZMwZGAs2PkaPVTWwR
# v1dBC/Em3BLbx0iORm2pVuYGXVng7I7MF1KgNo8kNMORcqc418hnYXKPaNYLxIS1
# idSR7nHJH8AGgf4EMKZFsEROz0RtQV7QjuSQZ+2pfMUcn8m/yQLmy45e0qUA0lwH
# T0zZ3ht5cZCuI+Mu71PgbLHdioNUvM2VWQBCaZiE8buYcLCIyg3u7gW33wq8kvHB
# Y0QUEvGbpZmW0eCnztPk5LazHhPjAuUHyYiFa8gqiBpXWu0LFrWEyqLG3TupjjuW
# f+xmsMSu6UpU0SI1ZjgdZAW30AZgsNf++UBX2F6Xvm3Hl/pJd55ZEqLSG1ck1cz3
# U/RVpVvVEt34LmnlaJ6r9rj1wkrxmuZOZEn3yN1oWQZKpJ89J4B2WIPPdXj+P1gn
# XhUZUiKMcDLvpVcFeTp0lUQKJkFd4vCWmsgvgSBnKx3saEZ3nkjTAJ80hOg78+JL
# tf3jCtmt8Aft/R7LxlXNC5VP14y0ooL28qBcV7AYYcqObX/7FRv9kIHUrS/8Wzov
# b0wQyJ8u/OvtTtDOwsi2p6QorV+jI3WpyHUkx7aiOHdoQs8fGDuEAJQ7NIHUIInt
# Qs8pQosp2/byCZHahIOyY+H+6jeH7O36BrfQ0fAzDc5WThcf/zKoPqFzdAs5BgID
# hBQJ49pr0u/ELQ==
# SIG # End signature block
