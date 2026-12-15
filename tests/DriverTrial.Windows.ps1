#requires -version 5.1
#requires -RunAsAdministrator
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Original,
    [Parameter(Mandatory)][string]$Alternative,
    [Parameter(Mandatory)][string]$Port
)
# Opt-in hardware-independent integration test. Use two installed drivers and a test port on an isolated Windows PC.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$exe = Join-Path $root 'build\Printenician.exe'
$assembly = [Reflection.Assembly]::LoadFrom($exe)
$static = [Reflection.BindingFlags]'Static, NonPublic'
$instance = [Reflection.BindingFlags]'Instance, NonPublic'
$type = $assembly.GetType('Printenician.DriverTrial')
$name = 'Printenician QA ' + [guid]::NewGuid().ToString('N')
$kit = $assembly.GetType('Printenician.Kit').GetMethod('Extract',$static).Invoke($null,@())
$created = $false
$store = [Security.Cryptography.X509Certificates.X509Store]::new('TrustedPublisher','CurrentUser')
$removeTrust = $false
$count = 0
function Check($value,$label) { if (!$value) { throw $label }; $script:count++ }
function Read-Trial { $type.GetMethod('Read',$static).Invoke($null,@($kit.PSObject.BaseObject,$name,$consent)) }
function Change-Trial($state,$target) { $null = $type.GetMethod('Change',$instance).Invoke($state,@($kit.PSObject.BaseObject,$target,$consent)) }
function Property($state,$key) { $type.GetProperty($key,$instance).GetValue($state) }
try {
    $sig = Get-AuthenticodeSignature -LiteralPath (Join-Path $kit 'technician\DriverTrial.ps1')
    Check ($sig.Status -eq 'Valid' -and $sig.TimeStamperCertificate -and $sig.SignerCertificate.GetNameInfo('SimpleName',$false) -ceq 'Princeton University') 'Verify the embedded worker before approving test-only publisher trust'
    $store.Open('ReadWrite')
    $removeTrust = !$store.Certificates.Contains($sig.SignerCertificate)
    $consent = [Func[string,bool]]{param($q) $q -in 'policy AllSigned','policy RemoteSigned',('publisher '+$sig.SignerCertificate.Thumbprint)}
    Add-Printer -Name $name -DriverName $Original -PortName $Port
    $created = $true
    $before = Get-PrintConfiguration -PrinterName $name
    $a = Read-Trial
    Check ((Property $a Current) -eq $Original -and (Property $a Candidates) -contains $Alternative) 'Packaged driver picker matches the disposable local queue'
    Change-Trial $a $Alternative
    $b = Read-Trial
    Check ((Get-Printer -Name $name).DriverName -eq $Alternative -and (Property $b Original) -eq $Original -and (Property $b Active)) 'A fresh read discovers B and its persisted rollback after the switch'
    Change-Trial $b ''
    $restored = Get-Printer -Name $name
    Check ($restored.DriverName -eq $Original -and $restored.PortName -eq $Port -and !(Property (Read-Trial) Active)) 'Restore A on the same queue and port'
    $after = Get-PrintConfiguration -PrinterObject $restored
    Check ($after.PaperSize -eq $before.PaperSize -and $after.DuplexingMode -eq $before.DuplexingMode -and $after.Color -eq $before.Color) 'Round trip retains observed paper, duplex and color defaults'
} finally {
    try {
        if ($created) {
            try {
                $pending = Read-Trial
                if (Property $pending Active) { Change-Trial $pending '' }
            } finally { Remove-Printer -Name $name }
        }
    } finally {
        if ($removeTrust -and $store.Certificates.Contains($sig.SignerCertificate)) { $store.Remove($sig.SignerCertificate) }
        $store.Close()
        Remove-Item -LiteralPath $kit -Recurse -Force
    }
}
if (!$count) { throw 'No driver integration checks ran' }
"$count live Windows driver checks passed, 0 skipped."
