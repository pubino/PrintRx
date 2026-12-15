#requires -version 5.1
# Exercise the shipped Windows-subsystem EXE, including redirection and process exit codes.
$ErrorActionPreference = 'Stop'
$exe = Join-Path (Split-Path $PSScriptRoot) 'build\PrintRx.exe'
$dir = [IO.Directory]::CreateDirectory((Join-Path $env:TEMP ('PrintRx checks ' + [guid]::NewGuid()))).FullName
$count = 0
function Check($value, $label) {
    if (!$value) { throw $label }
    $script:count++
}
function Run($line, $inputText = '') {
    $info = [Diagnostics.ProcessStartInfo]::new($exe, $line)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $info.RedirectStandardError = $info.RedirectStandardInput = $true
    $p = [Diagnostics.Process]::Start($info)
    try {
        $out = $p.StandardOutput.ReadToEndAsync()
        $err = $p.StandardError.ReadToEndAsync()
        $p.StandardInput.Write($inputText)
        $p.StandardInput.Close()
        if (!$p.WaitForExit(75000)) { $p.Kill(); throw "Command timed out: $line" }
        return @{ Code = $p.ExitCode; Text = $out.Result; Error = $err.Result }
    } finally { $p.Dispose() }
}
try {
    $r = Run '--cli version'
    Check ($r.Code -eq 0 -and $r.Text.Trim() -eq [Reflection.AssemblyName]::GetAssemblyName($exe).Version.ToString(3)) 'CLI version comes from the shipped EXE'
    # An elevated account is not a reliable source for the staff member's identity.
    $r = Run '--cli sid'
    Check ($r.Code -eq 1 -and !$r.Text -and $r.Error -like '*normally as the staff member*') 'Elevated CLI refuses to provide a staff SID'
    $r = Run '--console staff' ("U`r`n`r`n")
    Check ($r.Text -notmatch 'S-1-\d' -and $r.Error -like '*normally as the staff member*') 'Staff preview does not return an administrator SID'
    $file = Join-Path $dir 'status.json'
    $r = Run ('--cli status --out "' + $file + '"')
    $report = Get-Content -Raw -LiteralPath $file | ConvertFrom-Json
    Check ($r.Code -eq 0 -and $r.Text -match 'Print Spooler:' -and $report.PrintSpooler -and $report.OperationalLog) 'Headless report retains independent service and history readings'
    # Console and CLI outputs never replace an existing file. Only GUI save dialogs, which ask
    # first, may overwrite. A repeated --out used to replace the earlier report silently.
    $hash = (Get-FileHash -LiteralPath $file).Hash
    $r = Run ('--cli status --out "' + $file + '"')
    Check ($r.Code -eq 1 -and $r.Error -match 'already exists' -and (Get-FileHash -LiteralPath $file).Hash -eq $hash) "Status export refuses to replace an existing file (exit $($r.Code))"
    $r = Run '--cli test-page --printer'
    Check ($r.Code -ne 0 -and $r.Error -match 'missing' -and !$r.Text) 'Missing explicit printer fails before submission'
    $r = Run '--cli log invalid'
    Check ($r.Code -ne 0 -and $r.Error -match 'enabled, disabled') 'Invalid persistent log selection is rejected'
    $r = Run '--console staff' ("L`r`nR`r`ny`r`n`r`n")
    Check ($r.Text -match 'Staff preview' -and $r.Text -match 'restart simulated' -and $r.Error -match 'requires Technician') 'Elevated staff preview denies technician commands and simulates restart'

    $r = Run '--console staff' ("A`r`n`r`n")
    Check ($r.Error -match 'requires Technician' -and $r.Text -notmatch 'Alternative driver B') 'Staff preview rejects the driver menu before reading a queue'

    # The installer is a privileged interactive Windows operation, including in elevated Staff preview.
    $r = Run '--console staff' ("I`r`n`r`n")
    Check ($r.Error -match 'requires Technician' -and $r.Text -notmatch '\[I\] Install driver') 'Staff cannot open the driver installer'

    # An invalid case selection should allow another answer without dropping the session.
    $r = Run '--console technician' ("L`r`n9`r`n`r`n`r`n")
    Check ($r.Code -eq 0 -and $r.Text -match 'Choose a listed number' -and !$r.Error) 'Recover from an invalid selection without changing the log'
    $case = Join-Path $dir 'case'
    $null = mkdir $case
    Set-Content -LiteralPath "$case\case.json" '{"Schema":1,"Kind":"healthy","Incident":"test"}'
    Set-Content -LiteralPath "$case\001-healthy.json" '{"Number":1,"Capture":"healthy","Snapshot":{"Service":{"State":"OK","Rows":[{"State":"Running"}]}}}'
    Set-Content -LiteralPath "$case\002-observation.json" '{"Number":2,"Capture":"observation","Snapshot":{"Service":{"State":"OK","Rows":[{"State":"Stopped"}]}}}'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = Join-Path $dir 'case.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($case,$zip)
    Set-Content -LiteralPath "$case\case.json" '{"Schema":1,"Kind":"healthy","Incident":"baseline"}'
    $r = Run ('--cli captures "' + $zip + '"')
    Check ($r.Code -eq 0 -and $r.Text -match '001-healthy.json' -and $r.Text -match '002-observation.json') 'List selectable ZIP captures'
    $diff = Join-Path $dir 'comparison.json'
    $r = Run ('--cli compare --baseline "' + $case + '" --before 001-healthy.json --incident "' + $zip + '" --out "' + $diff + '"')
    Check ($r.Code -eq 0) ("Compare exit and diagnostics: " + $r.Error)
    $row = (Get-Content -LiteralPath $diff -Raw | ConvertFrom-Json).Rows | Where-Object Field -eq 'Spooler state'
    Check ($r.Code -eq 0 -and $row.Result -eq 'Changed' -and $row.Baseline -eq 'Running' -and $row.Incident -eq 'Stopped') 'Export selected baseline against latest ZIP capture in the GUI direction'
    Set-Content -LiteralPath $diff -Value 'earlier comparison'
    $r = Run ('--cli compare --baseline "' + $case + '" --before 001-healthy.json --incident "' + $zip + '" --out "' + $diff + '"')
    Check ($r.Code -eq 1 -and $r.Error -match 'already exists' -and (Get-Content -LiteralPath $diff) -eq 'earlier comparison') "Comparison export refuses to replace an existing file (exit $($r.Code))"
    $saved = Join-Path $dir 'native.txt'
    Set-Content -LiteralPath $saved -Value 'earlier native checks'
    $r = Run '--console technician' ("N`r`n$saved`r`n`r`n")
    Check ($r.Error -match 'already exists' -and (Get-Content -LiteralPath $saved) -eq 'earlier native checks') 'Console native checks refuse to replace an existing file'
    $created = Join-Path $dir 'native-new.txt'
    $r = Run '--console technician' ("N`r`n$created`r`n`r`n")
    Check ((Get-Content -Raw -LiteralPath $created) -match 'Print Spooler status') 'Console native checks save to a new file'

    $native = & (Join-Path (Split-Path $PSScriptRoot) 'technician\Native Printer Checks.cmd') --sample
    Check ($LASTEXITCODE -eq 0 -and $native -match 'RPC service status' -and $native -match 'USB print monitor driver registration') 'Native sample executes without opening an interactive menu'
} finally { Remove-Item -LiteralPath $dir -Recurse -Force }
if (!$count) { throw 'No console checks ran' }
Write-Output "$count Windows console checks passed, 0 skipped."
