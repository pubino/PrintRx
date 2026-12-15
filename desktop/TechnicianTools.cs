using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Eventing.Reader;
using System.IO;
using System.IO.Compression;

namespace Printenician
{
    internal sealed class PrintCase
    {
        internal string Id = Guid.NewGuid().ToString("N");
        internal string Previous, Queue;
        internal bool AwaitingPage;
        int number;
        internal string DirectoryPath { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "PrintDr", "Incidents", Id); } }

        internal string Capture(string kit, string action, string queue, string paper, string onset, string page, Func<string, bool> confirm)
        {
            if (Previous != null && !string.Equals(Queue, queue, StringComparison.OrdinalIgnoreCase) &&
                !(action == "selected-queue" && string.IsNullOrEmpty(Queue) && !string.IsNullOrEmpty(queue)))
                throw new InvalidOperationException("Start a new case to change printers.");
            string stem = (++number).ToString("D3") + "-" + action;
            var inputs = new Dictionary<string, string> {
                { "CASE", Id }, { "STEP", number.ToString() }, { "ACTION", action }, { "PREVIOUS", Previous ?? "" },
                { "QUEUE", queue ?? "" }, { "PAPER", paper }, { "ONSET", onset }, { "PAGE", page }
            };
            try { CaptureWorker.Run(kit, inputs, confirm); }
            catch (OperationCanceledException) { --number; throw; }
            finally
            {
                // Keep durable evidence selectable even if a later restart operation failed.
                if (File.Exists(Path.Combine(DirectoryPath, stem + ".txt")))
                {
                    Previous = stem;
                    Queue = queue;
                    AwaitingPage = action == "before-restart" || (action == "selected-queue" && AwaitingPage);
                }
            }
            if (Previous != stem) throw new IOException("Windows finished without saving findings. Try capturing again.");
            return File.ReadAllText(Path.Combine(DirectoryPath, stem + ".txt")).TrimEnd();
        }

        internal void Export(string path)
        {
            string destination = Path.GetFullPath(path);
            if (destination.StartsWith(DirectoryPath + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                throw new IOException("Choose a location outside the case folder.");
            string temp = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                ZipFile.CreateFromDirectory(DirectoryPath, temp);
                if (File.Exists(destination)) File.Replace(temp, destination, null);
                else File.Move(temp, destination);
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }
    }

    internal static class TechnicianTools
    {
        internal static void RequireAdmin()
        {
            if (!Program.IsAdministrator()) throw new UnauthorizedAccessException("Open Technician mode as administrator.");
        }

        internal static string SetLog(bool enable)
        {
            RequireAdmin();
            using (var channel = new EventLogConfiguration(StaffReport.OperationalChannel))
            {
                if (channel.IsEnabled != enable) { channel.IsEnabled = enable; channel.SaveChanges(); }
            }
            using (var saved = new EventLogConfiguration(StaffReport.OperationalChannel))
                if (saved.IsEnabled != enable) throw new IOException("Windows did not retain the requested print log setting.");
            return enable ? "Print log enabled for future jobs on this PC." : "Print log disabled. Existing events are retained.";
        }

        internal static string Configure(string kit, bool remove, string sid, Func<string, bool> policy, Func<string, bool> approve)
        {
            RequireAdmin();
            var inputs = new Dictionary<string, string> { { "REQUEST", remove ? "remove" : "setup" }, { "SID", sid ?? "" } };
            CaptureWorker.Run(kit, inputs, policy);
            string preview = remove ? "Remove the delegated restart task from this PC?" :
                "Grant " + sid + " access to restart printing on this PC? This replaces the previous operator grant.";
            if (!approve(preview)) return "Canceled. Staff restart access was unchanged.";
            inputs["APPLY"] = "yes";
            CaptureWorker.Run(kit, inputs, policy);
            return remove ? "Staff restart task removed or already absent." : "Staff restart access configured. Verify it in the staff member’s normal session.";
        }

        internal static string NativeSample(string kit)
        {
            RequireAdmin();
            var info = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"),
                "/d /c \"\"technician\\Native Printer Checks.cmd\" --sample\"") {
                WorkingDirectory = kit, UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true
            };
            using (var process = Process.Start(info))
            {
                var output = process.StandardOutput.ReadToEndAsync();
                if (!process.WaitForExit(30000)) { process.Kill(); throw new IOException("Native checks timed out."); }
                string sample = output.GetAwaiter().GetResult();
                if (process.ExitCode != 0 || sample.Length == 0) throw new IOException("Windows could not collect the native checks.");
                return sample;
            }
        }

        internal static void InstallDriver()
        {
            RequireAdmin();
            string system = Environment.SystemDirectory;
            string library = Path.Combine(system, "printui.dll");
            var wizard = new ProcessStartInfo(Path.Combine(system, "rundll32.exe"), "\"" + library + "\",PrintUIEntry /id") {
                UseShellExecute = false, WorkingDirectory = system
            };
            using (var process = Process.Start(wizard))
            {
                process.WaitForExit();
                if (process.ExitCode != 0)
                    throw new InvalidOperationException("The Windows Add Printer Driver Wizard closed with code " + process.ExitCode + ".");
            }
        }

        internal static void OpenTool(bool devices)
        {
            Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "mmc.exe"),
                Path.Combine(Environment.SystemDirectory, devices ? "devmgmt.msc" : "eventvwr.msc")) { UseShellExecute = true });
        }
    }
}
