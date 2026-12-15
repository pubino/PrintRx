#requires -version 5.1
# Run after release verification. Derive the metadata from the exact signed download.
param(
    [Parameter(Mandatory)][string] $Tag,
    [string] $ReleaseDirectory = (Join-Path (Split-Path $PSScriptRoot) 'build')
)
$ErrorActionPreference = 'Stop'
$exe = (Resolve-Path -LiteralPath (Join-Path $ReleaseDirectory 'PrintRx.exe')).ProviderPath
$version = [Reflection.AssemblyName]::GetAssemblyName($exe).Version.ToString(3)
if ($Tag -cne "v$version") { throw 'Release tag does not match PrintRx.exe' }
$hash = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
$lines = @(Get-Content -LiteralPath (Join-Path $ReleaseDirectory 'SHA256SUMS.txt') |
    Where-Object { $_ -cmatch '  PrintRx\.exe$' })
if ($lines.Count -ne 1 -or $lines[0] -ne "$hash  PrintRx.exe") { throw 'Expected one matching PrintRx.exe checksum' }

$id = 'pubino.PrintRx'
$repo = 'https://github.com/pubino/PrintRx'
$schema = '1.28.0'
$folder = Join-Path $ReleaseDirectory "winget/manifests/p/pubino/PrintRx/$version"
$null = New-Item -ItemType Directory -Path $folder -Force
function Write-Manifest([string] $Type, [string] $Suffix, [string] $Fields) {
    $content = @"
# yaml-language-server: `$schema=https://aka.ms/winget-manifest.$Type.$schema.schema.json

PackageIdentifier: $id
PackageVersion: $version
$Fields
ManifestType: $Type
ManifestVersion: $schema
"@
    Set-Content -LiteralPath (Join-Path $folder "$id$Suffix.yaml") -Value $content -Encoding ascii
}

Write-Manifest version '' 'DefaultLocale: en-US'
Write-Manifest defaultLocale '.locale.en-US' @"
PackageLocale: en-US
Publisher: Princeton University
PublisherUrl: https://github.com/pubino
PublisherSupportUrl: $repo/issues
PackageName: PrintRx
PackageUrl: $repo
License: MIT
LicenseUrl: $repo/blob/main/LICENSE
Copyright: Copyright (c) 2026 The Trustees of Princeton University
ShortDescription: Diagnose Windows printer problems, send test pages and export reports for IT.
Moniker: printrx
Tags:
- diagnostics
- printer
- printing
ReleaseNotesUrl: $repo/releases/tag/$Tag
"@
Write-Manifest installer '.installer' @"
InstallerType: portable
Commands:
- printrx
Installers:
- Architecture: neutral
  InstallerUrl: $repo/releases/download/$Tag/PrintRx.exe
  InstallerSha256: $hash
"@
Write-Output $folder
