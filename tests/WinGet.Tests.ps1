#requires -version 5.1
# Exercise the release generator with the CI build. Never publish this unsigned fixture.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$generator = Join-Path $root 'scripts/New-WinGetManifest.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ("printrx-winget-" + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $temp
try {
    $exe = Join-Path $temp 'PrintRx.exe'
    Copy-Item (Join-Path $root 'build/PrintRx.exe') $exe
    $version = [Reflection.AssemblyName]::GetAssemblyName($exe).Version.ToString(3)
    $tag = "v$version"
    $hash = (Get-FileHash $exe).Hash
    $line = $hash.ToLowerInvariant() + '  PrintRx.exe'
    $sums = Join-Path $temp 'SHA256SUMS.txt'
    $passed = 0
    # Never point WinGet at a different tag, a different binary or ambiguous checksums.
    foreach ($bad in @(
        @{ Tag = "$tag-preview"; Sums = $line }
        @{ Tag = $tag; Sums = ('0' * 64 + '  PrintRx.exe') }
        @{ Tag = $tag; Sums = @($line,$line) }
    )) {
        Set-Content -LiteralPath $sums -Value $bad.Sums
        try { & $generator -Tag $bad.Tag -ReleaseDirectory $temp; throw 'Accepted invalid input' }
        catch { if ($_.Exception.Message -notmatch '^(Release tag does not match|Expected one matching)') { throw } }
        if (Test-Path (Join-Path $temp 'winget')) { throw 'Invalid manifest written' }
        $passed++
    }
    Set-Content -LiteralPath $sums -Value @($line,"$hash  PrintRx-plugin.zip")
    $path = & $generator -Tag $tag -ReleaseDirectory $temp
    if (@(Get-ChildItem $path -File).Count -ne 3) { throw 'Expected a three-file submission' }
    $passed++
    foreach ($suffix in @('', '.installer', '.locale.en-US')) {
        $lines = Get-Content -LiteralPath (Join-Path $path "pubino.PrintRx$suffix.yaml")
        if ($lines -cnotcontains 'PackageIdentifier: pubino.PrintRx' -or $lines -cnotcontains "PackageVersion: $version") {
            throw "Incorrect metadata in $suffix"
        }
        $passed++
    }
    # WinGet rejects Scope on portable manifests. Select --scope user at install time.
    $installer = Get-Content -LiteralPath (Join-Path $path 'pubino.PrintRx.installer.yaml')
    if ($installer -match '^\s*Scope:' -or $installer -cnotcontains 'InstallerType: portable' -or
        $installer -cnotcontains "  InstallerSha256: $hash" -or
        $installer -cnotcontains "  InstallerUrl: https://github.com/pubino/PrintRx/releases/download/$tag/PrintRx.exe") {
        throw 'Invalid portable download'
    }
    $passed++
    # Keep the MIT notice with the standalone executable and the copy inside the plugin.
    $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($exe))
    $reader = [IO.StreamReader]::new($assembly.GetManifestResourceStream('LICENSE'))
    try {
        if ($reader.ReadToEnd() -cne (Get-Content (Join-Path $root 'LICENSE') -Raw)) { throw 'Missing license notice' }
    } finally { $reader.Dispose() }
    $passed++
    Write-Output "$passed WinGet and license checks passed, 0 skipped."
} finally { Remove-Item -LiteralPath $temp -Recurse -Force }
