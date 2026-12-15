using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;

namespace PrintRx
{
    [DataContract]
    internal sealed class DriverTrial
    {
        [DataMember] internal string Current { get; private set; }
        [DataMember] internal string Original { get; private set; }
        [DataMember] internal string Alternative { get; private set; }
        [DataMember] internal string OriginalPaper { get; private set; }
        [DataMember] internal string PortKey { get; private set; }
        [DataMember] internal string TrialId { get; private set; }
        [DataMember] internal string[] Candidates { get; private set; }
        internal string Printer { get; private set; }
        internal bool Active { get { return !string.IsNullOrEmpty(TrialId); } }

        internal static string RecoveryFolder
        {
            get { return Path.Combine(Environment.SystemDirectory, @"config\systemprofile\AppData\Local\Printenician\DriverTrials"); }
        }

        // A trial survives app closure. Read only its driver name, never its saved print ticket.
        [DataContract]
        sealed class TrialHeader
        {
            [DataMember] internal string Alternative { get; set; }
        }

        internal static string Warning(string folder, IEnumerable<string> names, Dictionary<string,string> observed)
        {
            try
            {
                var queues = names.Distinct(StringComparer.OrdinalIgnoreCase).ToDictionary(PrinterReading.FullKey);
                var warnings = new List<string>();
                foreach (string path in Directory.GetFiles(folder, "*.json"))
                {
                    string key = Path.GetFileNameWithoutExtension(path).ToUpperInvariant();
                    if (!Regex.IsMatch(key, @"\A[0-9A-F]{64}\z")) continue;
                    string printer, driver;
                    if (!queues.TryGetValue(key, out printer)) { warnings.Add("Saved trial for an unavailable printer"); continue; }
                    if (!observed.TryGetValue(printer, out driver) && printer.IndexOf('\\') < 0)
                        driver = Microsoft.Win32.Registry.GetValue(@"HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Print\Printers\" + printer, "Printer Driver", null) as string;
                    if (!string.IsNullOrEmpty(driver) && new FileInfo(path).Length < 4194304)
                    {
                        using (var file = File.OpenRead(path))
                        {
                            var header = (TrialHeader)new DataContractJsonSerializer(typeof(TrialHeader)).ReadObject(file);
                            if (header != null && string.Equals(driver, header.Alternative, StringComparison.OrdinalIgnoreCase))
                            {
                                warnings.Add("Driver B active on " + printer + " (" + driver + ")");
                                continue;
                            }
                        }
                    }
                    warnings.Add("Unresolved driver trial on " + printer);
                }
                if (warnings.Count == 0) return null;
                string more = warnings.Count > 2 ? " and " + (warnings.Count - 2) + " more" : "";
                return "Warning: " + string.Join(" · ", warnings.Take(2)) + more + ". Check Drivers → Read drivers before printing.";
            }
            catch (DirectoryNotFoundException) { return null; }
            catch (Exception) { return "Warning: Could not verify saved driver trials. Check Drivers before printing."; }
        }

        internal string Description()
        {
            string current = "Current driver: " + Current;
            if (Active) return current + "\nSaved driver A: " + Original + " · Paper: " + OriginalPaper + "\nTrial driver B: " + Alternative;
            return Candidates.Length == 0 ? current + "\nWindows lists no other installed driver for this architecture." : current;
        }

        internal string Confirmation(string target)
        {
            return Active ? "Restore " + Printer + " to " + Original + " and reapply its saved queue defaults?"
                : "Switch " + Printer + " from " + Current + " to " + target + "? This affects everyone using this queue. Check that the driver supports the printer.";
        }

        internal static DriverTrial Read(string kit, string printer, Func<string, bool> policy)
        {
            TechnicianTools.RequireAdmin();
            var inputs = new Dictionary<string,string> { { "REQUEST", "driver" }, { "ACTION", "inspect" }, { "QUEUE", printer } };
            return Run(kit, printer, inputs, policy);
        }

        static DriverTrial Run(string kit, string printer, Dictionary<string,string> inputs, Func<string,bool> policy)
        {
            string reply = CaptureWorker.Execute(kit, inputs, policy, true);
            if (reply == null) throw new IOException("Windows returned no driver information.");
            using (var stream = new MemoryStream(Convert.FromBase64String(reply)))
            {
                var state = (DriverTrial)new DataContractJsonSerializer(typeof(DriverTrial)).ReadObject(stream);
                if (string.IsNullOrEmpty(state.Current) || string.IsNullOrEmpty(state.PortKey) || state.Candidates == null)
                    throw new IOException("Windows returned incomplete driver information.");
                state.Printer = printer;
                return state;
            }
        }

        internal DriverTrial Change(string kit, string target, Func<string, bool> policy)
        {
            TechnicianTools.RequireAdmin();
            if (!Active && Array.IndexOf(Candidates, target) < 0) throw new ArgumentException("Select an installed driver.");
            var inputs = new Dictionary<string,string> { { "REQUEST", "driver" }, { "ACTION", Active ? "restore" : "switch" },
                { "QUEUE", Printer }, { "EXPECTED", Current }, { "PORTKEY", PortKey }, { "TRIAL", TrialId ?? "" }, { "ALTERNATIVE", target ?? "" } };
            return Run(kit, Printer, inputs, policy);
        }
    }
}
