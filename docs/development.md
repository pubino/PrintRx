# Build and verify

On 64-bit Windows, use Windows PowerShell 5.1, .NET Framework 4.8, and the .NET Framework 4.8 targeting pack. The Windows Server 2022 CI image supplies these. From the repository root, run:

```powershell
.\scripts\Build.ps1
.\tests\Check.ps1
.\tests\Desktop.Tests.ps1
```

Run the desktop suite in an elevated STA Windows PowerShell session. It renders staff and technician windows, checks accessible controls and embedded resources, and captures a read-only baseline in a temporary case. The portable suite includes a 20-second hung-provider test. On macOS or Linux with PowerShell 7, use `make check` or `make check PWSH=/path/to/pwsh`.

The executable and validation screenshots are written to `build/`. Run `build\Printenician.exe` normally for staff mode or as administrator for technician mode. No package restore, credentials, or database are required. Production signing certificates, if used, belong to the releasing organization.

For a release, take the executable from the successful **Windows-desktop** artifact for the exact release commit. Publish it with its SHA-256 as `Printenician.exe` and `SHA256SUMS.txt`, then verify the public download against the checksum. Test physical output and paper size on a real USB printer during the departmental pilot.
