using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.ServiceProcess;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Markup;
using Microsoft.Win32;

[assembly: AssemblyVersion("0.5.0.0")]
[assembly: AssemblyProduct("PrintRx")]

namespace PrintRx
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
            if (args.Length == 1 && args[0] == "--mcp")
            {
                Environment.ExitCode = McpServer.Start();
                return;
            }
            bool prepare = args.Length == 1 && (args[0] == "--prepare-healthy" || args[0] == "--prepare-incident");
            if (args.Length > 0 && !prepare)
            {
                Environment.ExitCode = ConsoleApp.Start(args);
                return;
            }
            try
            {
                var app = new Application();
                var desktop = new Desktop(IsAdministrator());
                if (!prepare) desktop.Window.ContentRendered += delegate { desktop.CheckForUpdates(false); };
                if (prepare && IsAdministrator())
                    desktop.PrepareCapture(args[0] == "--prepare-healthy");
                app.Run(desktop.Window);
            }
            catch (Exception ex) { MessageBox.Show(ex.Message, "PrintRx"); }
        }

        internal static bool IsAdministrator()
        {
            using (var identity = WindowsIdentity.GetCurrent())
                return new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
        }

        internal static string InstalledPath
        {
            get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "PrintRx", "PrintRx.exe"); }
        }

        internal const string ElevationRefusal = @"Technician mode opens only from a copy that IT controls. Ask IT to install PrintRx at C:\Program Files\PrintRx\PrintRx.exe.";

        // Choose the executable a technician approves in the Windows elevation prompt. A copy that
        // the signed-in account can replace would let code running as that account become administrator.
        internal static string ElevationTarget()
        {
            if (IsAdminControlled(InstalledPath)) return InstalledPath;
            throw new UnauthorizedAccessException(ElevationRefusal);
        }

        static readonly SecurityIdentifier[] Trusted = {
            new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
            new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null),
            new SecurityIdentifier("S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464") // TrustedInstaller
        };

        const FileSystemRights Mutating = FileSystemRights.WriteData | FileSystemRights.AppendData | FileSystemRights.WriteExtendedAttributes |
            FileSystemRights.DeleteSubdirectoriesAndFiles | FileSystemRights.WriteAttributes | FileSystemRights.Delete |
            FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership;

        // True when only SYSTEM, Administrators and TrustedInstaller own or can change the file
        // and every folder above it, excluding the volume root. Folder location alone is not
        // enough because IT can grant Users write access below Program Files.
        internal static bool IsAdminControlled(string path)
        {
            try
            {
                var file = new FileInfo(Path.GetFullPath(path));
                if (!file.Exists || (file.Attributes & FileAttributes.ReparsePoint) != 0) return false;
                if (!Protected(file.GetAccessControl())) return false;
                for (var dir = file.Directory; dir != null && dir.Parent != null; dir = dir.Parent)
                    if ((dir.Attributes & FileAttributes.ReparsePoint) != 0 || !Protected(dir.GetAccessControl())) return false;
                return true;
            }
            catch (Exception) { return false; } // Unknown ownership or access is never treated as protected.
        }

        static bool Protected(FileSystemSecurity security)
        {
            var owner = (SecurityIdentifier)security.GetOwner(typeof(SecurityIdentifier));
            if (!Trusted.Contains(owner)) return false;
            foreach (FileSystemAccessRule rule in security.GetAccessRules(true, true, typeof(SecurityIdentifier)))
            {
                if (rule.AccessControlType != AccessControlType.Allow || (rule.PropagationFlags & PropagationFlags.InheritOnly) != 0) continue;
                if ((rule.FileSystemRights & Mutating) != 0 && !Trusted.Contains((SecurityIdentifier)rule.IdentityReference)) return false;
            }
            return true;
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
        bool busy;
        bool checking;
        Version available;
        DriverTrial drivers;
        PrintCase current = new PrintCase();
        string kit;
        internal static readonly string[] OnsetCodes = { "None", "Unknown", "WakeOrDock", "DuringPrinting" };
        internal static readonly string[] PageCodes = { "Untested", "PrintedCorrectly", "WrongPaper", "NoPage" };
        internal static readonly string[] PaperCodes = { "Unspecified", "Letter", "A4", "Legal" };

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
            Button("CheckUpdates").Click += delegate { CheckForUpdates(true); };
            Button("DismissUpdate").Click += delegate { Find<Border>("UpdateBar").Visibility = Visibility.Collapsed; };
            Button("InstallUpdate").Click += async delegate { await InstallUpdate(); };
            Window.MaxHeight = Math.Max(310, SystemParameters.WorkArea.Height - 32);
            Button("Role").Click += delegate { RunSafely(SwitchMode); };
            Button("Refresh").Click += async delegate {
                RefreshDiagnostics();
                if (!technician) return;
                var inspected = drivers;
                ResetDriverPanel();
                await queueLoad;
                if (inspected != null && inspected.Printer == TestDestination() && !busy) await DriverOperation(false);
            };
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
            Combo("Queue").SelectionChanged += delegate {
                if (changingList) return;
                explicitQueue = true;
                ResetDriverPanel();
                UpdateTraceControls();
            };
            Combo("Queue").DropDownClosed += delegate { explicitQueue = true; };
            Combo("DriverB").SelectionChanged += delegate { UpdateDriverControls(); };
            Button("InstallDriver").Click += async delegate { await InstallDriver(); };
            Button("ReadDrivers").Click += async delegate { await DriverOperation(false); };
            Button("SwitchDriver").Click += async delegate { if (drivers != null && !drivers.Active) await DriverOperation(true); };
            Button("RestoreDriver").Click += async delegate { if (drivers != null && drivers.Active) await DriverOperation(true); };
            Combo("Paper").ItemsSource = new[] { "Unknown", "Letter", "A4", "Legal" };
            Combo("Paper").SelectedIndex = 0;
            Combo("Onset").ItemsSource = new[] { "None", "Unknown", "After wake or docking", "During printing" };
            Combo("Onset").SelectedIndex = 0;
            Button("AttachQueue").Click += async delegate { if (technician && !busy) await AttachQueue(); };
            Button("SetupAccess").Click += async delegate { await ConfigureAccess(false); };
            Button("RemoveAccess").Click += async delegate { await ConfigureAccess(true); };
            Button("NativeSample").Click += async delegate {
                if (!technician || busy) return;
                var dialog = new SaveFileDialog { Filter = "Text report|*.txt", FileName = "PrintRx-native-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".txt" };
                if (dialog.ShowDialog(Window) != true) return;
                await RunBusy("Collecting native checks…", () => Task.Run(delegate {
                    File.WriteAllText(dialog.FileName, TechnicianTools.NativeSample(GetKit()));
                    return "Native checks saved to " + dialog.FileName;
                }));
            };
            Button("Devices").Click += delegate { if (technician && !busy) RunSafely(() => TechnicianTools.OpenTool(true)); };
            Button("Events").Click += delegate { if (technician && !busy) RunSafely(() => TechnicianTools.OpenTool(false)); };
            Combo("Page").ItemsSource = new[] { "Untested", "Printed correctly", "Wrong paper size", "No page printed" };
            Combo("Page").SelectedIndex = 0;
            var tabs = Find<TabControl>("TechTabs");
            tabs.SelectionChanged += delegate(object sender, SelectionChangedEventArgs args) {
                if (args.OriginalSource != tabs) return;
                if (tabs.SelectedItem == Find<TabItem>("DriverPanel")) Place("TracePanel", "DriverTestHost");
                else if (tabs.SelectedItem == Find<TabItem>("DiagnosticsTab")) Place("TracePanel", "DiagnosticTestHost");
            };
            SetMode(technicianView && elevated);
            Button("Settings").Click += delegate { RunSafely(OpenSettings); };
            Button("Repair").Click += async delegate
            {
                bool preview = elevated && !technician;
                string prompt = preview ? "Simulate a staff restart request? Printing will continue running." :
                    "Restarting briefly interrupts every printer on this PC. Waiting pages may print again. Continue?";
                if (MessageBox.Show(Window, prompt,
                    "Restart printing?", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
                if (preview) { Status("Staff restart simulated. To verify delegated access, run PrintRx as the staff member."); return; }
                if (technician) await Capture("before-restart");
                else await RunBusy("Waiting for the printing service...", delegate { return Task.Run((Func<string>)RestartAsStaff); }, verifyRestart: true);
            };
            Button("Healthy").Click += async delegate { await Capture("healthy"); };
            Button("Incident").Click += async delegate { await Capture("incident"); };
            Button("Again").Click += async delegate { await Capture(current.AwaitingPage ? "after-restart" : "observation"); };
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
                try { Kit.Release(kit); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            };
            UpdateControls();
        }

        void UpdateNotice(string message, bool offer)
        {
            Find<TextBlock>("UpdateMessage").Text = message;
            Button("InstallUpdate").Visibility = offer ? Visibility.Visible : Visibility.Collapsed;
            Find<Border>("UpdateBar").Visibility = Visibility.Visible;
        }

        internal async void CheckForUpdates(bool manual)
        {
            if (checking || busy) return;
            bool enabled;
            try { enabled = Updates.Enabled; }
            catch (InvalidOperationException ex) { UpdateNotice(ex.Message, false); return; }
            if (!enabled)
            {
                if (manual) UpdateNotice("IT manages updates on this PC.", false);
                return;
            }
            available = null;
            checking = true;
            try
            {
                if (manual) UpdateNotice("Checking for updates…", false);
                var latest = await Task.Run(() => Updates.Latest());
                if (!Window.IsVisible) return;
                ShowRelease(latest, manual);
            }
            catch (Exception)
            {
                if (manual) UpdateNotice("Could not check for updates. Check your connection and try again.", false);
            }
            finally { checking = false; }
        }

        internal void ShowRelease(Version latest, bool manual)
        {
            if (latest <= Updates.Current)
            {
                if (manual) UpdateNotice("PrintRx is up to date.", false);
                return;
            }
            available = latest;
            bool install = (!elevated || technician) && Updates.CanInstall(typeof(Desktop).Assembly.Location, elevated);
            string message = "PrintRx v" + latest.ToString(3) + " is available.";
            UpdateNotice(install ? message : message + " Ask IT to update this copy.", install);
        }

        async Task InstallUpdate()
        {
            if (available == null || busy || checking || (elevated && !technician)) return;
            if (comparison != null && comparison.IsBusy) { UpdateNotice("Finish the case comparison first.", true); return; }
            if (MessageBox.Show(Window, "Restart PrintRx to install v" + available.ToString(3) +
                "? Save any test results or comparisons you need before continuing. Saved cases stay on this PC.",
                "Update PrintRx", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
            busy = true;
            UpdateControls();
            Find<TabControl>("TechTabs").IsEnabled = false;
            Button("DismissUpdate").IsEnabled = false;
            UpdateNotice("Downloading and verifying PrintRx…", false);
            try
            {
                await Task.Run(() => Updates.Install(available));
                busy = false;
                Window.Close();
            }
            catch (Exception ex)
            {
                busy = false;
                UpdateControls();
                Button("DismissUpdate").IsEnabled = true;
                Find<TabControl>("TechTabs").IsEnabled = technician;
                UpdateNotice(ex is InvalidDataException ? ex.Message : "Update failed. Try again or ask IT for help.", true);
            }
        }

        static ProcessStartInfo ElevationRequest()
        {
            return new ProcessStartInfo(Program.ElevationTarget()) {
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

        void Place(string panelName, string hostName)
        {
            var panel = Find<StackPanel>(panelName);
            var host = Find<StackPanel>(hostName);
            var previous = (Panel)panel.Parent;
            if (previous == host) return;
            previous.Children.Remove(panel);
            host.Children.Insert(0, panel);
        }

        internal void PrepareCapture(bool healthy)
        {
            Status(healthy ? "Choose the printer and select Capture healthy baseline." :
                "Choose the printer and when the fault was first noticed, then select Capture incident.");
            Window.ContentRendered += delegate { if (healthy) Button("Healthy").Focus(); else Combo("Onset").Focus(); };
        }

        void SetMode(bool useTechnician)
        {
            technician = useTechnician;
            lastSuccess = null;
            Find<TextBlock>("Recovery").Visibility = Visibility.Collapsed;
            if (available != null && Find<Border>("UpdateBar").Visibility == Visibility.Visible) ShowRelease(available, false);
            ResetDriverPanel();
            Find<StackPanel>("StaffTestResult").Visibility = Visibility.Collapsed;
            Place("Overview", technician ? "DiagnosticsHost" : "StaffHost");
            Find<Expander>("Timeline").IsExpanded = false;
            trace = null;
            Find<DataGrid>("TraceSteps").ItemsSource = null;
            Find<StackPanel>("TraceResults").Visibility = Visibility.Collapsed;
            Button("Role").Content = technician ? "Technician" : elevated ? "Staff (preview)" : "Staff";
            Button("Role").ToolTip = technician ? "Switch to Staff preview" : "Switch to Technician mode";
            Window.MinHeight = technician ? 390 : 220;
            Window.Width = technician ? 740 : 600;
            var show = technician ? Visibility.Visible : Visibility.Collapsed;
            Button("ChangePrintLog").Visibility = show;
            Window.SizeToContent = technician ? SizeToContent.Manual : SizeToContent.Height;
            if (technician) Window.Height = Math.Min(720, Window.MaxHeight);
            var tabs = Find<TabControl>("TechTabs");
            tabs.Visibility = Find<DockPanel>("TechnicianContext").Visibility = show;
            tabs.IsEnabled = Find<StackPanel>("CompareBody").IsEnabled = technician;
            foreach (TabItem tab in tabs.Items) tab.IsEnabled = technician;
            tabs.SelectedIndex = 0;
            var staff = Find<ScrollViewer>("StaffScreen");
            Find<StackPanel>("StaffDiagnostics").Visibility = staff.Visibility = technician ? Visibility.Collapsed : Visibility.Visible;
            staff.IsEnabled = !technician;
            var hint = Find<TextBlock>("StaffHint");
            hint.Visibility = technician ? Visibility.Collapsed : Visibility.Visible;
            if (elevated) hint.Text = "Preview uses your elevated account. Test pages print normally. Restart printing is simulated.";
            Find<TextBlock>("Status").Visibility = Visibility.Collapsed;
            Find<TextBox>("Findings").Visibility = technician && current.Previous != null ? Visibility.Visible : Visibility.Collapsed;
            if (technician)
            {
                if (comparison == null) comparison = new ComparisonPanel(Window);
            }
            var selected = !technician && Combo("Queue").SelectedIndex > 0 ? Combo("Queue").SelectedItem as string : null;
            RefreshDiagnostics(PrinterReading.Key(selected));
        }

        const string WholePc = "Whole PC / missing printer";
        int queueRefresh;
        string lastSuccess;
        bool changingList, explicitQueue;
        Dictionary<string, string> queueDrivers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        Task queueLoad = Task.FromResult(0);

        // Show registered queues at once, then add per-user connections from the print system.
        // A stalled print provider delays only the second step and never blocks the window.
        Task RefreshQueues(bool reset = false)
        {
            if (!technician) return queueLoad;
            var registered = QueueInventory.Registered();
            queueDrivers.Clear();
            ShowTrialWarning(DriverTrial.RecoveryFolder, registered);
            ShowQueues(QueueInventory.Merge(registered, new string[0]), !reset);
            int generation = ++queueRefresh;
            queueLoad = Task.Run(() => QueueInventory.Read()).ContinueWith(read => Window.Dispatcher.InvokeAsync(delegate {
                if (generation != queueRefresh || !technician) return;
                ApplyQueues(registered, read.Result);
            }).Task).Unwrap();
            return queueLoad;
        }

        void ApplyQueues(string[] registered, QueueInventory inventory)
        {
            if (report == null) return;
            report.SetInventory(inventory);
            var printers = inventory.Printers;
            queueDrivers = printers.Where(p => p.Reading != null && p.Reading.Driver != null)
                .GroupBy(p => p.Name, StringComparer.OrdinalIgnoreCase).ToDictionary(g => g.Key, g => g.First().Reading.Driver, StringComparer.OrdinalIgnoreCase);
            var names = QueueInventory.Merge(registered, printers.Select(p => p.Name));
            ShowQueues(names, true);
            ShowDiagnostics(null);
            ShowTrialWarning(DriverTrial.RecoveryFolder, names);
        }

        void ShowTrialWarning(string folder, string[] names)
        {
            string warning = DriverTrial.Warning(folder, names, queueDrivers);
            Find<TextBlock>("TrialWarning").Text = warning ?? "";
            Find<Border>("TrialBanner").Visibility = warning == null ? Visibility.Collapsed : Visibility.Visible;
        }

        void ShowQueues(string[] found, bool keepSelection)
        {
            var combo = Combo("Queue");
            if (!keepSelection) explicitQueue = false;
            string before = combo.SelectedItem as string;
            string selected = keepSelection && (explicitQueue || current.Previous != null || busy) ? before : null;
            var names = new List<string> { WholePc };
            names.AddRange(found);
            // An open case stays bound to its queue even if the queue disappears from both sources.
            if (selected != null && !names.Contains(selected, StringComparer.OrdinalIgnoreCase)) names.Add(selected);
            if (combo.Items.Cast<string>().SequenceEqual(names) && keepSelection && selected != null) return;
            changingList = true;
            try
            {
                combo.ItemsSource = names;
                if (selected != null) combo.SelectedItem = names.First(n => string.Equals(n, selected, StringComparison.OrdinalIgnoreCase));
                else combo.SelectedIndex = names.Count == 2 ? 1 : 0;
            }
            finally { changingList = false; }
            if (before != combo.SelectedItem as string) ResetDriverPanel();
            UpdateTraceControls();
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
            if (technician) { RefreshQueues(); return; }

            // A mode switch or a newer refresh can finish before this bounded provider call.
            queueLoad = Task.Run(() => QueueInventory.Read()).ContinueWith(read => Window.Dispatcher.InvokeAsync(delegate {
                if (report != snapshot) return;
                snapshot.SetInventory(read.Result);
                ShowDiagnostics(selection);
                UpdateControls();
            }).Task).Unwrap();
        }

        async Task ChangePrintLog()
        {
            if (!technician || !elevated || busy || !HasLogState) return;
            bool enable = report.OperationalLog == "Disabled";
            await RunBusy("Saving print log setting…", () => Task.Run(() => TechnicianTools.SetLog(enable)));
        }

        bool HasLogState { get { return report.OperationalLog == "Enabled" || report.OperationalLog == "Disabled"; } }

        void ShowDiagnostics(string selectedKey)
        {
            if (report.InventoryUtc != null)
                lastSuccess = DateTime.Parse(report.InventoryUtc, null, System.Globalization.DateTimeStyles.RoundtripKind).ToLocalTime().ToString("G");
            string state = report.QueueInventoryStatus;
            string suffix = state == "OK" ? "" : state == "Not checked" ? " · Refreshing…" : " · " + state;
            Find<TextBlock>("LastRefresh").Text = "Last successful printer refresh: " + (lastSuccess ?? "None this session") + suffix;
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
                FileName = "PrintRx-status-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".json", DefaultExt = ".json" };
            if (dialog.ShowDialog(Window) != true) return;
            report.Export(dialog.FileName, true);
            Status("Printer status report saved to " + dialog.FileName);
        }

        void UpdateControls()
        {
            UpdateTraceControls();
            bool hasCapture = current.Previous != null;
            foreach (string name in new[] { "Role", "Refresh", "Settings", "Repair" }) Button(name).IsEnabled = !busy;
            foreach (string name in new[] { "Advanced", "Healthy", "Incident", "Again", "Export", "NewCase" }) Button(name).IsEnabled = technician && !busy;
            Button("InstallUpdate").IsEnabled = !busy;
            Button("ChangePrintLog").IsEnabled = technician && !busy && HasLogState;
            bool inventoryReady = report != null && report.QueueInventoryStatus != "Not checked";
            Button("Refresh").IsEnabled = !busy && (technician || inventoryReady);
            Button("StaffExport").IsEnabled = Combo("StaffPrinter").IsEnabled = !technician && !busy && inventoryReady;
            Button("AttachQueue").Visibility = hasCapture && string.IsNullOrEmpty(current.Queue) ? Visibility.Visible : Visibility.Collapsed;
            foreach (string name in new[] { "SetupAccess", "RemoveAccess", "NativeSample", "Events", "Devices", "AttachQueue" })
                Button(name).IsEnabled = technician && !busy;
            Combo("Queue").IsEnabled = Combo("Onset").IsEnabled = Combo("Paper").IsEnabled = !busy && !hasCapture;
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
            UpdateDriverControls();
            string printer = TestDestination();
            Find<TextBlock>("TraceTarget").Text = printer != null ? "Send one test page to " + printer + "." :
                technician ? "Select a printer above to send a test page." : "Refresh status and select the affected printer above.";
            Button("SendTest").IsEnabled = technician && !busy && printer != null;
            Button("StaffSendTest").IsEnabled = !technician && !busy && printer != null;
            Combo("StaffOutcome").IsEnabled = !technician && !busy && trace != null;
            Button("SaveTrace").IsEnabled = Combo("TestOutcome").IsEnabled = technician && !busy && trace != null;
        }

        void ResetDriverPanel()
        {
            drivers = null;
            Combo("DriverB").ItemsSource = null;
            Find<TextBlock>("DriverStatus").Text = "Select a printer and read its installed drivers.";
            UpdateDriverControls();
        }

        void UpdateDriverControls()
        {
            bool selected = technician && TestDestination() != null;
            bool ready = selected && drivers != null && drivers.Printer == TestDestination();
            bool choose = ready && !drivers.Active && drivers.Candidates.Length > 0;
            Button("InstallDriver").IsEnabled = technician && elevated && !busy;
            Button("ReadDrivers").IsEnabled = selected && !busy;
            Combo("DriverB").Visibility = Find<Label>("DriverBLabel").Visibility = Button("SwitchDriver").Visibility = choose ? Visibility.Visible : Visibility.Collapsed;
            Combo("DriverB").IsEnabled = choose && !busy;
            Button("SwitchDriver").IsEnabled = choose && !busy && Combo("DriverB").SelectedIndex >= 0;
            Button("RestoreDriver").Visibility = ready && drivers.Active ? Visibility.Visible : Visibility.Collapsed;
            Button("RestoreDriver").IsEnabled = ready && drivers.Active && !busy;
        }

        async Task InstallDriver()
        {
            if (!technician || !elevated || busy) return;
            ResetDriverPanel();
            var label = Find<TextBlock>("DriverStatus");
            label.Text = "Finish or cancel the Windows Add Printer Driver Wizard to continue.";
            bool closed = false;
            await RunBusy(label.Text, async delegate {
                try
                {
                    await Task.Run((Action)TechnicianTools.InstallDriver);
                    closed = true;
                    label.Text = "Wizard closed. Select a printer to read its drivers.";
                }
                catch (Exception ex) { label.Text = ex.GetBaseException().Message; }
                return label.Text;
            }, false);
            if (closed && TestDestination() != null) await DriverOperation(false);
        }

        async Task DriverOperation(bool change)
        {
            string printer = TestDestination();
            if (!technician || !elevated || busy || printer == null) return;
            DriverTrial saved = drivers;
            string target = Combo("DriverB").SelectedItem as string;
            if (change && (saved == null || saved.Printer != printer || (!saved.Active && target == null))) return;
            if (change && MessageBox.Show(Window, saved.Confirmation(target), "Driver A/B test",
                MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
            var label = Find<TextBlock>("DriverStatus");
            label.Text = change ? "Updating the selected queue…" : "Reading installed drivers…";
            await RunBusy(label.Text, async delegate {
                try
                {
                    Func<string,bool> policy = question => Window.Dispatcher.Invoke(() => ConfirmCapture(question));
                    var result = await Task.Run(delegate {
                        string root = GetKit();
                        return change ? saved.Change(root, target, policy) : DriverTrial.Read(root, printer, policy);
                    });
                    drivers = result;
                    Combo("DriverB").ItemsSource = result.Candidates;
                    Combo("DriverB").SelectedIndex = -1;
                    label.Text = result.Description();
                    return !change ? "Driver information refreshed." : saved.Active ? "Driver A and its saved defaults were restored." : "Driver B is active. Send the second test page.";
                }
                catch (Exception ex)
                {
                    ResetDriverPanel();
                    label.Text = ex.GetBaseException().Message + " Read drivers to check the current driver and recovery options.";
                    return label.Text;
                }
            });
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
            {
                using (var key = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Print\Printers\" + printer))
                    if (key != null) driver = key.GetValue("Printer Driver") as string;
                // Network connections have no machine registration. Use the print system's reading.
                if (driver == null) queueDrivers.TryGetValue(printer, out driver);
            }
            if (string.Equals(driver, "Microsoft Print To PDF", StringComparison.OrdinalIgnoreCase))
            {
                var dialog = new SaveFileDialog { Title = "Save test page PDF", Filter = "PDF file (*.pdf)|*.pdf", FileName = "PrintRx-test.pdf" };
                if (dialog.ShowDialog(Window) != true) return;
                output = dialog.FileName;
            }
            await TracePage(printer, output, driver);
        }

        async Task TracePage(string printer, string output, string driver)
        {
            trace = new JobTrace(printer, technician ? "Technician" : elevated ? "Staff preview" : "Staff") { DriverBeforeTest = driver };
            var grid = Find<DataGrid>("TraceSteps");
            var pipeline = Find<ItemsControl>("TracePipeline");
            var finding = Find<TextBlock>("TraceFinding");
            if (technician)
            {
                Combo("TestOutcome").SelectedIndex = 0;
                grid.ItemsSource = trace.Steps;
                ShowTraceGuidance();
                pipeline.ItemsSource = trace.Pipeline();
                Find<TextBlock>("TraceCaption").Text = "Test job on " + printer + (driver == null ? "" : " · " + driver);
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
                FileName = "PrintRx-trace-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".json" };
            if (dialog.ShowDialog(Window) != true) return;
            trace.Export(dialog.FileName, true);
            Status("Job trace saved to " + dialog.FileName);
        }

        void ResetCase()
        {
            current = new PrintCase();
            Combo("Onset").SelectedIndex = 0;
            Combo("Page").SelectedIndex = 0;
            Find<TextBox>("Findings").Visibility = Visibility.Collapsed;
            Status("Choose a printer for the next case.");
            RefreshQueues(true);
            UpdateControls();
        }

        void RunSafely(Action operation)
        {
            try { operation(); } catch (Exception ex) { Status(ex.GetBaseException().Message); }
        }

        async Task RunBusy(string message, Func<Task<string>> work, bool refreshSystem = true, bool verifyRestart = false)
        {
            if (busy) return;
            busy = true;
            UpdateControls();
            Status(message);
            try
            {
                StaffReport before = null;
                if (verifyRestart)
                {
                    Find<TextBlock>("Recovery").Visibility = Visibility.Collapsed;
                    before = await Task.Run(() => StaffReport.Observe(technician ? "Technician" : "Staff"));
                }
                try { Status(await work()); }
                catch (Exception ex) { Status(ex.GetBaseException().Message); }
                if (refreshSystem) RefreshDiagnostics();
                if (before != null)
                {
                    await queueLoad;
                    var summary = Find<TextBlock>("Recovery");
                    summary.Text = "Restart check · " + DateTime.Now.ToString("T") + "\n" + report.Recovery(before);
                    summary.Visibility = Visibility.Visible;
                }
            }
            catch (Exception ex) { Status(ex.GetBaseException().Message); }
            finally { busy = false; UpdateControls(); }
        }

        void OpenSettings()
        {
            Process.Start(new ProcessStartInfo("ms-settings:printers") { UseShellExecute = true });
            Status("Select your printer and open its queue to check your waiting job.");
        }

        internal static string RestartAsStaff() { return RestartAsStaff(CancellationToken.None); }

        // The plugin passes its request deadline. The restart task keeps running in Windows even
        // when this observation stops early.
        internal static string RestartAsStaff(CancellationToken stop)
        {
            stop.ThrowIfCancellationRequested();
            dynamic folder, task;
            DateTime last;
            try
            {
                dynamic scheduler = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true));
                scheduler.Connect();
                folder = scheduler.GetFolder(@"\");
                task = folder.GetTask("PrintDr-RestartSpooler");
                last = task.LastRunTime;
                stop.ThrowIfCancellationRequested();
                task.Run(null);
            }
            catch (Exception) { return "Restart is unavailable for this account. Ask IT to set up staff access on this PC."; }
            var timer = Stopwatch.StartNew();
            while (timer.Elapsed.TotalSeconds < 125)
            {
                if (stop.WaitHandle.WaitOne(1000))
                    return "Restart requested. Windows had not confirmed it when this request's time ran out. Use printer_status in a moment to read the Print Spooler state, then check for waiting pages.";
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

        async Task ConfigureAccess(bool remove)
        {
            if (!technician || busy) return;
            string sid = Find<TextBox>("OperatorSid").Text.Trim();
            await RunBusy("Checking staff restart access…", () => Task.Run(() =>
                TechnicianTools.Configure(GetKit(), remove, sid,
                    question => Window.Dispatcher.Invoke(() => ConfirmCapture(question)),
                    preview => Window.Dispatcher.Invoke(() => MessageBox.Show(Window, preview, "Staff restart access",
                        MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) == MessageBoxResult.Yes))));
        }

        async Task AttachQueue()
        {
            if (current.Previous == null || !string.IsNullOrEmpty(current.Queue)) return;
            await RefreshQueues();
            var names = Combo("Queue").Items.Cast<string>().Skip(1).ToArray();
            Combo("Queue").SelectedIndex = 0;
            if (names.Length == 0) { Status("Windows still lists no printers. Try again after the queue reappears."); return; }
            var picker = new ComboBox { ItemsSource = names, SelectedIndex = names.Length == 1 ? 0 : -1 };
            var attach = new Button { Content = "Capture this printer", IsDefault = true, Margin = new Thickness(0,8,0,0) };
            var panel = new StackPanel { Margin = new Thickness(16) };
            panel.Children.Add(new Label { Content = "Reappearing printer", Target = picker });
            panel.Children.Add(picker);
            panel.Children.Add(attach);
            var dialog = new Window { Owner = Window, Title = "Attach printer to this case", Content = panel, Width = 400,
                SizeToContent = SizeToContent.Height, WindowStartupLocation = WindowStartupLocation.CenterOwner };
            attach.Click += delegate { if (picker.SelectedIndex >= 0) dialog.DialogResult = true; };
            if (dialog.ShowDialog() != true) return;
            Combo("Queue").SelectedItem = picker.SelectedItem;
            await Capture("selected-queue");
            if (string.IsNullOrEmpty(current.Queue)) Combo("Queue").SelectedIndex = 0;
        }

        async Task Capture(string verb)
        {
            if (!technician || busy) return;
            string queue = TestDestination(), paper = PaperCodes[Combo("Paper").SelectedIndex],
                onset = OnsetCodes[Combo("Onset").SelectedIndex], page = PageCodes[Combo("Page").SelectedIndex];
            if (verb == "incident" && onset == "None")
            {
                Status("Choose when the fault was first noticed. Select Unknown if you are unsure.");
                Combo("Onset").Focus();
                return;
            }
            if (verb == "healthy") { onset = "None"; Combo("Onset").SelectedIndex = 0; }
            await RunBusy("Collecting printer evidence…", async delegate {
                string findings;
                try {
                    findings = await Task.Run(() => current.Capture(GetKit(), verb, queue, paper, onset, page,
                        question => Window.Dispatcher.Invoke(() => ConfirmCapture(question))));
                } catch (OperationCanceledException) { return "Canceled before capture. You can try again."; }
                Combo("Page").SelectedIndex = 0;
                var box = Find<TextBox>("Findings");
                box.Text = findings;
                box.Visibility = Visibility.Visible;
                return current.AwaitingPage ? findings.Split('\n').Last().Trim() + " Select the physical page result, then choose Capture again."
                    : "Capture saved in " + current.DirectoryPath;
            }, verifyRestart: verb == "before-restart");
        }

        bool ConfirmCapture(string question)
        {
            bool policy = question.StartsWith("policy ", StringComparison.Ordinal);
            string message = policy
                ? "Windows restricts scripts on this PC. Use " + question.Substring(7) +
                  " for this operation? The setting expires when the operation finishes."
                : "Windows verified the Princeton University signature. Add this signing certificate to your Windows account's Trusted Publishers? " +
                  "This also approves other scripts signed with this certificate until you or IT remove it.\n\n" +
                  "PrintRx releases use short-lived certificates, so expect this question again after an update. " +
                  "An approval also trusts other scripts signed with this certificate.\n\nCertificate thumbprint: " + question.Substring(10);
            return MessageBox.Show(Window, message, policy ? "Allow printer diagnostics?" : "Trust Princeton University?",
                MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) == MessageBoxResult.Yes;
        }

        string GetKit()
        {
            if (!technician || !Program.IsAdministrator()) throw new UnauthorizedAccessException("Open PrintRx from an administrator-controlled location as administrator.");
            if (kit == null) kit = Kit.Extract();
            return kit;
        }

        async Task<int> OpenTechnicianConsole()
        {
            var info = new ProcessStartInfo(typeof(Desktop).Assembly.Location, "--console technician") { UseShellExecute = true };
            using (var proc = Process.Start(info))
            {
                await Task.Run((Action)proc.WaitForExit);
                return proc.ExitCode;
            }
        }

        void Export()
        {
            var dialog = new SaveFileDialog { Filter = "ZIP archive|*.zip", FileName = "PrintRx-" + current.Id + ".zip" };
            if (dialog.ShowDialog(Window) != true) return;
            current.Export(dialog.FileName, true);
            Status("Case ZIP saved to " + dialog.FileName);
        }
    }

    internal static class Kit
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool WritePrivateProfileString(string section, string key, string value, string file);

        const string Owner = ".printrx-kit-owner";
        static readonly System.Text.RegularExpressions.Regex KitName = new System.Text.RegularExpressions.Regex("^PrintRx-[0-9a-f]{32}$");

        static string Root { get { return Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles); } }

        static string Identity(Process process)
        {
            return process.Id.ToString(System.Globalization.CultureInfo.InvariantCulture) + " " +
                process.StartTime.ToUniversalTime().Ticks.ToString(System.Globalization.CultureInfo.InvariantCulture);
        }

        internal static string Extract()
        {
            RemoveAbandoned();
            // Only elevated tools need a script kit. Inherit the protected Program Files ACL.
            string root = Path.Combine(Root, "PrintRx-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(root);
            try
            {
                // Record the owner first so another instance never removes a kit in use.
                using (var self = Process.GetCurrentProcess()) File.WriteAllText(Path.Combine(root, Owner), Identity(self));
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

        internal static void Release(string root)
        {
            if (!string.IsNullOrEmpty(root) && Directory.Exists(root)) Directory.Delete(root, true);
        }

        // A name and age cannot establish ownership. Leave legacy, malformed and modified
        // folders for IT. A PID alone cannot identify a process after Windows reuses it.
        static void RemoveAbandoned()
        {
            string[] folders;
            try { folders = Directory.GetDirectories(Root, "PrintRx-*"); }
            catch (IOException) { return; }
            catch (UnauthorizedAccessException) { return; }
            foreach (string folder in folders)
            {
                try
                {
                    var info = new DirectoryInfo(folder);
                    if (!KitName.IsMatch(info.Name) || (info.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                    string marker = Path.Combine(folder, Owner);
                    if (!Program.IsAdminControlled(marker) || new FileInfo(marker).Length > 64 ||
                        Running(File.ReadAllText(marker).Trim())) continue;
                    if (KitContentsOnly(info, "kit/")) Directory.Delete(folder, true);
                }
                catch (IOException) { } // In use or already removed. Try again on the next extraction.
                catch (UnauthorizedAccessException) { }
            }
        }

        static bool KitContentsOnly(DirectoryInfo directory, string prefix)
        {
            string[] resources = typeof(Kit).Assembly.GetManifestResourceNames();
            foreach (var entry in directory.GetFileSystemInfos())
            {
                if ((entry.Attributes & FileAttributes.ReparsePoint) != 0) return false;
                if (prefix == "kit/" && entry.Name == Owner) continue;
                string name = prefix + entry.Name;
                var child = entry as DirectoryInfo;
                if (child == null)
                {
                    if (!resources.Contains(name) || !Program.IsAdminControlled(entry.FullName)) return false;
                }
                else if (!resources.Any(r => r.StartsWith(name + "/", StringComparison.Ordinal)) ||
                    !KitContentsOnly(child, name + "/")) return false;
            }
            return true;
        }

        static bool Running(string owner)
        {
            string[] parts = owner.Split(' ');
            int id;
            long ticks;
            if (parts.Length != 2 || !int.TryParse(parts[0], out id) || id <= 0 ||
                !long.TryParse(parts[1], out ticks) || ticks <= 0 || ticks > DateTime.UtcNow.Ticks ||
                owner != id + " " + ticks) return true;
            try { using (var process = Process.GetProcessById(id)) return Identity(process) == owner; }
            catch (ArgumentException) { return false; }      // No process has this ID.
            catch (InvalidOperationException) { return false; } // The process exited while reading it.
            catch (Win32Exception) { return true; }          // Cannot read its start time. Assume it is in use.
        }
    }
}
