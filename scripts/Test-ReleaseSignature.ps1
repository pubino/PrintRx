#requires -version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $Executable,
    [switch] $EmbeddedOnly
)
$ErrorActionPreference = 'Stop'

function Assert-SignedByPublisher($Path) {
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ($sig.Status -ne 'Valid' -or $sig.SignatureType -ne 'Authenticode') {
        throw "Invalid Authenticode signature for $Path ($($sig.Status)): $($sig.StatusMessage)"
    }
    if ($sig.SignerCertificate.GetNameInfo('SimpleName', $false) -cne 'Princeton University') {
        throw "Unexpected publisher for $Path"
    }
    if (!$sig.TimeStamperCertificate) { throw "Missing timestamp on $Path" }
}

$exe = (Resolve-Path -LiteralPath $Executable).ProviderPath
if (!$EmbeddedOnly) { Assert-SignedByPublisher $exe }
$assembly = [Reflection.Assembly]::ReflectionOnlyLoadFrom($exe)
$expected = @('kit/Configure-PrintRepair.ps1','kit/desktop/Capture.ps1','kit/staff/PrinterHelp.ps1',
    'kit/technician/Probe.ps1','kit/technician/Technician.ps1')
if ($assembly.GetName().Version -ge [version]'0.2.5.0') { $expected += 'kit/technician/DriverTrial.ps1' }
$actual = @($assembly.GetManifestResourceNames() | Where-Object { $_ -like '*.ps1' })
if (Compare-Object $expected $actual -CaseSensitive) { throw 'Unexpected embedded PowerShell file set' }

$temp = Join-Path ([IO.Path]::GetTempPath()) ('printenician-signature-' + [guid]::NewGuid())
$null = [IO.Directory]::CreateDirectory($temp)
try {
    foreach ($name in $expected) {
        $path = Join-Path $temp ([IO.Path]::GetFileName($name))
        $source = $assembly.GetManifestResourceStream($name)
        try {
            $file = [IO.File]::Create($path)
            try { $source.CopyTo($file) } finally { $file.Dispose() }
        } finally { $source.Dispose() }
        Assert-SignedByPublisher $path
    }
} finally { Remove-Item -LiteralPath $temp -Recurse -Force }
$count = $expected.Count
if (!$EmbeddedOnly) { $count++ }
Write-Output "$count timestamped Princeton University signatures verified by Windows."
