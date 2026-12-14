using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Diagnostics.Eventing.Reader;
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

[assembly: AssemblyVersion("0.2.3.0")]
[assembly: AssemblyProduct("Printenician")]

namespace Printenician
{
    public static class Program
    {
        [STAThread]
        public static void Main(string[] args)
        {
            if (args.Length == 1 && args[0] == "--test-page")
            {
                if (Console.IsInputRedirected && Console.IsOutputRedirected) TestPage.Worker();
                return;
            }
            if (args.Length == 1 && args[0] == "--read-printer-status")
            {
                if (Console.IsOutputRedirected) QueueInventory.WriteWorkerResult();
                return;
            }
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
        readonly bool elevated;
        bool technician;
        ComparisonPanel comparison;
        StaffReport report;
        JobTrace trace;
        readonly Action<ProcessStartInfo> launchElevated;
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

        public Desktop(bool technicianView) : this(technicianView, Program.IsAdministrator(), StartElevated) { }

        internal Desktop(bool technicianView, bool isElevated, Action<ProcessStartInfo> launch)
        {
            elevated = isElevated;
            launchElevated = launch;
            using (var layout = Assembly.GetExecutingAssembly().GetManifestResourceStream("Window.xaml"))
                Window = (Window)XamlReader.Load(layout);
            Find<TextBlock>("AppVersion").Text = "v" + typeof(Desktop).Assembly.GetName().Version.ToString(3);
            Window.MaxHeight = Math.Max(310, SystemParameters.WorkArea.Height - 32);
            Button("Role").Click += delegate { RunSafely(SwitchMode); };
            Button("Refresh").Click += delegate { RefreshDiagnostics(); };
            Button("ChangePrintLog").Click += async delegate { await ChangePrintLog(); };
            Combo("StaffPrinter").SelectionChanged += delegate { ShowPrinterReading(); };
            Button("StaffExport").Click += delegate { RunSafely(ExportStaff); };
            RoutedEventHandler send = async delegate {
                try { await SendTestPage(); } catch (Exception ex) { Status(ex.GetBaseException().Message); }
            };
            Button("SendTest").Click += send;
            Button("StaffSendTest").Click += send;
            Combo("StaffOutcome").ItemsSource = new[] { "Not checked yet", "Yes, it printed correctly", "It printed incorrectly", "No page came out", "The saved file looks correct" };
            Combo("StaffOutcome").SelectionChanged += delegate {
                int index = Combo("StaffOutcome").SelectedIndex;
                if (!technician && trace != null && index >= 0) trace.PhysicalResult = (string)Combo("TestOutcome").Items[index];
            };
            Button("SaveTrace").Click += delegate { RunSafely(SaveTrace); };
            Combo("TestOutcome").ItemsSource = new[] { "Unchecked", "Page printed correctly", "Incorrect output", "No page observed", "File output verified" };
            Combo("TestOutcome").SelectionChanged += delegate {
                if (trace == null) return;
                trace.PhysicalResult = (string)Combo("TestOutcome").SelectedItem;
                ShowTraceGuidance();
            };
            Combo("Queue").SelectionChanged += delegate { UpdateTraceControls(); };
            Combo("Paper").ItemsSource = new[] { "Unknown", "Letter", "A4", "Legal" };
            Combo("Paper").SelectedIndex = 0;
            Combo("Page").ItemsSource = new[] { "Untested", "Printed correctly", "Wrong paper size", "No page printed" };
            Combo("Page").SelectedIndex = 0;
            SetMode(technicianView && elevated);
            Button("Settings").Click += delegate { RunSafely(OpenSettings); };
            Button("Repair").Click += async delegate
            {
                bool preview = elevated && !technician;
                string prompt = preview ? "Simulate a staff restart request? Printing will continue running." :
                    "Restarting briefly interrupts every printer on this PC. Waiting pages may print again. Continue?";
                if (MessageBox.Show(Window, prompt,
                    "Restart printing?", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
                if (preview) { Status("Staff restart simulated. To verify delegated access, run Printenician as the staff member."); return; }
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
                await RunBusy("Console is open.", async delegate
                {
                    int exit = await OpenTechnicianConsole();
                    return exit == 0 ? "Console closed." : "The console ended before completing. Review the message in the console.";
                });
            };
            Window.Closing += delegate(object sender, CancelEventArgs args)
            {
                if (busy) { args.Cancel = true; Status("An operation is in progress. Wait for it to finish before closing."); }
            };
            Window.Closed += delegate
            {
                report = null;
                if (kit != null) { try { Directory.Delete(kit, true); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
            };
            UpdateControls();
        }

        static ProcessStartInfo ElevationRequest()
        {
            return new ProcessStartInfo(typeof(Desktop).Assembly.Location) {
                UseShellExecute = true, Verb = "runas", WorkingDirectory = Environment.SystemDirectory
            };
        }

        static void StartElevated(ProcessStartInfo request)
        {
            using (var child = Process.Start(request))
            {
                if (child == null) throw new InvalidOperationException("Windows could not start Technician mode.");
            }
        }

        void SwitchMode()
        {
            if (busy || (comparison != null && comparison.IsBusy)) { Status("Wait for the current operation to finish before switching modes."); return; }
            if (elevated) { SetMode(!technician); return; }
            try
            {
                launchElevated(ElevationRequest());
                Window.Close();
            }
            catch (Win32Exception ex)
            {
                if (ex.NativeErrorCode != 1223) throw;
                Status("Elevation canceled. Staff mode is still open.");
            }
        }

        void SetMode(bool useTechnician)
        {
            technician = useTechnician;
            Find<StackPanel>("StaffTestResult").Visibility = Visibility.Collapsed;
            var tracePanel = Find<Expander>("TracePanel");
            tracePanel.Visibility = technician ? Visibility.Visible : Visibility.Collapsed;
            tracePanel.IsEnabled = technician;
            trace = null;
            Find<DataGrid>("TraceSteps").ItemsSource = null;
            Find<StackPanel>("TraceResults").Visibility = Visibility.Collapsed;
            Button("Role").Content = technician ? "Technician" : elevated ? "Staff (preview)" : "Staff";
            Button("Role").ToolTip = technician ? "Switch to Staff preview" : "Switch to Technician mode";
            Window.MinHeight = technician ? 390 : 220;
            Window.Width = technician ? 740 : 600;
            var show = technician ? Visibility.Visible : Visibility.Collapsed;
            Button("ChangePrintLog").Visibility = show;
            var workbench = Find<StackPanel>("Workbench");
            var comparePanel = Find<Expander>("Comparison");
            workbench.IsEnabled = comparePanel.IsEnabled = technician;
            Find<StackPanel>("CompareBody").IsEnabled = technician;
            var staff = Find<StackPanel>("StaffDiagnostics");
            staff.Visibility = technician ? Visibility.Collapsed : Visibility.Visible;
            staff.IsEnabled = !technician;
            workbench.Visibility = comparePanel.Visibility = show;
            var hint = Find<TextBlock>("StaffHint");
            hint.Visibility = technician ? Visibility.Collapsed : Visibility.Visible;
            if (elevated) hint.Text = "Preview uses your elevated account. Test pages print normally. Restart printing is simulated.";
            Find<TextBlock>("Status").Visibility = Visibility.Collapsed;
            Find<TextBox>("Findings").Visibility = technician && previous != null ? Visibility.Visible : Visibility.Collapsed;
            if (technician)
            {
                if (comparison == null) comparison = new ComparisonPanel(Window);
                if (Combo("Queue").Items.Count == 0) RefreshQueues();
            }
            var selected = !technician && Combo("Queue").SelectedIndex > 0 ? Combo("Queue").SelectedItem as string : null;
            RefreshDiagnostics(PrinterReading.Key(selected));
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

        void RefreshDiagnostics(string preferredKey = null)
        {
            var snapshot = StaffReport.ReadSystem(technician ? "Technician" : elevated ? "Staff preview (elevated account)" : "Staff");
            var previous = Combo("StaffPrinter").SelectedItem as StaffPrinter;
            string selection = preferredKey ?? (previous == null ? null : previous.Reading.QueueKey);
            snapshot.TestPage = technician ? null : trace;
            report = snapshot;
            ShowDiagnostics(selection);
            UpdateControls();
            if (technician) return;

            // A mode switch or a newer refresh can finish before this bounded provider call.
            Task.Run(delegate {
                var inventory = QueueInventory.Read();
                Window.Dispatcher.BeginInvoke(new Action(delegate {
                    if (report != snapshot) return;
                    snapshot.SetInventory(inventory);
                    ShowDiagnostics(selection);
                    UpdateControls();
                }));
            });
        }

        async Task ChangePrintLog()
        {
            if (!technician || !elevated || busy || !HasLogState) return;
            bool enable = report.OperationalLog == "Disabled";
            await RunBusy("Saving print log setting…", () => Task.Run(delegate {
                using (var channel = new EventLogConfiguration(StaffReport.OperationalChannel))
                {
                    if (channel.IsEnabled != enable)
                    {
                        channel.IsEnabled = enable;
                        channel.SaveChanges();
                    }
                }
                using (var saved = new EventLogConfiguration(StaffReport.OperationalChannel))
                    if (saved.IsEnabled != enable) return "Windows did not retain the requested print log setting.";
                return enable ? "Print log enabled for future jobs on this PC." : "Print log disabled. Existing events are retained.";
            }));
        }

        bool HasLogState { get { return report.OperationalLog == "Enabled" || report.OperationalLog == "Disabled"; } }

        void ShowDiagnostics(string selectedKey)
        {
            Find<TextBlock>("Service").Text = "Print Spooler: " + report.PrintSpooler;
            Find<TextBlock>("PrintLog").Text = "Print Job History: " + report.OperationalLog;
            Button("ChangePrintLog").Content = HasLogState
                ? (report.OperationalLog == "Enabled" ? "Disable print log" : "Enable print log") : "Change print log";
            if (technician) return;
            var picker = Combo("StaffPrinter");
            picker.ItemsSource = report.Picker;
            picker.SelectedItem = report.Picker.Find(p => p.Reading.QueueKey == selectedKey);
            if (picker.SelectedIndex < 0 && picker.Items.Count == 1) picker.SelectedIndex = 0;
            picker.Visibility = picker.Items.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
            var label = Find<Label>("StaffPrinterLabel");
            label.Visibility = picker.Visibility;
            label.Content = picker.Items.Count > 1 ? "Choose the affected printer" : "Affected printer";
            string inventoryText;
            if (report.QueueInventoryStatus == "Not checked") inventoryText = "Finding your printers…";
            else if (report.QueueInventoryStatus != "OK") inventoryText = "Printer lookup: " + report.QueueInventoryStatus + ". Use Refresh status to try again.";
            else if (picker.Items.Count == 0) inventoryText = "No printers found. Use Open printers to check the installation, then Refresh status.";
            else inventoryText = "Visible printers: " + report.VisibleQueueCount;
            Find<TextBlock>("StaffInventory").Text = inventoryText;
            ShowPrinterReading();
        }

        void ShowPrinterReading()
        {
            var item = Combo("StaffPrinter").SelectedItem as StaffPrinter;
            if (report == null) return;
            report.SelectedQueueKey = item == null ? null : item.Reading.QueueKey;
            var text = Find<TextBlock>("StaffReading");
            UpdateTraceControls();
            if (item == null) { text.Text = ""; return; }
            var r = item.Reading;
            text.Text = "Windows queue status: " + (r.Status ?? "Unavailable") +
                "\nQueued jobs: " + (r.QueuedJobs.HasValue ? r.QueuedJobs.Value.ToString() : "Unavailable") +
                "\nDriver: " + (r.Driver ?? "Unavailable") + "\nPort: " + (r.Port ?? "Unavailable");
        }

        void ExportStaff()
        {
            if (technician || busy) return;
            var dialog = new SaveFileDialog { Title = "Save report for IT", Filter = "Printer status report (*.json)|*.json",
                FileName = "Printenician-status-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".json", DefaultExt = ".json" };
            if (dialog.ShowDialog(Window) != true) return;
            report.Export(dialog.FileName);
            Status("Printer status report saved to " + dialog.FileName);
        }

        void UpdateControls()
        {
            UpdateTraceControls();
            bool hasCapture = previous != null;
            foreach (string name in new[] { "Role", "Refresh", "Settings", "Repair" }) Button(name).IsEnabled = !busy;
            foreach (string name in new[] { "Advanced", "Healthy", "Incident", "Again", "Export", "NewCase" }) Button(name).IsEnabled = technician && !busy;
            Button("ChangePrintLog").IsEnabled = technician && !busy && HasLogState;
            bool inventoryReady = report != null && report.QueueInventoryStatus != "Not checked";
            Button("Refresh").IsEnabled = !busy && (technician || inventoryReady);
            Button("StaffExport").IsEnabled = Combo("StaffPrinter").IsEnabled = !technician && !busy && inventoryReady;
            Combo("Queue").IsEnabled = Combo("Paper").IsEnabled = !busy && !hasCapture;
            Combo("Page").IsEnabled = !busy;
            Button("Healthy").Visibility = Button("Incident").Visibility = hasCapture ? Visibility.Collapsed : Visibility.Visible;
            Find<StackPanel>("Followup").Visibility = hasCapture ? Visibility.Visible : Visibility.Collapsed;
            Find<ProgressBar>("Progress").Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
        }

        string TestDestination()
        {
            if (technician) return Combo("Queue").SelectedIndex > 0 ? Combo("Queue").SelectedItem as string : null;
            var printer = Combo("StaffPrinter").SelectedItem as StaffPrinter;
            return printer == null ? null : printer.Name;
        }

        void UpdateTraceControls()
        {
            string printer = TestDestination();
            Find<TextBlock>("TraceTarget").Text = printer != null ? "Send one test page to " + printer + "." :
                technician ? "Select a printer above to send a test page." : "Refresh status and select the affected printer above.";
            Button("SendTest").IsEnabled = technician && !busy && printer != null;
            Button("StaffSendTest").IsEnabled = !technician && !busy && printer != null;
            Combo("StaffOutcome").IsEnabled = !technician && !busy && trace != null;
            Button("SaveTrace").IsEnabled = Combo("TestOutcome").IsEnabled = technician && !busy && trace != null;
        }

        async Task SendTestPage()
        {
            string printer = TestDestination();
            if (busy || printer == null) return;
            string output = null;
            // Prompt for the PDF destination in our window before entering the driver.
            var staffPrinter = Combo("StaffPrinter").SelectedItem as StaffPrinter;
            string driver = !technician && staffPrinter != null ? staffPrinter.Reading.Driver : null;
            if (technician)
                using (var key = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Print\Printers\" + printer))
                    if (key != null) driver = key.GetValue("Printer Driver") as string;
            if (string.Equals(driver, "Microsoft Print To PDF", StringComparison.OrdinalIgnoreCase))
            {
                var dialog = new SaveFileDialog { Title = "Save test page PDF", Filter = "PDF file (*.pdf)|*.pdf", FileName = "Printenician-test.pdf" };
                if (dialog.ShowDialog(Window) != true) return;
                output = dialog.FileName;
            }
            await TracePage(printer, output);
        }

        async Task TracePage(string printer, string output)
        {
            trace = new JobTrace(printer, technician ? "Technician" : elevated ? "Staff preview" : "Staff");
            var grid = Find<DataGrid>("TraceSteps");
            var pipeline = Find<ItemsControl>("TracePipeline");
            var finding = Find<TextBlock>("TraceFinding");
            if (technician)
            {
                Combo("TestOutcome").SelectedIndex = 0;
                grid.ItemsSource = trace.Steps;
                ShowTraceGuidance();
                pipeline.ItemsSource = trace.Pipeline();
                Find<TextBlock>("TraceCaption").Text = "Test job on " + printer;
                finding.Text = "Watching the test job…";
                Find<StackPanel>("TraceResults").Visibility = Visibility.Visible;
            }
            else
            {
                report.TestPage = trace;
                Combo("StaffOutcome").SelectedIndex = 0;
                Find<Label>("StaffOutcomeLabel").Content = "Did the test page print correctly on " + printer + "?";
                Find<StackPanel>("StaffTestResult").Visibility = Visibility.Collapsed;
            }
            await RunBusy(technician ? "Tracking the test page…" : "Sending and checking the test page…", async delegate {
                try
                {
                    await Task.Run(() => JobTrace.RunWorker(printer, output, step => Window.Dispatcher.Invoke(new Action(delegate {
                        trace.Record(step);
                        if (technician) { pipeline.ItemsSource = trace.Pipeline(); grid.ScrollIntoView(step); }
                    }))));
                }
                catch (Exception ex) { trace.Record(new TraceStep(DateTime.UtcNow.ToString("o"), "Trace worker", "Failed", StaffReport.Failure(ex))); }
                if (!technician)
                {
                    Find<StackPanel>("StaffTestResult").Visibility = Visibility.Visible;
                    return "Choose the test page result. Use Save report for IT if you need help.";
                }
                finding.Text = trace.Finding();
                ShowTraceGuidance();
                return "Test observation finished. Record the output you saw.";
            }, false);
        }

        void ShowTraceGuidance()
        {
            var checks = trace.NextChecks();
            Find<ItemsControl>("NextChecks").ItemsSource = checks;
            Find<Border>("TraceGuidance").Visibility = checks.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        }

        void SaveTrace()
        {
            if (trace == null || busy) return;
            var dialog = new SaveFileDialog { Title = "Save job trace", Filter = "Job trace (*.json)|*.json",
                FileName = "Printenician-trace-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".json" };
            if (dialog.ShowDialog(Window) != true) return;
            trace.Export(dialog.FileName);
            Status("Job trace saved to " + dialog.FileName);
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

        async Task RunBusy(string message, Func<Task<string>> work, bool refreshSystem = true)
        {
            if (busy) return;
            busy = true;
            UpdateControls();
            Status(message);
            try { Status(await work()); }
            catch (Exception ex) { Status(ex.GetBaseException().Message); }
            finally { busy = false; UpdateControls(); if (refreshSystem) RefreshDiagnostics(); }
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
            await RunBusy("Collecting printer evidence…", async delegate
            {
                if (caseId == null) caseId = Guid.NewGuid().ToString("N");
                ++step;
                string stem = step.ToString("D3") + "-" + verb;
                var inputs = new Dictionary<string, string> {
                    { "CASE", caseId }, { "STEP", step.ToString() }, { "ACTION", verb }, { "PREVIOUS", previous ?? "" },
                    { "QUEUE", Combo("Queue").SelectedIndex > 0 ? (string)Combo("Queue").SelectedItem : "" },
                    { "PAPER", PaperCodes[Combo("Paper").SelectedIndex] }, { "PAGE", PageCodes[Combo("Page").SelectedIndex] }
                };
                string root = GetKit();
                string error = null;
                try
                {
                    await Task.Run(delegate { CaptureWorker.Run(root, inputs, question =>
                        Window.Dispatcher.Invoke(new Func<bool>(() => ConfirmCapture(question)))); });
                }
                catch (OperationCanceledException) { --step; return "Canceled before capture. You can try again."; }
                catch (Exception ex) { error = ex.GetBaseException().Message; }
                string findingsFile = Path.Combine(CaseDirectory, stem + ".txt");
                string restartResult = null;
                if (File.Exists(findingsFile))
                {
                    previous = stem;
                    awaitingPage = verb == "before-restart";
                    Combo("Page").SelectedIndex = 0;
                    var report = Find<TextBox>("Findings");
                    string[] findings = File.ReadAllLines(findingsFile);
                    report.Text = string.Join(Environment.NewLine, findings);
                    if (awaitingPage && findings.Length > 0) restartResult = findings[findings.Length - 1];
                    report.Visibility = Visibility.Visible;
                }
                if (error != null) return error + (previous == stem ? " Evidence saved in " + CaseDirectory : "");
                if (previous != stem) return "Windows finished without saving findings. Try capturing again.";
                return awaitingPage ? restartResult + " Select the physical page result, then choose Capture again." : "Capture saved in " + CaseDirectory;
            });
        }

        bool ConfirmCapture(string question)
        {
            bool policy = question.StartsWith("policy ", StringComparison.Ordinal);
            string message = policy
                ? "Windows restricts scripts on this PC. Use " + question.Substring(7) +
                  " for this operation? The setting expires when the operation finishes."
                : "Windows verified the Princeton University signature. Add this signing certificate to your Windows account's Trusted Publishers? " +
                  "This also approves other scripts signed with this certificate until you or IT remove it.\n\nCertificate thumbprint: " + question.Substring(10);
            return MessageBox.Show(Window, message, policy ? "Allow printer diagnostics?" : "Trust Princeton University?",
                MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) == MessageBoxResult.Yes;
        }

        string GetKit()
        {
            if (!technician || !Program.IsAdministrator()) throw new UnauthorizedAccessException("Open Printenician from an administrator-controlled location as administrator.");
            if (kit == null) kit = Kit.Extract();
            return kit;
        }

        async Task<int> OpenTechnicianConsole()
        {
            var info = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "cmd.exe"), "/d /c \"Printer Technician.cmd\"");
            info.WorkingDirectory = GetKit();
            info.UseShellExecute = false;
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
