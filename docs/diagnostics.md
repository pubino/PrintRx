# Read a printer case

Start with the numbered `.txt` findings. Open the matching `.json` for probe results, UTC timestamps, and event record numbers. Use **Capture again** after changing one thing so the comparison has a clear interpretation.

In Technician mode, expand **Compare saved cases**. Select a known-good baseline and a separate post-incident case from this account, or browse for a case’s **case.json** or exported ZIP. Each selector defaults to its highest-numbered capture. Choose the incident capture from the time of the fault to investigate a stall, or **after-restart** to inspect recovery. Then select **Compare captures**.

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
