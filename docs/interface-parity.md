# GUI and CLI feature parity

Audited against the v0.2.3 QA source. The GUI is the portable Windows app. The CLI consists of the interactive source-kit launchers `staff/Printer Help.cmd` and `Printer Technician.cmd`. The GUI’s **Console** button opens that same technician menu. Rows below describe actions offered directly by each interface.

## Staff

| Task | GUI | Staff CLI |
| --- | --- | --- |
| Inspect the queue in Windows | **Open printers** | Option **1** opens the same Windows settings page. |
| Request a spooler restart | **Restart printing** confirms and checks the result of the IT-configured task. | Option **2** confirms, runs the same task and checks the result. |
| Check printer status before repair | **Diagnostics** shows spooler and print-history state, visible printers, queue flags, job count, driver and port. | Opens Windows settings for manual inspection. Service status is checked during restart verification. |
| Send a test page and record the result | **Send test page** targets the selected printer and prompts for the observed result. | Manual page from a Windows application. The menu cannot send or track a test job. |
| Export a ticket report | **Save report for IT…** writes status, latest test evidence and observed output to JSON. | No report export. |
| Switch roles | The header requests elevation. An elevated technician can preview Staff mode with a simulated restart. | Start the technician launcher separately as administrator. No preview mode. |

## Technicians

| Task | GUI | Technician CLI |
| --- | --- | --- |
| Capture an incident and follow up | **Capture incident** and **Capture again** collect queue or whole-PC evidence, paper expectations, page outcomes and changes from the last capture. | **1 — Diagnose a printer**, then **C**. Both interfaces use the same snapshot and findings code. |
| Capture a known-good baseline | **Capture healthy baseline** records a healthy case. | The first snapshot is called `baseline`, but its case is classified as an incident. There is no healthy-case choice. |
| Record onset or attach a reappearing queue | The onset is saved as unknown. Queue selection is locked after the first capture. Start a new case to select a different queue. | Records wake/docking, during printing or unknown. **S** can attach a reappearing queue to the same case. |
| Restart with evidence | **Restart printing** captures evidence before the restart. Record the page result and choose **Capture again** afterward. | **R** saves a fresh pre-restart capture, records the restart result and prompts for the follow-up capture. |
| Export a case ZIP | **Export case ZIP** lets the operator pick the location and continue the case. | **Z** writes a ZIP beside the case folder and finishes the case. |
| Read or change Print Job History | **Refresh status** reads the setting. **Enable print log** and **Disable print log** persist it on the PC. | Captures record channel availability. No menu action changes the setting. |
| Diagnose a specific test job | Send a page, follow its job ID through the pipeline, see stage-specific guidance and export the trace as JSON. | Captures sample queue and event evidence around a manually printed page. No built-in submission, correlated trace or trace export. |
| Compare two saved cases | **Compare saved cases** accepts local cases, case files or ZIPs. Select the two captures, compare, export JSON or clear the selection. | Follow-up findings compare consecutive captures within the current case. No cross-case comparison or comparison export. |
| Set up or remove delegated restart access | Open **Console** and use its setup or removal menu. | Options **2** and **3** preview and apply the change. The standalone configuration script also supports `-WhatIf`. |

## Launch and fallback

The GUI shows its running version in the header. The interactive menus have no app-version display. Staff GUI operations use Windows APIs directly. Both technician capture paths use Windows PowerShell and prompt for applicable execution-policy decisions. The GUI hosts capture and publisher prompts in the window. The launchers perform policy preflight in the terminal.

For a PC where PowerShell cannot run, the kit also includes `technician/Native Printer Checks.cmd`. It saves repeatable text samples of the spooler, RPC service, USB monitor registration and PrintService Admin log information, and opens Device Manager, Event Viewer or printer settings. This fallback has no dedicated GUI action.

For unattended setup or removal, use `Configure-PrintRepair.ps1`. The packaged executable’s redirected-input worker switches serve the desktop internally. The project exposes no supported headless executable commands for sending a page, exporting a staff report, comparing saved cases or toggling Print Job History.

**Audit basis.** Reviewed the GUI action handlers, case comparison and capture bridge against the staff and technician menus, setup script and native fallback. The Windows validation suite exercises shared capture and restart logic, GUI role restrictions, report exports, print-log toggling and layout. Parity findings reflect the implemented entry points. [GUI handlers](../desktop/Desktop.cs) · [GUI capture bridge](../desktop/Capture.ps1) · [Case comparison](../desktop/ComparisonPanel.cs) · [Staff menu](../staff/PrinterHelp.ps1) · [Technician menu](../technician/Technician.ps1) · [Setup script](../Configure-PrintRepair.ps1) · [Native fallback](../technician/Native%20Printer%20Checks.cmd)
