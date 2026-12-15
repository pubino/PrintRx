using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Diagnostics.Eventing.Reader;
using System.IO;
using System.Linq;
using System.Printing;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.Cryptography;
using System.ServiceProcess;
using System.Text;
using System.Text.RegularExpressions;

namespace PrintRx
{
    [DataContract]
    internal sealed class PrinterReading
    {
        [DataMember] internal string QueueKey;
        [DataMember] internal string Driver;
        [DataMember] internal string Port;
        [DataMember] internal string Status;
        [DataMember] internal int? QueuedJobs;

        // Use the same identifiers as technician case files.
        internal static string Key(string value)
        {
            return string.IsNullOrEmpty(value) ? null : FullKey(value).Substring(0, 20);
        }

        internal static string FullKey(string value)
        {
            if (string.IsNullOrEmpty(value)) return null;
            using (var sha = SHA256.Create())
                return BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(value.ToUpperInvariant()))).Replace("-", "");
        }

        internal static string PortLabel(string port)
        {
            if (string.IsNullOrEmpty(port)) return null;
            return Regex.IsMatch(port, @"^(USB|DOT4_|LPT|COM)\d+:?$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)
                ? port : "Other-" + Key(port);
        }
    }

    [DataContract]
    internal sealed class StaffPrinter
    {
        [DataMember] internal string Name;
        [DataMember] internal PrinterReading Reading;
        public override string ToString() { return Name; }
    }

    [DataContract]
    internal sealed class QueueInventory
    {
        [DataMember] internal string State;
        [DataMember] internal List<StaffPrinter> Printers = new List<StaffPrinter>();

        // Keep the Windows connection address through discovery, selection and submission.
        internal PrinterReading AddQueue(string shortName, string fullName)
        {
            string name = string.IsNullOrEmpty(fullName) ? shortName : fullName;
            var reading = new PrinterReading { QueueKey = PrinterReading.Key(name) };
            Printers.Add(new StaffPrinter { Name = name, Reading = reading });
            return reading;
        }

        // Called in a short-lived process with the caller's token. A stalled print provider
        // must not block the window or prevent exporting the independent spooler observation.
        internal static void WriteWorkerResult()
        {
            var result = new QueueInventory { State = "OK" };
            try
            {
                var fields = new[] { PrintQueueIndexedProperty.Name, PrintQueueIndexedProperty.NumberOfJobs,
                    PrintQueueIndexedProperty.QueueStatus, PrintQueueIndexedProperty.QueueDriver, PrintQueueIndexedProperty.QueuePort };
                using (var server = new LocalPrintServer(PrintSystemDesiredAccess.EnumerateServer))
                using (var queues = server.GetPrintQueues(fields, new[] { EnumeratedPrintQueueTypes.Local, EnumeratedPrintQueueTypes.Connections }))
                    foreach (var q in queues)
                    using (q)
                    {
                        var reading = result.AddQueue(q.Name, q.FullName);
                        try
                        {
                            reading.Status = q.QueueStatus == PrintQueueStatus.None ? "No flags reported" : q.QueueStatus.ToString();
                            reading.QueuedJobs = q.NumberOfJobs;
                            reading.Driver = q.QueueDriver == null ? null : q.QueueDriver.Name;
                            reading.Port = PrinterReading.PortLabel(q.QueuePort == null ? null : q.QueuePort.Name);
                        }
                        catch (Exception ex) { reading.Status = reading.Status ?? StaffReport.Failure(ex); }
                    }
            }
            catch (Exception ex) { result.State = StaffReport.Failure(ex); }
            using (var stream = Console.OpenStandardOutput())
                new DataContractJsonSerializer(typeof(QueueInventory)).WriteObject(stream, result);
        }

        // Local queues registered for the whole PC. Per-user network connections are not listed here.
        internal static string[] Registered()
        {
            using (var key = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Print\Printers"))
                return key == null ? new string[0] : key.GetSubKeyNames();
        }

        // One sorted list of every queue a technician can select, from the registry and the print system.
        internal static string[] Merge(IEnumerable<string> registered, IEnumerable<string> inventory)
        {
            var names = registered.Concat(inventory).Where(n => !string.IsNullOrWhiteSpace(n)).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
            Array.Sort(names, StringComparer.CurrentCultureIgnoreCase);
            return names;
        }

        internal static QueueInventory Read() { return ReadForRequest(null); }

        internal static QueueInventory ReadForRequest(ChatPrompts request)
        {
            if (request != null) request.ThrowIfStopped();
            try
            {
                var info = new ProcessStartInfo(typeof(QueueInventory).Assembly.Location, "--read-printer-status") {
                    UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, StandardOutputEncoding = Encoding.UTF8
                };
                using (var process = Process.Start(info))
                {
                    var output = process.StandardOutput.ReadToEndAsync();
                    int limit = request == null ? 12000 : (int)Math.Min(12000, request.Remaining.TotalMilliseconds);
                    using (var cancel = request == null ? default(System.Threading.CancellationTokenRegistration) :
                        request.Token.Register(() => JobTrace.StopWorker(process)))
                    if (!process.WaitForExit(limit))
                    {
                        JobTrace.StopWorker(process);
                        return new QueueInventory { State = "Timed out" };
                    }
                    if (process.ExitCode != 0) return new QueueInventory { State = "Unavailable" };
                    using (var stream = new MemoryStream(Encoding.UTF8.GetBytes(output.GetAwaiter().GetResult())))
                        return (QueueInventory)new DataContractJsonSerializer(typeof(QueueInventory)).ReadObject(stream);
                }
            }
            catch (Exception ex) { return new QueueInventory { State = StaffReport.Failure(ex) }; }
            finally { if (request != null) request.ThrowIfStopped(); }
        }
    }

    [DataContract]
    internal sealed class StaffReport
    {
        [DataMember] internal string CapturedUtc, Version, Mode, PrintSpooler, OperationalLog, QueueInventoryStatus, SelectedQueueKey;
        [DataMember(EmitDefaultValue = false)] internal string InventoryUtc;
        [DataMember] internal int? VisibleQueueCount;
        [DataMember] internal PrinterReading[] Queues;
        [DataMember(EmitDefaultValue = false)] internal JobTrace TestPage;
        internal List<StaffPrinter> Picker = new List<StaffPrinter>();

        internal static string Failure(Exception ex)
        {
            var win = ex.GetBaseException() as Win32Exception;
            return ex is UnauthorizedAccessException || ex.HResult == unchecked((int)0x80070005) || (win != null && win.NativeErrorCode == 5)
                ? "Access denied" : "Unavailable";
        }

        internal const string OperationalChannel = "Microsoft-Windows-PrintService/Operational";

        internal static StaffReport ReadSystem(string mode)
        {
            var r = new StaffReport { CapturedUtc = DateTime.UtcNow.ToString("o"), Version = typeof(StaffReport).Assembly.GetName().Version.ToString(3),
                Mode = mode, QueueInventoryStatus = "Not checked", Queues = new PrinterReading[0] };
            try { using (var service = new ServiceController("Spooler")) r.PrintSpooler = service.Status.ToString(); }
            catch (Exception ex) { r.PrintSpooler = Failure(ex); }
            try
            {
                using (var log = new EventLogConfiguration(OperationalChannel))
                    r.OperationalLog = log.IsEnabled ? "Enabled" : "Disabled";
            }
            catch (Exception ex) { r.OperationalLog = Failure(ex); }
            return r;
        }

        internal void SetInventory(QueueInventory inventory)
        {
            QueueInventoryStatus = inventory.State;
            InventoryUtc = inventory.State == "OK" ? DateTime.UtcNow.ToString("o") : null;
            Picker = inventory.Printers.OrderBy(p => p.Name, StringComparer.CurrentCultureIgnoreCase).ToList();
            Queues = Picker.Select(p => p.Reading).ToArray();
            VisibleQueueCount = inventory.State == "OK" ? (int?)Queues.Length : null;
        }

        internal static StaffReport Observe(string mode, ChatPrompts request = null)
        {
            var result = ReadSystem(mode);
            result.SetInventory(QueueInventory.ReadForRequest(request));
            return result;
        }

        string Waiting()
        {
            if (QueueInventoryStatus != "OK" || Queues.Any(q => !q.QueuedJobs.HasValue)) return "unknown";
            return Queues.Sum(q => (long)q.QueuedJobs.Value).ToString();
        }

        internal string Recovery(StaffReport before)
        {
            bool comparable = before.QueueInventoryStatus == "OK" && QueueInventoryStatus == "OK" &&
                new HashSet<string>(before.Queues.Select(q => q.QueueKey)).SetEquals(Queues.Select(q => q.QueueKey));
            string prior = before.Waiting(), current = Waiting();
            return "Print Spooler: " + before.PrintSpooler + " → " + PrintSpooler +
                ". Waiting jobs: " + prior + " → " + current + ". " +
                (!comparable ? "Visible printers changed or lookup failed. Check the queues again." :
                 current == "unknown" || prior == "unknown" ? "Some job counts were unavailable." :
                 "Check the physical output before resending.");
        }

        internal void Export(string path, bool replace) { ReportFile.Save(path, this, replace); }
    }
}
