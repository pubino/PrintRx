# PrintRx

Diagnose an offline or stalled Windows USB printer while the fault is still present. Staff can see when printer status last refreshed, save a report for IT and request an IT-authorized restart. PrintRx then compares the spooler and waiting jobs before and after the restart. Technicians can capture a working baseline, investigate a fault, and export the evidence for a ticket.

## Download and run

In a regular **Windows PowerShell** window, paste this one line. It saves the portable app in your profile and opens the staff view.

```powershell
$p = Join-Path $env:LOCALAPPDATA 'PrintRx.exe'; Invoke-WebRequest -UseBasicParsing -ErrorAction Stop -Uri 'https://github.com/pubino/PrintRx/releases/latest/download/PrintRx.exe' -OutFile $p; Start-Process -FilePath $p
```

Next time, open `%LOCALAPPDATA%\PrintRx.exe`. On first launch, choose whether to check for updates automatically. In **Updates**, change this choice, enable automatic downloads or select **Check now**. Downloads are off by default. Save your work and select **Update and restart** to install. [Managed updates and rollback](docs/operations.md#updates)

You can also download the executable and SHA-256 checksum from the [release page](https://github.com/pubino/PrintRx/releases/latest).

Use Windows 10 or 11 with .NET Framework 4.8 or later. Technician diagnostics also use the built-in Windows PowerShell 5.1. The executable and its six runtime scripts carry timestamped **Princeton University** signatures. To verify the download, open **Properties → Digital Signatures**, select Princeton University, and check **Details** for a valid signature.

### Install with WinGet

The public catalog listing is pending. Until `winget show --id pubino.PrintRx --exact --source winget` finds PrintRx, use the direct download above. Once listed, run this in a regular terminal on a PC where IT permits WinGet.

```powershell
winget install --id pubino.PrintRx --exact --source winget --scope user
```

Open a new terminal and run `printrx`. For this copy, use [WinGet for updates and removal](docs/operations.md#winget). Restart permission still requires IT setup.

### Open Technician mode

For a portable copy, verify **Properties → Digital Signatures → Princeton University → Details** and confirm Windows reports a valid signature. Right-click **PrintRx.exe → Run as administrator**, or run the following in PowerShell from the folder containing that verified file.

```powershell
Start-Process -FilePath .\PrintRx.exe -Verb RunAs
```

Approve the Windows prompt with administrator credentials. Check the publisher before approving. If the publisher is missing or unexpected, cancel. [Find a WinGet copy or launch the elevated console](docs/operations.md#open-a-portable-copy-as-a-technician).

The **Staff** button inside PrintRx requests elevation only through an IT-controlled copy at `C:\Program Files\PrintRx\PrintRx.exe`. A portable installation alone does not enable that switch.

## ChatGPT Desktop plugin

Download **PrintRx-plugin.zip** from the same release to check printer status, save a local report for IT, send a test page, request a delegated restart, prepare a technician capture, or compare saved cases from a local Windows chat. [Install the plugin and try example requests](docs/desktop-plugin.md)

## When a printer stops printing

**Staff**

1. While the printer is stalled, open PrintRx normally. **Print system** shows the Print Spooler state and whether Windows is recording print-job history.
2. PrintRx finds your printers automatically. Choose the affected printer if more than one is listed. To test it, select **Send test page** and record whether it printed correctly.
3. Select **Save report for IT…** and attach the JSON file to your ticket. It includes the latest test and your answer. Include the printer model, which application you used and whether a page came out. You can save a report even when the queue cannot be read.

Select **Open printers** to inspect the queue in Windows. If it remains stalled, choose **Restart printing** and confirm when other printing on the PC can pause. Check the printer for waiting pages before sending another. If restart is unavailable, select **Copy my SID** in **Diagnostics** and paste it into your IT ticket. IT can use this Windows account identifier to [grant restart access](docs/operations.md#enable-the-staff-restart-button) on this PC.

**IT** [Open Technician mode](#open-technician-mode). Choose the printer above the tabs. For a healthy baseline, leave **Fault first noticed** at **None**. For an incident, choose an onset or explicitly select **Unknown**.

| Goal | What to do |
| --- | --- |
| Compare installed drivers on the same queue | On **Drivers**, choose **Read drivers**. Save a test trace with A, switch to a compatible B, repeat the test, then **Restore A and defaults…**. [Driver trial steps](docs/operations.md#test-two-installed-drivers) |
| Record a working baseline | Choose **Capture healthy baseline**. Print one page from the staff member’s usual app. Select the physical result, choose **Capture again**, then **Export case ZIP**. |
| Diagnose an incident | Choose **Capture incident** before reconnecting, rebooting, or removing the printer. If the queue is missing, select **Whole PC / missing printer**. When it returns, select **Attach reappearing printer…** in the same case. |
| Trace a test page as a technician | On **Diagnostics** or **Drivers**, choose **Send test page**. Read the finding and suggested checks, expand **Job timeline** for stage evidence, record **Observed output**, and choose **Save job trace…** for the ticket. |
| Record future print events | In **Technician → Diagnostics**, select **Enable print log** before reproducing the issue. Windows keeps recording across restarts. Select **Disable print log** to stop recording and retain existing events. |
| Test a spooler restart | Choose **Restart printing**. Approve any policy or publisher prompts in the app. Technician mode saves fresh evidence before requesting the restart. Check the printed page, select its result, and choose **Capture again** to compare. |
| Compare two cases | Open **Compare cases**. Select the baseline and post-incident cases, choose one numbered capture from each, then select **Compare captures**. Use **Browse** for a ZIP or **case.json**. **Export comparison…** saves the displayed results as JSON. **Clear comparison** resets both selections. |

In **Diagnostics**, **Refresh status** updates the spooler state and shows whether Windows is recording print-job history. Select **Technician** to preview the staff workflow. Restart requests are simulated in preview. Launch normally as the staff member to test actual delegated access.

Cases stay under `%LOCALAPPDATA%\PrintDr\Incidents` for the account running diagnostics. Comparison reads the saved evidence and leaves both cases intact.

- [Advanced technician controls for staff restart access and native diagnostics](docs/operations.md#advanced)
- [Set up staff restart access, handle policy prompts, or remove the pilot](docs/operations.md)
- [Interpret findings and select the next test](docs/diagnostics.md)
- [Run the interactive console or automate status reports, test pages, log changes and comparisons](docs/interface-parity.md)
- [Build and test from source](docs/development.md)

## License

[MIT](LICENSE) © 2026 The Trustees of Princeton University.
