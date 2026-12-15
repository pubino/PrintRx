#requires -version 5.1
param([string] $Executable = (Join-Path (Split-Path $PSScriptRoot) 'build/PrintRx.exe'),
      [string] $Output = (Join-Path (Split-Path $PSScriptRoot) 'build/PrintRx-plugin.zip'))
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression,System.IO.Compression.FileSystem
$exe = (Resolve-Path -LiteralPath $Executable).ProviderPath
$root = (Resolve-Path (Join-Path (Split-Path $PSScriptRoot) 'plugin')).ProviderPath
$version = (Get-Content -Raw -LiteralPath (Join-Path $root 'plugins/printrx/plugin.json') | ConvertFrom-Json).version
if ([Reflection.AssemblyName]::GetAssemblyName($exe).Version.ToString(3) -ne $version) { throw 'Plugin version differs from executable' }
$dest = [IO.Path]::GetFullPath($Output)
$temp = "$dest.$([guid]::NewGuid()).tmp"
try {
    $zip = [IO.Compression.ZipFile]::Open($temp, 'Create')
    try {
        foreach ($file in Get-ChildItem -LiteralPath $root -Recurse -File -Force) {
            $relative = $file.FullName.Substring($root.Length + 1).Replace('\','/')
            $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,$file.FullName,$relative)
        }
        $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,$exe,'plugins/printrx/PrintRx.exe')
    } finally { $zip.Dispose() }
    if ([IO.File]::Exists($dest)) { [IO.File]::Replace($temp,$dest,[Management.Automation.Language.NullString]::Value) }
    else { [IO.File]::Move($temp,$dest) }
} finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
