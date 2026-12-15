using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Text;
using System.Text.RegularExpressions;
using System.Xml;
using System.Xml.Linq;

namespace PrintRx
{
    internal sealed class SavedCase
    {
        const int MaxJsonBytes = 16 * 1024 * 1024;
        static readonly Regex CaptureName = new Regex(@"^(\d{3,10})-(healthy|incident|baseline|before-restart|after-restart|selected-queue|observation)\.json$", RegexOptions.CultureInvariant);
        internal readonly string SourcePath;
        readonly bool archive;
        internal readonly string Id, Kind;
        internal readonly string[] Captures;
        internal readonly DateTime SavedAt;
        public override string ToString() { return Kind + " · " + SavedAt.ToString("g") + " · " + Id.Substring(0, Math.Min(8, Id.Length)); }

        internal SavedCase(string file)
        {
            SourcePath = Path.GetFullPath(file);
            archive = string.Equals(Path.GetExtension(SourcePath), ".zip", StringComparison.OrdinalIgnoreCase);
            if (!archive && !string.Equals(Path.GetFileName(SourcePath), "case.json", StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Select case.json from a saved case or open its exported ZIP.");

            string[] names;
            XElement metadata;
            if (archive)
            {
                using (var zip = ZipFile.OpenRead(SourcePath))
                {
                    names = zip.Entries.Select(e => e.FullName).Where(n => CaptureName.IsMatch(n)).ToArray();
                    metadata = ReadEntry(zip, "case.json");
                    SavedAt = zip.GetEntry("case.json").LastWriteTime.LocalDateTime;
                }
            }
            else
            {
                names = Directory.EnumerateFiles(Path.GetDirectoryName(SourcePath), "*.json").Select(Path.GetFileName).Where(n => CaptureName.IsMatch(n)).ToArray();
                metadata = ReadLocal(SourcePath);
                SavedAt = File.GetLastWriteTime(SourcePath);
            }
            Id = (string)metadata.Element("Incident");
            Kind = (string)metadata.Element("Kind") ?? "Case";
            if ((string)metadata.Element("Schema") != "1" || string.IsNullOrWhiteSpace(Id))
                throw new InvalidDataException("This file does not contain a supported PrintRx case.");
            if (names.Length == 0) throw new InvalidDataException("This case has no completed captures.");
            if (names.Distinct(StringComparer.OrdinalIgnoreCase).Count() != names.Length)
                throw new InvalidDataException("This case contains duplicate capture names.");
            Captures = names.OrderBy(n => long.Parse(CaptureName.Match(n).Groups[1].Value, CultureInfo.InvariantCulture)).ToArray();
        }

        internal bool IsEvidenceFile(string destination)
        {
            if (string.Equals(destination, SourcePath, StringComparison.OrdinalIgnoreCase)) return true;
            return !archive && string.Equals(Path.GetDirectoryName(destination), Path.GetDirectoryName(SourcePath), StringComparison.OrdinalIgnoreCase)
                && Regex.IsMatch(Path.GetFileName(destination), @"^\d+-", RegexOptions.CultureInvariant);
        }

        internal XElement ReadCapture(string name)
        {
            if (!Captures.Contains(name)) throw new InvalidDataException("Select a numbered capture from this case.");
            XElement capture;
            if (archive)
            {
                using (var zip = ZipFile.OpenRead(SourcePath)) capture = ReadEntry(zip, name);
            }
            else capture = ReadLocal(Path.Combine(Path.GetDirectoryName(SourcePath), name));
            var snapshot = capture.Element("Snapshot");
            var match = CaptureName.Match(name);
            if (snapshot == null || !snapshot.HasElements || (string)capture.Element("Capture") != match.Groups[2].Value ||
                (string)capture.Element("Number") != long.Parse(match.Groups[1].Value, CultureInfo.InvariantCulture).ToString(CultureInfo.InvariantCulture))
                throw new InvalidDataException("The selected capture is incomplete or its label does not match its filename.");
            return capture;
        }

        static XElement ReadLocal(string file)
        {
            using (var stream = File.OpenRead(file)) return ReadJson(stream, stream.Length);
        }

        static XElement ReadEntry(ZipArchive zip, string name)
        {
            var entries = zip.Entries.Where(e => e.FullName == name).Take(2).ToArray();
            if (entries.Length != 1) throw new InvalidDataException("The ZIP needs exactly one " + name + " at its top level.");
            using (var stream = entries[0].Open()) return ReadJson(stream, entries[0].Length);
        }

        static XElement ReadJson(Stream stream, long length)
        {
            if (length <= 0 || length > MaxJsonBytes) throw new InvalidDataException("Each case JSON file must be within 16 MB.");
            // Read only the declared entry size. Never extract paths or instantiate types supplied by a case.
            var bytes = new byte[(int)length];
            int offset = 0;
            while (offset < bytes.Length)
            {
                int read = stream.Read(bytes, offset, bytes.Length - offset);
                if (read == 0) throw new EndOfStreamException("Incomplete case file.");
                offset += read;
            }
            if (stream.ReadByte() != -1) throw new InvalidDataException("The case file size changed while reading.");
            var quotas = new XmlDictionaryReaderQuotas { MaxDepth = 32, MaxStringContentLength = 65536 };
            using (var reader = JsonReaderWriterFactory.CreateJsonReader(bytes, quotas)) return XElement.Load(reader);
        }
    }

    internal static class ReportFile
    {
        // The command line and console have no overwrite prompt, so they pass replace: false and an
        // existing report, trace or case file is never lost to a mistyped path. The GUI save dialog
        // has already asked the user, so it passes replace: true.
        internal static void Save<T>(string destination, T data, bool replace)
        {
            Write(destination, replace, temp => {
                using (var stream = new FileStream(temp, FileMode.CreateNew, FileAccess.Write))
                using (var json = JsonReaderWriterFactory.CreateJsonWriter(stream, Encoding.UTF8, false, true, "  "))
                    new DataContractJsonSerializer(typeof(T)).WriteObject(json, data);
            });
        }

        internal static void Write(string destination, bool replace, Action<string> create)
        {
            if (!replace) RequireNew(destination);
            string temp = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                create(temp);
                if (replace && File.Exists(destination)) File.Replace(temp, destination, null);
                else
                {
                    // File.Move never replaces, so a file created meanwhile still survives.
                    try { File.Move(temp, destination); }
                    catch (IOException) { RequireNew(destination); throw; }
                }
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }

        internal static void RequireNew(string destination)
        {
            if (File.Exists(destination) || Directory.Exists(destination))
                throw new IOException(destination + " already exists. Choose a new file name.");
        }

    }

    [DataContract]
    public sealed class ComparisonRow
    {
        [DataMember(Order = 0)] public string Field { get; private set; }
        [DataMember(Order = 1)] public string Baseline { get; private set; }
        [DataMember(Order = 2)] public string Incident { get; private set; }
        [DataMember(Order = 3)] public string Result { get; private set; }

        internal ComparisonRow(string field, string baseline, string incident, bool comparable)
        {
            Field = field; Baseline = baseline; Incident = incident;
            Result = !comparable ? "Incomplete" : baseline == incident ? "Same" : "Changed";
        }
    }

    [DataContract]
    internal sealed class ComparedCapture
    {
        [DataMember] internal readonly string CaseId;
        [DataMember] internal readonly string Capture;
        [DataMember] internal readonly string CapturedUtc;
        internal readonly SavedCase Source;

        internal ComparedCapture(SavedCase source, string capture, XElement data)
        {
            Source = source;
            CaseId = source.Id;
            Capture = capture;
            DateTimeOffset time;
            if (DateTimeOffset.TryParse((string)data.Element("Snapshot").Element("Utc"), CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal, out time)) CapturedUtc = time.UtcDateTime.ToString("o", CultureInfo.InvariantCulture);
        }

        internal string DisplayTime { get { return CapturedUtc == null ? "Time unavailable" : CapturedUtc.Substring(0, 19).Replace('T', ' ') + " UTC"; } }
    }

    [DataContract]
    internal sealed class CaseComparison
    {
        [DataMember(Order = 0)] internal readonly ComparedCapture Baseline;
        [DataMember(Order = 1)] internal readonly ComparedCapture PostIncident;
        [DataMember(Order = 2)] internal readonly ComparisonRow[] Rows;
        internal string CaptureTimes { get { return "Baseline: " + Baseline.DisplayTime + "   ·   Post-incident: " + PostIncident.DisplayTime; } }

        CaseComparison(IEnumerable<ComparisonRow> rows, ComparedCapture baseline, ComparedCapture incident)
        {
            Rows = rows.OrderBy(r => r.Result == "Changed" ? 0 : r.Result == "Incomplete" ? 1 : 2).ToArray();
            Baseline = baseline;
            PostIncident = incident;
        }

        internal void Export(string destination, bool replace)
        {
            destination = Path.GetFullPath(destination);
            if (Baseline.Source.IsEvidenceFile(destination) || PostIncident.Source.IsEvidenceFile(destination))
                throw new IOException("Choose a filename outside the source evidence.");
            ReportFile.Save(destination, this, replace);
        }

        static readonly string[,] Fields = {
            { "Service", "State", "Spooler state" }, { "Service", "ProcessId", "Spooler PID" },
            { "Queue", "Found", "Queue present" }, { "Queue", "Key", "Queue key" },
            { "Queue", "WorkOffline", "Work offline" }, { "QueueFlags", "Flags", "Queue status" },
            { "Queue", "Port", "Queue port" }, { "Port", "Monitor", "Port monitor" },
            { "Queue", "Driver", "Queue driver" }, { "Driver", "DriverVersion", "Driver version" },
            { "Paper", "PaperSize", "Default paper" }, { "Jobs", "Count", "Queued jobs" },
            { "SpoolFiles", "FileCount", "Spool files" }, { "System", "BootUtc", "Last boot (UTC)" }
        };

        static string Value(XElement capture, string section, string field, out bool available)
        {
            var probe = capture.Element("Snapshot").Element(section);
            available = false;
            if (probe == null) return "Not captured";
            string state = (string)probe.Element("State");
            if (state != "OK") return string.IsNullOrEmpty(state) ? "Unavailable" : state;
            var value = probe.Elements("Rows").Elements("item").Take(1).Elements(field).FirstOrDefault();
            if (value == null || value.HasElements || (string)value.Attribute("type") == "null" || value.Value.Length == 0)
                return "Not reported";
            available = true;
            return value.Value;
        }

        static int? PresentUsbNodes(XElement capture)
        {
            var devices = capture.Element("Snapshot").Element("Devices");
            if (devices == null || (string)devices.Element("State") != "OK") return null;
            var rows = devices.Element("Rows");
            if (rows == null || (string)rows.Attribute("type") != "array") return null;
            int present = 0;
            foreach (var node in rows.Elements("item"))
            {
                bool usb, connected;
                if (!bool.TryParse((string)node.Element("UsbPrintNode"), out usb)) return null;
                if (!usb) continue;
                if (!bool.TryParse((string)node.Element("Present"), out connected)) return null;
                if (connected) ++present;
            }
            return present;
        }

        internal static CaseComparison Compare(SavedCase baseline, string before, SavedCase incident, string after)
        {
            if (string.Equals(baseline.Id, incident.Id, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Choose two different cases. These selections have the same case ID.");
            var left = baseline.ReadCapture(before);
            var right = incident.ReadCapture(after);
            var rows = new List<ComparisonRow>();
            for (int i = 0; i < Fields.GetLength(0); ++i)
            {
                bool hadValue, hasValue;
                string a = Value(left, Fields[i, 0], Fields[i, 1], out hadValue);
                string b = Value(right, Fields[i, 0], Fields[i, 1], out hasValue);
                rows.Add(new ComparisonRow(Fields[i, 2], a, b, hadValue && hasValue));
            }
            int? oldUsb = PresentUsbNodes(left), newUsb = PresentUsbNodes(right);
            rows.Add(new ComparisonRow("USB print nodes (PC)", oldUsb.HasValue ? oldUsb.Value.ToString() : "Unavailable",
                newUsb.HasValue ? newUsb.Value.ToString() : "Unavailable", oldUsb.HasValue && newUsb.HasValue));
            string oldPage = (string)left.Element("PhysicalPage"), newPage = (string)right.Element("PhysicalPage");
            bool bothTested = !string.IsNullOrEmpty(oldPage) && !string.IsNullOrEmpty(newPage) && oldPage != "Untested" && newPage != "Untested";
            rows.Add(new ComparisonRow("Physical page", string.IsNullOrEmpty(oldPage) ? "Untested" : oldPage,
                string.IsNullOrEmpty(newPage) ? "Untested" : newPage, bothTested));
            return new CaseComparison(rows, new ComparedCapture(baseline, before, left), new ComparedCapture(incident, after, right));
        }
    }
}
