# Use the GUI or console

These workflows are available in the **PrintRx v0.5.2 release**. Open the EXE for the GUI. For the interactive console, run this in Windows PowerShell from the folder containing the EXE. Enter exits the menu.

```powershell
Start-Process .\PrintRx.exe -ArgumentList '--console staff' -NoNewWindow -Wait
```

The desktop **Updates** tab is available to both roles. The console and plugin never initiate automatic checks or downloads.

Technicians can open **Advanced → Console** in the GUI or [start the portable console as administrator](operations.md#open-a-portable-copy-as-a-technician). **M** switches roles. Requesting elevation from an existing Staff session requires an IT-controlled installation in Program Files. In elevated Staff preview, test pages print normally and restart requests are simulated.

| Task | GUI | Interactive console |
| --- | --- | --- |
| Inspect spooler, log, printers and queued jobs | Diagnostics → Refresh status | **S** |
| Send one test page and record what came out | Select printer → Send test page → choose observed output | **T**, select printer number, then record output |
| Retrieve your Windows SID for IT | Staff → Diagnostics → Copy my SID | **U** in a normal staff session |
| Export a status report, including the last test in this session | Staff → Save report for IT | **E** |
| Open Windows printer settings or request a restart | Open printers or Restart printing | **P** or **R** |
| Capture a baseline or investigate a failure | Select printer, expected paper and onset, then Capture healthy baseline or Capture incident | **C**, select printer, paper and case type. Incidents require an onset or Unknown |
| Follow a case, including after a restart | Capture again, Attach reappearing printer, Restart printing or Export case ZIP | Inside the case use **C**, **S**, **R** or **Z**. Enter finishes the case. |
| Install an additional local driver | Technician → Drivers → Install driver… | **I** opens the Windows Add Printer Driver Wizard |
| Test a different installed driver on the same queue and restore A | Technician → Drivers | **A** to inspect, switch or restore. Use **T** for each test page. |
| Trace a test job and save stage-specific findings | Diagnostics or Drivers → Send test page → Job timeline | Technician → **T**, record output and enter a trace JSON path |
| Compare two cases, export or clear | Compare cases → select captures → Compare captures, Export comparison or Clear comparison | **B**, select two cases and captures, then **X** to export or **K** to clear |
| Enable or disable future print history | Diagnostics → Enable print log or Disable print log | **L** |
| Preview and apply staff restart access | Advanced → Set up staff restart or Remove staff restart | **2** or **3** |
| Collect checks when scripts are restricted | Advanced → Save native checks, Device Manager or Event Viewer | **N**, **D** or **V** |

A technician restart saves a fresh capture before interrupting printing. Check for waiting pages, record the outcome and capture again. Start a whole-PC case if the queue is missing. When it reappears, attach it to continue under the same case ID. Export the ZIP at any point after the first capture.

## Run a single command

Use the following Windows PowerShell commands with PrintRx.exe. The pipeline waits for this Windows GUI executable and displays its console output. Check `$LASTEXITCODE` immediately afterward. Zero means the operation completed. A test returns **3** for an observed failure, blockage or timeout. Other errors return **1**. Physical delivery requires an operator’s observation.

```powershell
.\PrintRx.exe --cli version | Out-Host
.\PrintRx.exe --cli status --out .\status.json | Out-Host
.\PrintRx.exe --cli test-page --printer 'Microsoft Print to PDF' --pdf .\page.pdf --out .\test.json | Out-Host
```

To retrieve your own Windows SID, run `.\PrintRx.exe --cli sid | Out-Host` in a non-elevated staff session. Share it only with the technician handling your access request.

Use the printer name shown by **status**. For a physical printer, omit `--pdf`. Use new filenames for every output. The command line and console refuse to replace an existing file and return **1**. JSON reports use queue identifiers and omit document names. Unattended tests leave the physical result unchecked. To record observed output, use the interactive test workflow.

Run the following as a technician. `--trace` exports the same job trace as the GUI. `captures` lists valid capture names. Each case input can be a directory, its `case.json`, or an exported ZIP. Omitting a capture name selects the latest capture on that side.

```powershell
.\PrintRx.exe --cli test-page --printer 'Front Desk' --trace .\trace.json | Out-Host
.\PrintRx.exe --cli captures .\working.zip | Out-Host
.\PrintRx.exe --cli compare --baseline .\working.zip --before 001-healthy.json --incident .\incident.zip --out .\comparison.json | Out-Host
.\PrintRx.exe --cli log status | Out-Host
.\PrintRx.exe --cli log enabled | Out-Host
.\PrintRx.exe --cli log disabled | Out-Host
```

Use `--after` to specify the incident capture. Reading log status works as staff. Changing it persists on the PC. For unattended setup and removal, use the signed configuration script. [Pilot setup](operations.md)
