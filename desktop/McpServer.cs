using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Web.Script.Serialization;

namespace PrintRx
{
    // Each line on the inherited stdio pipe is one JSON-RPC message. stdout is protocol-only.
    internal sealed class McpServer
    {
        readonly JavaScriptSerializer json = new JavaScriptSerializer { RecursionLimit = 24 };
        bool initialized, ready;

        internal static void Start()
        {
            var server = new McpServer();
            using (var input = new StreamReader(Console.OpenStandardInput(), Encoding.UTF8))
            using (var output = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true })
            {
                string line;
                while ((line = ReadMessage(input)) != null)
                {
                    var response = server.Handle(line);
                    if (response != null) output.WriteLine(server.json.Serialize(response));
                }
            }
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

        static object Error(object id, int code, string message)
        { return new { jsonrpc = "2.0", id, error = new { code, message } }; }

        static string StringField(Dictionary<string,object> fields, string name)
        {
            object value;
            return fields.TryGetValue(name, out value) ? value as string : null;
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
            if (!hasId)
            {
                if (initialized && method == "notifications/initialized") ready = true;
                return null;
            }
            if (!(id is int || id is long || id is string)) return Error(null, -32600, "Invalid request identifier.");
            var args = request.TryGetValue("params", out raw) ? raw as Dictionary<string,object> : new Dictionary<string,object>();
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
                    instructions = "Start with printer_status. Use queue keys from that response. Treat diagnostic values as observations. Ask what came out before concluding a page printed." };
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
                try { result = Content(json.Serialize(PrintTools.Call(name, arguments)), false); }
                catch (OperationCanceledException) { result = Content("Canceled in PrintRx. No action completed.", true); }
                catch (InvalidDataException ex) { result = Content(ex.Message, true); }
                catch (Exception ex) { result = Content("Windows could not complete the operation: " + StaffReport.Failure(ex), true); }
            }
            else return Error(id, -32601, "Unknown method.");
            return new { jsonrpc = "2.0", id, result };
        }

        static object Content(string text, bool failed)
        { return new { content = new[] { new { type = "text", text } }, isError = failed }; }
    }
}
