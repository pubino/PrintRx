using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Eventing.Reader;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Printing;
using System.Runtime.InteropServices;
using System.ServiceProcess;
using System.Text;
using System.Threading;

namespace Printenician
{
    // Printer APIs can block inside a driver. This process receives one destination via
    // stdin, submits once, and streams only our job's observations back to the window.
    internal sealed class TestPage
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct DocInfo { internal int Size; internal string Name, Output, DataType; internal int Flags; }
        [DllImport("gdi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr CreateDC(string driver, string device, string output, IntPtr mode);
        [DllImport("gdi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern int StartDoc(IntPtr dc, ref DocInfo info);
        [DllImport("gdi32.dll", SetLastError = true)] static extern int StartPage(IntPtr dc);
        [DllImport("gdi32.dll", SetLastError = true)] static extern int EndPage(IntPtr dc);
        [DllImport("gdi32.dll", SetLastError = true)] static extern int EndDoc(IntPtr dc);
        [DllImport("gdi32.dll")] static extern int AbortDoc(IntPtr dc);
        [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr dc);

        readonly string printer, output;
        readonly string title = "Printenician " + Guid.NewGuid().ToString("N");
        readonly DateTime started = DateTime.UtcNow;
        readonly HashSet<string> observations = new HashSet<string>();
        string stage;
        int job;

        TestPage(string printer, string output) { this.printer = printer; this.output = output; }

        void Note(string phase, string state, string detail)
        {
            Console.WriteLine(DateTime.UtcNow.ToString("o") + "\t" + phase + "\t" + state + "\t" + detail);
            Console.Out.Flush();
        }

        void Begin(string phase, string detail) { stage = phase; Note(stage, "Checking", detail); }
        void Once(string phase, string state, string detail)
        {
            if (observations.Add(phase + state + detail)) Note(phase, state, detail);
        }

        internal static void Worker()
        {
            string printer, output;
            // The launching Windows host can send a UTF-8 or UTF-16 preamble.
            using (var input = new StreamReader(Console.OpenStandardInput(), Encoding.UTF8, true))
            {
                try { printer = Decode(input.ReadLine()); output = Decode(input.ReadLine()); }
                catch (FormatException) { Environment.ExitCode = 2; return; }
                catch (ArgumentNullException) { Environment.ExitCode = 2; return; }
            }
            if (string.IsNullOrWhiteSpace(printer)) return;
            var test = new TestPage(printer, output.Length == 0 ? null : output);
            try { test.Run(); }
            catch (Exception ex)
            {
                test.Note(test.stage ?? "Test page", "Failed", "Windows error 0x" + ex.HResult.ToString("X8") + ". Check this stage before retrying.");
            }
        }

        static string Decode(string data) { return Encoding.UTF8.GetString(Convert.FromBase64String(data)); }

        void Run()
        {
            Begin("Spooler", "Reading Windows service state.");
            using (var service = new ServiceController("Spooler"))
            {
                var status = service.Status;
                if (status != ServiceControllerStatus.Running) { Note(stage, "Blocked", "Service is " + status + "."); return; }
            }
            Note(stage, "Observed", "Service is running.");
            Begin("Printer driver", "Opening the selected destination.");
            var dc = CreateDC("WINSPOOL", printer, null, IntPtr.Zero);
            if (dc == IntPtr.Zero) { NativeFailure(); return; }
            bool openJob = false;
            try
            {
                Note(stage, "Observed", "Windows opened the printer device context.");
                Begin("Submission", "Requesting a spooler job ID.");
                var doc = new DocInfo { Size = Marshal.SizeOf(typeof(DocInfo)), Name = title, Output = output };
                job = StartDoc(dc, ref doc);
                if (job <= 0) { NativeFailure(); return; }
                openJob = true;
                Note(stage, "Observed", "Windows assigned job " + job + ".");
                Begin("Page rendering", "Drawing one test page through the printer driver.");
                if (StartPage(dc) <= 0) { NativeFailure(); return; }
                using (var graphics = Graphics.FromHdc(dc))
                using (var font = new Font("Arial", 12))
                {
                    graphics.PageUnit = GraphicsUnit.Inch;
                    graphics.DrawString("Printenician test page", font, Brushes.Black, .15f, .15f);
                    graphics.DrawString("Windows job " + job, font, Brushes.Black, .15f, .45f);
                    graphics.DrawString(started.ToString("yyyy-MM-dd HH:mm:ss 'UTC'"), font, Brushes.Black, .15f, .75f);
                }
                if (EndPage(dc) <= 0) { NativeFailure(); return; }
                Note(stage, "Observed", "Driver accepted the rendered page.");
                Begin("Spool submission", "Completing the document.");
                if (EndDoc(dc) <= 0) { NativeFailure(); return; }
                openJob = false;
                Note(stage, "Observed", "EndDoc returned successfully.");
            }
            finally { if (openJob) AbortDoc(dc); DeleteDC(dc); }
            Monitor();
        }

        void NativeFailure()
        {
            int code = Marshal.GetLastWin32Error();
            Note(stage, "Failed", code == 0 ? "The driver rejected the request without a Windows error code." : "Windows error " + code + ".");
        }

        // Only use event payloads with a matching queue and identifier (or our unique
        // document title for 372). Never copy event payloads or driver text into traces.
        internal static bool Matches(int id, string[] fields, string printer, int job, string title)
        {
            if (id == 372) return fields.Length >= 3 && fields[0] == title &&
                string.Equals(fields[2], printer, StringComparison.OrdinalIgnoreCase);
            int queueField = id == 307 ? 4 : 2;
            return (id == 307 || id == 842) && fields.Length > queueField && fields[0] == job.ToString(CultureInfo.InvariantCulture) &&
                string.Equals(fields[queueField], printer, StringComparison.OrdinalIgnoreCase);
        }

        bool ReadEvents(string channel, bool operational)
        {
            string filter = operational ? "(EventID=307 or EventID=842)" : "EventID=372";
            string query = "*[System[" + filter + " and TimeCreated[@SystemTime >= '" +
                started.ToString("yyyy-MM-ddTHH:mm:ss.fffffffZ", CultureInfo.InvariantCulture) + "']]]";
            bool terminal = false;
            using (var reader = new EventLogReader(new EventLogQuery(channel, PathType.LogName, query) { ReverseDirection = true }))
                for (int n = 0; n < 256; n++)
                {
                    using (var record = reader.ReadEvent())
                    {
                        if (record == null) break;
                        string[] values = record.Properties.Select(p => Convert.ToString(p.Value, CultureInfo.InvariantCulture)).ToArray();
                        if (!Matches(record.Id, values, printer, job, title)) continue;
                        string reference = "Event " + record.Id + ", record " + record.RecordId + ". ";
                        if (record.Id == 842 && values.Length >= 6)
                        {
                            bool ok = values[5] == "0";
                            Once("Print processor", ok ? "Observed" : "Error", reference + (ok ? "Processor returned success." : "Processor reported an error."));
                        }
                        else if (record.Id == 307) { Once("Port handoff", "Observed", reference + "Windows reported printing through the port."); terminal = true; }
                        else if (record.Id == 372) { Once("Print processor", "Failed", reference + "Windows reported the test document failed."); terminal = true; }
                    }
                }
            return terminal;
        }

        bool PollEvents(string channel, bool operational, ref bool readable)
        {
            if (!readable) return false;
            try { return ReadEvents(channel, operational); }
            catch (Exception ex)
            {
                readable = false;
                Once(operational ? "Print Job History" : "Print errors", StaffReport.Failure(ex), "Event channel could not be read.");
                return false;
            }
        }

        void Monitor()
        {
            Begin("Queue", "Checking the assigned job and local print events for up to 20 seconds.");
            bool history = false, adminLog = true;
            try { using (var config = new EventLogConfiguration(StaffReport.OperationalChannel)) history = config.IsEnabled; }
            catch (Exception ex) { Once("Print Job History", StaffReport.Failure(ex), "Channel configuration could not be read."); }
            if (!history) Once("Port handoff", "Unverified", "Print Job History is disabled or unavailable.");
            var timer = Stopwatch.StartNew();
            PrintQueue queue = null;
            try
            {
                using (var server = new LocalPrintServer())
                {
                    try { queue = server.GetPrintQueue(printer); }
                    catch (Exception ex) { Once("Queue", StaffReport.Failure(ex), "Cannot inspect this queue."); }
                    do
                    {
                        if (queue != null)
                            try
                            {
                                queue.Refresh();
                                var queueFlags = queue.QueueStatus & (PrintQueueStatus.Paused | PrintQueueStatus.Offline |
                                    PrintQueueStatus.Error | PrintQueueStatus.PaperOut | PrintQueueStatus.PaperJam | PrintQueueStatus.UserIntervention);
                                if (queueFlags != PrintQueueStatus.None) Once("Queue", "Blocked", "Queue flags: " + queueFlags + ".");
                                using (var info = queue.GetJob(job))
                                {
                                    if (!string.Equals(info.Name, title, StringComparison.Ordinal))
                                        Once("Queue", "Unverified", "Could not verify the test job identity.");
                                    else
                                    {
                                        var flags = info.JobStatus;
                                        var blocked = flags & (PrintJobStatus.Paused | PrintJobStatus.Error | PrintJobStatus.Blocked |
                                            PrintJobStatus.Offline | PrintJobStatus.PaperOut | PrintJobStatus.UserIntervention);
                                        Once("Queue", blocked == 0 ? "Observed" : "Blocked", "Job " + job + " flags: " + flags + ".");
                                    }
                                }
                            }
                            catch (Exception ex) { Once("Queue", "Unverified", "Job lookup: " + StaffReport.Failure(ex) + ". The job may already have left."); }
                        bool done = PollEvents(StaffReport.OperationalChannel, true, ref history);
                        done |= PollEvents("Microsoft-Windows-PrintService/Admin", false, ref adminLog);
                        if (done) return;
                        Thread.Sleep(800);
                    } while (timer.Elapsed.TotalSeconds < 20);
                }
            }
            finally { if (queue != null) queue.Dispose(); }
            Once("Port handoff", "Unverified", "No matching Windows completion event observed in the time window. Check the printer and its connection.");
        }
    }
}
