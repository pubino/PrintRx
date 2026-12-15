#requires -version 5.1
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'Build.cmd')
if ($LASTEXITCODE -ne 0) { throw "Desktop compile failed ($LASTEXITCODE)" }
& (Join-Path $PSScriptRoot 'Package-Plugin.ps1')
