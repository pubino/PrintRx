using System;
using System.Collections.ObjectModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.Serialization;
using System.Text;
using System.Threading.Tasks;

namespace Printenician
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

        internal void Export(string path) { ReportFile.Save(path, this); }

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
            var start = new ProcessStartInfo(typeof(TestPage).Assembly.Location, "--test-page") {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true
            };
            using (var process = Process.Start(start))
            {
                var observations = ReadSteps(process.StandardOutput, publish);
                using (var input = process.StandardInput) { input.WriteLine(Encode(printer)); input.WriteLine(Encode(output)); }
                bool exited = process.WaitForExit(60000);
                if (!exited) { if (!process.HasExited) process.Kill(); process.WaitForExit(); }
                observations.GetAwaiter().GetResult();
                if (!exited || process.ExitCode != 0)
                    publish(new TraceStep(DateTime.UtcNow.ToString("o"), "Trace worker", exited ? "Failed" : "Timed out",
                        "Observation stopped. Check the last stage and queue before sending another page."));
            }
        }
    }
}
