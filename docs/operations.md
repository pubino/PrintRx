# Pilot setup and removal

## Enable the staff restart button

1. On the target PC, run `whoami /user` in the **staff member’s normal session**. Copy the SID.
2. IT can compare `Get-FileHash .\Printenician.exe -Algorithm SHA256` with `SHA256SUMS.txt` on the release page. Check the **Princeton University** signature under **Properties → Digital Signatures**. Put the verified executable in an administrator-controlled location, run it as administrator, and expand **Technician tools** in the QA build.
3. Enter the staff SID, choose **Set up staff restart…**, review the grant and confirm. In the signed v0.1.3 release, open **Console** and choose **2**.
4. Open the app normally as the staff member. On an idle PC, choose **Restart printing** and verify a one-page print on the expected paper. Repeat during an actual stall before expanding the pilot.

Setup creates the on-demand task `\PrintDr-RestartSpooler`. The selected SID receives read and execute access. SYSTEM runs a fixed local spooler restart. Repeating setup with another SID replaces the operator grant. The restart affects every printer on that PC and can resume queued jobs.

## If Windows blocks a script

Staff GUI actions use Windows directly. Technician captures and restarts show consent, findings, and errors in Printenician. Only **Console** opens a terminal.

| Prompt or restriction | Action |
| --- | --- |
| Local Restricted policy | Review the offered process-only policy change. Choose **Yes** to use the displayed policy for this operation or **No** to cancel before collection or restart. |
| Printenician asks whether to trust Princeton University | If authorized, choose **Yes** to add the verified signing certificate to the current technician account’s **Trusted Publishers**. This approval also applies to other scripts signed with that certificate. To revoke it, open **certmgr.msc → Trusted Publishers → Certificates** and match the thumbprint. On managed endpoints, have endpoint IT approve the publisher. |
| Invalid or missing signature on a release file | Download a fresh copy and check the publisher and checksum. |
| Managed Restricted or application control | Ask endpoint IT to authorize the release under departmental policy. For an approved source kit, use **Technician tools → Save native checks…** in the QA app, or launch `technician\Native Printer Checks.cmd` for native service checks, Device Manager, and Event Viewer. |

To use the console independently, extract the **Source code (zip)** for your version from the [releases page](https://github.com/pubino/printenician/releases) to a local IT-controlled folder. The source launchers **Printer Technician.cmd** and **staff/Printer Help.cmd** use the EXE alongside the kit or in its `build` folder. A full checkout builds the EXE on first use and requires write access to `build`. For a staff-only pilot, place the EXE beside **Printer Help.cmd**. A stripped script-only kit retains its original recovery menu. [Microsoft’s execution policy reference](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies?view=powershell-5.1)

## Remove or deploy

For removal, use **Technician tools → Remove staff restart…** or console option **3**, review the preview and confirm. Close the app and delete the executable. Review saved cases separately under the collecting account’s profile. Keep any ticket evidence required by local retention policy.

For an Intune pilot, package the approved executable and setup script as a Win32 app. Install under System to a protected folder, supply the intended staff or group SID, and provide a normal-user shortcut. Detect the executable version and expected task grant. Uninstall the task with `Configure-PrintRepair.ps1 -Remove`, then remove the shortcut and executable. [Intune Win32 deployment](https://learn.microsoft.com/en-us/intune/app-management/deployment/add-win32)
