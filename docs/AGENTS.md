# Repository map

PrintRx provides staff printer recovery and local technician diagnostics for Windows.

- `desktop/` contains the WPF interface, shared console commands, case sessions, capture bridge, and read-only comparison of saved case files.
- `plugin/` contains the ChatGPT Desktop marketplace and printer-help skill. The bundled EXE serves local MCP over stdio with `--mcp`. Keep stdout protocol-only and use redacted queue identifiers in chat.
- `technician/` owns probes, incident files, comparisons and native fallback checks.
- `staff/` owns console launch and policy preflight. `Configure-PrintRepair.ps1` grants access to the fixed restart task.
- `scripts/` builds the portable executable. `tests/` validates console, policy and desktop behavior.

Keep capture and restart prompts in the owning WPF window. Use the shared report, trace, comparison and case implementations for both interfaces. Keep redirected CLI stdout, stderr and exit codes usable from automation.

Keep the operator grant scoped to the fixed task. Save a fresh capture before an elevated restart. Pass queue names as data and keep private print job details out of case files. Use synthetic values for privacy tests and keep generated kits and cases out of commits.

## Invariants

- Elevate only `%ProgramFiles%\PrintRx\PrintRx.exe`, and only when `Program.IsAdminControlled` confirms that SYSTEM, Administrators or TrustedInstaller alone can change the file and every parent folder. Never elevate the running copy, which may be the user-writable `%LOCALAPPDATA%\PrintRx.exe`.
- Trust a signature only when the subject, the Microsoft ID Verified CS issuer and the identity-validation EKU OID `1.3.6.1.4.1.311.97.762448564.463778373.833833179.27142189` all match. `CaptureHost.txt` and `scripts/Test-ReleaseSignature.ps1` share this check. If the Trusted Signing identity validation is renewed, update the OID in both files.
- The desktop updater embeds `scripts/Test-ReleaseSignature.ps1` directly. Verify both the unsigned refusal and signed acceptance when changing publisher checks. Never prune earlier publisher approvals or delete kits without a protected process marker, confirmed inactivity and known contents.
- Do not edit the signed runtime scripts listed in `.gitattributes` without re-signing them. `CaptureHost.txt` and the files in `scripts/` are not signed.
- Answer every MCP request before the host's tool timeout. A tool call shares one deadline (`PRINTRX_MCP_TIMEOUT_SECONDS`) with any prompt it opens, and the reader keeps answering pings and cancellation while a call runs.
- Command-line and console exports never replace an existing file. GUI save dialogs ask first and may replace.

## Frozen legacy identifiers

The project was renamed from PrintDr. These names stay because deployed PCs, saved cases and delegated grants already use them. Changing one breaks upgrades in place.

| Identifier | Used by |
| --- | --- |
| Scheduled task `\PrintDr-RestartSpooler` | Delegated staff restart created by `Configure-PrintRepair.ps1` |
| `%LOCALAPPDATA%\PrintDr\Incidents` | Saved case folders |
| System profile `AppData\Local\Printenician\DriverTrials` | Driver trial recovery state |
| `PRINTDR_*` environment variables | Values passed between the EXE and the signed scripts |
| `PrintDr.ManualPilot.v1` | Schema of saved case files |

[Build and validation](development.md) · [Pilot operation](operations.md) · [Diagnostic evidence](diagnostics.md)
