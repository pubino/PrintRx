# Pilot setup and removal

## Enable the staff restart button

1. On the target PC, run `whoami /user` in the **staff member’s normal session**. Copy the SID.
2. IT can compare `Get-FileHash .\Printenician.exe -Algorithm SHA256` with `SHA256SUMS.txt` on the release page. Put the verified executable in an administrator-controlled location, run it as administrator, and open **Technician console**.
3. Choose **2 — Set up staff restart**, enter the staff SID, review the preview, and confirm. Enter closes the console and returns to the GUI.
4. Open the app normally as the staff member. On an idle PC, choose **Restart printing** and verify a one-page print on the expected paper. Repeat during an actual stall before expanding the pilot.

Setup creates the on-demand task `\PrintDr-RestartSpooler`. The selected SID receives read and execute access. SYSTEM runs a fixed local spooler restart. Repeating setup with another SID replaces the operator grant. The restart affects every printer on that PC and can resume queued jobs.

## If Windows blocks a script

Staff GUI actions use Windows directly. For technician operations, check the separate PowerShell window for prompts.

| Prompt or restriction | Action |
| --- | --- |
| Local Restricted policy | Review the offered process-only policy change. It ends when that console closes. |
| Downloaded unsigned script under unmanaged RemoteSigned or Unrestricted | Review the named file and source before typing **UNBLOCK**. The mark is removed from that extracted file. The GUI extracts a fresh kit for each technician session. |
| Managed Restricted, required publisher signature, or application control | Ask endpoint IT to approve or sign the distribution under departmental policy. For an approved source kit, launch `technician\Native Printer Checks.cmd` for native service checks, Device Manager, and Event Viewer. |

To use the console independently, extract the [tagged source ZIP](https://github.com/pubino/printenician/archive/refs/tags/v0.1.0.zip) to a local IT-controlled folder. Run **Printer Technician.cmd** as administrator. For the non-elevated console, keep the **staff** folder together and open **Printer Help.cmd**. [Microsoft’s execution policy reference](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies?view=powershell-5.1)

## Remove or deploy

For removal, use **Technician console → 3 — Remove staff restart**, review the preview and confirm. Close the app and delete the executable. Review saved cases separately under the collecting account’s profile. Keep any ticket evidence required by local retention policy.

For an Intune pilot, package the approved executable and setup script as a Win32 app. Install under System to a protected folder, supply the intended staff or group SID, and provide a normal-user shortcut. Detect the executable version and expected task grant. Uninstall the task with `Configure-PrintRepair.ps1 -Remove`, then remove the shortcut and executable. [Intune Win32 deployment](https://learn.microsoft.com/en-us/intune/app-management/deployment/add-win32)
