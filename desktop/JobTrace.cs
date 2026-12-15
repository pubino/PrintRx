using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.Serialization;
using System.Text;
using System.Threading.Tasks;
using System.Threading;

namespace PrintRx
{
    [DataContract]
    public sealed class TraceStep
    {
        [DataMember] public string Utc { get; private set; }
        [DataMember] public string Stage { get; private set; }
        [DataMember] public string State { get; private set; }
        [DataMember] public string Evidence { get; private set; }
        public string Time { get { return DateTime.Parse(Utc, null, DateTimeStyles.RoundtripKind).ToLocalTime().ToString("HH:mm:ss"); } }
        internal TraceStep(string utc, string stage, string state, string evidence)
        { Utc = utc; Stage = stage; State = state; Evidence = evidence; }
    }

    [DataContract]
    internal sealed class JobTrace
    {
        [DataMember] internal readonly string QueueKey, StartedUtc, Mode;
        [DataMember] internal readonly string Version = typeof(JobTrace).Assembly.GetName().Version.ToString(3);
        [DataMember(EmitDefaultValue = false)] internal string DriverBeforeTest;
        [DataMember] internal string PhysicalResult = "Unchecked";
        [DataMember] internal readonly ObservableCollection<TraceStep> Steps = new ObservableCollection<TraceStep>();

        internal JobTrace(string printer, string mode)
        { QueueKey = PrinterReading.Key(printer); StartedUtc = DateTime.UtcNow.ToString("o"); Mode = mode; }

        internal TraceStep[] Pipeline()
        {
            var stages = new[] { "Spooler", "Printer driver", "Submission", "Page rendering", "Spool submission", "Queue", "Print processor", "Port handoff" };
            return stages.Select(stage => {
                var readings = Steps.Where(step => step.Stage == stage).ToList();
                return readings.LastOrDefault(step => step.State == "Failed" || step.State == "Error" || step.State == "Timed out") ??
                    readings.LastOrDefault(step => step.State == "Blocked") ??
                    readings.LastOrDefault(step => step.State == "Observed") ??
                    readings.LastOrDefault() ?? new TraceStep(StartedUtc, stage, "Unobserved", "No observation for this stage.");
            }).ToArray();
        }

        internal void Record(TraceStep step)
        {
            if (step.Stage == "Trace worker" && step.State == "Timed out")
            {
                var last = Steps.LastOrDefault();
                if (last != null && last.State == "Checking")
                    step = new TraceStep(step.Utc, last.Stage, step.State, step.Evidence);
            }
            Steps.Add(step);
        }

        internal string Finding()
        {
            var problem = Steps.LastOrDefault(s => s.State == "Failed" || s.State == "Error" || s.State == "Timed out");
            if (problem != null) return problem.Stage + ": " + problem.Evidence;
            if (Steps.Any(s => s.Stage == "Port handoff" && s.State == "Observed"))
                return "Windows reported port handoff. Check for the test page at the selected printer.";
            var blocked = Steps.LastOrDefault(s => s.State == "Blocked");
            if (blocked != null) return "Observed blockage at " + blocked.Stage + ": " + blocked.Evidence;
            var last = Steps.LastOrDefault(s => s.State == "Observed");
            return (last == null ? "No print stage confirmed." : "Last observed stage: " + last.Stage + ".") +
                " Downstream delivery is unverified.";
        }

        internal KeyValuePair<string, string>[] NextChecks()
        {
            var checks = new List<KeyValuePair<string, string>>();
            bool handoff = Steps.Any(s => s.Stage == "Port handoff" && s.State == "Observed");
            foreach (var stage in Steps.GroupBy(s => s.Stage))
            {
                var problems = stage.Where(s => s.State == "Blocked" || s.State == "Failed" || s.State == "Error" || s.State == "Timed out").ToArray();
                if (problems.Length > 0)
                {
                    var advice = problems.Select(ProblemAdvice).Distinct();
                    checks.Add(new KeyValuePair<string, string>(stage.Key, string.Join(" ", advice)));
                }
                else if (!handoff && stage.Any(s => s.State == "Unverified" || s.State == "Unavailable" || s.State == "Access denied"))
                {
                    if (stage.Key == "Queue")
                        checks.Add(new KeyValuePair<string, string>("Queue observation", "Open printers and look for the test job. A fast job may already have left the queue."));
                    if (stage.Key == "Port handoff")
                        checks.Add(new KeyValuePair<string, string>("Port observation", "Check the printer or saved file for output. For a repeat test, have a technician check Print Job History in Diagnostics first."));
                    if (stage.Key == "Print Job History" || stage.Key == "Print errors")
                        checks.Add(new KeyValuePair<string, string>(stage.Key, "Save the trace so IT can check access to the PrintService logs on this PC."));
                }
            }
            if (handoff && PhysicalResult == "No page observed")
                checks.Add(new KeyValuePair<string, string>("Output", "Confirm the destination, then check its display and output tray. For a file printer, open the saved file."));
            if (PhysicalResult == "Incorrect output")
                checks.Add(new KeyValuePair<string, string>("Output", "Compare the printed page with the selected printer’s paper size and printing preferences. Record what differed when sending the trace to IT."));
            return checks.ToArray();
        }

        static string ProblemAdvice(TraceStep step)
        {
            if (step.State == "Timed out") return "Open printers and check whether the test job is still waiting before sending another page. Save the trace if it continues to stall.";
            switch (step.Stage)
            {
                case "Spooler": return "Use Refresh status to check the Print Spooler. If it stays stopped, save the trace for IT before using Restart printing.";
                case "Printer driver": return "Use Open printers to confirm the selected printer is installed. If it is listed, send IT the trace so they can check its driver.";
                case "Submission": return "Open the selected printer’s queue and check for the test job before retrying. If the queue refuses new jobs, ask IT to check print permissions.";
                case "Page rendering": return "Check the printer’s paper size and printing preferences. Give IT the driver name and the trace if rendering still fails.";
                case "Spool submission": return "Look for the assigned job in the queue before retrying. If it remains at Spooling, save the trace for IT to inspect the driver and spooler.";
                case "Queue":
                    var actions = new List<string>();
                    if (step.Evidence.Contains("Paused")) actions.Add("Check whether the queue or this job is paused. Resume it if the pause was unintended.");
                    if (step.Evidence.Contains("Offline")) actions.Add("Check printer power and the USB or network connection, then refresh its status.");
                    if (step.Evidence.Contains("PaperOut") || step.Evidence.Contains("PaperJam") || step.Evidence.Contains("UserIntervention"))
                        actions.Add("Check the printer display for a paper, jam, or attention message and follow its instructions.");
                    return actions.Count > 0 ? string.Join(" ", actions) : "Open printers, select the affected queue, and check the test job and the printer display for an error.";
                case "Print processor": return "Save the trace for IT. Use the event and record numbers in the timeline to locate the PrintService event and review the Windows error.";
                case "Port handoff": return "Check the physical connection and printer display. Ask IT to verify the queue’s configured port against a working baseline.";
                default: return "Check the queue before retrying. Save the trace so IT can inspect the last observed stage.";
            }
        }

        internal void Export(string path, bool replace) { ReportFile.Save(path, this, replace); }

        static string Encode(string value) { return Convert.ToBase64String(Encoding.UTF8.GetBytes(value ?? "")); }

        static async Task ReadSteps(StreamReader reader, Action<TraceStep> publish)
        {
            string line;
            while ((line = await reader.ReadLineAsync().ConfigureAwait(false)) != null)
            {
                string[] fields = line.Split('\t');
                if (fields.Length != 4) throw new InvalidDataException("Invalid trace observation.");
                publish(new TraceStep(fields[0], fields[1], fields[2], fields[3]));
            }
        }

        internal static void RunWorker(string printer, string output, Action<TraceStep> publish)
        {
            RunWorker(printer, output, publish, CancellationToken.None);
        }

        internal static void StopWorker(Process worker)
        {
            try { if (!worker.HasExited) worker.Kill(); }
            catch (InvalidOperationException) { }
            catch (System.ComponentModel.Win32Exception) { }
        }

        // A blocked driver call ends the observation at the limit. The submitted page may still print.
        internal static void RunWorker(string printer, string output, Action<TraceStep> publish, CancellationToken stop)
        {
            stop.ThrowIfCancellationRequested();
            var start = new ProcessStartInfo(typeof(TestPage).Assembly.Location, "--test-page") {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true
            };
            using (var process = Process.Start(start))
            using (stop.Register(() => StopWorker(process)))
            {
                stop.ThrowIfCancellationRequested();
                var observations = ReadSteps(process.StandardOutput, publish);
                using (var input = process.StandardInput) { input.WriteLine(Encode(printer)); input.WriteLine(Encode(output)); }
                bool exited = process.WaitForExit(60000);
                stop.ThrowIfCancellationRequested();
                if (!exited) { if (!process.HasExited) process.Kill(); process.WaitForExit(); }
                observations.GetAwaiter().GetResult();
                if (!exited || process.ExitCode != 0)
                    publish(new TraceStep(DateTime.UtcNow.ToString("o"), "Trace worker", exited ? "Failed" : "Timed out",
                        "Observation stopped. Check the last stage and queue before sending another page."));
            }
        }
    }
}
