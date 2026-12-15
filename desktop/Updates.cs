using System;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;

namespace PrintRx
{
    internal static class Updates
    {
        const string Releases = "https://github.com/pubino/PrintRx/releases/";
        internal static readonly Version Current = typeof(Updates).Assembly.GetName().Version;
        static readonly string Executable = typeof(Updates).Assembly.Location;

        // Use GitHub's latest stable redirect so PCs sharing a campus IP need no API token.
        internal static Version ParseRelease(string location)
        {
            string prefix = Releases + "tag/v";
            Version version;
            if (location == null || !location.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) ||
                !Version.TryParse(location.Substring(prefix.Length), out version) || version.Build < 0 ||
                version.ToString(3) != location.Substring(prefix.Length))
                throw new InvalidDataException("Unexpected release tag.");
            return new Version(version.Major, version.Minor, version.Build, 0);
        }

        static HttpClient Client(int seconds, long limit)
        {
            // Framework csc builds can inherit older TLS defaults on Windows 10.
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
            var client = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false }) {
                Timeout = TimeSpan.FromSeconds(seconds), MaxResponseContentBufferSize = limit
            };
            client.DefaultRequestHeaders.UserAgent.ParseAdd("PrintRx/" + Current.ToString(3));
            return client;
        }

        internal static async Task<Version> Latest()
        {
            using (var client = Client(8, 65536))
            using (var response = await client.GetAsync(Releases + "latest").ConfigureAwait(false))
            {
                if (response.StatusCode != HttpStatusCode.Found) throw new IOException("Release check unavailable.");
                return ParseRelease(response.Headers.Location == null ? null : response.Headers.Location.ToString());
            }
        }

        static async Task<byte[]> Asset(Version version, string file, long limit)
        {
            var url = new Uri(Releases + "download/v" + version.ToString(3) + "/" + file);
            using (var client = Client(30, limit))
            using (var redirect = await client.GetAsync(url).ConfigureAwait(false))
            {
                var link = redirect.Headers.Location;
                if (redirect.StatusCode != HttpStatusCode.Found || link == null || !link.IsAbsoluteUri ||
                    link.Scheme != Uri.UriSchemeHttps || link.Host != "release-assets.githubusercontent.com" || !link.IsDefaultPort)
                    throw new InvalidDataException("Unexpected release download location.");
                return await client.GetByteArrayAsync(link).ConfigureAwait(false);
            }
        }

        internal static void CheckHash(string sums, byte[] bytes)
        {
            var entries = Regex.Matches(sums, @"(?m)^([0-9a-fA-F]{64})  PrintRx\.exe\r?$");
            using (var sha = SHA256.Create())
            {
                var hash = BitConverter.ToString(sha.ComputeHash(bytes)).Replace("-", "");
                if (entries.Count != 1 || !hash.Equals(entries[0].Groups[1].Value, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("PrintRx checksum verification failed.");
            }
        }

        // Reuse the exact publisher, timestamp, issuer and identity checks run by release CI.
        // The embedded command is fixed. The candidate path travels as data.
        internal static void Verify(string path, Version version)
        {
            string script;
            using (var reader = new StreamReader(typeof(Updates).Assembly.GetManifestResourceStream("ReleaseVerifier.txt")))
                script = "& {\n" + reader.ReadToEnd() + "\n} -File $env:PRINTRX_CANDIDATE";
            var info = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"),
                "-NoLogo -NoProfile -NonInteractive -EncodedCommand " + Convert.ToBase64String(Encoding.Unicode.GetBytes(script))) {
                WorkingDirectory = Environment.SystemDirectory, UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true
            };
            info.EnvironmentVariables["PRINTRX_CANDIDATE"] = path;
            using (var process = Process.Start(info))
            {
                var output = process.StandardOutput.ReadToEndAsync();
                process.BeginErrorReadLine();
                if (!process.WaitForExit(30000))
                {
                    process.Kill();
                    throw new IOException("Windows timed out checking the update signature.");
                }
                if (process.ExitCode != 0 || !output.Result.StartsWith("Verified the Princeton University Trusted Signing identity on ", StringComparison.Ordinal))
                    throw new InvalidDataException("Windows could not verify the Princeton University signature.");
            }
            if (FileVersionInfo.GetVersionInfo(path).ProductName != "PrintRx" || AssemblyName.GetAssemblyName(path).Version != version)
                throw new InvalidDataException("The downloaded app does not match the release.");
        }

        internal static bool Enabled
        {
            get
            {
                string policy = Environment.GetEnvironmentVariable("PRINTRX_UPDATES", EnvironmentVariableTarget.Machine);
                string value = policy ?? Environment.GetEnvironmentVariable("PRINTRX_UPDATES");
                if (value == null || value == "1") return true;
                if (value == "0") return false;
                throw new InvalidOperationException("PRINTRX_UPDATES must be 0 or 1.");
            }
        }

        internal static bool CanInstall(string path, bool elevated)
        {
            bool installed = path.Equals(Program.InstalledPath, StringComparison.OrdinalIgnoreCase);
            if (elevated) return installed && Program.IsAdminControlled(path);
            return !installed && Path.GetFileName(path).Equals("PrintRx.exe", StringComparison.OrdinalIgnoreCase)
                && !File.Exists(Path.Combine(Path.GetDirectoryName(path), "mcp.json"));
        }

        // Keep one checksum-verified download in memory. No executable is written into
        // the installation directory until the user explicitly approves installation.
        internal sealed class Package
        {
            internal readonly Version Version;
            internal readonly string Sums;
            internal readonly byte[] Bytes;

            internal Package(Version version, string sums, byte[] bytes)
            {
                CheckHash(sums, bytes);
                Version = version;
                Sums = sums;
                Bytes = bytes;
            }
        }

        static void RequireEligible(Version version)
        {
            if (!Enabled || version <= Current || !CanInstall(Executable, Program.IsAdministrator()))
                throw new InvalidOperationException("Ask IT to update this copy of PrintRx.");
        }

        internal static async Task<Package> Download(Version version)
        {
            RequireEligible(version);
            byte[] sums = await Asset(version, "SHA256SUMS.txt", 16384).ConfigureAwait(false);
            byte[] bytes = await Asset(version, "PrintRx.exe", 16 * 1024 * 1024).ConfigureAwait(false);
            return new Package(version, Encoding.ASCII.GetString(sums), bytes);
        }

        internal static async Task Install(Version version, Package cached)
        {
            RequireEligible(version);
            Package package = cached != null && cached.Version == version ? cached : await Download(version).ConfigureAwait(false);
            byte[] bytes = package.Bytes;
            string stage = Executable + "." + Guid.NewGuid().ToString("N") + ".exe";
            using (var stream = new FileStream(stage, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                try { stream.Write(bytes, 0, bytes.Length); }
                catch { stream.Close(); File.Delete(stage); throw; }
            }
            try
            {
                using (var held = File.Open(stage, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    CheckHash(package.Sums, File.ReadAllBytes(stage));
                    Verify(stage, version);
                }
                RequireEligible(version);
                ReplaceAndRestart(stage);
            }
            finally { if (File.Exists(stage)) File.Delete(stage); }
        }

        static void ReplaceAndRestart(string stage)
        {
            // The old Windows image remains mapped until exit. Keep one verified rollback copy.
            string previous = Path.ChangeExtension(Executable, "previous.exe");
            using (var guard = new FileStream(Executable + ".update.lock", FileMode.CreateNew,
                FileAccess.ReadWrite, FileShare.None, 1, FileOptions.DeleteOnClose))
            {
                if (AssemblyName.GetAssemblyName(Executable).Version != Current)
                    throw new IOException("Another copy updated PrintRx. Close and reopen it.");
                if (File.Exists(previous))
                {
                    Version prior = AssemblyName.GetAssemblyName(previous).Version;
                    if (prior >= Current) throw new IOException("A newer backup exists. Ask IT to check the installation.");
                    Verify(previous, prior);
                    File.Delete(previous);
                }
                try { File.Replace(stage, Executable, previous); }
                catch
                {
                    if (!File.Exists(Executable) && File.Exists(previous)) File.Move(previous, Executable);
                    throw;
                }
                try
                {
                    using (var child = Process.Start(new ProcessStartInfo(Executable) {
                        UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(Executable)
                    }))
                    {
                        if (child == null) throw new IOException("Windows could not start PrintRx.");
                    }
                }
                catch { File.Replace(previous, Executable, null); throw; }
            }
        }
    }
}
