using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Threading;

namespace PrintRx
{
    // Each line on the inherited stdio pipe is one JSON-RPC message. stdout is protocol-only.
    // The reader thread keeps answering pings and cancellations while one tool call runs on its
    // own STA thread, so a Windows prompt can never block the connection.
    internal sealed class McpServer
    {
        internal const string TimeoutVariable = "PRINTRX_MCP_TIMEOUT_SECONDS";
        const int DefaultSeconds = 50, MinSeconds = 5, MaxSeconds = 600;
        readonly JavaScriptSerializer json = new JavaScriptSerializer { RecursionLimit = 24 };
        readonly TextWriter output;
        readonly TimeSpan budget;
        readonly object writeLock = new object(), callLock = new object();
        bool initialized, ready;
        ToolCall active;

        McpServer(TextWriter output, TimeSpan budget) { this.output = output; this.budget = budget; }

        // Returns the process exit code. An invalid setting stops before any protocol output.
        internal static int Start()
        {
            TimeSpan budget;
            string problem = ReadBudget(Environment.GetEnvironmentVariable(TimeoutVariable), out budget);
            if (problem != null) { Console.Error.WriteLine(problem); return 2; }
            using (var input = new StreamReader(Console.OpenStandardInput(), Encoding.UTF8))
            using (var output = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true })
            {
                var server = new McpServer(output, budget);
                string line;
                while ((line = ReadMessage(input)) != null) server.Receive(line);
                server.Disconnect();
            }
            return 0;
        }

        internal static string ReadBudget(string value, out TimeSpan budget)
        {
            budget = TimeSpan.FromSeconds(DefaultSeconds);
            if (string.IsNullOrEmpty(value)) return null;
            int seconds;
            if (!int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out seconds) || seconds < MinSeconds || seconds > MaxSeconds)
                return TimeoutVariable + " must be a whole number of seconds from " + MinSeconds + " to " + MaxSeconds + ".";
            budget = TimeSpan.FromSeconds(seconds);
            return null;
        }

        static string ReadMessage(TextReader input)
        {
            var line = new StringBuilder();
            int ch;
            while ((ch = input.Read()) >= 0 && ch != '\n')
                if (line.Length <= 65536) line.Append((char)ch);
            if (ch < 0 && line.Length == 0) return null;
            return line.Length > 65536 ? "" : line.ToString();
        }

        void Receive(string line)
        {
            var response = Handle(line);
            if (response != null) Write(response);
        }

        void Write(object message)
        {
            lock (writeLock) output.WriteLine(json.Serialize(message));
        }

        static object Error(object id, int code, string message)
        { return new { jsonrpc = "2.0", id, error = new { code, message } }; }

        static string StringField(Dictionary<string,object> fields, string name)
        {
            object value;
            return fields.TryGetValue(name, out value) ? value as string : null;
        }

        static bool ValidId(object id) { return id is int || id is long || id is string; }

        static bool SameId(object a, object b)
        {
            return ValidId(a) && ValidId(b) && (a is string) == (b is string) &&
                Convert.ToString(a, CultureInfo.InvariantCulture) == Convert.ToString(b, CultureInfo.InvariantCulture);
        }

        object Handle(string line)
        {
            Dictionary<string,object> request;
            try { request = json.DeserializeObject(line) as Dictionary<string,object>; }
            catch (Exception) { return Error(null, -32700, "Invalid JSON."); }
            if (request == null || StringField(request, "jsonrpc") != "2.0" || StringField(request, "method") == null)
                return Error(null, -32600, "Invalid JSON-RPC request.");
            string method = (string)request["method"];
            object id, raw;
            bool hasId = request.TryGetValue("id", out id);
            var args = request.TryGetValue("params", out raw) ? raw as Dictionary<string,object> : new Dictionary<string,object>();
            if (!hasId)
            {
                if (initialized && method == "notifications/initialized") ready = true;
                if (method == "notifications/cancelled" && args != null && args.TryGetValue("requestId", out raw)) Cancel(raw);
                return null;
            }
            if (!ValidId(id)) return Error(null, -32600, "Invalid request identifier.");
            if (args == null) return Error(id, -32602, "Expected object parameters.");
            object result;
            if (method == "initialize")
            {
                if (initialized) return Error(id, -32600, "Already initialized.");
                string version = StringField(args, "protocolVersion");
                if (version == null) return Error(id, -32602, "Missing protocolVersion.");
                var versions = new[] { "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };
                result = new { protocolVersion = versions.Contains(version) ? version : versions[0],
                    capabilities = new { tools = new { } },
                    serverInfo = new { name = "printrx", version = typeof(McpServer).Assembly.GetName().Version.ToString(3) },
                    instructions = "Start with printer_status. Use queue keys from that response. Treat diagnostic values as observations. " +
                        "Ask what came out before concluding a page printed. Actions wait up to " + (int)budget.TotalSeconds +
                        " seconds for the person at this PC to answer a Windows prompt, then cancel without changing anything." };
                initialized = true;
            }
            else if (method == "ping") result = new { };
            else if (!ready) return Error(id, -32002, "Initialize the connection first.");
            else if (method == "tools/list") result = new { tools = PrintTools.Catalog() };
            else if (method == "tools/call")
            {
                var arguments = args.TryGetValue("arguments", out raw) ? raw as Dictionary<string,object> : new Dictionary<string,object>();
                string name = StringField(args, "name");
                if (!PrintTools.Valid(name, arguments)) return Error(id, -32602, "Unknown tool or invalid arguments.");
                object token = null;
                var meta = args.TryGetValue("_meta", out raw) ? raw as Dictionary<string,object> : null;
                if (meta != null && meta.TryGetValue("progressToken", out raw) && ValidId(raw)) token = raw;
                ToolCall call;
                lock (callLock)
                {
                    if (active != null)
                        return new { jsonrpc = "2.0", id, result = Content("Another PrintRx request is already waiting on this PC. Answer or close that window, then try again.", true) };
                    active = call = new ToolCall(this, id, name, arguments, token, budget);
                }
                call.Start();
                return null;
            }
            else return Error(id, -32601, "Unknown method.");
            return new { jsonrpc = "2.0", id, result };
        }

        void Cancel(object requestId)
        {
            lock (callLock) if (active != null && SameId(active.Id, requestId)) active.Cancel(false);
        }

        // The host closed stdin. Close any open prompt, answer the call if the pipe is still
        // readable, and let a started Windows action finish before the process exits.
        void Disconnect()
        {
            ToolCall call;
            lock (callLock) call = active;
            if (call == null) return;
            call.Cancel(true);
            call.Join(budget + TimeSpan.FromSeconds(10));
        }

        void Reply(ToolCall call, object result)
        {
            try { Write(new { jsonrpc = "2.0", id = call.Id, result }); }
            catch (IOException) { } // The host already closed the pipe.
        }

        static object Content(string text, bool failed)
        { return new { content = new[] { new { type = "text", text } }, isError = failed }; }

        sealed class ToolCall
        {
            readonly McpServer server;
            readonly string name;
            readonly Dictionary<string,object> arguments;
            readonly object progressToken;
            readonly ChatPrompts prompts;
            readonly object progressLock = new object();
            Thread thread;
            Timer progress;
            int ticks;
            bool finished;
            volatile bool respond = true;
            internal readonly object Id;

            internal ToolCall(McpServer server, object id, string name, Dictionary<string,object> arguments, object progressToken, TimeSpan budget)
            {
                this.server = server; Id = id; this.name = name; this.arguments = arguments; this.progressToken = progressToken;
                prompts = new ChatPrompts(budget);
                // A blocked provider, scheduler or UAC call can outlive its STA thread budget.
                // Answer once at expiry and keep the action slot reserved until cleanup finishes.
                prompts.Token.Register(delegate {
                    if (prompts.TimedOut) Finish(Content("No answer from Windows or the user within " +
                        (int)budget.TotalSeconds + " seconds. Check printer status before repeating an approved action.", true));
                });
            }

            internal void Start()
            {
                thread = new Thread(Run) { IsBackground = true, Name = "PrintRx tool " + name };
                thread.SetApartmentState(ApartmentState.STA);
                if (progressToken != null) progress = new Timer(Tick, null, 2000, 2000);
                thread.Start();
            }

            // A cancelled request gets no response. A disconnect still answers if the pipe allows.
            internal void Cancel(bool disconnected)
            {
                // A one-shot caller closes stdin after its packet and still reads stdout.
                // Finish the bounded status read, but close any interactive request.
                if (disconnected && name == "printer_status") return;
                if (!disconnected) respond = false;
                prompts.Cancel();
            }

            internal void Join(TimeSpan limit) { thread.Join(limit); }

            void Tick(object state)
            {
                lock (progressLock)
                {
                    if (finished) return;
                    try {
                        server.Write(new { jsonrpc = "2.0", method = "notifications/progress",
                            @params = new { progressToken, progress = ++ticks * 2, message = "Waiting for Windows on this PC." } });
                    } catch (IOException) { }
                }
            }

            void Finish(object result)
            {
                lock (progressLock)
                {
                    if (finished) return;
                    finished = true;
                    if (progress != null) progress.Dispose();
                    if (respond) server.Reply(this, result);
                }
            }

            void Run()
            {
                prompts.Bind();
                object result;
                try { result = Content(new JavaScriptSerializer { RecursionLimit = 24 }.Serialize(PrintTools.Call(name, arguments, prompts)), false); }
                catch (OperationCanceledException)
                {
                    result = Content("Canceled in PrintRx. Check status before repeating an approved action.", true);
                }
                catch (InvalidDataException ex) { result = Content(ex.Message, true); }
                catch (Exception ex) { result = Content("Windows could not complete the operation: " + StaffReport.Failure(ex), true); }
                prompts.Dispose();
                lock (server.callLock) if (server.active == this) server.active = null;
                Finish(result);
                Dispatcher.CurrentDispatcher.InvokeShutdown();
            }
        }
    }
}
