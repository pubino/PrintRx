using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.ServiceProcess;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Markup;
using Microsoft.Win32;

[assembly: AssemblyVersion("0.1.0.0")]
[assembly: AssemblyProduct("Printenician")]

namespace Printenician
{
    public static class Program
    {
        [STAThread]
        public static void Main()
        {
            try
            {
                var app = new Application();
                var desktop = new Desktop(IsAdministrator());
                app.Run(desktop.Window);
            }
            catch (Exception ex) { MessageBox.Show(ex.Message, "Printenician"); }
        }

        internal static bool IsAdministrator()
        {
            using (var identity = WindowsIdentity.GetCurrent())
                return new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
        }
    }

    public sealed class Desktop
    {
        public Window Window { get; private set; }
        readonly bool technician;
        bool busy, awaitingPage;
        string caseId, previous, kit;
        int step;
        static readonly string[] PageCodes = { "Untested", "PrintedCorrectly", "WrongPaper", "NoPage" };
        static readonly string[] PaperCodes = { "Unspecified", "Letter", "A4", "Legal" };

        T Find<T>(string name) where T : FrameworkElement { return (T)Window.FindName(name); }
        Button Button(string name) { return Find<Button>(name); }
        ComboBox Combo(string name) { return Find<ComboBox>(name); }
        void Status(string text)
        {
            var status = Find<TextBlock>("Status");
            status.Text = text;
            status.Visibility = Visibility.Visible;
        }

        public Desktop(bool technicianView)
        {
            technician = technicianView;
            using (var layout = Assembly.GetExecutingAssembly().GetManifestResourceStream("Window.xaml"))
                Window = (Window)XamlReader.Load(layout);
            Find<TextBlock>("Role").Text = technician ? "Technician" : "Staff";
            Window.MaxHeight = Math.Max(310, SystemParameters.WorkArea.Height - 32);
            if (!technician) { Window.MinHeight = 300; Window.Width = 600; }
            Find<StackPanel>("Workbench").Visibility = technician ? Visibility.Visible : Visibility.Collapsed;
            Find<TextBlock>("StaffHint").Visibility = technician ? Visibility.Collapsed : Visibility.Visible;
            Combo("Paper").ItemsSource = new[] { "Unknown", "Letter", "A4", "Legal" };
            Combo("Paper").SelectedIndex = 0;
            Combo("Page").ItemsSource = new[] { "Untested", "Printed correctly", "Wrong paper size", "No page printed" };
            Combo("Page").SelectedIndex = 0;
            RefreshQueues();
            RefreshService();
            Button("Settings").Click += delegate { RunSafely(OpenSettings); };
            Button("Repair").Click += async delegate
            {
                if (MessageBox.Show(Window, "Restarting briefly interrupts every printer on this PC. Waiting pages may print again. Continue?",
                    "Restart printing?", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
                if (technician) await Capture("before-restart");
                else await RunBusy("Waiting for the printing service...", delegate { return Task.Run((Func<string>)RestartAsStaff); });
            };
            Button("Healthy").Click += async delegate { await Capture("healthy"); };
            Button("Incident").Click += async delegate { await Capture("incident"); };
            Button("Again").Click += async delegate { await Capture(awaitingPage ? "after-restart" : "observation"); };
            Button("Export").Click += delegate { RunSafely(Export); };
            Button("NewCase").Click += delegate { ResetCase(); };
            Button("Advanced").Click += async delegate
            {
                await RunBusy("Technician console is open.", async delegate
                {
                    int exit = await StartKitCommand("Printer Technician.cmd", null);
                    return exit == 0 ? "Technician console closed." : "The console ended before completing. Review the message in the console.";
                });
            };
            Window.Closing += delegate(object sender, CancelEventArgs args)
            {
                if (busy) { args.Cancel = true; Status("An operation is in progress. Wait for it to finish before closing."); }
            };
            Window.Closed += delegate
            {
                if (kit != null) { try { Directory.Delete(kit, true); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
            };
            UpdateControls();
        }

        void RefreshQueues()
        {
            if (!technician) return;
            var names = new List<string> { "Whole PC / missing printer" };
            using (var key = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Print\Printers"))
            {
                if (key != null) { var queues = key.GetSubKeyNames(); Array.Sort(queues, StringComparer.CurrentCultureIgnoreCase); names.AddRange(queues); }
            }
            Combo("Queue").ItemsSource = names;
            Combo("Queue").SelectedIndex = names.Count == 2 ? 1 : 0;
        }

        void RefreshService()
        {
            string state;
            try { using (var service = new ServiceController("Spooler")) state = service.Status.ToString(); }
            catch (Exception) { state = "Unavailable"; }
            Find<TextBlock>("Service").Text = "Print Spooler   /   " + state;
        }

        void UpdateControls()
        {
            bool hasCapture = previous != null;
            foreach (string name in new[] { "Settings", "Repair", "Advanced", "Healthy", "Incident", "Again", "Export", "NewCase" })
                Button(name).IsEnabled = !busy;
            Combo("Queue").IsEnabled = Combo("Paper").IsEnabled = !busy && !hasCapture;
            Combo("Page").IsEnabled = !busy;
            Button("Healthy").Visibility = Button("Incident").Visibility = hasCapture ? Visibility.Collapsed : Visibility.Visible;
            Find<StackPanel>("Followup").Visibility = hasCapture ? Visibility.Visible : Visibility.Collapsed;
            Find<ProgressBar>("Progress").Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
        }

        void ResetCase()
        {
            previous = caseId = null;
            step = 0;
            awaitingPage = false;
            Combo("Page").SelectedIndex = 0;
            Find<TextBox>("Findings").Visibility = Visibility.Collapsed;
            Status("Choose a printer for the next case.");
            RefreshQueues();
            UpdateControls();
        }

        void RunSafely(Action operation)
        {
            try { operation(); } catch (Exception ex) { Status(ex.GetBaseException().Message); }
        }

        async Task RunBusy(string message, Func<Task<string>> work)
        {
            if (busy) return;
            busy = true;
            UpdateControls();
            Status(message);
            try { Status(await work()); }
            catch (Exception ex) { Status(ex.GetBaseException().Message); }
            finally { busy = false; UpdateControls(); RefreshService(); }
        }

        void OpenSettings()
        {
            Process.Start(new ProcessStartInfo("ms-settings:printers") { UseShellExecute = true });
            Status("Select your printer and open its queue to check your waiting job.");
        }

        static string RestartAsStaff()
        {
            dynamic folder, task;
            DateTime last;
            try
            {
                dynamic scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true));
                scheduler.Connect();
                folder = scheduler.GetFolder(@"\");
                task = folder.GetTask("PrintDr-RestartSpooler");
                last = task.LastRunTime;
                task.Run(null);
            }
            catch (Exception) { return "Restart is unavailable for this account. Ask IT to set up staff access on this PC."; }
            var timer = Stopwatch.StartNew();
            while (timer.Elapsed.TotalSeconds < 125)
            {
                System.Threading.Thread.Sleep(1000);
                task = folder.GetTask("PrintDr-RestartSpooler");
                int result = task.LastTaskResult;
                int state = task.State;
                if (task.LastRunTime == last || state == 2 || state == 4 || result == 267009 || result == 267045) continue;
                using (var service = new ServiceController("Spooler"))
                    if (state == 3 && result == 0 && service.Status == ServiceControllerStatus.Running)
                        return "Printing restarted. Check for your waiting page before sending another.";
                return "Restart could not be confirmed. Give IT the task result " + result + " and the time.";
            }
            return "Windows did not confirm the restart. Tell IT the time and whether a page came out.";
        }

        string CaseDirectory { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "PrintDr", "Incidents", caseId); } }

        async Task Capture(string verb)
        {
            await RunBusy("Collecting printer evidence. Check the PowerShell window for any policy prompt.", async delegate
            {
                if (caseId == null) caseId = Guid.NewGuid().ToString("N");
                ++step;
                string stem = step.ToString("D3") + "-" + verb;
                var inputs = new Dictionary<string, string> {
                    { "CASE", caseId }, { "STEP", step.ToString() }, { "ACTION", verb }, { "PREVIOUS", previous ?? "" },
                    { "QUEUE", Combo("Queue").SelectedIndex > 0 ? (string)Combo("Queue").SelectedItem : "" },
                    { "PAPER", PaperCodes[Combo("Paper").SelectedIndex] }, { "PAGE", PageCodes[Combo("Page").SelectedIndex] }
                };
                int exit = await StartKitCommand(@"desktop\Capture.cmd", inputs);
                string findingsFile = Path.Combine(CaseDirectory, stem + ".txt");
                if (File.Exists(findingsFile))
                {
                    previous = stem;
                    awaitingPage = verb == "before-restart";
                    Combo("Page").SelectedIndex = 0;
                    var report = Find<TextBox>("Findings");
                    report.Text = File.ReadAllText(findingsFile);
                    report.Visibility = Visibility.Visible;
                }
                if (exit != 0 || previous != stem) return "Capture did not finish. Check the console message. Any completed evidence is in " + CaseDirectory;
                return awaitingPage ? "Check the printer, select the physical page result, then choose Capture again." : "Capture saved in " + CaseDirectory;
            });
        }

        async Task<int> StartKitCommand(string command, Dictionary<string, string> inputs)
        {
            if (!Program.IsAdministrator()) throw new UnauthorizedAccessException("Open Printenician from an administrator-controlled location as administrator.");
            if (kit == null) kit = Kit.Extract();
            var info = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"), "/d /c \"" + command + "\"");
            info.UseShellExecute = false;
            info.WorkingDirectory = kit;
            if (inputs != null) foreach (var item in inputs) info.EnvironmentVariables["PRINTENICIAN_" + item.Key] = item.Value;
            using (var proc = Process.Start(info))
            {
                await Task.Run((Action)proc.WaitForExit);
                return proc.ExitCode;
            }
        }

        void Export()
        {
            var dialog = new SaveFileDialog { Filter = "ZIP archive|*.zip", FileName = "Printenician-" + caseId + ".zip" };
            if (dialog.ShowDialog(Window) != true) return;
            string destination = Path.GetFullPath(dialog.FileName);
            if (destination.StartsWith(CaseDirectory + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                throw new IOException("Choose a location outside the case folder.");
            string temp = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                ZipFile.CreateFromDirectory(CaseDirectory, temp);
                if (File.Exists(destination)) File.Replace(temp, destination, null);
                else File.Move(temp, destination);
                Status("Case ZIP saved to " + destination);
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }
    }

    internal static class Kit
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool WritePrivateProfileString(string section, string key, string value, string file);

        internal static string Extract()
        {
            // Only elevated tools need a script kit. Inherit the protected Program Files ACL.
            string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Printenician-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(root);
            try
            {
                var assembly = Assembly.GetExecutingAssembly();
                foreach (string resource in assembly.GetManifestResourceNames())
                {
                    if (!resource.StartsWith("kit/", StringComparison.Ordinal)) continue;
                    string dest = Path.Combine(root, resource.Substring(4).Replace('/', Path.DirectorySeparatorChar));
                    Directory.CreateDirectory(Path.GetDirectoryName(dest));
                    using (var source = assembly.GetManifestResourceStream(resource))
                    using (var target = new FileStream(dest, FileMode.CreateNew, FileAccess.Write)) source.CopyTo(target);
                    // Embedded scripts shipped over the internet get the same policy checks as the ZIP.
                    if (dest.EndsWith(".ps1", StringComparison.OrdinalIgnoreCase) &&
                        !WritePrivateProfileString("ZoneTransfer", "ZoneId", "3", dest + ":Zone.Identifier"))
                        throw new Win32Exception(Marshal.GetLastWin32Error());
                }
                return root;
            }
            catch { Directory.Delete(root, true); throw; }
        }
    }
}
