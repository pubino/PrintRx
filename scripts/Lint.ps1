#requires -version 5.1
# Analyze every tracked PowerShell file with the pinned PSScriptAnalyzer release.
$ErrorActionPreference = 'Stop'
$version = '1.25.0'
$root = Split-Path $PSScriptRoot
try { Import-Module PSScriptAnalyzer -RequiredVersion $version -ErrorAction Stop }
catch { throw "Install PSScriptAnalyzer $version first: Install-Module PSScriptAnalyzer -RequiredVersion $version -Scope CurrentUser" }
$files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.ps1' |
    Where-Object { $_.FullName.Substring($root.Length) -notmatch '^[\\/](build|\.git)[\\/]' })
if (!$files.Count) { throw 'No PowerShell files were found to analyze.' }
$settings = Join-Path $root 'PSScriptAnalyzerSettings.psd1'
$findings = @($files | ForEach-Object { Invoke-ScriptAnalyzer -Path $_.FullName -Settings $settings })
$findings | Format-Table -AutoSize ScriptName, Line, Severity, RuleName, Message | Out-String -Width 220 | Write-Output
if ($findings.Count) { throw "$($findings.Count) PSScriptAnalyzer findings in $($files.Count) files." }
Write-Output "PSScriptAnalyzer $version found no issues in $($files.Count) files."
