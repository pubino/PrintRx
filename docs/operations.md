# Pilot setup and removal

## Open a portable copy as a technician

1. Locate the executable. The README download command saves it at `%LOCALAPPDATA%\PrintRx.exe`. For WinGet, open a fresh PowerShell window as the installing user and run `Get-Command printrx.exe -CommandType Application -All | Select-Object Source`. If the result is a link, inspect its target with `(Get-Item -LiteralPath (Get-Command printrx.exe -CommandType Application).Source).Target`. Check the intended copy if there are several.
2. In File Explorer, open **Properties → Digital Signatures** on the actual executable. Select **Princeton University → Details** and confirm the signature is valid. Prefer a verified IT-controlled copy for routine elevation.
3. Right-click **PrintRx.exe → Run as administrator**. Alternatively, open PowerShell in that folder and choose one command below. Confirm the expected publisher and file in the Windows elevation prompt before entering administrator credentials.

```powershell
# Technician GUI
Start-Process -FilePath .\PrintRx.exe -Verb RunAs

# Interactive Technician console
Start-Process -FilePath .\PrintRx.exe -ArgumentList '--console technician' -Verb RunAs
```

Direct launch opens a separate process. Save work in any existing Staff window first. Switching from **Staff** in the GUI or **M** in the unelevated console requires the protected installation at `C:\Program Files\PrintRx\PrintRx.exe`. Running PrintRx as administrator does not grant ongoing restart access to staff.

## WinGet

After the WinGet listing is available, use the [per-user install command](../README.md#install-with-winget). Close PrintRx before updating or uninstalling. WinGet tracks the version it installed, so decline automatic checks in PrintRx or turn them off under **Updates** for this Windows account. This preference also applies to other standalone copies for that account.

```powershell
winget upgrade --id pubino.PrintRx --exact --source winget --scope user
winget uninstall --id pubino.PrintRx --exact --scope user
```

The package covers the portable app. Manage the ChatGPT plugin, the IT installation and any delegated restart task separately.

## Updates

Open **Updates** in Staff or Technician mode. Settings apply to the current Windows account. A technician using different administrator credentials has separate preferences.

- **Automatically check for updates** is on by default. PrintRx asks once when you first open v0.5.1 or later. Choose **Yes** to check now and at launch, or **No** for manual checks only. If you close without answering, checks start next launch. An unreadable preference defaults to checks on and downloads off.
- **Automatically download updates** starts off. Enable it to fetch a newer stable release in the background after either a launch check or a manual check. The checksum-verified download stays in memory until you close the app.
- **Check now** or the header version checks GitHub on demand. **Dismiss** keeps the current version running. Save open results before confirming **Update and restart**. PrintRx checks the SHA-256 checksum, product, version, timestamp and Princeton signing identity before replacing the EXE. Downloads never trigger an automatic restart.

### Installation and management

- **Staff** can update a writable portable `PrintRx.exe` without administrator rights. For an IT installation, ask a technician to update the installed copy.
- **IT** can update `%ProgramFiles%\PrintRx\PrintRx.exe` from Technician mode. To use Intune exclusively, set the machine environment variable `PRINTRX_UPDATES` to `0` and start a fresh session. This suppresses the first-run prompt and disables checks and downloads regardless of saved preferences. Use `1` or leave it unset to allow checks. A machine setting takes precedence over the process setting. Allow HTTPS to GitHub and release-assets.githubusercontent.com for self-updates. The check sends the app version and no printer data.
- **Rollback** Close all copies. Move the new EXE aside, verify the signature of `PrintRx.previous.exe` beside it, then rename that backup to `PrintRx.exe`. Use an administrator account for Program Files. Saved cases and permissions stay in place.
- **ChatGPT plugin** [Update the whole plugin](desktop-plugin.md) separately. Console and MCP launches never check for app updates.

## Advanced

Open **Technician** mode and select the **Advanced** tab.

| Action | When to use it |
| --- | --- |
| **Set up staff restart…** | Give a staff member permission to restart printing on this PC. Paste the SID from **Copy my SID** in the staff member’s normal Windows session, review the grant and confirm. [Setup and verification](#enable-the-staff-restart-button) |
| **Remove staff restart…** | End delegated access on this PC. Review and confirm removal of the restart task. |
| **Save native checks…** | While printing is stalled, save a `.txt` report for IT. It captures the spooler state, process ID and startup setting, RPC service status, USB print monitor registration, and PrintService Admin log information. It works when PowerShell scripts are blocked. |
| **Device Manager** | If a USB printer disappears, check whether Windows still lists the device and record any status or problem code shown in its properties. |
| **Event Viewer** | At the time of the failure, check **Applications and Services Logs → Microsoft → Windows → PrintService → Admin** and **Windows Logs → System**. Include relevant event IDs and timestamps in the ticket. |
| **Console** | Open the interactive technician menu. |

## Enable the staff restart button

1. On the target PC, have the staff member open PrintRx normally, select **Diagnostics → Copy my SID** and paste it into their IT ticket. Staff preview shows the button but disables it to prevent copying the administrator’s SID. The SID stays out of diagnostic reports and chat results.
2. IT can compare `Get-FileHash .\PrintRx.exe -Algorithm SHA256` with `SHA256SUMS.txt` on the release page. Check the **Princeton University** signature under **Properties → Digital Signatures**. Put the verified executable at `%ProgramFiles%\PrintRx\PrintRx.exe`, run it as administrator, and open the **Advanced** tab.
3. Verify the staff member and target PC, paste their SID into **Advanced → Staff SID**, choose **Set up staff restart…**, review the grant and confirm.
4. Open the app normally as the staff member. On an idle PC, choose **Restart printing** and verify a one-page print on the expected paper. Repeat during an actual stall before expanding the pilot.

Setup creates the on-demand task `\PrintDr-RestartSpooler`. The selected SID receives read and execute access. SYSTEM runs a fixed local spooler restart. Repeating setup with another SID replaces the operator grant. The restart affects every printer on that PC and can resume queued jobs.

## If Windows blocks a script

Staff GUI actions use Windows directly. Technician captures and restarts show consent, findings, and errors in PrintRx. Only **Console** opens a terminal.

| Prompt or restriction | Action |
| --- | --- |
| Local Restricted policy | Review the offered process-only policy change. Choose **Yes** to use the displayed policy for this operation or **No** to cancel before collection or restart. |
| PrintRx asks whether to trust Princeton University | If authorized, choose **Yes** to add the verified signing certificate to the current technician account’s **Trusted Publishers**. PrintRx checks the publisher name, the Microsoft identity-verification issuer and the validated identity of the release. The signing service issues a new certificate every few days, so a later release can ask again. Older timestamped scripts may still need an expired signing certificate. PrintRx preserves prior approvals. This approval also applies to other scripts signed with that certificate. To revoke it, open **certmgr.msc → Trusted Publishers → Certificates** and match the thumbprint. On managed endpoints, have endpoint IT approve the publisher. |
| Invalid or missing signature on a release file | Download a fresh copy and check the publisher and checksum. |
| Managed Restricted or application control | Ask endpoint IT to authorize the release under departmental policy. For an approved source kit, use **Advanced → Save native checks…**, or launch `technician\Native Printer Checks.cmd` for native service checks, Device Manager, and Event Viewer. |

To use the console independently, extract the **Source code (zip)** for your version from the [releases page](https://github.com/pubino/PrintRx/releases) to a local IT-controlled folder. The source launchers **Printer Technician.cmd** and **staff/Printer Help.cmd** use the EXE alongside the kit or in its `build` folder. A full checkout builds the EXE on first use and requires write access to `build`. For a staff-only pilot, place the EXE beside **Printer Help.cmd**. A stripped script-only kit retains its original recovery menu. [Microsoft’s execution policy reference](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies?view=powershell-5.1)

## Test two installed drivers

1. In Technician mode, select the affected local queue above the tabs and open **Drivers**. Use **Send test page**, record the physical result, and save the trace as `driver-A.json`. If paper size matters, also capture a baseline.
2. Select **Read drivers**. If the driver is missing, select **Install driver…**. In the Windows wizard, select a model or use **Have Disk…** to browse to the manufacturer’s INF for this PC’s architecture. When the wizard closes, PrintRx refreshes the selected queue’s driver list. Choose the compatible alternative, then **Switch to B…** and confirm. Schedule a quiet period: the change affects everyone using the queue. Queued jobs block a switch or restore.
3. Send the same test page or repeat the same application print. Check the output and paper size. Save the second trace as `driver-B.json`. Each trace records the driver observed before submission. On **Diagnostics**, **Capture again** records queue driver, version and paper evidence in the case.
4. Select **Restore A and defaults…**. PrintRx rebinds the saved driver, reapplies its queue print ticket and checks the reported paper size. Check one page from the staff application to verify its own preferences.

Closing the app leaves the selected driver active. A warning stays above all Technician tabs, including after relaunch, until you restore the original driver and defaults. **Driver B active** means the observed driver matches the saved alternative. **Unresolved** means PrintRx found recovery data but could not confirm that match. Standard users cannot read these protected records. To resume, select the same queue and **Read drivers** again. The recovery folder retains its original name so earlier trials can be restored. The original driver and ticket are saved before the first change, under the system profile’s `AppData\Local\Printenician\DriverTrials`. If Windows reports a partial change, read the current state and retry **Restore A and defaults…**. If the queue’s port or driver was changed independently, inspect it in Print Management first.

The picker lists installed driver names for the PC’s architecture. Two releases registered under the same driver name need separate package-level testing. [Windows Add Printer Driver Wizard](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/rundll32-printui) · [Microsoft’s queue driver settings](https://learn.microsoft.com/en-us/powershell/module/printmanagement/set-printer) · [Windows queue print tickets](https://learn.microsoft.com/en-us/powershell/module/printmanagement/set-printconfiguration)

## Remove or deploy

For removal, use **Advanced → Remove staff restart…** or console option **3**, review the preview and confirm. Close the app and delete the executable. Review saved cases separately under the collecting account’s profile. Keep any ticket evidence required by local retention policy.

For an Intune pilot, package the approved executable and setup script as a Win32 app. Install under System to `%ProgramFiles%\PrintRx`, supply the intended staff or group SID, and provide a normal-user shortcut. Detect the executable version and expected task grant. Uninstall the task with `Configure-PrintRepair.ps1 -Remove`, then remove the shortcut and executable. [Intune Win32 deployment](https://learn.microsoft.com/en-us/intune/app-management/deployment/add-win32)
