using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;

namespace Printenician
{
    internal static class CaptureWorker
    {
        internal static ProcessStartInfo StartInfo(string kit, IDictionary<string, string> inputs)
        {
            string command;
            using (var reader = new StreamReader(Assembly.GetExecutingAssembly().GetManifestResourceStream("CaptureHost.txt")))
                command = Convert.ToBase64String(Encoding.Unicode.GetBytes(reader.ReadToEnd()));
            var info = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"),
                "-NoLogo -NoProfile -NonInteractive -EncodedCommand " + command) {
                WorkingDirectory = kit, UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
            };
            // Never inherit a configuration request from the parent environment.
            info.EnvironmentVariables["PRINTENICIAN_REQUEST"] = "capture";
            info.EnvironmentVariables.Remove("PRINTENICIAN_APPLY");
            info.EnvironmentVariables.Remove("PRINTENICIAN_SID");
            if (inputs != null)
                foreach (var item in inputs) info.EnvironmentVariables["PRINTENICIAN_" + item.Key] = item.Value;
            return info;
        }

        internal static void Run(string kit, IDictionary<string, string> inputs, Func<string, bool> confirm)
        {
            Execute(kit, inputs, confirm, false);
        }

        internal static string Execute(string kit, IDictionary<string, string> inputs, Func<string, bool> confirm, bool driver)
        {
            string result = null;
            using (var process = Process.Start(StartInfo(kit, inputs)))
            {
                var errors = process.StandardError.ReadToEndAsync();
                try
                {
                    string line;
                    while (true)
                    {
                        var next = process.StandardOutput.ReadLineAsync();
                        if (driver && !next.Wait(TimeSpan.FromSeconds(90)))
                        {
                            process.Kill();
                            throw new IOException("The print provider timed out. Refresh the driver status and check for a saved trial before retrying.");
                        }
                        line = next.GetAwaiter().GetResult();
                        if (line == null) break;
                        if (driver && result == null && line.StartsWith("driver ", StringComparison.Ordinal))
                        {
                            result = line.Substring(7);
                            continue;
                        }
                        if (line != "policy AllSigned" && line != "policy RemoteSigned" &&
                            !System.Text.RegularExpressions.Regex.IsMatch(line, @"^publisher [0-9A-F]{40}$"))
                            throw new IOException("Unexpected response from Windows PowerShell.");
                        process.StandardInput.WriteLine(confirm(line) ? "yes" : "no");
                    }
                    process.WaitForExit();
                    if (process.ExitCode == 2) throw new OperationCanceledException();
                    if (process.ExitCode != 0)
                    {
                        string message = errors.GetAwaiter().GetResult().Trim();
                        throw new IOException(message.Length == 0 ? "Windows PowerShell could not complete the capture." : message);
                    }
                    return result;
                }
                finally
                {
                    process.StandardInput.Close();
                    process.WaitForExit();
                }
            }
        }
    }
}
