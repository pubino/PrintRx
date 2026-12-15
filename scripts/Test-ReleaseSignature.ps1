#requires -version 5.1
# Verify the release executable and its embedded runtime scripts, or one file with -File.
[CmdletBinding(DefaultParameterSetName = 'Executable')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Executable')][string] $Executable,
    [Parameter(ParameterSetName = 'Executable')][switch] $EmbeddedOnly,
    [Parameter(Mandatory, ParameterSetName = 'File')][string] $File
)
$ErrorActionPreference = 'Stop'
# Microsoft Trusted Signing adds this usage for the verified Princeton University identity.
# It stays the same when the short-lived signing certificate rotates.
$identity = '1.3.6.1.4.1.311.97.762448564.463778373.833833179.27142189'

function Assert-SignedByPublisher($Path) {
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ($sig.Status -ne 'Valid' -or $sig.SignatureType -ne 'Authenticode') {
        throw "Invalid Authenticode signature for $Path ($($sig.Status)): $($sig.StatusMessage)"
    }
    $signer = $sig.SignerCertificate
    $usages = @($signer.Extensions | Where-Object { $_ -is [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension] } |
        ForEach-Object { $_.EnhancedKeyUsages } | ForEach-Object { $_.Value })
    if ($signer.GetNameInfo('SimpleName', $false) -cne 'Princeton University' -or $usages -notcontains $identity -or
        $signer.Issuer -cnotmatch '(^|, )CN=Microsoft ID Verified CS (AOC|EOC) CA \d{2}(,|$)') {
        throw "Unexpected publisher for $Path"
    }
    if (!$sig.TimeStamperCertificate) { throw "Missing timestamp on $Path" }
}

if ($PSCmdlet.ParameterSetName -eq 'File') {
    Assert-SignedByPublisher (Resolve-Path -LiteralPath $File).ProviderPath
    Write-Output "Verified the Princeton University Trusted Signing identity on $File."
    return
}
$exe = (Resolve-Path -LiteralPath $Executable).ProviderPath
if (!$EmbeddedOnly) { Assert-SignedByPublisher $exe }
$assembly = [Reflection.Assembly]::ReflectionOnlyLoadFrom($exe)
$expected = @('kit/Configure-PrintRepair.ps1','kit/desktop/Capture.ps1','kit/staff/PrinterHelp.ps1',
    'kit/technician/Probe.ps1','kit/technician/Technician.ps1')
if ($assembly.GetName().Version -ge [version]'0.2.5.0') { $expected += 'kit/technician/DriverTrial.ps1' }
$actual = @($assembly.GetManifestResourceNames() | Where-Object { $_ -like '*.ps1' })
if (Compare-Object $expected $actual -CaseSensitive) { throw 'Unexpected embedded PowerShell file set' }

$temp = Join-Path ([IO.Path]::GetTempPath()) ('printrx-signature-' + [guid]::NewGuid())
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
} finally {
    # Antivirus can hold a freshly written script briefly. A leftover temp copy must not hide
    # the verification result, so retry and then only warn.
    foreach ($attempt in 1..10) {
        try { Remove-Item -LiteralPath $temp -Recurse -Force; break }
        catch { if ($attempt -eq 10) { Write-Warning "Could not remove $temp`: $($_.Exception.Message)" } else { Start-Sleep -Milliseconds 500 } }
    }
}
$count = $expected.Count
if (!$EmbeddedOnly) { $count++ }
Write-Output "$count timestamped Princeton University signatures verified by Windows."
