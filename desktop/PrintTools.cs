using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;

namespace PrintRx
{
    internal static class PrintTools
    {
        sealed class Tool
        {
            internal readonly string Name, Description, Argument;
            internal readonly bool ReadOnly;
            internal Tool(string name, string description, bool readOnly, string argument = null)
            { Name = name; Description = description; ReadOnly = readOnly; Argument = argument; }
        }

        static readonly Tool[] Tools = {
            new Tool("printer_status", "Read this PC's spooler, print history, and printer status. Queue keys identify printers without sending queue names.", true),
            new Tool("export_staff_report", "Ask the user to save a fresh, redacted printer status JSON report for IT on this PC. The file stays local.", false),
            new Tool("send_test_page", "Ask the user on this PC to confirm one page for the queue key from printer_status. Return observed stages and next checks. Check the physical output with the user.", false, "queue_key"),
            new Tool("restart_printing", "Request the staff restart previously delegated by IT. Windows asks the user before interrupting printing for the entire PC.", false),
            new Tool("compare_cases", "Ask the user to choose a baseline and incident on this PC. Compare their latest numbered captures and return the evidence to chat.", true),
            new Tool("start_capture", "Open the installed Technician window to prepare a healthy or incident capture. The technician reviews the printer and starts collection in that window.", false, "kind")
        };

        internal static object Catalog()
        {
            return Tools.Select(tool => {
                var properties = new Dictionary<string,object>();
                if (tool.Argument == "kind") properties.Add("kind", new { type = "string", @enum = new[] { "healthy", "incident" } });
                if (tool.Argument == "queue_key") properties.Add("queue_key", new { type = "string", pattern = "^[A-F0-9]{20}$" });
                return new { name = tool.Name, description = tool.Description,
                    inputSchema = new { type = "object", properties, required = properties.Keys.ToArray(), additionalProperties = false },
                    annotations = new { readOnlyHint = tool.ReadOnly, destructiveHint = tool.Name == "restart_printing", openWorldHint = false } };
            }).ToArray();
        }

        internal static bool Valid(string name, Dictionary<string,object> args)
        {
            var tool = Tools.FirstOrDefault(t => t.Name == name);
            if (tool == null || args == null) return false;
            if (tool.Argument == null) return args.Count == 0;
            object raw;
            if (args.Count != 1 || !args.TryGetValue(tool.Argument, out raw) || !(raw is string)) return false;
            string value = (string)raw;
            return tool.Argument == "kind" ? value == "healthy" || value == "incident" : Regex.IsMatch(value, @"\A[A-F0-9]{20}\z");
        }

        internal static object Call(string name, Dictionary<string,object> args, ChatPrompts prompts)
        {
            switch (name)
            {
                case "printer_status":
                    var report = StaffReport.Observe(Program.IsAdministrator() ? "Technician" : "Staff", prompts);
                    return new { report.CapturedUtc, report.InventoryUtc, report.Mode, report.PrintSpooler, report.OperationalLog, report.QueueInventoryStatus,
                        report.VisibleQueueCount, Queues = report.Queues.Select(q => new { q.QueueKey, q.Status, q.QueuedJobs, q.Driver, q.Port }).ToArray() };
                case "export_staff_report":
                    string destination = prompts.SaveFile("Save a new report for IT", "PrintRx-status.json", "Printer status (*.json)|*.json");
                    return SaveStaffReport(destination, prompts);
                case "send_test_page": return Test((string)args["queue_key"], prompts);
                case "restart_printing":
                    if (Program.IsAdministrator()) throw new InvalidDataException("Use Restart printing in Technician Diagnostics to capture evidence before restarting.");
                    prompts.Confirm("Restart printing for every printer on this PC? Waiting jobs may resume.");
                    var before = StaffReport.Observe("Staff", prompts);
                    prompts.ThrowIfStopped();
                    string outcome = Desktop.RestartAsStaff(prompts.Token);
                    var after = StaffReport.Observe("Staff", prompts);
                    return new { observation = outcome, verification = after.Recovery(before) };
                case "compare_cases":
                    var baseline = PickCase(prompts, "Choose the baseline to share with ChatGPT");
                    var incident = PickCase(prompts, "Choose the incident to share with ChatGPT");
                    var diff = CaseComparison.Compare(baseline, baseline.Captures.Last(), incident, incident.Captures.Last());
                    return new { baseline = baseline.Captures.Last(), incident = incident.Captures.Last(), diff.CaptureTimes, diff.Rows };
                case "start_capture":
                    Program.ElevationTarget();
                    string kind = (string)args["kind"];
                    prompts.Confirm("Open PrintRx as a technician to prepare a " + kind + " capture?");
                    prompts.ThrowIfStopped();
                    using (Process.Start(new ProcessStartInfo(Program.ElevationTarget(), "--prepare-" + kind) {
                        WorkingDirectory = Environment.SystemDirectory, UseShellExecute = true, Verb = "runas" })) { }
                    return new { prepared = kind, next = "Choose the printer and start the capture in the Technician window." };
                default: throw new InvalidDataException("Unknown tool.");
            }
        }

        // Only the native picker supplies a destination. Never return a local path to chat.
        internal static object SaveStaffReport(string destination, ChatPrompts prompts)
        {
            if (!destination.EndsWith(".json", StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Choose a new JSON file.");
            if (File.Exists(destination)) throw new InvalidDataException("Choose a new name to keep the existing report.");
            var saved = StaffReport.Observe(Program.IsAdministrator() ? "Staff preview (elevated account)" : "Staff", prompts);
            prompts.ThrowIfStopped();
            saved.Export(destination, false);
            return new { saved = true, saved.CapturedUtc, saved.QueueInventoryStatus, saved.VisibleQueueCount };
        }

        static SavedCase PickCase(ChatPrompts prompts, string title)
        {
            return new SavedCase(prompts.OpenFile(title, "PrintRx case (ZIP or case.json)|*.zip;case.json"));
        }

        static object Test(string key, ChatPrompts prompts)
        {
            var printer = QueueInventory.ReadForRequest(prompts).Printers.FirstOrDefault(p => p.Reading.QueueKey == key);
            if (printer == null) throw new InvalidDataException("Queue unavailable. Refresh printer_status and choose a current queue key.");
            prompts.Confirm("Send one test page to " + printer.Name + " and return the observations to this chat?");
            string pdf = null;
            if (string.Equals(printer.Reading.Driver, "Microsoft Print to PDF", StringComparison.OrdinalIgnoreCase))
                pdf = prompts.SaveFile("Save the PrintRx test page", "PrintRx-test.pdf", "PDF|*.pdf");
            var trace = new JobTrace(printer.Name, Program.IsAdministrator() ? "Technician" : "Staff") { DriverBeforeTest = printer.Reading.Driver };
            prompts.ThrowIfStopped();
            JobTrace.RunWorker(printer.Name, pdf, trace.Record, prompts.Token);
            return new { trace.QueueKey, trace.DriverBeforeTest, finding = trace.Finding(), nextChecks = trace.NextChecks(),
                stages = trace.Pipeline(), trace.PhysicalResult };
        }
    }
}
