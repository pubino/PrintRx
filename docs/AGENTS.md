# Repository map

Printenician provides staff printer recovery and local technician diagnostics for Windows.

- `desktop/` contains the WPF interface, native entry point, capture bridge, and read-only comparison of saved case files.
- `technician/` owns probes, incident files, comparisons and native fallback checks.
- `staff/` owns console launch and policy preflight. `Configure-PrintRepair.ps1` grants access to the fixed restart task.
- `scripts/` builds the portable executable. `tests/` validates console, policy and desktop behavior.

Keep capture and restart prompts in the owning WPF window. Only the explicit technician console action starts an interactive terminal.

Keep the operator grant scoped to the fixed task. Save a fresh capture before an elevated restart. Pass queue names as data and keep private print job details out of case files. Use synthetic values for privacy tests and keep generated kits and cases out of commits.

[Build and validation](development.md) · [Pilot operation](operations.md) · [Diagnostic evidence](diagnostics.md)
