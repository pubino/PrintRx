# Repository map

PrintRx provides staff printer recovery and local technician diagnostics for Windows.

- `desktop/` contains the WPF interface, shared console commands, case sessions, capture bridge, and read-only comparison of saved case files.
- `plugin/` contains the ChatGPT Desktop marketplace and printer-help skill. The bundled EXE serves local MCP over stdio with `--mcp`. Keep stdout protocol-only and use redacted queue identifiers in chat.
- `technician/` owns probes, incident files, comparisons and native fallback checks.
- `staff/` owns console launch and policy preflight. `Configure-PrintRepair.ps1` grants access to the fixed restart task.
- `scripts/` builds the portable executable. `tests/` validates console, policy and desktop behavior.

Keep capture and restart prompts in the owning WPF window. Use the shared report, trace, comparison and case implementations for both interfaces. Keep redirected CLI stdout, stderr and exit codes usable from automation.

Keep the operator grant scoped to the fixed task. Save a fresh capture before an elevated restart. Pass queue names as data and keep private print job details out of case files. Use synthetic values for privacy tests and keep generated kits and cases out of commits.

[Build and validation](development.md) · [Pilot operation](operations.md) · [Diagnostic evidence](diagnostics.md)
