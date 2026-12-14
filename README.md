# Printer Help for a Windows USB printer

## Capture an incident

1. **Leave the printer in its failed state.** Extract the complete ZIP to a local folder controlled by IT. Keep the staff member signed in so they can test from their usual app. Use the technician's protected copy when running elevated.
2. Right-click **Printer Technician.cmd**, choose **Run as administrator**, then **1 — Diagnose a printer**. Pick the affected queue, expected paper size, and when the problem appeared. If the live queue list is unavailable, the tool checks the local printer registry. Press Enter at the picker to investigate a missing printer.
3. Read the baseline findings. **C** captures another sample after a test of your choice, such as moving the USB cable from a dock to a direct port. **R** asks for confirmation, collects a fresh baseline, and restarts the spooler. This briefly interrupts every queue on the PC. Watch for waiting pages before resending anything.
4. If the queue is empty, have the staff member try one page from their usual app. Enter **printed correctly**, **wrong paper**, **no page**, or **untested**. The console captures another snapshot and compares the service, queue, jobs, and paper. If you started without a queue, **S** lets you select it when it reappears.
5. Press **Enter** to finish or **Z** to also save a local ZIP for a ticket. The technician menu then lets you start another case or configure the staff shortcut.

To preview the technician workflow in an approved PowerShell session, run **.\technician\Technician.ps1 --dry-run**. This prints the proposed workflow without collecting data, creating reports or requesting a restart.

## Reading the findings

| Evidence | What to investigate |
| --- | --- |
| Unexpected spooler termination or print process crash | Check the System and Application event record numbers, time, process, and faulting module. Compare driver versions across affected PCs. |
| Spooler running, same oldest job across captures | Compare job status and age, queue flags, and the printer display. Confirm which queue the application used, especially if multiple queues share a port. |
| Queue registered but missing from the live provider, or configured port absent | Inspect the queue registration, port monitor and driver before reinstalling. |
| Queue offline or matched printer node has a problem code | Compare PnP evidence around wake, docking, or a direct USB test. A logical print queue can survive a physical USB disconnect. PC-wide USB observations alone cannot identify a specific printer. |
| Correct document on 3x5 paper | Compare the captured paper size with the expected size, the staff account's preferences, and the application's page setup. Elevated accounts can have different preferences. |

Each snapshot collects OS build and boot time, spooler state/start mode/PID/exit codes, queue registration and live flags, port monitor, print processor, driver details and signed driver versions, paper/duplex settings, and up to 100 oldest jobs with IDs, sizes and submission times. It records print-related PnP nodes and problem codes, plus counts, total size and oldest write time in the **conventional machine-wide spool directory**. Custom spool paths can differ. [Windows printer properties](https://learn.microsoft.com/en-us/windows/win32/cimwin32prov/win32-printer) and [Get-PrintConfiguration](https://learn.microsoft.com/en-us/powershell/module/printmanagement/get-printconfiguration)

Event queries cover the previous 24 hours of PrintService Admin and Operational, spooler service transitions, print process crashes, Kernel-PnP warnings/errors, and wake events. Each query scans up to 200 recent matching records before local correlation. The JSON identifies capped queries, disabled channels, failed probes and timeouts. Each data probe has a 20-second deadline. A restart request has a 60-second deadline. Windows can still be processing the request after a timeout. Check the subsequent service state and compare the event record numbers in Event Viewer on that PC.

## PowerShell policy and locked-down devices

Both launchers check effective Windows PowerShell policy before loading any script. The technician launcher also displays every scope. When the effective policy is locally **Restricted**, you can allow **RemoteSigned** for the launcher process and its child collectors. An underlying **AllSigned** retains its signature requirement. Closing the launcher ends the session setting. Enterprise policy takes precedence. [PowerShell execution policies](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies?view=powershell-5.1)

Under **RemoteSigned**, a downloaded unsigned file can still be blocked. Under unmanaged policy, the technician launcher names each marked kit file and offers to clear its download mark. Verify the file and its source before typing **UNBLOCK**. This file change persists. Staff are directed to IT for marked files. For **AllSigned**, use scripts signed by a publisher trusted on the endpoint, including the child collector. For managed **Restricted** or application-control restrictions, use the native checks and request an approved deployment from endpoint IT. [Unblock-File](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.utility/unblock-file?view=powershell-5.1)

**technician/Native Printer Checks.cmd** uses Windows utilities to save spooler/RPC status, spooler PID and startup setting, USB monitor registration, and PrintService Admin log metadata. The menu opens Device Manager, Event Viewer or printer settings, and saves successive samples after a manual test. Use it wherever endpoint policy permits those tools and PowerShell is unavailable.

## Case files

Look under **%LOCALAPPDATA%\PrintDr\Incidents** in the account running the tool. The console shows the exact path. Read the numbered **.txt** findings first, then the matching **.json** for detail. Restart request and result records sit between the before/after samples. The PowerShell reports use stable keys for queue names, device instance IDs and nonstandard port names. They exclude job owners, document titles, raw event messages and spool contents. The ZIP stays local until IT attaches it to a ticket. Use the ticket for the asset identifier and remove completed cases according to departmental retention policy.

## Give one staff member the restart button

Use a Windows 10/11 pilot workstation with built-in Windows PowerShell 5.1 and Task Scheduler. The kit runs locally without an Intune assignment.

1. In the **staff member's ordinary Windows session**, run **whoami /user** and copy their SID.
2. In **Printer Technician.cmd**, choose **2 — Set up staff restart**. Enter the SID, review the preview and confirm. Option **3** previews and removes the task.
3. Give the user a separate copy of the **entire staff folder**. Put a shortcut to **Printer Help.cmd** on their desktop. Keep IT's elevated copy in its administrator-controlled location.
4. Test from the ordinary account while the printer is idle. Confirm that option 2 completes without an administrator prompt and that a page prints on the right paper size. Test again during a real incident before widening the pilot.

The setup creates one on-demand task named `\PrintDr-RestartSpooler`. SYSTEM runs a fixed Windows PowerShell command embedded in the task. The designated SID gets task read and execute access. Administrators and SYSTEM control its definition. The action has no triggers, user-supplied command, or dependency on files in the staff folder. Rerunning setup with another SID replaces the previous operator grant. Every request affects all print queues on that PC, including another signed-in user's printing. Queued jobs can resume or repeat. The action leaves the installed queues, drivers, paper preferences, and spool files in place. [Windows service access rights](https://learn.microsoft.com/en-us/windows/win32/services/service-security-and-access-rights) and [Task Scheduler security contexts](https://learn.microsoft.com/en-us/windows/win32/taskschd/security-contexts-for-running-tasks)

## Staff instructions

Double-click **Printer Help**. Choose **1** to check the USB printer's queue. If one of your own documents is stuck, you can cancel just that document and wait for it to disappear. In a classic queue with a **Printer** menu, check **Pause Printing** and **Use Printer Offline**. Clear a checked option if Windows allows it. If Windows asks for administrator credentials, close the prompt and contact IT. [Microsoft's offline printer guide](https://support.microsoft.com/en-gb/windows/hardware/printer/troubleshooting-offline-printer-problems-in-windows)

If the printer still won't print, open **Printer Help** again and choose **2**. Wait until any active printout finishes, then type **Y**. Check whether the waiting page comes out. If the queue is empty, send one page. If that fails, tell IT the time, printer model, what the printer display says, and the message from Printer Help.

## If Windows reports Running but nothing prints

| Observation | IT follow-up |
| --- | --- |
| One document blocks later jobs | With its owner's agreement, cancel that document and test a small document from another app. Check the app's selected queue and paper size. |
| Queue stays Offline or paused | Check the queue's offline/pause controls where available. Compare its configured port with the known working configuration for that model, particularly if duplicate queues exist. |
| Printer disappears from Device Manager, especially after sleep or docking | Check the physical USB path, try a known-good cable and a direct PC port, and compare before and after wake. Review model-specific driver and firmware guidance. |
| Spooler stops again, restart times out, or the repair fails | Check the service state and startup policy. Review **Event Viewer > Applications and Services Logs > Microsoft > Windows > PrintService > Admin** and the **System** log around the recorded time. Investigate recurring driver or service errors before another restart. |

Before an IT-directed reinstall, record the queue, driver, port, printing defaults, and the affected user's printing preferences. After reinstall, check both the default paper size and the application's page setup from that user's session. A Windows test page alone can miss the app-specific 3x5 symptom. [Microsoft's printer connection and printing guide](https://support.microsoft.com/en-us/windows/hardware/printer/fix-printer-connection-and-printing-problems-in-windows)

## Pilot validation and removal

Run `make check` with PowerShell 7 available as `pwsh`, or run `.\tests\Check.ps1` directly in PowerShell. Use a development PowerShell session that permits local test scripts. The suite includes a 20-second hung-worker test. It checks policy decisions, evidence redaction, partial captures, case and ZIP creation, before/after ordering and staff task outcomes. On the pilot PC, use the following acceptance checks.

- On a locally Restricted pilot, decline the session change, reopen and accept it. Verify a separate, fresh PowerShell window keeps its original policy. On a managed pilot, confirm the applicable policy and publisher requirement are honored.
- Capture a fault before restarting. Check the queue or registry fallback, device/driver evidence, event channel states and report location. Verify the before/after service PID and physical page. Open the ticket ZIP and check the timestamps, findings and JSON. Try the native fallback on a device where PowerShell is restricted.
- Run setup twice. Inspect the task in Task Scheduler. Verify one on-demand action, the built-in SYSTEM account, and the fixed command targeting Spooler.
- As the pilot user, decline the restart and check that Last Run Time stays the same. Accept a restart and check the page and paper size. Confirm the user cannot edit the task. From another ordinary account, confirm the task is unavailable.
- Repeat with one synthetic queued job during a fault. Record the pre/post service state, time to print, and any recurrence after sleep or docking. Keep document titles and contents out of pilot notes.
- To roll back, choose option 3 in the technician launcher, or have IT run the commands below in an approved PowerShell session from the setup folder. Close any open Printer Help window first. Remove the staff shortcut and the staff folder. After removal, option 2 in any remaining copy should report that the restart is unavailable.

```powershell
.\Configure-PrintRepair.ps1 -Remove -WhatIf
.\Configure-PrintRepair.ps1 -Remove
```

## Later deployment through Intune

If the local trial restores printing reliably, package the reviewed setup and staff files as a Win32 app with **System** install behavior. Use a narrowly assigned pilot group. Plan an operator SID or approved departmental security-group SID available in the user's local token. Running `whoami /user` inside a SYSTEM installer would select the wrong identity. Have the installer place the staff files and shortcut, and have detection verify the task action, operator grant, and launcher version. For uninstall, remove the task, shortcut, and staff files. Installation makes the button available; staff decide when to interrupt printing. [Microsoft Intune Win32 app deployment](https://learn.microsoft.com/en-us/intune/app-management/deployment/add-win32)
