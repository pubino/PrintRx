# Build and verify

On 64-bit Windows, use Windows PowerShell 5.1, .NET Framework 4.8, and its included C# compiler. The build prefers the 4.8 targeting pack when installed and otherwise uses the framework’s WPF assemblies. The Windows Server 2022 CI image supplies these. From the repository root, run:

```powershell
.\scripts\Build.ps1
.\tests\Check.ps1
.\tests\Console.Tests.ps1
python tests/Mcp.Tests.py
.\tests\Desktop.Tests.ps1 -TestApprovedPublisher -TestImpostorPublisher -TestPrinterConnection
```

Run `make lint` before a pull request. It runs PSScriptAnalyzer 1.25.0 with `PSScriptAnalyzerSettings.psd1` and Ruff from `requirements/lint.txt`. Install Ruff with `pip install --require-hashes -r requirements/lint.txt`.

The desktop switches change the test machine. `-TestImpostorPublisher` adds two self-signed look-alike certificates to the machine root and publisher stores and removes them afterward. `-TestPrinterConnection` shares a temporary queue and connects to it through the computer name. It skips when Windows refuses loopback connections. The desktop suite always runs a synthetic UNC connection through the worker mapping, serialization, picker, test-page destination and redacted report. It also checks saved driver warnings without changing a printer. `-TestApprovedPublisher` adds and later removes expired certificate fixtures. Set `PRINTRX_TEST_CONTINUE=1` to report every failed check instead of stopping at the first one. CI uses this setting. Each suite prints its passed and skipped counts.

Run the console and desktop suites in an elevated STA Windows PowerShell session. The console suite launches the compiled executable with redirected streams and checks exit codes, role restrictions and exported evidence. It renders staff and technician windows, checks accessible controls and embedded resources, and exercises the windowless capture worker under Restricted and AllSigned policies. It verifies cancellation before data collection and saves a read-only baseline in a temporary case. On the test PC it enables and disables the PrintService Operational channel and restores the original setting. The desktop suite also compares two synthetic local cases through the WPF panel. The portable suite checks folder and ZIP comparisons, incomplete evidence and capture selection. It includes a 20-second hung-provider test. On macOS or Linux with PowerShell 7, use `make check`. The transport test starts its own worker by looking up `pwsh` on PATH. If the UTF-8 queue test fails before the worker starts, check that `(Get-Command pwsh -CommandType Application).Source` in PowerShell returns exactly one executable. Setting `PWSH` for Make alone does not select the child process.

On an isolated Windows PC with two installed drivers, run the packaged driver round-trip test after building. Supply names from `Get-PrinterDriver` and an existing local port from `Get-PrinterPort`:

```powershell
.\tests\DriverTrial.Windows.ps1 -Original 'Microsoft Print To PDF' -Alternative 'Microsoft Virtual Print Class Driver' -Port 'PORTPROMPT:'
```

For a zero-write preview of the worker entry point, run `.\technician\DriverTrial.ps1 -Action switch --dry-run`. The live test creates and removes its own queue. It checks driver B, recovery from a fresh read, the original driver and port, and the restored paper, duplex and color defaults.

On a fresh Windows test account, include `-TestApprovedPublisher` so the capture worker can run under AllSigned. The publisher test temporarily approves the validated signing certificates for the test user and removes its grants on exit. Use an isolated Windows test account.

The plugin host resolves a bundled executable from a contained relative command such as `./PrintRx.exe`. To smoke-test discovery, install the extracted marketplace in a Windows local host and call **printer_status**.

The build also creates `build/PrintRx-plugin.zip`. The plugin tests use Python 3.9+ with its standard library and launch the MCP command from a fresh extraction.

To repeat the first-launch prompt in a disposable Windows profile, close PrintRx and remove only the `UpdatePreferences` value under `HKCU\Software\PrintRx`. This DWORD uses bit 0 for launch checks and bit 1 for downloads. The desktop suite uses a separate temporary key. Managed PCs with `PRINTRX_UPDATES=0` skip the prompt.

The executable and validation screenshots are written to `build/`. Run `build\PrintRx.exe` normally for staff mode or as administrator for technician mode. No package restore, credentials, or database are required. Production signing certificates, if used, belong to the releasing organization.

## Publish a signed release

1. On a trusted release workstation, sign the runtime scripts identified in `.gitattributes` with the approved Azure Artifact Signing Public Trust profile. Use SHA-256 and an RFC 3161 timestamp. Preserve exact bytes when committing the scripts. Build and test the release commit on Windows.
2. Download `PrintRx.exe` from the successful **Windows-desktop** artifact for the merge commit. Check its build provenance with `gh attestation verify PrintRx.exe --repo pubino/PrintRx` before you sign it. Sign and timestamp that file with the same publisher. Run `scripts/Package-Plugin.ps1` using the signed executable, then generate `SHA256SUMS.txt` for both the EXE and plugin ZIP.
3. Upload both files and their checksums to a draft release targeting the merge commit. Run **Verify signed release** on the release commit with the tag and **draft** selected. Publish after Windows verifies the executable and embedded signatures, checksum, version and GUI launch. The published-release workflow repeats verification against the public download.

Jsign 7.6 supports the runtime scripts and executable. Get a short-lived Azure CLI token for `https://codesigning.azure.net` on the release workstation. Supply it to Jsign through `--storepass env:PRINTRX_SIGNING_TOKEN`, with `--storetype TRUSTEDSIGNING`, the regional endpoint as `--keystore`, and `account/profile` as `--alias`. Keep the token out of source control, command arguments and CI. Each signature carries the identity-validation OID listed in [AGENTS.md](AGENTS.md). If the identity validation is renewed, update that OID in `desktop/CaptureHost.txt` and `scripts/Test-ReleaseSignature.ps1` before the release. [Jsign reference](https://ebourg.github.io/jsign/) · [Microsoft signing integrations](https://learn.microsoft.com/en-us/azure/artifact-signing/how-to-signing-integrations)

## Prepare a WinGet submission

For a verified public release starting with v0.5.2, **Verify signed release** uploads a **WinGet-manifests** artifact. It uses the desktop executable from the versioned GitHub download. Draft and prerelease events skip packaging. To regenerate the artifact for a public release, run the workflow on main with its tag and **draft** unchecked. Use a checkout matching the released plugin metadata and tests.

1. Extract **WinGet-manifests** into a clean checkout of your fork of [microsoft/winget-pkgs](https://github.com/microsoft/winget-pkgs). The artifact contains the submission path under `manifests/p/pubino/PrintRx/`.
2. Run `winget validate --manifest .\manifests\p\pubino\PrintRx\0.5.2` on Windows with WinGet 1.28 or newer. Substitute the release version. Keep scope off the portable manifest and use `--scope user` at install time.
3. On an isolated PC with local manifest installs enabled, run `winget install --manifest .\manifests\p\pubino\PrintRx\0.5.2 --scope user` as a standard user. Open a new terminal, verify `printrx --cli version` and uninstall the test copy. If the test account reports `LocalManifestFiles` disabled in `winget settings export`, local installation is blocked even if another account enabled it. Catalog installs do not require this setting.
4. Check for an existing submission and open a pull request with only the three YAML files for that version. Follow the [Microsoft checklist](https://github.com/microsoft/winget-pkgs/blob/master/doc/FirstContribution.md) and monitor validation. Publication in the catalog requires Microsoft review. The workflow has no external write credentials.

For local generation, first verify the release signatures and checksums above. Put the signed PrintRx.exe and SHA256SUMS.txt in `build/` and run `.\scripts\New-WinGetManifest.ps1 -Tag v0.5.2`. Find the same tree under `build/winget/`. Run `.\tests\WinGet.Tests.ps1` after a new Windows build to check the generator and embedded MIT notice.
