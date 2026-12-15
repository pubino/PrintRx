# Read a printer case

## Staff status report

Open PrintRx under the affected account. Printers load automatically. Select the affected printer, or use **Refresh status** to check again. Choose **Send test page** to print one page and record the result. **Save report for IT…** includes the latest test evidence and your answer under `TestPage` when a test has run. The JSON records the UTC capture time, app version, mode, spooler and print-history status, and the visible queues. Match the selected queue using `SelectedQueueKey`. Each queue includes Windows status flags, job count, driver name and port when available. Queue names and custom port names are replaced with identifiers. The report excludes document titles and owners.

**Last successful printer refresh** shows local time for the latest successful inventory in this mode. A failed refresh keeps that time visible and shows the failure. The JSON field `InventoryUtc` records successful completion in UTC. `CapturedUtc` marks the start of the system check.

**Restart check** compares the spooler and total waiting jobs across visible queues immediately before and after a restart attempt. A lower count can mean jobs left the queue. Confirm physical output before resending. If queues changed, counts are unknown or the service is still starting, select **Refresh status** and inspect the affected queue.

**Disabled** on the Operational log means Windows was not recording that channel at capture time. **Running** means the spooler service was active. Check the printer itself for the page. **Access denied**, **Unavailable**, **Timed out** and null job counts indicate a missing observation. A reported count of zero is a successful measurement. Staff preview uses the elevated account for reads. Run normally as the affected staff member to see their actual queues and permissions.

## Trace a test page

In Technician mode, select the affected printer and open **Diagnostics** or **Drivers**. Check the destination beside **Send test page**. Each click submits a new one-page document and tracks its assigned Windows job ID. For Microsoft Print to PDF, choose where to save the test file. To collect print processor and port events, enable **Print Job History** in Technician mode before the test.

After the trace finishes, read **What to check** above the timeline. It shows a next step for each affected stage. If Windows reported port handoff but no page arrived, select **No page observed** under **Observed output** for a destination check.

| Last observation | What to check |
| --- | --- |
| Spooler stopped or driver failed to open | Check the service, selected queue and installed driver. |
| Job ID assigned, rendering or spool submission failed | Windows accepted a job. Check the driver and the reported stage or error code. |
| Queue paused, offline, or out of paper | Inspect the queue and printer before sending another page. |
| Print processor error | Use the event record number to inspect the Windows PrintService logs on the PC. |
| Windows reported port handoff | Look for the page at the printer or open the PDF. Windows cannot verify paper delivery. |

Fast jobs can leave the queue between samples. The monitor checks the local queue and local PrintService logs for up to 20 seconds after submission. Disabled logging, access restrictions, remote print servers and drivers can leave gaps. A blocked driver call ends the trace after 60 seconds. Check the queue before repeating a timed-out test because the first page may still print.

Choose **Observed output** and **Save job trace…** to save the timestamped timeline as JSON. The export uses a queue identifier and omits document titles, owners and output paths.

## Technician case

A healthy baseline records **None** for fault onset. To capture an incident, choose **After wake or docking**, **During printing**, or **Unknown**. Earlier cases keep their recorded values.

To collect print history for an intermittent fault, select **Enable print log** in Technician **Diagnostics** before reproducing it. Windows saves this setting on the PC across app and Windows restarts. Earlier jobs cannot be recovered from a period when the channel was disabled. Select **Disable print log** to stop future events. Previously recorded events remain subject to the channel’s retention settings. **Refresh status** reads the current setting if another administrator or policy changes it.

Start with the numbered `.txt` findings. Open the matching `.json` for probe results, UTC timestamps, and event record numbers. Use **Capture again** after changing one thing so the comparison has a clear interpretation.

In Technician mode, open **Compare cases**. Select a known-good baseline and a separate post-incident case from this account, or browse for a case’s **case.json** or exported ZIP. Each selector defaults to its highest-numbered capture. Choose the incident capture from the time of the fault to investigate a stall, or **after-restart** to inspect recovery. Then select **Compare captures**. Switching tabs keeps the displayed comparison. Use **Refresh case list** to pick up newly saved captures.

Read the baseline and post-incident columns from left to right. Changed fields appear first. **Incomplete** means one or both captures lack a measurement, including a timed-out probe or an untested physical page. Check the queue keys when comparing replacements or renamed printers. Use the original case files for event records and USB device details.

| Observation | Next test |
| --- | --- |
| Spooler stopped or print process crashed | Look up the System or Application event record on that PC. Compare the faulting module and driver version with a working workstation. |
| Service running, oldest job persists | Inspect its status, pause/offline settings, and the printer display. Confirm which queue the application selected, particularly if multiple queues share a port. |
| Registered queue missing from live inventory, or missing port | Compare the port, monitor and driver with the healthy case. Record the configuration before reinstalling. |
| USB node disappears or reports a problem | Compare before and after wake, docking, or connecting directly. A machine-wide USB observation can include other printers. |
| Job leaves the queue but no page arrives | Confirm the selected queue and physical destination. Record **No page printed** even if Windows reports the service running. |
| Page prints at 3x5 | Compare the captured queue default, the staff account’s Printing Preferences, and the application’s page setup. Verify the result from that user’s application. |

A capture includes spooler state/PID, queue and port registration, driver versions, paper settings, job counts and up to 100 oldest jobs, print-related devices, and aggregate conventional spool-directory metadata. Event probes look back 24 hours and scan up to 200 matching records per query. Check the JSON for disabled channels, missing data, timeouts or scan limits before drawing conclusions.

Restart requests and results are saved beside the captures. A service restart can recover an incident without identifying its underlying cause. Record whether an actual page printed. In console mode, **C** captures again, **R** restarts with confirmation, and **Z** saves a case ZIP.

Cases use keys for queue names, instance IDs and nonstandard ports. Reports exclude job owners, document titles, raw event messages and spool contents. Exporting a ZIP saves it locally. Attach it to a ticket when ready.
