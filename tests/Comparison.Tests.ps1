# Exercise the native reader with the JSON shapes produced by both capture front ends.
$ErrorActionPreference = 'Stop'
$source = Join-Path (Split-Path $PSScriptRoot) 'desktop/CaseComparison.cs'
$testApi = @'
public static class CompareFixture {
    public static void Export(string left, string before, string right, string after, string to, bool replace) {
        PrintRx.CaseComparison.Compare(new PrintRx.SavedCase(left), before, new PrintRx.SavedCase(right), after).Export(to, replace);
    }
    public static string[] Captures(string path) { return new PrintRx.SavedCase(path).Captures; }
    public static PrintRx.ComparisonRow[] Run(string left, string before, string right, string after) {
        return PrintRx.CaseComparison.Compare(new PrintRx.SavedCase(left), before, new PrintRx.SavedCase(right), after).Rows;
    }
}
'@
$options = @{}
if ($PSVersionTable.PSEdition -ne 'Core') {
    $options.ReferencedAssemblies = 'System.Core','System.Xml','System.Xml.Linq','System.IO.Compression','System.IO.Compression.FileSystem','System.Runtime.Serialization'
}
if (!('CompareFixture' -as [type])) { Add-Type -TypeDefinition (([IO.File]::ReadAllText($source)) + $testApi) @options }
$dir = Join-Path ([IO.Path]::GetTempPath()) ('printrx-compare-' + [guid]::NewGuid().ToString('N'))
$checks = [Collections.Generic.List[string]]::new()
function Expect($condition, $label) { if (!$condition) { throw $label }; $checks.Add($label) }
function Json($path, $data) { [IO.File]::WriteAllText($path, (ConvertTo-Json $data -Depth 8)) }
try {
    $a = [IO.Directory]::CreateDirectory((Join-Path $dir 'a')).FullName
    $b = [IO.Directory]::CreateDirectory((Join-Path $dir 'b')).FullName
    $baseline = Join-Path $a 'case.json'; $incident = Join-Path $b 'case.json'
    Json $baseline @{ Schema=1; Kind='healthy'; Incident='baseline-A' }
    Json $incident @{ Schema=1; Kind='Incident'; Incident='incident-B' }
    $snapshot = @{ Utc='2026-12-14T12:00:00Z'; Service=@{State='OK'; Rows=@(@{State='Running'; ProcessId=123})}
        Devices=@{State='OK';Rows=@(@{UsbPrintNode=$true;Present=$true})}; Jobs=@{State='OK';Rows=@(@{Count=0})}; Paper=@{State='OK';Rows=@(@{PaperSize='Letter'})}
        Queue=@{State='OK';Rows=@(@{Found=$true; Key='abc'; WorkOffline=$false})} }
    Json (Join-Path $a '001-healthy.json') @{Number=1; Capture='healthy'; Snapshot=$snapshot; PhysicalPage='PrintedCorrectly'}
    Json (Join-Path $b '002-baseline.json') @{Number=2; Capture='baseline'; Snapshot=$snapshot}
    Json (Join-Path $b '003-restart-result.json') @{Result='OK'}
    $snapshot.Paper.Rows[0].PaperSize = '3x5'
    $snapshot.Devices.Rows = @()
    $snapshot.Jobs = @{State='Timeout'; Rows=@()}
    $snapshot.Queue.Rows[0].WorkOffline = $true
    Json (Join-Path $b '1000-after-restart.json') @{Number=1000; Capture='after-restart'; Snapshot=$snapshot; PhysicalPage='WrongPaper'}
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = Join-Path $dir 'export.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($b,$zip)
    $names = [CompareFixture]::Captures($zip)
    Expect (($names -join ',') -eq '002-baseline.json,1000-after-restart.json') 'Order captures numerically and exclude action records'
    $rows = [CompareFixture]::Run($baseline,'001-healthy.json',$zip,$names[-1])
    $paper = $rows | Where-Object Field -eq 'Default paper'
    Expect ($paper.Result -eq 'Changed' -and $paper.Baseline -eq 'Letter' -and $paper.Incident -eq '3x5') 'Paper comparison direction'
    $usb = $rows | Where-Object Field -eq 'USB print nodes (PC)'
    Expect ($usb.Result -eq 'Changed' -and $usb.Baseline -eq '1' -and $usb.Incident -eq '0') 'Distinguish an empty successful USB inventory from missing evidence'
    $jobs = $rows | Where-Object Field -eq 'Queued jobs'
    Expect ($jobs.Baseline -eq '0' -and $jobs.Incident -eq 'Timeout' -and $jobs.Result -eq 'Incomplete') 'Timeout cannot masquerade as zero queued jobs'
    Expect (($rows | Where-Object Field -eq 'Physical page').Result -eq 'Changed') 'Retain physical page outcomes'
    Expect (($rows | Where-Object Field -eq 'Work offline').Baseline -ceq 'false') 'False is a recorded value'
    Expect (($rows | Where-Object Field -eq 'Spooler state').Result -eq 'Same' -and $rows[0].Result -eq 'Changed') 'Changes precede unchanged fields'
    Expect (($rows | Where-Object Field -eq 'Port monitor').Result -eq 'Incomplete') 'Missing historical probes do not imply a match'
    $dest = Join-Path $dir 'comparison.json'
    foreach ($attempt in 1,2) { [CompareFixture]::Export($baseline,'001-healthy.json',$zip,$names[-1],$dest,$true) }
    # Command-line exports pass replace: false. A mistyped --out must never destroy an earlier report.
    $hash = (Get-FileHash $dest).Hash
    $refused = $false
    try { [CompareFixture]::Export($baseline,'001-healthy.json',$zip,$names[-1],$dest,$false) }
    catch { $refused = $_.Exception.GetBaseException().Message -like '*already exists*' }
    Expect ($refused -and (Get-FileHash $dest).Hash -eq $hash -and !(Get-ChildItem $dir -Filter 'comparison.json.*.tmp')) 'Export without replace keeps an existing file and leaves no temporary file'
    $report = Get-Content $dest -Raw | ConvertFrom-Json
    Expect ($report.Baseline.CaseId -eq 'baseline-A' -and $report.PostIncident.Capture -eq $names[-1]) 'Export identifies both comparison selections'
    Expect (([datetimeoffset]$report.Baseline.CapturedUtc) -eq [datetimeoffset]'2026-12-14T12:00:00Z' -and $report.Rows.Count -eq $rows.Count) 'Export contains capture times and all displayed rows'
    Expect (($report.Rows | Where-Object Field -eq 'Queued jobs').Result -eq 'Incomplete') 'Export preserves incomplete measurements'
    foreach ($protected in $baseline,$zip,(Join-Path $a '001-healthy.json')) {
        $hash = (Get-FileHash $protected).Hash
        $blocked = $false
        try { [CompareFixture]::Export($baseline,'001-healthy.json',$zip,$names[-1],$protected,$true) }
        catch { $blocked = $_.Exception.GetBaseException().Message -like '*source evidence*' }
        Expect ($blocked -and (Get-FileHash $protected).Hash -eq $hash) 'Comparison export preserves original inputs'
    }
    $other = [CompareFixture]::Run($baseline,'001-healthy.json',$incident,$names[0])
    Expect (($other | Where-Object Field -eq 'Default paper').Result -eq 'Same') 'Chosen capture controls the comparison'
    $rejected = $false
    try { $null = [CompareFixture]::Run($incident,$names[0],$zip,$names[-1]) } catch { $rejected = $_.Exception.GetBaseException().Message -like '*same case ID*' }
    Expect $rejected 'A ZIP and its source are the same case'
    [IO.File]::WriteAllText((Join-Path $a '001-healthy.json'), '{}')
    $rejected = $false
    try { $null = [CompareFixture]::Run($baseline,'001-healthy.json',$zip,$names[0]) } catch { $rejected = $_.Exception.GetBaseException().Message -like '*incomplete*' }
    Expect $rejected 'Damaged captures do not display a comparison'
} finally { if (Test-Path $dir) { Remove-Item -LiteralPath $dir -Recurse -Force } }
$checks.Count
