#requires -version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('inspect','switch','restore')][string] $Action = 'inspect',
    [string] $QueueName, [string] $Alternative, [string] $ExpectedDriver,
    [string] $ExpectedPortKey, [string] $TrialId
)

function Get-TrialKey([string]$Value) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Value.ToUpperInvariant()))).Replace('-','') }
    finally { $sha.Dispose() }
}

function Get-TrialQueue($Name) {
    # Match literal names (including brackets). Bind all mutations to the resulting local CIM instance.
    $found = @(Get-Printer -ErrorAction Stop | Where-Object { $_.Type -eq 'Local' -and $_.Name -eq $Name })
    if ($found.Count -ne 1 -or !$found[0].PortName -or !$found[0].DriverName) {
        throw 'Choose an installed local queue with a driver and port, then refresh.'
    }
    $found[0]
}

function Get-NativeDrivers {
    $arch = (Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).Architecture
    $environment = switch ($arch) { 0 {'Windows NT x86'} 9 {'Windows x64'} 12 {'Windows ARM64'} default { throw 'Unknown printer driver architecture.' } }
    Get-PrinterDriver -PrinterEnvironment $environment -ErrorAction Stop
}

function Assert-TrialIdle($Queue) {
    if (@(Get-PrintJob -PrinterObject $Queue -ErrorAction Stop).Count) {
        throw 'The queue has print jobs. Wait for it to empty, then retry the driver change.'
    }
}

function Invoke-DriverTrial($Action, $Name, $Alternative, $ExpectedDriver, $ExpectedPortKey, $TrialId, $Root) {
    $ErrorActionPreference = 'Stop'
    if ($Action -notin 'inspect','switch','restore' -or [string]::IsNullOrWhiteSpace($Name)) { throw 'Select a queue and driver action.' }
    $key = Get-TrialKey $Name
    $path = Join-Path $Root "$key.json"
    $lock = $null
    try {
        if ($Action -ne 'inspect') {
            $null = [IO.Directory]::CreateDirectory($Root)
            try { $lock = [IO.FileStream]::new((Join-Path $Root "$key.lock"),'OpenOrCreate','ReadWrite','None',4096,'DeleteOnClose') }
            catch [IO.IOException] { throw 'Another driver operation is using this queue. Refresh and retry.' }
        }
        $queue = Get-TrialQueue $Name
        $port = Get-TrialKey $queue.PortName
        $record = if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) | ConvertFrom-Json }
        if ($record -and ($record.Schema -ne 1 -or !$record.Id -or !$record.Original -or !$record.Alternative -or !$record.Ticket)) {
            throw 'Incomplete driver recovery record. Have IT inspect the saved record before changing this queue.'
        }
        $drivers = @(Get-NativeDrivers)
        if ($Action -eq 'inspect') {
            return [pscustomobject]@{
                Current = $queue.DriverName; PortKey = $port; TrialId = $record.Id; Original = $record.Original
                Alternative = $record.Alternative; OriginalPaper = $record.Paper
                Candidates = @($drivers.Name | Where-Object { $_ -and $_ -ne $queue.DriverName } | Sort-Object -Unique)
            }
        }
        if ($ExpectedDriver -ne $queue.DriverName -or $ExpectedPortKey -ne $port) { throw 'The queue driver or port changed. Refresh and review it again.' }

        if ($Action -eq 'switch') {
            if ($record) { throw 'This queue already has a saved trial. Restore driver A before starting another.' }
            if ($Alternative -eq $queue.DriverName -or $drivers.Name -notcontains $Alternative) { throw 'Choose a different installed driver for this PC.' }
            $config = Get-PrintConfiguration -PrinterObject $queue
            if ([string]::IsNullOrWhiteSpace($config.PrintTicketXML)) { throw 'Windows could not save the original print defaults. The driver change was canceled.' }
            $record = [ordered]@{ Schema = 1; Id = [guid]::NewGuid().ToString('N'); Port = $port
                Original = $queue.DriverName; Alternative = $Alternative; Paper = [string]$config.PaperSize; Ticket = $config.PrintTicketXML }
            Assert-TrialIdle $queue
            # Publish the complete original settings before Windows gets a mutation request.
            $temp = "$path.$($record.Id).tmp"
            try {
                [IO.File]::WriteAllText($temp, ($record | ConvertTo-Json -Compress))
                [IO.File]::Move($temp,$path)
            } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
            Set-Printer -InputObject $queue -DriverName $Alternative
            $applied = Get-TrialQueue $Name
            if ($applied.DriverName -ne $Alternative -or (Get-TrialKey $applied.PortName) -ne $port) { throw 'Windows did not confirm driver B on the original port.' }
            return
        }

        if (!$record -or $record.Id -cne $TrialId -or $port -ne $record.Port -or $queue.DriverName -notin $record.Original,$record.Alternative) {
            throw 'The queue no longer matches this trial. Refresh and check its driver and port in Print Management.'
        }
        if ($drivers.Name -notcontains $record.Original) { throw 'The original driver is no longer installed. Have IT restore its package and retry.' }
        Assert-TrialIdle $queue
        if ($queue.DriverName -ne $record.Original) { Set-Printer -InputObject $queue -DriverName $record.Original }
        $restored = Get-TrialQueue $Name
        if ($restored.DriverName -ne $record.Original -or (Get-TrialKey $restored.PortName) -ne $port) { throw 'Windows did not confirm driver A on the original port.' }
        Set-PrintConfiguration -PrinterObject $restored -PrintTicketXml $record.Ticket
        $config = Get-PrintConfiguration -PrinterObject $restored
        if ($record.Paper -and [string]$config.PaperSize -ne $record.Paper) {
            throw 'Driver A is active, but Windows did not restore the original paper size. Check printing defaults and retry Restore A.'
        }
        [IO.File]::Delete($path)
    } finally { if ($lock) { $lock.Dispose() } }
}

if ($MyInvocation.InvocationName -ne '.') {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Driver trials require Technician mode.' }
    if ($Action -eq 'inspect' -or $PSCmdlet.ShouldProcess($QueueName, "$Action queue driver")) {
        # The system profile protects vendor-specific defaults and is shared across elevated technician accounts.
        $root = Join-Path ([Environment]::SystemDirectory) 'config\systemprofile\AppData\Local\Printenician\DriverTrials'
        Invoke-DriverTrial $Action $QueueName $Alternative $ExpectedDriver $ExpectedPortKey $TrialId $root
    }
}

# SIG # Begin signature block
# MIIxJAYJKoZIhvcNAQcCoIIxFTCCMRECAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCBz9G1YfkLb4MRx
# 0cUXf9tqSrIzEZIu0/+ITyE9INDjWaCCFYQwggayMIIEmqADAgECAhMzAA9oXozN
# qCG1BGaFAAAAD2heMA0GCSqGSIb3DQEBDAUAMFoxCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJ
# RCBWZXJpZmllZCBDUyBBT0MgQ0EgMDMwHhcNMjYxMjEzMjE1MzQ0WhcNMjYxMjE2
# MjE1MzQ0WjB0MQswCQYDVQQGEwJVUzETMBEGA1UECBMKTmV3IEplcnNleTESMBAG
# A1UEBxMJUHJpbmNldG9uMR0wGwYDVQQKExRQcmluY2V0b24gVW5pdmVyc2l0eTEd
# MBsGA1UEAxMUUHJpbmNldG9uIFVuaXZlcnNpdHkwggGiMA0GCSqGSIb3DQEBAQUA
# A4IBjwAwggGKAoIBgQCaPypaYYjvzUNMUYgaYIm2301Rhg89zYTJV875xaPSXvfI
# oOL1Ynlad8knvUtnuaMxv2HzSatZqazuelz9Hw823CqoQvb10fr/uIX7UimtfR5h
# N+vq8xHA8cSGjZo+zYfv7U5N1W+rlFSrAD34i8giIbnwur4/1fGCTGiUVCZ5jTLS
# zQ49Jr2qyQuXy2Uw1f/m2c8YvWN0wctpZkbXYFBt32oAlz+A+n3LTjEplDL3x6xH
# /CY4Pcz4/hm6RPPpmFqbh/YwqdNoweH3durvOefZFk0e6eX8r7RAJySnU8VOboye
# CODKFipGmbHcPOlgLPC77o6scrwWSYrmJQCcDcOavYjiG4H+B72oKRJhpe5MBVsI
# z5NlR+C+ObsM3DGy0T2xwuepYjcDVQE4J2AjhJo9914dPhYbPZo8MysA83YnSFCF
# 64QCyiQNHYuuDlkrB9+MdP+5EvQ0n8a+l1t0TtsCnUQXEDxuEGUMVGzDtV6V6t8S
# ga1EfsUEphAR7p87678CAwEAAaOCAdUwggHRMAwGA1UdEwEB/wQCMAAwDgYDVR0P
# AQH/BAQDAgeAMDwGA1UdJQQ1MDMGCisGAQQBgjdhAQAGCCsGAQUFBwMDBhsrBgEE
# AYI3YYLryJU0gd2S5EWDjc2RW4z40C0wHQYDVR0OBBYEFHralA+AJWuVL8yyE/8q
# ZI7jOrFJMB8GA1UdIwQYMBaAFKRDDH92WqWF5z6NKA8MF6JFaXDGMGcGA1UdHwRg
# MF4wXKBaoFiGVmh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY3JsL01p
# Y3Jvc29mdCUyMElEJTIwVmVyaWZpZWQlMjBDUyUyMEFPQyUyMENBJTIwMDMuY3Js
# MHQGCCsGAQUFBwEBBGgwZjBkBggrBgEFBQcwAoZYaHR0cDovL3d3dy5taWNyb3Nv
# ZnQuY29tL3BraW9wcy9jZXJ0cy9NaWNyb3NvZnQlMjBJRCUyMFZlcmlmaWVkJTIw
# Q1MlMjBBT0MlMjBDQSUyMDAzLmNydDBUBgNVHSAETTBLMEkGBFUdIAAwQTA/Bggr
# BgEFBQcCARYzaHR0cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9Eb2NzL1Jl
# cG9zaXRvcnkuaHRtMA0GCSqGSIb3DQEBDAUAA4ICAQBEZQlobufsfoDFlPwWN9wn
# hwtx34lDDLbfQ2zrwakoT8zre+JBPgC/+WA35BeZMyHPAQKbpZb0hQ6rkBjtjp5q
# SBOAYc+gzj4OBYcCLgOIpg+0d+zo6p7Zbv/oIFsXrVDQvODIHCxDpk6MAQiBKgf4
# aFXmDIFe6LTkk/fCCHLO/7Mnn6zlcqltrOuvNFucqz+MEgbf3z9zdyEdbHHrgiYZ
# eWOnpCKQMQGaALgM7Hr5jpqgUBOAF5lPFCZjqBblcVidlD6VvcBQuTdVjS6gcODZ
# ty4hBBPVpDgrr9/NE+g0jYwcDL4btso8EFYU9Z1XtJaE4aBsqeZrBn3zDAL2Jdxc
# DE9AhEk+dqndSU0dQNwi1VpADjqfDbYPjG5R51ZTwOHz79U3ny/0K5PVBxsVw+jn
# Ib6MKN0OA2T8yjbd+VibUjIGuwGZXqKprBR3VqKDDcQlOunQTHbqhGab1UFh8M6O
# lA2AwuMQ2mf2Bfu44/UCEm6bUzDQMdLMKM5A71xkKVcqULPn7fitjN16IC25UTBu
# vSdXBWAxtX1Gajp2gLcgByRV1tAuLfl2vjGZ8BpTd5F5SogUc8766pKkaUU7JkF1
# /VSB1xIcmapY+LXrT608IXN9dv0XH0j4FD2GoAN6r1KC+/VcYjMDRckimm+OvmR7
# U7xLSnHf5fY/8V2pB81tHDCCBygwggUQoAMCAQICEzMAAAAYDeuRVamKAJgAAAAA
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
# ji+tHD6n58vhavFIrmcxghr2MIIa8gIBATBxMFoxCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xKzApBgNVBAMTIk1pY3Jvc29mdCBJ
# RCBWZXJpZmllZCBDUyBBT0MgQ0EgMDMCEzMAD2hejM2oIbUEZoUAAAAPaF4wDQYJ
# YIZIAWUDBAIBBQCggcIwGQYJKoZIhvcNAQkDMQwGCisGAQQBgjcCAQQwHAYKKwYB
# BAGCNwIBCzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIB1TCFxE3Xcr
# dE0FbwZZ6v5ucvdwNXzR99VpMp7mAR4RMFYGCisGAQQBgjcCAQwxSDBGoBqAGABQ
# AHIAaQBuAHQAZQBuAGkAYwBpAGEAbqEogCZodHRwczovL2dpdGh1Yi5jb20vcHVi
# aW5vL3ByaW50ZW5pY2lhbjANBgkqhkiG9w0BAQEFAASCAYCHsUq2mM4l4qYtI5nA
# GCkACCiu0PTJ5vpa6T9Q9AeQKCF4lIBE1zpuePE68Sq5cM7XBMzso7dMB1Kq5Yjn
# Fg7MR5biH/b335BwBQNgFHjzfRpv+uwG7pb6US2NUWhYeRzPspwy7bWY6DcEzhtz
# uhCT2SAxi4ClfUsofc5PLDjdIO3nukKLVRAGMoNobefqmJ40ZIIWM1EcfBcTHr0D
# kXzfSP/zBUalqFel/xEljJ3/Tr2oM/BWBJsx/HMDTc0WasSyod3bdsFtgIz9EeKY
# OZPy5+NTewxVuN71wnkjxtK1ovc12cJISxWyWcEZpqMCe7GX6puQ9BmwFl0Au/yb
# 0B0NZuGdunwpgqllnwv2rNsktYaN5QOf9N5MAYBstP0Mz7ViW7hFUnhEIrx4488t
# zP+D8Gh7jxqn86wKCKMs4ce6Dp6Mv2JfvcD7us2LA0pF9mRLSMsaLhnOSHl5WOBX
# CBFXLzB6zGHX+uXX3OQa2kqmFj9g/yYu1em+k5nwP+RnYLOhghgRMIIYDQYKKwYB
# BAGCNwMDATGCF/0wghf5BgkqhkiG9w0BBwKgghfqMIIX5gIBAzEPMA0GCWCGSAFl
# AwQCAQUAMIIBYgYLKoZIhvcNAQkQAQSgggFRBIIBTTCCAUkCAQEGCisGAQQBhFkK
# AwEwMTANBglghkgBZQMEAgEFAAQgikOCDUgHsBcCYd2oTy2fal1Jr70QrqaVnHtg
# dJMOor4CBmsgMNQl6hgTMjAyNjEyMTUxMjEyNDEuNzY2WjAEgAIB9KCB4aSB3jCB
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
# SOXgLkv1S0bB8qouEx0VwyMxggdDMIIHPwIBATB4MGExCzAJBgNVBAYTAlVTMR4w
# HAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29m
# dCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwAhMzAAAAXyrk+CNFvBpJ
# AAAAAABfMA0GCWCGSAFlAwQCAQUAoIIEnDARBgsqhkiG9w0BCRACDzECBQAwGgYJ
# KoZIhvcNAQkDMQ0GCyqGSIb3DQEJEAEEMBwGCSqGSIb3DQEJBTEPFw0yNjEyMTUx
# MjEyNDFaMC8GCSqGSIb3DQEJBDEiBCBUGu2uWuufGMbv5QLg7lE7VcSPg0/WQcoe
# Ifja5qbIHDCBuQYLKoZIhvcNAQkQAi8xgakwgaYwgaMwgaAEIGz2CX6rV/SA4NKF
# JPRKsLdQXmycedbifzBeUsdbLiXDMHwwZaRjMGExCzAJBgNVBAYTAlVTMR4wHAYD
# VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29mdCBQ
# dWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwAhMzAAAAXyrk+CNFvBpJAAAA
# AABfMIIDXgYLKoZIhvcNAQkQAhIxggNNMIIDSaGCA0UwggNBMIICKQIBATCCAQmh
# geGkgd4wgdsxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYD
# VQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJTAj
# BgNVBAsTHE1pY3Jvc29mdCBBbWVyaWNhIE9wZXJhdGlvbnMxJzAlBgNVBAsTHm5T
# aGllbGQgVFNTIEVTTjo3RDAwLTA1RTAtRDk0NzE1MDMGA1UEAxMsTWljcm9zb2Z0
# IFB1YmxpYyBSU0EgVGltZSBTdGFtcGluZyBBdXRob3JpdHmiIwoBATAHBgUrDgMC
# GgMVAHEJOt7wvLuYy68AiPJTS+6G8uxvoGcwZaRjMGExCzAJBgNVBAYTAlVTMR4w
# HAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29m
# dCBQdWJsaWMgUlNBIFRpbWVzdGFtcGluZyBDQSAyMDIwMA0GCSqGSIb3DQEBCwUA
# AgUA7stYFzAiGA8yMDI2MTIxNTA2MDkyN1oYDzIwMjYxMjE2MDYwOTI3WjB0MDoG
# CisGAQQBhFkKBAExLDAqMAoCBQDuy1gXAgEAMAcCAQACAkQLMAcCAQACAhINMAoC
# BQDuzKmXAgEAMDYGCisGAQQBhFkKBAIxKDAmMAwGCisGAQQBhFkKAwKgCjAIAgEA
# AgMHoSChCjAIAgEAAgMBhqAwDQYJKoZIhvcNAQELBQADggEBACrHdKklhp5x10Zh
# JJ4uuN3KXPosLEYGmB4c0k4ayzTWKtejT0UHwQsOLHaSHozg9AigBtmo70JiW2jR
# zllHHiFvHN/2M8WOs2n1A3ZO/Jy8CiFHMKTmJ0AENtPogxAz6e2WItwMaQEwu4wV
# vsYRqnIppXkdfdtSCiZOSgOwmFESfMDDuK7jbNX/SeAHfxWt3U+R65LZ8LYJggba
# akNg1+Mn7kcHRIyra9MluSnJlHR3YDutXauVmMalE3zDkFzWSPiGlpTqWuj+5bPc
# 0eDF7UyDMUgtQfhnosyeDrkdsObKIM4HypVbttWGFWD8kAdgH7kYk30HF6YZs4rN
# Wfbbhr4wDQYJKoZIhvcNAQEBBQAEggIAhScxwOFq/AHqD/zHgd5Ho3LtG1qroiIb
# ZiLx7EimNY4DrmINTIrk6QIVl09WfNV1+A+pUAduCGSvFylW/ynmWYRJ+vfECkSW
# w7oiJ753BxHr+f9gjEL+lqPF23MlcIdRf18VdYObRS0z17E2+TOvVcKeY1qt0zQw
# 5H6FOcxGQSIuSQhEcrxFqoadIYOFQ38m/iKAxHtyUlsUiRAa5xAmjzVRGDuCMI9o
# CYWJSCIe7Ev930+KITv9BdQhxgelZlmh/9hrxBlFV8+vmPAVS/g2WPT6Rxp+MxMC
# 2b0N2uTf3wOt8fDWAfXkciUPvcM91sAXyu+LTHP+k+jrNfHacRBJC3mx+aISL5eM
# AyBuup0VwzZ+LOXUTsWs0/beAN2KbgO8PGf1Nx2WgDcly8vXs2cUbD8u6cCuWr2W
# 7MkTjG2/MtdItcoB0aPo5U3DwQV45C4f67c5rcTlOk4HdW4KXZHM1YUUpHkiMsAl
# tvd0k4F+rUtc4ZG5cVW7b7AvCXqj8ay9k4+undxeDkaKOhzBdIC7x1kvkyhSw47z
# oge0S63aESHQeCFebD8vMD+REAU/Z9xgaupg8zjIYgyAznQ7liJiVciUEj+sI0ct
# dCLgFJRKI+GkiJ8LcREzcC63J4xFNyGQYtAie4Vg4XUOhtot7nDrwZ0h2t35s2ov
# 8JaIHGBjO6A=
# SIG # End signature block
