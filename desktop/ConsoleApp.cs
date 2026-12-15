using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;

namespace PrintRx
{
    internal sealed class ConsoleApp : IDisposable
    {
        [DllImport("kernel32.dll")] static extern bool AttachConsole(uint process);
        [DllImport("kernel32.dll")] static extern bool AllocConsole();
        [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int handle);
        [DllImport("kernel32.dll")] static extern uint GetFileType(IntPtr handle);
        [DllImport("kernel32.dll")] static extern bool SetStdHandle(int handle, IntPtr value);

        const string Usage = @"PrintRx --console [staff|technician]
PrintRx --cli version
PrintRx --cli sid
PrintRx --cli status [--printer NAME] [--out REPORT.json]
PrintRx --cli test-page --printer NAME [--pdf FILE.pdf] [--out REPORT.json] [--trace TRACE.json]
PrintRx --cli compare --baseline CASE --incident CASE [--before CAPTURE] [--after CAPTURE] [--out DIFF.json]
PrintRx --cli log enabled|disabled|status
PrintRx --cli captures CASE
CASE accepts a directory, case.json or case ZIP. Capture names include .json.";
        readonly bool elevated = Program.IsAdministrator();
        bool technician;
        string kit;
        JobTrace latest;
        static readonly string[] Outcomes = { "Unchecked", "Page printed correctly", "Incorrect output", "No page observed", "File output verified" };
        string Mode { get { return technician ? "Technician" : elevated ? "Staff preview" : "Staff"; } }
        string KitPath { get { RequireTechnician(); return kit ?? (kit = Kit.Extract()); } }

        internal static int Start(string[] args)
        {
            // Preserve inherited pipes and files when attaching a Windows-subsystem EXE to its terminal.
            var redirected = new Dictionary<int, IntPtr>();
            foreach (int id in new[] { -10, -11, -12 })
            {
                IntPtr handle = GetStdHandle(id);
                uint kind = GetFileType(handle);
                if (kind == 1 || kind == 3) redirected[id] = handle;
            }
            if (!AttachConsole(uint.MaxValue) && args[0] == "--console" && redirected.Count != 3) AllocConsole();
            foreach (var stream in redirected) SetStdHandle(stream.Key, stream.Value);
            try
            {
                using (var app = new ConsoleApp())
                {
                    app.technician = app.elevated;
                    if (args[0] == "--console" && args.Length <= 2)
                    {
                        if (args.Length == 2)
                        {
                            if (args[1] == "staff") app.technician = false;
                            else if (args[1] == "technician" && !app.elevated) { app.Elevate(); return 0; }
                            else if (args[1] != "technician") throw new ArgumentException("Choose staff or technician.");
                        }
                        app.Menu();
                        return 0;
                    }
                    if (args[0] != "--cli") throw new ArgumentException(Usage);
                    return app.Command(args.Skip(1).ToArray());
                }
            }
            catch (Exception ex) { Console.Error.WriteLine(ex.GetBaseException().Message); return 1; }
        }

        void RequireTechnician()
        {
            if (!technician || !elevated) throw new UnauthorizedAccessException("This action requires Technician mode.");
        }

        void Elevate()
        {
            using (var child = Process.Start(new ProcessStartInfo(Program.ElevationTarget(), "--console technician") {
                UseShellExecute = true, Verb = "runas", WorkingDirectory = Environment.SystemDirectory }))
                child.WaitForExit();
        }

        public void Dispose() { Kit.Release(kit); }

        static string Ask(string prompt)
        {
            Console.Write(prompt + " > ");
            var reply = Console.ReadLine();
            if (reply == null) throw new EndOfStreamException("Console input closed.");
            return reply.Trim();
        }

        static bool Yes(string prompt) { return string.Equals(Ask(prompt + " [y/N]"), "y", StringComparison.OrdinalIgnoreCase); }

        static bool Policy(string question)
        {
            return Yes(question.StartsWith("policy ", StringComparison.Ordinal)
                ? "Use process-only " + question.Substring(7) + " for this operation?"
                : "Trust this verified Princeton University signer for this Windows account, including other scripts it signs? " +
                  "Updates use new short-lived certificates and ask again. Approval also trusts other scripts signed with this certificate. " + question.Substring(10));
        }

        static Dictionary<string,string> Options(string[] args, params string[] allowed)
        {
            var result = new Dictionary<string,string>();
            for (int i = 1; i < args.Length; i += 2)
            {
                string key = args[i];
                if (!allowed.Contains(key) || result.ContainsKey(key) || i + 1 >= args.Length ||
                    string.IsNullOrWhiteSpace(args[i+1]) || args[i+1].StartsWith("--", StringComparison.Ordinal))
                    throw new ArgumentException("Invalid, missing or repeated option: " + key);
                result.Add(key, args[i+1]);
            }
            return result;
        }

        static string Value(Dictionary<string,string> opts, string key, bool required = false)
        {
            string value;
            if (opts.TryGetValue(key, out value)) return value;
            if (required) throw new ArgumentException("Provide " + key + ".");
            return null;
        }

        static SavedCase OpenCase(string path) { return new SavedCase(Directory.Exists(path) ? Path.Combine(path, "case.json") : path); }

        int Command(string[] args)
        {
            if (args.Length == 0 || (args.Length == 1 && args[0] == "help")) { Console.WriteLine(Usage); return 0; }
            switch (args[0])
            {
                case "sid":
                    Options(args); Console.WriteLine(Program.StaffSid(elevated)); return 0;
                case "version":
                    Options(args); Console.WriteLine(typeof(ConsoleApp).Assembly.GetName().Version.ToString(3)); return 0;
                case "status":
                    var status = Options(args, "--printer", "--out");
                    var report = Read();
                    var name = Value(status, "--printer");
                    if (name != null) report.SelectedQueueKey = Select(report, name).Reading.QueueKey;
                    Show(report);
                    if (status.ContainsKey("--out")) report.Export(status["--out"], false);
                    return 0;
                case "test-page":
                    var test = Options(args, "--printer", "--pdf", "--trace", "--out");
                    string tracePath = Value(test, "--trace"), reportPath = Value(test, "--out");
                    if (tracePath != null) RequireTechnician();
                    string pdf = Value(test, "--pdf");
                    var paths = new[] { tracePath, reportPath, pdf }.Where(p => p != null).Select(Path.GetFullPath).ToArray();
                    if (paths.Distinct(StringComparer.OrdinalIgnoreCase).Count() != paths.Length || paths.Any(File.Exists))
                        throw new IOException("Choose distinct new output files for this test.");
                    foreach (var path in paths)
                        if (!Directory.Exists(Path.GetDirectoryName(path))) throw new DirectoryNotFoundException("Output directory is missing.");
                    var snapshot = Read();
                    var printer = Select(snapshot, Value(test, "--printer", true));
                    Send(snapshot, printer, pdf);
                    if (reportPath != null) snapshot.Export(reportPath, false);
                    if (tracePath != null) latest.Export(tracePath, false);
                    return latest.Steps.Any(s => s.State == "Failed" || s.State == "Error" || s.State == "Timed out" || s.State == "Blocked") ? 3 : 0;
                case "captures":
                    RequireTechnician();
                    if (args.Length != 2) throw new ArgumentException("Provide one case path.");
                    foreach (var capture in OpenCase(args[1]).Captures) Console.WriteLine(capture);
                    return 0;
                case "compare":
                    RequireTechnician();
                    var options = Options(args, "--baseline", "--incident", "--before", "--after", "--out");
                    var baseline = OpenCase(Value(options, "--baseline", true));
                    var incident = OpenCase(Value(options, "--incident", true));
                    var diff = Compare(baseline, Value(options, "--before"), incident, Value(options, "--after"));
                    if (options.ContainsKey("--out")) diff.Export(options["--out"], false);
                    return 0;
                case "log":
                    if (args.Length != 2) throw new ArgumentException("Choose enabled, disabled or status.");
                    if (args[1] == "status") Console.WriteLine(StaffReport.ReadSystem(Mode).OperationalLog);
                    else {
                        RequireTechnician();
                        if (args[1] != "enabled" && args[1] != "disabled") throw new ArgumentException("Choose enabled, disabled or status.");
                        Console.WriteLine(TechnicianTools.SetLog(args[1] == "enabled"));
                    }
                    return 0;
                default: throw new ArgumentException(Usage);
            }
        }

        StaffReport Read()
        {
            var report = StaffReport.Observe(Mode);
            report.TestPage = latest;
            if (latest != null) report.SelectedQueueKey = latest.QueueKey;
            return report;
        }

        static void Show(StaffReport report)
        {
            Console.WriteLine("Print Spooler: {0}\nPrint Job History: {1}\nPrinter lookup: {2}\nVisible printers: {3}",
                report.PrintSpooler, report.OperationalLog, report.QueueInventoryStatus, report.VisibleQueueCount);
            if (report.InventoryUtc != null) Console.WriteLine("Printer status refreshed (UTC): " + report.InventoryUtc);
            foreach (var printer in report.Picker)
            {
                var r = printer.Reading;
                Console.WriteLine("{0} | {1} | Jobs: {2} | Driver: {3} | Port: {4}", printer.Name, r.Status,
                    r.QueuedJobs.HasValue ? r.QueuedJobs.ToString() : "Unavailable", r.Driver, r.Port);
            }
        }

        static StaffPrinter Select(StaffReport report, string name)
        {
            var match = report.Picker.FirstOrDefault(p => string.Equals(name, p.Name, StringComparison.OrdinalIgnoreCase));
            if (match == null) throw new ArgumentException("Choose a visible printer from status.");
            return match;
        }

        static bool IsPdf(StaffPrinter printer)
        { return string.Equals(printer.Reading.Driver, "Microsoft Print To PDF", StringComparison.OrdinalIgnoreCase); }

        void Send(StaffReport report, StaffPrinter printer, string pdf)
        {
            if (IsPdf(printer) != !string.IsNullOrWhiteSpace(pdf)) throw new ArgumentException("Supply a PDF path only for Microsoft Print to PDF, which requires one.");
            report.SelectedQueueKey = printer.Reading.QueueKey;
            latest = report.TestPage = new JobTrace(printer.Name, Mode) { DriverBeforeTest = printer.Reading.Driver };
            try {
                JobTrace.RunWorker(printer.Name, pdf == null ? null : Path.GetFullPath(pdf), step => {
                    latest.Record(step);
                    if (technician) Console.WriteLine("{0} | {1} | {2}", step.Stage, step.State, step.Evidence);
                });
            } catch (Exception ex) { latest.Record(new TraceStep(DateTime.UtcNow.ToString("o"), "Trace worker", "Failed", StaffReport.Failure(ex))); }
            Console.WriteLine(latest.Finding());
            if (technician) Guidance();
        }

        void Guidance() { foreach (var check in latest.NextChecks()) Console.WriteLine("{0}: {1}", check.Key, check.Value); }

        static CaseComparison Compare(SavedCase baseline, string before, SavedCase incident, string after)
        {
            var diff = CaseComparison.Compare(baseline, before ?? baseline.Captures.Last(), incident, after ?? incident.Captures.Last());
            Console.WriteLine(diff.CaptureTimes);
            foreach (var row in diff.Rows) Console.WriteLine("{0} | {1}: {2} -> {3}", row.Result, row.Field, row.Baseline, row.Incident);
            return diff;
        }

        static string Pick(string prompt, string[] choices, bool optional = false)
        {
            for (int i = 0; i < choices.Length; ++i) Console.WriteLine("{0}. {1}", i + 1, choices[i]);
            if (choices.Length == 0)
            {
                if (optional) return null;
                throw new InvalidOperationException("No choices are available.");
            }
            while (true)
            {
                string answer = Ask(prompt);
                if (optional && answer == "") return null;
                int n;
                if (int.TryParse(answer, out n) && n >= 1 && n <= choices.Length) return choices[n-1];
                Console.WriteLine("Choose a listed number.");
            }
        }

        void Menu()
        {
            CaseComparison comparison = null;
            while (true)
            {
                Console.WriteLine("\nPrintRx v{0} | {1}", typeof(ConsoleApp).Assembly.GetName().Version.ToString(3), Mode);
                if (technician)
                {
                    var warning = DriverTrial.Warning(DriverTrial.RecoveryFolder, QueueInventory.Registered(), new Dictionary<string,string>());
                    if (warning != null) Console.WriteLine(warning.Replace("Drivers → Read drivers", "[A] Driver A/B test"));
                }
                Console.WriteLine("[S] Status  [T] Test page  [E] Save report for IT  [P] Printer settings  [R] Restart");
                if (technician) Console.WriteLine("[C] Open case  [B] Compare cases  [L] Print log  [2] Set up staff restart  [3] Remove staff restart\n[N] Native checks  [D] Device Manager  [V] Event Viewer  [A] Driver A/B test  [I] Install driver");
                if (technician && comparison != null) Console.WriteLine("[X] Export comparison  [K] Clear comparison");
                if (!elevated) Console.WriteLine("[U] Show my Windows SID for IT");
                Console.WriteLine("[M] Switch role  [Enter] Exit");
                string input = Console.ReadLine();
                if (string.IsNullOrWhiteSpace(input)) return;
                try {
                    switch (input.Trim().ToUpperInvariant())
                    {
                        case "U": Console.WriteLine(Program.StaffSid(elevated)); break;
                        case "S": Show(Read()); break;
                        case "E":
                            var report = Read(); Show(report);
                            string selected = Pick("Affected printer (Enter to skip)", report.Picker.Select(p => p.Name).ToArray(), true);
                            if (selected != null) report.SelectedQueueKey = PrinterReading.Key(selected);
                            report.Export(Ask("Save report to JSON path"), false); break;
                        case "T":
                            var snapshot = Read();
                            var printer = Select(snapshot, Pick("Send one test page to printer number", snapshot.Picker.Select(p => p.Name).ToArray()));
                            string pdf = IsPdf(printer) ? Ask("New PDF path") : null;
                            if (pdf != null && File.Exists(pdf)) throw new IOException("Choose a new PDF filename.");
                            Send(snapshot, printer, pdf);
                            latest.PhysicalResult = Pick("Observed output (Enter for unchecked)", Outcomes, true) ?? "Unchecked";
                            if (technician) { Guidance(); string path = Ask("Save trace JSON (Enter to skip)"); if (path != "") latest.Export(path, false); }
                            break;
                        case "P": Process.Start(new ProcessStartInfo("ms-settings:printers") { UseShellExecute = true }); break;
                        case "M":
                            if (!elevated) { Elevate(); return; }
                            technician = !technician; latest = null; comparison = null; break;
                        case "R":
                            if (technician) { CaseMenu(true); break; }
                            if (Yes("Restart interrupts printing on this PC. Continue?"))
                            {
                                if (elevated) Console.WriteLine("Staff restart simulated.");
                                else
                                {
                                    var priorStatus = Read();
                                    Console.WriteLine(Desktop.RestartAsStaff());
                                    Console.WriteLine(Read().Recovery(priorStatus));
                                }
                            }
                            break;
                        case "C": RequireTechnician(); CaseMenu(false); break;
                        case "B":
                            RequireTechnician(); comparison = null;
                            var baseline = OpenCase(Ask("Baseline ZIP, folder or case.json"));
                            var before = Pick("Baseline capture (Enter for latest)", baseline.Captures, true);
                            var incident = OpenCase(Ask("Post-incident ZIP, folder or case.json"));
                            comparison = Compare(baseline, before, incident, Pick("Post-incident capture (Enter for latest)", incident.Captures, true)); break;
                        case "X": RequireTechnician(); if (comparison == null) throw new InvalidOperationException("Compare two cases first.");
                            comparison.Export(Ask("Comparison JSON path"), false); break;
                        case "K": RequireTechnician(); comparison = null; break;
                        case "L":
                            RequireTechnician(); Console.WriteLine("Print Job History: " + StaffReport.ReadSystem(Mode).OperationalLog);
                            var state = Pick("Persistent log setting (Enter to leave unchanged)", new[] { "Enabled", "Disabled" }, true);
                            if (state != null) Console.WriteLine(TechnicianTools.SetLog(state == "Enabled")); break;
                        case "2": Console.WriteLine(TechnicianTools.Configure(KitPath, false, Ask("Staff SID from Copy my SID in Staff Diagnostics"), Policy, Yes)); break;
                        case "3": Console.WriteLine(TechnicianTools.Configure(KitPath, true, null, Policy, Yes)); break;
                        case "A": RequireTechnician(); DriverMenu(); break;
                        case "I":
                            RequireTechnician();
                            TechnicianTools.InstallDriver();
                            Console.WriteLine("Wizard closed. Use A to view installed drivers for a queue.");
                            break;
                        case "N":
                            var sample = TechnicianTools.NativeSample(KitPath); Console.WriteLine(sample);
                            string native = Ask("Save native checks to text path");
                            ReportFile.RequireNew(native);
                            using (var file = new FileStream(native, FileMode.CreateNew, FileAccess.Write))
                            using (var writer = new StreamWriter(file)) writer.Write(sample);
                            break;
                        case "D": case "V": RequireTechnician(); TechnicianTools.OpenTool(input.Trim().ToUpperInvariant() == "D"); break;
                        default: Console.WriteLine("Choose a listed action."); break;
                    }
                } catch (EndOfStreamException) { return; }
                catch (Exception ex) { Console.Error.WriteLine(ex.GetBaseException().Message); }
            }
        }

        void DriverMenu()
        {
            string printer = PickQueue();
            if (string.IsNullOrEmpty(printer)) return;
            var state = DriverTrial.Read(KitPath, printer, Policy);
            Console.WriteLine(state.Description());
            string target = null;
            if (!state.Active)
            {
                if (state.Candidates.Length == 0) return;
                target = Pick("Alternative driver B (Enter to cancel)", state.Candidates, true);
                if (target == null) return;
            }
            if (!Yes(state.Confirmation(target))) return;
            state.Change(KitPath, target, Policy);
            Console.WriteLine(state.Active ? "Restored driver A and its saved defaults." : "Driver B is active. Use T for a test page, then A to restore the original driver.");
        }

        string PickQueue()
        {
            // Match the GUI: machine queues even if the print system stalls, plus per-user connections.
            var names = QueueInventory.Merge(QueueInventory.Registered(), Read().Picker.Select(p => p.Name));
            return Pick("Printer number (Enter for whole PC / missing printer)", names, true);
        }

        void CaseMenu(bool restart)
        {
            var current = new PrintCase();
            string queue = PickQueue();
            string paper = Pick("Expected paper (Enter for unknown)", Desktop.PaperCodes, true) ?? "Unspecified";
            string action = restart ? "before-restart" : Pick("Case type", new[] { "incident", "healthy" });
            string onset = action == "healthy" ? "None" : Pick("Fault first noticed (choose Unknown if unsure)", Desktop.OnsetCodes.Skip(1).ToArray());
            string page = "Untested";
            while (true)
            {
                if (action != null)
                {
                    if (action != "before-restart" || Yes("Save fresh evidence and restart printing on this PC?"))
                    {
                        var before = action == "before-restart" ? Read() : null;
                        try { Console.WriteLine(current.Capture(KitPath, action, queue, paper, onset, page, Policy)); }
                        catch (Exception ex)
                        {
                            Console.Error.WriteLine(ex.GetBaseException().Message);
                            if (current.Previous == null) return;
                            queue = current.Queue;
                        }
                        finally { if (before != null) Console.WriteLine(Read().Recovery(before)); }
                        Console.WriteLine("Case folder: " + current.DirectoryPath);
                    }
                    else if (current.Previous == null) return;
                }
                string choice = Ask("[C] Capture again  [R] Restart  [Z] Export ZIP" +
                    (string.IsNullOrEmpty(queue) ? "  [S] Attach reappearing printer" : "") + "  [Enter] Finish").ToUpperInvariant();
                action = null;
                if (choice == "") return;
                if (choice == "Z")
                {
                    string path = Ask("Case ZIP destination");
                    try { current.Export(path, false); Console.WriteLine("Case ZIP saved to " + path); }
                    catch (Exception ex) { Console.Error.WriteLine(ex.GetBaseException().Message); }
                    continue;
                }
                if (choice == "S" && string.IsNullOrEmpty(queue))
                {
                    queue = PickQueue(); if (!string.IsNullOrEmpty(queue)) action = "selected-queue";
                }
                if (choice == "R") action = "before-restart";
                if (choice == "C") action = current.AwaitingPage ? "after-restart" : "observation";
                page = choice == "C" ? Pick("Observed page (Enter for untested)", Desktop.PageCodes, true) ?? "Untested" : "Untested";
            }
        }
    }
}
