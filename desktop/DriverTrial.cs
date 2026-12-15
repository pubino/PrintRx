using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;

namespace Printenician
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
