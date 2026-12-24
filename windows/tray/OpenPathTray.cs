// OpenPath Windows classroom tray.
//
// Compiled on the target machine with the in-box .NET Framework compiler
// (csc.exe v4.0.30319) using /target:winexe and the five references listed in
// Tray.Build.ps1. C# 5 only: no interpolation, no null-conditional operator.
//
// The tray is advisory only: AppLocker enforcement, the two-minute grace count
// and the PID-verified close live in the SYSTEM agent. If Smart App Control
// blocks this unsigned locally compiled executable, the classroom still works.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Eventing.Reader;
using System.Globalization;
using System.IO;
using System.Net;
using System.Reflection;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using System.Drawing;

namespace OpenPathTray
{
    internal sealed class JsonObject
    {
        private readonly List<string> _keys = new List<string>();
        private readonly List<object> _values = new List<object>();

        public int Count { get { return _keys.Count; } }
        public string KeyAt(int index) { return _keys[index]; }
        public object ValueAt(int index) { return _values[index]; }

        public void Add(string key, object value)
        {
            _keys.Add(key);
            _values.Add(value);
        }

        public void Set(string key, object value)
        {
            for (int i = 0; i < _keys.Count; i++)
            {
                if (string.Equals(_keys[i], key, StringComparison.Ordinal))
                {
                    _values[i] = value;
                    return;
                }
            }
            Add(key, value);
        }

        public bool ContainsKey(string key)
        {
            for (int i = 0; i < _keys.Count; i++)
            {
                if (string.Equals(_keys[i], key, StringComparison.Ordinal)) { return true; }
            }
            return false;
        }

        public object Get(string key)
        {
            for (int i = 0; i < _keys.Count; i++)
            {
                if (string.Equals(_keys[i], key, StringComparison.Ordinal)) { return _values[i]; }
            }
            return null;
        }

        public object Get(string key, object fallback)
        {
            object value = Get(key);
            return value == null ? fallback : value;
        }

        public string GetString(string key, string fallback)
        {
            object value = Get(key);
            if (value == null) { return fallback; }
            return Convert.ToString(value, CultureInfo.InvariantCulture);
        }

        public bool GetBool(string key, bool fallback)
        {
            object value = Get(key);
            if (value is bool) { return (bool)value; }
            if (value is string)
            {
                bool parsed = false;
                if (bool.TryParse((string)value, out parsed)) { return parsed; }
            }
            return fallback;
        }

        public JsonObject GetObject(string key)
        {
            return Get(key) as JsonObject;
        }

        public List<object> GetArray(string key)
        {
            return Get(key) as List<object>;
        }
    }

    internal static class Json
    {
        public static object Parse(string text)
        {
            int index = 0;
            object value = ParseValue(text, ref index, 0);
            SkipWhitespace(text, ref index);
            if (index < text.Length) { throw new FormatException("json-trailing-data"); }
            return value;
        }

        public static string Stringify(object value)
        {
            StringBuilder builder = new StringBuilder();
            Write(builder, value, 0);
            return builder.ToString();
        }

        private static void SkipWhitespace(string text, ref int index)
        {
            while (index < text.Length)
            {
                char c = text[index];
                if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || (index == 0 && c == '\uFEFF')) { index++; }
                else { break; }
            }
        }

        private static object ParseValue(string text, ref int index, int depth)
        {
            if (depth > 40) { throw new FormatException("json-depth"); }
            SkipWhitespace(text, ref index);
            if (index >= text.Length) { throw new FormatException("json-eof"); }
            char c = text[index];
            if (c == '{') { return ParseObject(text, ref index, depth); }
            if (c == '[') { return ParseArray(text, ref index, depth); }
            if (c == '"') { return ParseString(text, ref index); }
            if (c == 't')
            {
                Expect(text, ref index, "true");
                return true;
            }
            if (c == 'f')
            {
                Expect(text, ref index, "false");
                return false;
            }
            if (c == 'n')
            {
                Expect(text, ref index, "null");
                return null;
            }
            return ParseNumber(text, ref index);
        }

        private static void Expect(string text, ref int index, string token)
        {
            if (index + token.Length > text.Length ||
                !string.Equals(text.Substring(index, token.Length), token, StringComparison.Ordinal))
            {
                throw new FormatException("json-token");
            }
            index += token.Length;
        }

        private static JsonObject ParseObject(string text, ref int index, int depth)
        {
            JsonObject obj = new JsonObject();
            index++;
            SkipWhitespace(text, ref index);
            if (index < text.Length && text[index] == '}')
            {
                index++;
                return obj;
            }
            while (true)
            {
                SkipWhitespace(text, ref index);
                if (index >= text.Length || text[index] != '"') { throw new FormatException("json-key"); }
                string key = ParseString(text, ref index);
                SkipWhitespace(text, ref index);
                if (index >= text.Length || text[index] != ':') { throw new FormatException("json-colon"); }
                index++;
                object value = ParseValue(text, ref index, depth + 1);
                obj.Add(key, value);
                SkipWhitespace(text, ref index);
                if (index >= text.Length) { throw new FormatException("json-object-end"); }
                if (text[index] == ',') { index++; continue; }
                if (text[index] == '}') { index++; return obj; }
                throw new FormatException("json-object-separator");
            }
        }

        private static List<object> ParseArray(string text, ref int index, int depth)
        {
            List<object> list = new List<object>();
            index++;
            SkipWhitespace(text, ref index);
            if (index < text.Length && text[index] == ']')
            {
                index++;
                return list;
            }
            while (true)
            {
                list.Add(ParseValue(text, ref index, depth + 1));
                SkipWhitespace(text, ref index);
                if (index >= text.Length) { throw new FormatException("json-array-end"); }
                if (text[index] == ',') { index++; continue; }
                if (text[index] == ']') { index++; return list; }
                throw new FormatException("json-array-separator");
            }
        }

        private static string ParseString(string text, ref int index)
        {
            StringBuilder builder = new StringBuilder();
            index++;
            while (index < text.Length)
            {
                char c = text[index++];
                if (c == '"') { return builder.ToString(); }
                if (c == '\\')
                {
                    if (index >= text.Length) { throw new FormatException("json-escape"); }
                    char e = text[index++];
                    if (e == '"') { builder.Append('"'); }
                    else if (e == '\\') { builder.Append('\\'); }
                    else if (e == '/') { builder.Append('/'); }
                    else if (e == 'b') { builder.Append('\b'); }
                    else if (e == 'f') { builder.Append('\f'); }
                    else if (e == 'n') { builder.Append('\n'); }
                    else if (e == 'r') { builder.Append('\r'); }
                    else if (e == 't') { builder.Append('\t'); }
                    else if (e == 'u')
                    {
                        if (index + 4 > text.Length) { throw new FormatException("json-unicode"); }
                        string hex = text.Substring(index, 4);
                        index += 4;
                        int code = int.Parse(hex, NumberStyles.HexNumber, CultureInfo.InvariantCulture);
                        builder.Append((char)code);
                    }
                    else { throw new FormatException("json-escape-char"); }
                    continue;
                }
                builder.Append(c);
            }
            throw new FormatException("json-string-end");
        }

        private static object ParseNumber(string text, ref int index)
        {
            int start = index;
            while (index < text.Length)
            {
                char c = text[index];
                if ((c >= '0' && c <= '9') || c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E') { index++; }
                else { break; }
            }
            if (index == start) { throw new FormatException("json-number"); }
            string token = text.Substring(start, index - start);
            long integerValue = 0;
            if (long.TryParse(token, NumberStyles.Integer, CultureInfo.InvariantCulture, out integerValue)) { return integerValue; }
            double doubleValue = 0;
            if (double.TryParse(token, NumberStyles.Float, CultureInfo.InvariantCulture, out doubleValue)) { return doubleValue; }
            throw new FormatException("json-number-format");
        }

        private static void Write(StringBuilder builder, object value, int depth)
        {
            if (depth > 40) { throw new FormatException("json-depth"); }
            if (value == null) { builder.Append("null"); return; }
            if (value is bool) { builder.Append(((bool)value) ? "true" : "false"); return; }
            if (value is int) { builder.Append(((int)value).ToString(CultureInfo.InvariantCulture)); return; }
            if (value is long) { builder.Append(((long)value).ToString(CultureInfo.InvariantCulture)); return; }
            if (value is double) { builder.Append(((double)value).ToString("R", CultureInfo.InvariantCulture)); return; }
            if (value is string) { WriteString(builder, (string)value); return; }
            JsonObject obj = value as JsonObject;
            if (obj != null)
            {
                builder.Append('{');
                for (int i = 0; i < obj.Count; i++)
                {
                    if (i > 0) { builder.Append(','); }
                    WriteString(builder, obj.KeyAt(i));
                    builder.Append(':');
                    Write(builder, obj.ValueAt(i), depth + 1);
                }
                builder.Append('}');
                return;
            }
            System.Collections.IEnumerable items = value as System.Collections.IEnumerable;
            if (items != null)
            {
                builder.Append('[');
                bool first = true;
                foreach (object item in items)
                {
                    if (!first) { builder.Append(','); }
                    first = false;
                    Write(builder, item, depth + 1);
                }
                builder.Append(']');
                return;
            }
            throw new InvalidOperationException("json-type");
        }

        private static void WriteString(StringBuilder builder, string text)
        {
            builder.Append('"');
            for (int i = 0; i < text.Length; i++)
            {
                char c = text[i];
                if (c == '"') { builder.Append("\\\""); }
                else if (c == '\\') { builder.Append("\\\\"); }
                else if (c == '\b') { builder.Append("\\b"); }
                else if (c == '\f') { builder.Append("\\f"); }
                else if (c == '\n') { builder.Append("\\n"); }
                else if (c == '\r') { builder.Append("\\r"); }
                else if (c == '\t') { builder.Append("\\t"); }
                else if (c < ' ')
                {
                    builder.Append("\\u");
                    builder.Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
                }
                else { builder.Append(c); }
            }
            builder.Append('"');
        }
    }

    internal static class Utf8Files
    {
        public static string ReadAllText(string path)
        {
            using (StreamReader reader = new StreamReader(path, new UTF8Encoding(false), true))
            {
                return reader.ReadToEnd();
            }
        }

        public static void WriteAllText(string path, string text)
        {
            string parent = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(parent) && !Directory.Exists(parent)) { Directory.CreateDirectory(parent); }
            string temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                File.WriteAllText(temporary, text, new UTF8Encoding(false));
                if (File.Exists(path)) { File.Delete(path); }
                File.Move(temporary, path);
            }
            finally
            {
                if (File.Exists(temporary)) { try { File.Delete(temporary); } catch { } }
            }
        }
    }

    internal sealed class AppRef
    {
        public string PublisherName = "";
        public string ProductName = "";
    }

    internal sealed class AppInfo
    {
        public string PublisherName = "";
        public string ProductName = "";
        public string BinaryName = "";
        public string Version = "";
        public string Fqbn = "";
        public bool Unsigned = false;
    }

    internal sealed class BlockInfo
    {
        public string PublisherName = "";
        public string ProductName = "";
        public string BinaryName = "";
        public string DisplayName = "";
        public string FilePath = "";
        public string Fqbn = "";
        public string Classification = "";
        public DateTime SeenAtUtc = DateTime.UtcNow;
    }

    internal sealed class GraceEntry
    {
        public string DisplayName = "";
        public string ImageName = "";
        public string ProductName = "";
        public string PublisherName = "";
        public bool Requestable = false;
        public DateTime DeadlineUtc = DateTime.UtcNow;
    }

    internal sealed class StudentAppState
    {
        public bool FeatureAvailable = false;
        public string State = "unavailable";
        public string RestrictedGroupSid = "";
        public List<AppRef> ApprovedApplications = new List<AppRef>();
        // Normalized keys written by the agent from the shared catalog contract.
        // They are added to the built-in fallback, never substituted for it.
        public List<string> NeverApprovableKeys = new List<string>();

        public bool IsApproved(string publisherName, string productName)
        {
            for (int i = 0; i < ApprovedApplications.Count; i++)
            {
                AppRef app = ApprovedApplications[i];
                if (string.Equals((app.PublisherName ?? "").Trim(), (publisherName ?? "").Trim(), StringComparison.OrdinalIgnoreCase) &&
                    string.Equals((app.ProductName ?? "").Trim(), (productName ?? "").Trim(), StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }
    }

    internal sealed class NativeConfig
    {
        public string ApiBaseUrl = "";
        public string MachineToken = "";
    }

    internal sealed class PendingRequest
    {
        public string RequestId = "";
        public string PublisherName = "";
        public string ProductName = "";
        public string DisplayName = "";
        public DateTime SubmittedAtUtc = DateTime.UtcNow;
        public DateTime LastCheckedUtc = DateTime.MinValue;
        public string Status = "pending";
    }

    internal sealed class PendingBlockEvent
    {
        public string Xml = "";
        public string UserSid = "";
    }

    internal sealed class CompletedSubmit
    {
        public BlockInfo Block;
        public SubmitResult Result;
    }

    internal sealed class CompletedStatusPoll
    {
        public string RequestId = "";
        public string Status = "";
        public DateTime CheckedAtUtc = DateTime.UtcNow;
    }

    internal sealed class SubmitResult
    {
        public bool Success = false;
        public string Status = "";
        public string RequestId = "";
        public string ErrorCode = "";
        public string MessageKey = "";
    }

    internal static class TrayLogic
    {
        // Fallback copy of shared/contracts/app-control-catalog.contract.json
        // neverApprovableProducts, normalized. Windows.Tray.Build.Tests.ps1 fails
        // when it drifts from the contract.
        public static readonly string[] NeverApprovableKeys = new string[]
        {
            "GOOGLECHROME",
            "MICROSOFTEDGE",
            "MICROSOFTWINDOWSOPERATINGSYSTEM",
            "BRAVEBROWSER",
            "BRAVE",
            "OPERAINTERNETBROWSER",
            "OPERA",
            "OPERAGX",
            "OPERAGXINTERNETBROWSER",
            "VIVALDI",
            "TORBROWSER",
            "CHROMIUM",
            "FLOORP",
            "INTERNETEXPLORER",
            "FIREFOX",
            "MOZILLAFIREFOX",
            "FIREFOXDEVELOPEREDITION",
            "FIREFOXNIGHTLY",
            "LIBREWOLF",
            "WATERFOX",
            "PALEMOON",
            "POWERSHELL",
            "THECURLEXECUTABLE",
            "CURL",
            "OPENSSHFORWINDOWS",
            "OPENSSH",
            "WINDOWSPACKAGEMANAGER",
            "FILEZILLA",
            "WINSCP",
            "PUTTYSUITE",
            "PUTTY"
        };

        public static readonly string[] AllowedRequestKeys = new string[]
        {
            "publisherName",
            "productName",
            "displayName",
            "sampleBinary",
            "reason",
            "clientVersion"
        };

        public static string NormalizeKey(string name)
        {
            if (string.IsNullOrEmpty(name)) { return ""; }
            string compatibility = name.Normalize(NormalizationForm.FormKC);
            StringBuilder builder = new StringBuilder();
            int index = 0;
            while (index < compatibility.Length)
            {
                int length = 1;
                if (char.IsHighSurrogate(compatibility[index]) &&
                    index + 1 < compatibility.Length &&
                    char.IsLowSurrogate(compatibility[index + 1]))
                {
                    length = 2;
                }
                UnicodeCategory category = CharUnicodeInfo.GetUnicodeCategory(compatibility, index);
                int categoryValue = (int)category;
                bool isLetter = categoryValue >= 0 && categoryValue <= 4;
                bool isDecimalDigit = categoryValue == 8;
                if (isLetter || isDecimalDigit)
                {
                    string segment = compatibility.Substring(index, length);
                    string upper = segment.ToUpperInvariant();
                    if (upper.Length == length) { builder.Append(upper); }
                    else { builder.Append(segment); }
                }
                index += length;
            }
            return builder.ToString();
        }

        public static bool IsNeverApprovable(string productName)
        {
            return IsNeverApprovable(productName, null);
        }

        public static bool IsNeverApprovable(string productName, List<string> extraKeys)
        {
            if (string.IsNullOrWhiteSpace(productName)) { return false; }
            string key = NormalizeKey(productName);
            for (int i = 0; i < NeverApprovableKeys.Length; i++)
            {
                if (string.Equals(key, NeverApprovableKeys[i], StringComparison.Ordinal)) { return true; }
            }
            if (extraKeys != null)
            {
                for (int i = 0; i < extraKeys.Count; i++)
                {
                    if (string.Equals(key, extraKeys[i], StringComparison.Ordinal)) { return true; }
                }
            }
            return false;
        }

        public static AppInfo ParseFqbn(string fqbn)
        {
            AppInfo info = new AppInfo();
            info.Fqbn = fqbn ?? "";
            string trimmed = info.Fqbn.Trim();
            if (string.Equals(trimmed, "-", StringComparison.Ordinal))
            {
                info.Unsigned = true;
                info.PublisherName = "-";
                return info;
            }
            if (trimmed.Length == 0)
            {
                info.Unsigned = true;
                info.PublisherName = "-";
                return info;
            }
            string[] parts = trimmed.Split('\\');
            if (parts.Length >= 4)
            {
                int publisherEnd = parts.Length - 4;
                StringBuilder publisher = new StringBuilder();
                for (int i = 0; i <= publisherEnd; i++)
                {
                    if (i > 0) { publisher.Append('\\'); }
                    publisher.Append(parts[i]);
                }
                info.PublisherName = publisher.ToString();
                info.ProductName = parts[parts.Length - 3];
                info.BinaryName = parts[parts.Length - 2];
                info.Version = parts[parts.Length - 1];
            }
            else if (parts.Length == 3)
            {
                info.PublisherName = parts[0];
                info.ProductName = parts[1];
                info.BinaryName = parts[2];
            }
            else if (parts.Length == 2)
            {
                info.PublisherName = parts[0];
                info.ProductName = parts[1];
            }
            else
            {
                info.PublisherName = trimmed;
            }
            if (string.Equals(info.PublisherName.Trim(), "-", StringComparison.Ordinal)) { info.Unsigned = true; }
            return info;
        }

        public static string ExpandPath(string path)
        {
            if (string.IsNullOrEmpty(path)) { return ""; }
            string drive = Environment.GetEnvironmentVariable("SystemDrive");
            if (string.IsNullOrEmpty(drive)) { drive = "C:"; }
            string expanded = path;
            int index = expanded.IndexOf("%OSDRIVE%", StringComparison.OrdinalIgnoreCase);
            if (index >= 0)
            {
                expanded = expanded.Substring(0, index) + drive + expanded.Substring(index + "%OSDRIVE%".Length);
            }
            return Environment.ExpandEnvironmentVariables(expanded);
        }

        public static string Classify(AppInfo info, StudentAppState state)
        {
            if (info == null) { return "free-state"; }
            if (info.Unsigned) { return "unsigned"; }
            if (IsNeverApprovable(info.ProductName, state == null ? null : state.NeverApprovableKeys)) { return "never-approvable"; }
            if (state != null && state.IsApproved(info.PublisherName, info.ProductName))
            {
                return "approved-but-path-denied";
            }
            if (state != null && string.Equals(state.State, "free", StringComparison.OrdinalIgnoreCase))
            {
                return "free-state";
            }
            return "requestable";
        }

        public static string GetBinaryName(string path)
        {
            if (string.IsNullOrEmpty(path)) { return ""; }
            string normalized = path.Replace('/', '\\');
            int index = normalized.LastIndexOf('\\');
            if (index >= 0) { return normalized.Substring(index + 1); }
            return normalized;
        }

        public static string BuildRequestBodyJson(
            string publisherName,
            string productName,
            string displayName,
            string sampleBinary,
            string reason,
            string clientVersion)
        {
            JsonObject body = new JsonObject();
            body.Add("publisherName", publisherName ?? "");
            body.Add("productName", productName ?? "");
            body.Add("displayName", displayName ?? "");
            body.Add("sampleBinary", sampleBinary ?? "");
            if (!string.IsNullOrEmpty(reason)) { body.Add("reason", reason); }
            if (!string.IsNullOrEmpty(clientVersion)) { body.Add("clientVersion", clientVersion); }
            return Json.Stringify(body);
        }

        public static string DefaultClientVersion()
        {
            try
            {
                Assembly assembly = Assembly.GetExecutingAssembly();
                object[] attrs = assembly.GetCustomAttributes(typeof(AssemblyInformationalVersionAttribute), false);
                if (attrs != null && attrs.Length > 0)
                {
                    return ((AssemblyInformationalVersionAttribute)attrs[0]).InformationalVersion;
                }
                Version version = assembly.GetName().Version;
                return version == null ? "" : version.ToString();
            }
            catch { return ""; }
        }

        public static string ExtractXmlField(string xml, string fieldName)
        {
            if (string.IsNullOrEmpty(xml) || string.IsNullOrEmpty(fieldName)) { return ""; }
            string open = "<" + fieldName + ">";
            string close = "</" + fieldName + ">";
            int start = xml.IndexOf(open, StringComparison.OrdinalIgnoreCase);
            if (start >= 0)
            {
                start += open.Length;
                int end = xml.IndexOf(close, start, StringComparison.OrdinalIgnoreCase);
                if (end > start)
                {
                    return WebUtility.HtmlDecode(xml.Substring(start, end - start));
                }
            }
            string doubleMarker = "Name=\"" + fieldName + "\"";
            string singleMarker = "Name='" + fieldName + "'";
            int markerIndex = xml.IndexOf(doubleMarker, StringComparison.OrdinalIgnoreCase);
            if (markerIndex < 0) { markerIndex = xml.IndexOf(singleMarker, StringComparison.OrdinalIgnoreCase); }
            if (markerIndex >= 0)
            {
                int gt = xml.IndexOf('>', markerIndex);
                int dataEnd = gt >= 0 ? xml.IndexOf("</Data>", gt, StringComparison.OrdinalIgnoreCase) : -1;
                if (gt >= 0 && dataEnd > gt)
                {
                    return WebUtility.HtmlDecode(xml.Substring(gt + 1, dataEnd - gt - 1));
                }
            }
            return "";
        }
    }

    internal static class SelfTest
    {
        private static string GetFirstString(JsonObject obj, string[] names, string fallback)
        {
            for (int i = 0; i < names.Length; i++)
            {
                if (obj.ContainsKey(names[i])) { return obj.GetString(names[i], fallback); }
            }
            return fallback;
        }

        public static bool Run(string fixturePath)
        {
            try
            {
                if (string.IsNullOrEmpty(fixturePath) || !File.Exists(fixturePath)) { return false; }
                string text = Utf8Files.ReadAllText(fixturePath);
                JsonObject root = Json.Parse(text) as JsonObject;
                if (root == null) { return false; }

                List<object> normalization = root.GetArray("normalizationVectors");
                if (normalization != null)
                {
                    foreach (object item in normalization)
                    {
                        JsonObject entry = item as JsonObject;
                        if (entry == null) { return false; }
                        string input = GetFirstString(entry, new string[] { "input", "Input" }, "");
                        string expected = GetFirstString(entry, new string[] { "key", "Key" }, "");
                        if (!string.Equals(TrayLogic.NormalizeKey(input), expected, StringComparison.Ordinal))
                        {
                            Console.Error.WriteLine("normalization mismatch: " + input);
                            return false;
                        }
                    }
                }

                List<object> fqbnEntries = root.GetArray("fqbn");
                if (fqbnEntries == null) { fqbnEntries = root.GetArray("fqbnVectors"); }
                if (fqbnEntries != null)
                {
                    foreach (object item in fqbnEntries)
                    {
                        JsonObject entry = item as JsonObject;
                        if (entry == null) { return false; }
                        string fqbn = GetFirstString(entry, new string[] { "fqbn", "Fqbn", "input" }, "");
                        AppInfo info = TrayLogic.ParseFqbn(fqbn);
                        if (entry.ContainsKey("publisherName") && !string.Equals(info.PublisherName, entry.GetString("publisherName", ""), StringComparison.Ordinal)) { return false; }
                        if (entry.ContainsKey("productName") && !string.Equals(info.ProductName, entry.GetString("productName", ""), StringComparison.Ordinal)) { return false; }
                        if (entry.ContainsKey("binaryName") && !string.Equals(info.BinaryName, entry.GetString("binaryName", ""), StringComparison.Ordinal)) { return false; }
                        if (entry.ContainsKey("version") && !string.Equals(info.Version, entry.GetString("version", ""), StringComparison.Ordinal)) { return false; }
                        if (entry.ContainsKey("unsigned") && info.Unsigned != entry.GetBool("unsigned", false)) { return false; }
                        string expectedClassification = GetFirstString(entry, new string[] { "classification", "expected", "expectedClassification" }, "");
                        if (!string.IsNullOrEmpty(expectedClassification))
                        {
                            StudentAppState emptyState = new StudentAppState();
                            emptyState.FeatureAvailable = true;
                            emptyState.State = "class";
                            if (entry.ContainsKey("approved") && entry.GetBool("approved", false))
                            {
                                AppRef approved = new AppRef();
                                approved.PublisherName = info.PublisherName;
                                approved.ProductName = info.ProductName;
                                emptyState.ApprovedApplications.Add(approved);
                            }
                            string observed = TrayLogic.Classify(info, emptyState);
                            if (!string.Equals(observed, expectedClassification, StringComparison.Ordinal)) { return false; }
                        }
                    }
                }

                List<object> classifications = root.GetArray("classifications");
                if (classifications != null)
                {
                    foreach (object item in classifications)
                    {
                        JsonObject entry = item as JsonObject;
                        if (entry == null) { return false; }
                        string fqbn = GetFirstString(entry, new string[] { "fqbn", "Fqbn" }, "");
                        AppInfo info;
                        if (!string.IsNullOrEmpty(fqbn))
                        {
                            info = TrayLogic.ParseFqbn(fqbn);
                            if (entry.ContainsKey("publisherName") && !string.Equals(info.PublisherName, entry.GetString("publisherName", ""), StringComparison.Ordinal))
                            {
                                info.PublisherName = entry.GetString("publisherName", info.PublisherName);
                            }
                            if (entry.ContainsKey("productName") && !string.Equals(info.ProductName, entry.GetString("productName", ""), StringComparison.Ordinal))
                            {
                                info.ProductName = entry.GetString("productName", info.ProductName);
                            }
                        }
                        else
                        {
                            info = new AppInfo();
                            info.PublisherName = entry.GetString("publisherName", "");
                            info.ProductName = entry.GetString("productName", "");
                            info.BinaryName = entry.GetString("binaryName", "");
                        }
                        StudentAppState state = new StudentAppState();
                        state.FeatureAvailable = true;
                        state.State = entry.GetString("state", "class");
                        if (entry.ContainsKey("approved") && entry.GetBool("approved", false))
                        {
                            AppRef approved = new AppRef();
                            approved.PublisherName = info.PublisherName;
                            approved.ProductName = info.ProductName;
                            state.ApprovedApplications.Add(approved);
                        }
                        List<object> approvedList = entry.GetArray("approvedApplications");
                        if (approvedList != null)
                        {
                            foreach (object approvedItem in approvedList)
                            {
                                JsonObject approvedObj = approvedItem as JsonObject;
                                if (approvedObj == null) { continue; }
                                AppRef approved = new AppRef();
                                approved.PublisherName = approvedObj.GetString("publisherName", "");
                                approved.ProductName = approvedObj.GetString("productName", "");
                                state.ApprovedApplications.Add(approved);
                            }
                        }
                        List<object> neverKeyList = entry.GetArray("neverApprovableKeys");
                        if (neverKeyList != null)
                        {
                            foreach (object neverKeyItem in neverKeyList)
                            {
                                string neverKey = neverKeyItem as string;
                                if (!string.IsNullOrEmpty(neverKey)) { state.NeverApprovableKeys.Add(neverKey); }
                            }
                        }
                        string expected = GetFirstString(entry, new string[] { "expected", "classification", "expectedClassification" }, "");
                        string observed = TrayLogic.Classify(info, state);
                        if (!string.Equals(observed, expected, StringComparison.Ordinal))
                        {
                            Console.Error.WriteLine("classification mismatch: " + expected + " != " + observed);
                            return false;
                        }
                    }
                }

                List<object> pathExpansions = root.GetArray("pathExpansion");
                if (pathExpansions != null)
                {
                    foreach (object item in pathExpansions)
                    {
                        JsonObject entry = item as JsonObject;
                        if (entry == null) { return false; }
                        string input = GetFirstString(entry, new string[] { "input", "path" }, "");
                        string expected = GetFirstString(entry, new string[] { "expected", "output" }, "");
                        string observed = TrayLogic.ExpandPath(input);
                        if (!string.Equals(observed, expected, StringComparison.Ordinal))
                        {
                            Console.Error.WriteLine("path expansion mismatch: " + observed);
                            return false;
                        }
                    }
                }

                JsonObject requestBody = root.GetObject("requestBody");
                if (requestBody != null)
                {
                    string publisherName = requestBody.GetString("publisherName", "O=EXAMPLE");
                    string productName = requestBody.GetString("productName", "EXAMPLE");
                    string displayName = requestBody.GetString("displayName", productName);
                    string sampleBinary = requestBody.GetString("sampleBinary", "example.exe");
                    string reason = requestBody.GetString("reason", "");
                    string clientVersion = requestBody.GetString("clientVersion", "test");
                    string serialized = TrayLogic.BuildRequestBodyJson(publisherName, productName, displayName, sampleBinary, reason, clientVersion);
                    JsonObject parsedBody = Json.Parse(serialized) as JsonObject;
                    if (parsedBody == null) { return false; }
                    List<string> allowed = new List<string>(TrayLogic.AllowedRequestKeys);
                    List<object> allowedFixture = requestBody.GetArray("allowedKeys");
                    if (allowedFixture != null)
                    {
                        allowed = new List<string>();
                        foreach (object allowedItem in allowedFixture) { allowed.Add(Convert.ToString(allowedItem, CultureInfo.InvariantCulture)); }
                    }
                    foreach (string required in new string[] { "publisherName", "productName", "displayName", "sampleBinary" })
                    {
                        if (!parsedBody.ContainsKey(required)) { return false; }
                    }
                    for (int i = 0; i < parsedBody.Count; i++)
                    {
                        string key = parsedBody.KeyAt(i);
                        if (!allowed.Contains(key)) { return false; }
                        if (string.Equals(key, "imagePath", StringComparison.OrdinalIgnoreCase) ||
                            string.Equals(key, "filePath", StringComparison.OrdinalIgnoreCase) ||
                            string.Equals(key, "userSid", StringComparison.OrdinalIgnoreCase) ||
                            string.Equals(key, "processId", StringComparison.OrdinalIgnoreCase))
                        {
                            return false;
                        }
                    }
                    if (serialized.IndexOf("\\Users\\", StringComparison.OrdinalIgnoreCase) >= 0) { return false; }
                }
                return true;
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("tray self-test failed");
                return false;
            }
        }
    }

    internal static class TrayStateReader
    {
        public static StudentAppState LoadAppControl(string root)
        {
            StudentAppState state = new StudentAppState();
            string path = Path.Combine(Path.Combine(root, "student"), "app-control.json");
            try
            {
                if (!File.Exists(path)) { return state; }
                JsonObject obj = Json.Parse(Utf8Files.ReadAllText(path)) as JsonObject;
                if (obj == null) { return null; }
                state.FeatureAvailable = obj.GetBool("featureAvailable", false);
                state.State = obj.GetString("state", "unavailable");
                state.RestrictedGroupSid = obj.GetString("restrictedGroupSid", "");
                List<object> apps = obj.GetArray("approvedApplications");
                if (apps != null)
                {
                    foreach (object item in apps)
                    {
                        JsonObject app = item as JsonObject;
                        if (app == null) { continue; }
                        AppRef reference = new AppRef();
                        reference.PublisherName = app.GetString("publisherName", "");
                        reference.ProductName = app.GetString("productName", "");
                        state.ApprovedApplications.Add(reference);
                    }
                }
                List<object> neverKeys = obj.GetArray("neverApprovableKeys");
                if (neverKeys != null)
                {
                    foreach (object item in neverKeys)
                    {
                        string neverKey = item as string;
                        if (!string.IsNullOrEmpty(neverKey)) { state.NeverApprovableKeys.Add(neverKey); }
                    }
                }
            }
            catch
            {
                if (File.Exists(path)) { return null; }
            }
            return state;
        }

        public static List<GraceEntry> LoadGraceEntries(string root, string sid)
        {
            List<GraceEntry> entries = new List<GraceEntry>();
            try
            {
                string path = Path.Combine(Path.Combine(Path.Combine(root, "student"), "grace"), sid + ".json");
                if (!File.Exists(path)) { return entries; }
                JsonObject obj = Json.Parse(Utf8Files.ReadAllText(path)) as JsonObject;
                if (obj == null) { return entries; }
                List<object> list = obj.GetArray("entries");
                if (list == null) { return entries; }
                foreach (object item in list)
                {
                    JsonObject entry = item as JsonObject;
                    if (entry == null) { continue; }
                    GraceEntry grace = new GraceEntry();
                    grace.DisplayName = entry.GetString("displayName", "");
                    grace.ImageName = entry.GetString("imageName", "");
                    grace.ProductName = entry.GetString("productName", "");
                    grace.PublisherName = entry.GetString("publisherName", "");
                    grace.Requestable = entry.GetBool("requestable", false);
                    string deadline = entry.GetString("deadlineUtc", "");
                    DateTime parsed = DateTime.UtcNow;
                    if (DateTime.TryParse(deadline, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out parsed))
                    {
                        grace.DeadlineUtc = parsed.ToUniversalTime();
                    }
                    entries.Add(grace);
                }
            }
            catch { }
            return entries;
        }

        public static NativeConfig LoadNativeConfig(string root)
        {
            NativeConfig config = new NativeConfig();
            try
            {
                string path = Path.Combine(Path.Combine(Path.Combine(Path.Combine(root, "browser-extension"), "firefox"), "native"), "native-state.json");
                if (!File.Exists(path))
                {
                    path = Path.Combine(Path.Combine(root, "data"), "config.json");
                }
                if (!File.Exists(path)) { return config; }
                JsonObject obj = Json.Parse(Utf8Files.ReadAllText(path)) as JsonObject;
                if (obj == null) { return config; }
                string requestApiUrl = obj.GetString("requestApiUrl", "").Trim();
                string apiUrl = obj.GetString("apiUrl", "").Trim();
                string baseUrl = requestApiUrl.Length > 0 ? requestApiUrl : apiUrl;
                config.ApiBaseUrl = baseUrl.TrimEnd('/');
                config.MachineToken = obj.GetString("requestToken", "").Trim();
                string whitelistUrl = obj.GetString("whitelistUrl", "");
                int marker = whitelistUrl.IndexOf("/w/", StringComparison.OrdinalIgnoreCase);
                if (config.MachineToken.Length == 0 && marker >= 0)
                {
                    int start = marker + 3;
                    int end = whitelistUrl.IndexOf('/', start);
                    if (end > start) { config.MachineToken = whitelistUrl.Substring(start, end - start); }
                }
            }
            catch { }
            return config;
        }

        public static string GetRequestsStorePath()
        {
            string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrEmpty(local)) { local = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "AppData", "Local"); }
            return Path.Combine(Path.Combine(local, "OpenPath"), "tray-requests.json");
        }

        public static List<PendingRequest> LoadPendingRequests()
        {
            List<PendingRequest> list = new List<PendingRequest>();
            try
            {
                string path = GetRequestsStorePath();
                if (!File.Exists(path)) { return list; }
                JsonObject root = Json.Parse(Utf8Files.ReadAllText(path)) as JsonObject;
                if (root == null) { return list; }
                List<object> items = root.GetArray("requests");
                if (items == null) { return list; }
                foreach (object item in items)
                {
                    JsonObject obj = item as JsonObject;
                    if (obj == null) { continue; }
                    PendingRequest pending = new PendingRequest();
                    pending.RequestId = obj.GetString("requestId", "");
                    pending.PublisherName = obj.GetString("publisherName", "");
                    pending.ProductName = obj.GetString("productName", "");
                    pending.DisplayName = obj.GetString("displayName", "");
                    pending.Status = obj.GetString("status", "pending");
                    DateTime parsed;
                    if (DateTime.TryParse(obj.GetString("submittedAtUtc", ""), CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out parsed)) { pending.SubmittedAtUtc = parsed.ToUniversalTime(); }
                    if (DateTime.TryParse(obj.GetString("lastCheckedUtc", ""), CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out parsed)) { pending.LastCheckedUtc = parsed.ToUniversalTime(); }
                    list.Add(pending);
                }
            }
            catch { }
            return list;
        }

        public static void SavePendingRequests(List<PendingRequest> pending)
        {
            try
            {
                JsonObject root = new JsonObject();
                root.Add("schemaVersion", 1);
                List<object> items = new List<object>();
                for (int i = 0; i < pending.Count; i++)
                {
                    PendingRequest item = pending[i];
                    JsonObject obj = new JsonObject();
                    obj.Add("requestId", item.RequestId ?? "");
                    obj.Add("publisherName", item.PublisherName ?? "");
                    obj.Add("productName", item.ProductName ?? "");
                    obj.Add("displayName", item.DisplayName ?? "");
                    obj.Add("submittedAtUtc", item.SubmittedAtUtc.ToUniversalTime().ToString("o", CultureInfo.InvariantCulture));
                    obj.Add("lastCheckedUtc", item.LastCheckedUtc.ToUniversalTime().ToString("o", CultureInfo.InvariantCulture));
                    obj.Add("status", item.Status ?? "pending");
                    items.Add(obj);
                }
                root.Add("requests", items);
                Utf8Files.WriteAllText(GetRequestsStorePath(), Json.Stringify(root));
            }
            catch { }
        }
    }

    internal static class TrayHttp
    {
        public static SubmitResult Submit(NativeConfig config, string bodyJson)
        {
            SubmitResult result = new SubmitResult();
            if (config == null || string.IsNullOrEmpty(config.ApiBaseUrl) || string.IsNullOrEmpty(config.MachineToken))
            {
                result.MessageKey = "generic-error";
                return result;
            }
            try
            {
                ServicePointManager.SecurityProtocol = ServicePointManager.SecurityProtocol | SecurityProtocolType.Tls12;
                string url = config.ApiBaseUrl + "/api/machines/app-requests";
                HttpWebRequest request = (HttpWebRequest)WebRequest.Create(url);
                request.Method = "POST";
                request.ContentType = "application/json; charset=utf-8";
                request.Accept = "application/json";
                request.Headers["Authorization"] = "Bearer " + config.MachineToken;
                request.Timeout = 10000;
                byte[] bytes = new UTF8Encoding(false).GetBytes(bodyJson);
                request.ContentLength = bytes.Length;
                using (Stream stream = request.GetRequestStream())
                {
                    stream.Write(bytes, 0, bytes.Length);
                }
                using (HttpWebResponse response = (HttpWebResponse)request.GetResponse())
                using (StreamReader reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8))
                {
                    return ParseSubmitResponse(reader.ReadToEnd());
                }
            }
            catch (WebException ex)
            {
                HttpWebResponse response = ex.Response as HttpWebResponse;
                if (response != null)
                {
                    try
                    {
                        using (StreamReader reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8))
                        {
                            JsonObject obj = Json.Parse(reader.ReadToEnd()) as JsonObject;
                            string code = obj == null ? "" : obj.GetString("code", "");
                            if (string.Equals(code, "APP_NEVER_APPROVABLE", StringComparison.OrdinalIgnoreCase))
                            {
                                result.ErrorCode = "APP_NEVER_APPROVABLE";
                                result.MessageKey = "never-approvable";
                                return result;
                            }
                            if ((int)response.StatusCode == 429)
                            {
                                result.MessageKey = "rate-limited";
                                return result;
                            }
                        }
                    }
                    catch { }
                }
                result.MessageKey = "generic-error";
                return result;
            }
            catch
            {
                result.MessageKey = "generic-error";
                return result;
            }
        }

        private static SubmitResult ParseSubmitResponse(string text)
        {
            SubmitResult result = new SubmitResult();
            try
            {
                JsonObject obj = Json.Parse(text) as JsonObject;
                if (obj == null)
                {
                    result.MessageKey = "generic-error";
                    return result;
                }
                result.Success = obj.GetBool("success", false);
                result.Status = obj.GetString("status", "");
                result.RequestId = obj.GetString("requestId", "");
                if (string.Equals(result.Status, "already_approved", StringComparison.OrdinalIgnoreCase))
                {
                    result.MessageKey = "already-approved";
                }
                else if (string.Equals(result.Status, "pending", StringComparison.OrdinalIgnoreCase))
                {
                    result.MessageKey = "request-sent";
                }
                else
                {
                    result.MessageKey = "generic-error";
                }
            }
            catch
            {
                result.MessageKey = "generic-error";
            }
            return result;
        }

        public static string GetStatus(NativeConfig config, string requestId)
        {
            if (config == null || string.IsNullOrEmpty(config.ApiBaseUrl) || string.IsNullOrEmpty(config.MachineToken) || string.IsNullOrEmpty(requestId))
            {
                return "";
            }
            try
            {
                ServicePointManager.SecurityProtocol = ServicePointManager.SecurityProtocol | SecurityProtocolType.Tls12;
                string url = config.ApiBaseUrl + "/api/machines/app-requests/" + Uri.EscapeDataString(requestId);
                HttpWebRequest request = (HttpWebRequest)WebRequest.Create(url);
                request.Method = "GET";
                request.Accept = "application/json";
                request.Headers["Authorization"] = "Bearer " + config.MachineToken;
                request.Timeout = 10000;
                using (HttpWebResponse response = (HttpWebResponse)request.GetResponse())
                using (StreamReader reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8))
                {
                    JsonObject obj = Json.Parse(reader.ReadToEnd()) as JsonObject;
                    if (obj == null) { return ""; }
                    return obj.GetString("status", "");
                }
            }
            catch { return ""; }
        }
    }

    internal sealed class TrayController : ApplicationContext
    {
        private readonly string _root;
        private readonly Mutex _mutex;
        private readonly string _ownSid;
        private readonly NotifyIcon _notifyIcon;
        private readonly ContextMenuStrip _menu;
        private readonly System.Windows.Forms.Timer _timer;
        private EventLogWatcher _watcher;
        // EventLogWatcher raises EventRecordWritten on a thread-pool thread; the
        // menu, balloon and _recentBlocks belong to the UI thread, so the watcher
        // only enqueues and OnTimerTick drains on the UI thread.
        private const int MaxPendingBlockEvents = 64;
        private readonly object _pendingBlockEventsLock = new object();
        private readonly Queue<PendingBlockEvent> _pendingBlockEvents = new Queue<PendingBlockEvent>();
        // TrayHttp calls block up to 10 s, so they run on the thread pool and
        // OnTimerTick drains their results back onto the UI thread.
        private readonly object _httpResultsLock = new object();
        private readonly Queue<CompletedSubmit> _completedSubmits = new Queue<CompletedSubmit>();
        private readonly Queue<CompletedStatusPoll> _completedPolls = new Queue<CompletedStatusPoll>();
        private bool _pollInFlight = false;
        private string _menuSignature = "";
        private readonly List<BlockInfo> _recentBlocks = new List<BlockInfo>();
        private readonly Dictionary<string, DateTime> _lastBalloonByProduct = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);
        private readonly string _trayDir;
        private readonly string _initialSourceSha256;
        private StudentAppState _state;
        private NativeConfig _nativeConfig;
        private List<GraceEntry> _graceEntries = new List<GraceEntry>();
        private List<PendingRequest> _pendingRequests;
        private Form _graceForm;
        private TableLayoutPanel _graceRows;
        private Label _graceHeader;
        private DateTime _lastPollUtc = DateTime.MinValue;
        private DateTime _lastSelfCheckUtc = DateTime.MinValue;
        private string _graceSignature = "";
        private bool _restarting = false;

        public TrayController(string root, StudentAppState state, Mutex mutex)
        {
            _root = root;
            _state = state;
            _mutex = mutex;
            try { _ownSid = WindowsIdentity.GetCurrent().User.Value; } catch { _ownSid = ""; }
            _trayDir = Path.Combine(root, "tray");
            _initialSourceSha256 = ReadCurrentSourceSha256(_trayDir);
            _nativeConfig = TrayStateReader.LoadNativeConfig(root);
            _pendingRequests = TrayStateReader.LoadPendingRequests();
            _graceEntries = TrayStateReader.LoadGraceEntries(root, _ownSid);

            _menu = new ContextMenuStrip();
            _notifyIcon = new NotifyIcon();
            _notifyIcon.Icon = SystemIcons.Application;
            _notifyIcon.Text = "OpenPath";
            _notifyIcon.ContextMenuStrip = _menu;
            bool active = _state != null && _state.FeatureAvailable;
            _notifyIcon.Visible = active;
            _notifyIcon.DoubleClick += OnTrayDoubleClick;

            _timer = new System.Windows.Forms.Timer();
            _timer.Interval = 1000;
            _timer.Tick += OnTimerTick;
            _timer.Start();
            RefreshUi();
        }

        private bool IsSpanish()
        {
            try
            {
                return CultureInfo.CurrentUICulture.TwoLetterISOLanguageName.StartsWith("es", StringComparison.OrdinalIgnoreCase);
            }
            catch { return false; }
        }

        private string T(string key)
        {
            bool es = IsSpanish();
            switch (key)
            {
                case "free": return es ? "Navegación libre: no hay apps bloqueadas" : "Free browsing: no apps are blocked";
                case "request-unlock": return es ? "Solicitar desbloqueo" : "Request unblock";
                case "reason": return es ? "Motivo (opcional)" : "Reason (optional)";
                case "send": return es ? "Enviar" : "Send";
                case "cancel": return es ? "Cancelar" : "Cancel";
                case "recent": return es ? "Bloqueos recientes" : "Recent blocks";
                case "requests": return es ? "Solicitudes" : "Requests";
                case "exit": return es ? "Salir" : "Exit";
                case "grace-title": return es ? "Empieza la clase" : "Class has started";
                case "grace-header": return es ? "Empieza la clase. En {0} se cerrarán:" : "Class has started. In {0} these will close:";
                case "never-approvable": return es ? "No se puede solicitar" : "Cannot be requested";
                case "rate-limited": return es ? "Has enviado muchas solicitudes. Espera un minuto" : "Too many requests. Wait a minute";
                case "blocked-requestable": return es ? "Bloqueada. Haz doble clic en el icono de OpenPath para solicitar el desbloqueo" : "Blocked. Double-click the OpenPath icon to request it";
                case "already-approved": return es ? "Ya está permitida. Si no se abre, quizá la estás abriendo desde Descargas o el Escritorio" : "Already allowed. If it does not open, you may be opening it from Downloads or the Desktop";
                case "request-sent": return es ? "Solicitud enviada" : "Request sent";
                case "generic-error": return es ? "No se pudo enviar la solicitud" : "Could not send the request";
                case "status-approved": return es ? "Aplicación aprobada" : "App approved";
                case "status-rejected": return es ? "Solicitud rechazada" : "Request rejected";
                case "pending": return es ? "Pendiente" : "Pending";
                case "unknown-block": return es ? "Bloqueo reciente" : "Recent block";
                default: return key;
            }
        }

        private void OnTrayDoubleClick(object sender, EventArgs e)
        {
            ShowLastRequestForm();
        }

        private void OnTimerTick(object sender, EventArgs e)
        {
            try
            {
                StudentAppState latest = TrayStateReader.LoadAppControl(_root);
                if (latest != null)
                {
                    _state = latest;
                }
                if (_state != null && !string.IsNullOrEmpty(_state.RestrictedGroupSid) && !Program.IsCurrentUserMember(_state.RestrictedGroupSid))
                {
                    ExitThread();
                    return;
                }
                _nativeConfig = TrayStateReader.LoadNativeConfig(_root);
                _graceEntries = TrayStateReader.LoadGraceEntries(_root, _ownSid);
                DrainBlockEvents();
                DrainHttpResults();
                DateTime now = DateTime.UtcNow;
                if ((now - _lastPollUtc).TotalSeconds >= 60)
                {
                    _lastPollUtc = now;
                    PollPendingRequests(now);
                }
                if ((now - _lastSelfCheckUtc).TotalSeconds >= 2)
                {
                    _lastSelfCheckUtc = now;
                    CheckForSelfRestart();
                }
                RefreshUi();
            }
            catch { }
        }

        private string ReadCurrentSourceSha256(string trayDir)
        {
            try
            {
                string path = Path.Combine(trayDir, "current.json");
                if (!File.Exists(path)) { return ""; }
                JsonObject obj = Json.Parse(Utf8Files.ReadAllText(path)) as JsonObject;
                return obj == null ? "" : obj.GetString("sourceSha256", "");
            }
            catch { return ""; }
        }

        private void CheckForSelfRestart()
        {
            if (_restarting) { return; }
            try
            {
                string currentPath = Path.Combine(_trayDir, "current.json");
                if (!File.Exists(currentPath)) { return; }
                JsonObject obj = Json.Parse(Utf8Files.ReadAllText(currentPath)) as JsonObject;
                if (obj == null) { return; }
                string hash = obj.GetString("sourceSha256", "");
                string exe = obj.GetString("exe", "");
                if (string.IsNullOrEmpty(hash) || string.IsNullOrEmpty(exe)) { return; }
                if (string.Equals(hash, _initialSourceSha256, StringComparison.OrdinalIgnoreCase)) { return; }
                string newExe = Path.IsPathRooted(exe) ? exe : Path.Combine(_trayDir, exe);
                if (!File.Exists(newExe)) { return; }
                _restarting = true;
                _timer.Stop();
                if (_graceForm != null && !_graceForm.IsDisposed) { _graceForm.Close(); }
                _notifyIcon.Visible = false;
                _notifyIcon.Dispose();
                if (_mutex != null)
                {
                    try { _mutex.ReleaseMutex(); } catch { }
                    try { _mutex.Dispose(); } catch { }
                }
                Program.ActiveMutex = null;
                Process.Start(new ProcessStartInfo(newExe) { UseShellExecute = false });
                ExitThread();
            }
            catch { _restarting = false; }
        }

        private void RefreshUi()
        {
            bool active = _state != null && _state.FeatureAvailable;
            _notifyIcon.Visible = active;
            if (!active)
            {
                if (_graceForm != null && !_graceForm.IsDisposed)
                {
                    _graceForm.Close();
                    _graceForm = null;
                    _graceRows = null;
                    _graceHeader = null;
                    _graceSignature = "";
                }
            }
            RebuildMenu();
            UpdateGraceWindow();
        }

        private string ComputeMenuSignature()
        {
            StringBuilder builder = new StringBuilder();
            bool featureAvailable = _state != null && _state.FeatureAvailable;
            builder.Append(featureAvailable ? "1" : "0");
            builder.Append("|");
            builder.Append(_state == null ? "" : (_state.State ?? ""));
            builder.Append("|");
            for (int i = 0; i < _recentBlocks.Count; i++)
            {
                BlockInfo block = _recentBlocks[i];
                builder.Append(block.ProductName ?? "");
                builder.Append("\u001f");
                builder.Append(block.PublisherName ?? "");
                builder.Append("\u001f");
                builder.Append(block.DisplayName ?? "");
                builder.Append("\u001f");
                builder.Append(block.Classification ?? "");
                builder.Append("|");
            }
            if (_pendingRequests != null)
            {
                for (int i = 0; i < _pendingRequests.Count; i++)
                {
                    PendingRequest pending = _pendingRequests[i];
                    builder.Append(pending.RequestId ?? "");
                    builder.Append("\u001f");
                    builder.Append(pending.ProductName ?? "");
                    builder.Append("\u001f");
                    builder.Append(pending.DisplayName ?? "");
                    builder.Append("\u001f");
                    builder.Append(pending.Status ?? "");
                    builder.Append("|");
                }
            }
            return builder.ToString();
        }

        private void RebuildMenu()
        {
            if (_menu.Visible) { return; }
            string sig = ComputeMenuSignature();
            if (string.Equals(sig, _menuSignature, StringComparison.Ordinal)) { return; }
            _menuSignature = sig;
            _menu.Items.Clear();
            bool free = _state != null && _state.FeatureAvailable && string.Equals(_state.State, "free", StringComparison.OrdinalIgnoreCase);
            if (free)
            {
                ToolStripMenuItem freeItem = new ToolStripMenuItem(T("free"));
                freeItem.Enabled = false;
                _menu.Items.Add(freeItem);
            }
            else
            {
                ToolStripMenuItem recentHeader = new ToolStripMenuItem(T("recent"));
                recentHeader.Enabled = false;
                _menu.Items.Add(recentHeader);
                for (int i = _recentBlocks.Count - 1; i >= 0 && i >= _recentBlocks.Count - 8; i--)
                {
                    BlockInfo block = _recentBlocks[i];
                    string label = string.IsNullOrEmpty(block.DisplayName) ? block.ProductName : block.DisplayName;
                    if (string.Equals(block.Classification, "never-approvable", StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(block.Classification, "unsigned", StringComparison.OrdinalIgnoreCase))
                    {
                        ToolStripMenuItem blockedItem = new ToolStripMenuItem(label + " (" + T("never-approvable") + ")");
                        blockedItem.Enabled = false;
                        _menu.Items.Add(blockedItem);
                    }
                    else
                    {
                        ToolStripMenuItem blockItem = new ToolStripMenuItem(label + " - " + T("request-unlock"));
                        BlockInfo capturedBlock = block;
                        blockItem.Click += delegate(object s, EventArgs e) { ShowRequestForm(capturedBlock); };
                        _menu.Items.Add(blockItem);
                    }
                }
                _menu.Items.Add(new ToolStripSeparator());
                ToolStripMenuItem requestItem = new ToolStripMenuItem(T("request-unlock"));
                if (FindLastRequestableBlock() == null) { requestItem.Enabled = false; }
                requestItem.Click += delegate(object s, EventArgs e) { ShowLastRequestForm(); };
                _menu.Items.Add(requestItem);
            }

            _menu.Items.Add(new ToolStripSeparator());
            ToolStripMenuItem requestsHeader = new ToolStripMenuItem(T("requests"));
            requestsHeader.Enabled = false;
            _menu.Items.Add(requestsHeader);
            if (_pendingRequests != null && _pendingRequests.Count > 0)
            {
                for (int i = 0; i < _pendingRequests.Count; i++)
                {
                    PendingRequest pending = _pendingRequests[i];
                    string name = string.IsNullOrEmpty(pending.DisplayName) ? pending.ProductName : pending.DisplayName;
                    ToolStripMenuItem requestStatus = new ToolStripMenuItem(name + " - " + pending.Status);
                    requestStatus.Enabled = false;
                    _menu.Items.Add(requestStatus);
                }
            }
            else
            {
                ToolStripMenuItem noneItem = new ToolStripMenuItem(T("pending"));
                noneItem.Enabled = false;
                _menu.Items.Add(noneItem);
            }
            _menu.Items.Add(new ToolStripSeparator());
            ToolStripMenuItem exitItem = new ToolStripMenuItem(T("exit"));
            exitItem.Click += delegate(object s, EventArgs e) { ExitThread(); };
            _menu.Items.Add(exitItem);
        }

        private BlockInfo FindLastRequestableBlock()
        {
            for (int i = _recentBlocks.Count - 1; i >= 0; i--)
            {
                if (string.Equals(_recentBlocks[i].Classification, "requestable", StringComparison.OrdinalIgnoreCase))
                {
                    return _recentBlocks[i];
                }
            }
            return null;
        }

        private void ShowLastRequestForm()
        {
            BlockInfo block = FindLastRequestableBlock();
            if (block == null) { return; }
            ShowRequestForm(block);
        }

        private void ShowRequestForm(BlockInfo block)
        {
            Form form = new Form();
            form.Text = "OpenPath";
            form.Width = 380;
            form.Height = 180;
            form.StartPosition = FormStartPosition.CenterScreen;
            // Opened from the TopMost grace window too: stay above it.
            form.TopMost = true;
            Label title = new Label();
            title.Left = 12; title.Top = 12; title.Width = 340; title.Height = 20;
            title.Text = string.IsNullOrEmpty(block.DisplayName) ? block.ProductName : block.DisplayName;
            Label reasonLabel = new Label();
            reasonLabel.Left = 12; reasonLabel.Top = 36; reasonLabel.Width = 340; reasonLabel.Height = 18;
            reasonLabel.Text = T("reason");
            TextBox reasonBox = new TextBox();
            reasonBox.Left = 12; reasonBox.Top = 56; reasonBox.Width = 340;
            reasonBox.MaxLength = 200;
            Button send = new Button();
            send.Text = T("send");
            send.Left = 12; send.Top = 92; send.Width = 120;
            Button cancel = new Button();
            cancel.Text = T("cancel");
            cancel.Left = 144; cancel.Top = 92; cancel.Width = 120;
            send.Click += delegate(object s, EventArgs e)
            {
                SubmitRequest(block, reasonBox.Text);
                form.Close();
            };
            cancel.Click += delegate(object s, EventArgs e) { form.Close(); };
            form.Controls.Add(title);
            form.Controls.Add(reasonLabel);
            form.Controls.Add(reasonBox);
            form.Controls.Add(send);
            form.Controls.Add(cancel);
            form.Show();
        }

        private void SubmitRequest(BlockInfo block, string reason)
        {
            string body = TrayLogic.BuildRequestBodyJson(
                block.PublisherName,
                block.ProductName,
                string.IsNullOrEmpty(block.DisplayName) ? block.ProductName : block.DisplayName,
                block.BinaryName,
                reason,
                TrayLogic.DefaultClientVersion());
            NativeConfig configSnapshot = _nativeConfig;
            ThreadPool.QueueUserWorkItem(delegate(object unused)
            {
                SubmitResult res = TrayHttp.Submit(configSnapshot, body);
                CompletedSubmit completed = new CompletedSubmit();
                completed.Block = block;
                completed.Result = res;
                lock (_httpResultsLock) { _completedSubmits.Enqueue(completed); }
            });
        }

        private void DrainHttpResults()
        {
            List<CompletedSubmit> submits = new List<CompletedSubmit>();
            List<CompletedStatusPoll> polls = new List<CompletedStatusPoll>();
            lock (_httpResultsLock)
            {
                while (_completedSubmits.Count > 0) { submits.Add(_completedSubmits.Dequeue()); }
                while (_completedPolls.Count > 0) { polls.Add(_completedPolls.Dequeue()); }
            }
            for (int i = 0; i < submits.Count; i++)
            {
                CompletedSubmit completed = submits[i];
                BlockInfo block = completed.Block;
                SubmitResult result = completed.Result;
                if (block == null || result == null) { continue; }
                if (_pendingRequests == null) { _pendingRequests = new List<PendingRequest>(); }
                if (result.Success && string.Equals(result.Status, "pending", StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(result.RequestId))
                {
                    bool exists = false;
                    for (int j = 0; j < _pendingRequests.Count; j++)
                    {
                        if (string.Equals(_pendingRequests[j].RequestId, result.RequestId, StringComparison.Ordinal)) { exists = true; break; }
                    }
                    if (!exists)
                    {
                        PendingRequest pending = new PendingRequest();
                        pending.RequestId = result.RequestId;
                        pending.PublisherName = block.PublisherName;
                        pending.ProductName = block.ProductName;
                        pending.DisplayName = string.IsNullOrEmpty(block.DisplayName) ? block.ProductName : block.DisplayName;
                        pending.SubmittedAtUtc = DateTime.UtcNow;
                        pending.LastCheckedUtc = DateTime.UtcNow;
                        pending.Status = "pending";
                        _pendingRequests.Add(pending);
                        TrayStateReader.SavePendingRequests(_pendingRequests);
                    }
                }
                string text = T(result.MessageKey);
                if (!string.IsNullOrEmpty(text))
                {
                    try { _notifyIcon.ShowBalloonTip(5000, "OpenPath", text, ToolTipIcon.Info); } catch { }
                }
            }
            bool pollsChanged = false;
            for (int i = 0; i < polls.Count; i++)
            {
                CompletedStatusPoll poll = polls[i];
                if (_pendingRequests == null) { break; }
                for (int j = 0; j < _pendingRequests.Count; j++)
                {
                    PendingRequest pending = _pendingRequests[j];
                    if (!string.Equals(pending.RequestId, poll.RequestId, StringComparison.Ordinal)) { continue; }
                    pending.LastCheckedUtc = poll.CheckedAtUtc;
                    if (string.Equals(poll.Status, "approved", StringComparison.OrdinalIgnoreCase))
                    {
                        NotifyStatus(T("status-approved"));
                        _pendingRequests.RemoveAt(j);
                        pollsChanged = true;
                    }
                    else if (string.Equals(poll.Status, "rejected", StringComparison.OrdinalIgnoreCase))
                    {
                        NotifyStatus(T("status-rejected"));
                        _pendingRequests.RemoveAt(j);
                        pollsChanged = true;
                    }
                    else
                    {
                        pollsChanged = true;
                    }
                    break;
                }
            }
            if (pollsChanged)
            {
                TrayStateReader.SavePendingRequests(_pendingRequests);
            }
        }

        private void PollPendingRequests(DateTime now)
        {
            if (_pendingRequests == null || _pendingRequests.Count == 0) { return; }
            bool changed = false;
            List<PendingRequest> remaining = new List<PendingRequest>();
            for (int i = 0; i < _pendingRequests.Count; i++)
            {
                PendingRequest pending = _pendingRequests[i];
                if (pending.SubmittedAtUtc > DateTime.MinValue && (now - pending.SubmittedAtUtc).TotalHours >= 24)
                {
                    changed = true;
                    continue;
                }
                if (_state != null && _state.IsApproved(pending.PublisherName, pending.ProductName))
                {
                    NotifyStatus(T("status-approved"));
                    changed = true;
                    continue;
                }
                remaining.Add(pending);
            }
            if (changed)
            {
                _pendingRequests = remaining;
                TrayStateReader.SavePendingRequests(_pendingRequests);
            }
            if (_pendingRequests.Count == 0) { return; }
            List<string> requestIds = new List<string>();
            for (int i = 0; i < _pendingRequests.Count; i++)
            {
                PendingRequest pending = _pendingRequests[i];
                if (!string.IsNullOrEmpty(pending.RequestId) && (now - pending.LastCheckedUtc).TotalSeconds >= 60)
                {
                    requestIds.Add(pending.RequestId);
                }
            }
            if (requestIds.Count == 0 || _pollInFlight) { return; }
            _pollInFlight = true;
            NativeConfig configSnapshot = _nativeConfig;
            ThreadPool.QueueUserWorkItem(delegate(object unused)
            {
                try
                {
                    for (int i = 0; i < requestIds.Count; i++)
                    {
                        string status = TrayHttp.GetStatus(configSnapshot, requestIds[i]);
                        CompletedStatusPoll poll = new CompletedStatusPoll();
                        poll.RequestId = requestIds[i];
                        poll.Status = status ?? "";
                        poll.CheckedAtUtc = DateTime.UtcNow;
                        lock (_httpResultsLock) { _completedPolls.Enqueue(poll); }
                    }
                }
                finally
                {
                    _pollInFlight = false;
                }
            });
        }

        private void NotifyStatus(string text)
        {
            if (string.IsNullOrEmpty(text)) { return; }
            try { _notifyIcon.ShowBalloonTip(5000, "OpenPath", text, ToolTipIcon.Info); } catch { }
        }

        private void UpdateGraceWindow()
        {
            if (_state == null || !_state.FeatureAvailable || _graceEntries == null || _graceEntries.Count == 0)
            {
                if (_graceForm != null && !_graceForm.IsDisposed) { _graceForm.Close(); _graceForm = null; _graceRows = null; _graceHeader = null; }
                _graceSignature = "";
                return;
            }
            string signature = "";
            for (int i = 0; i < _graceEntries.Count; i++)
            {
                GraceEntry entry = _graceEntries[i];
                signature += entry.ProductName + "|" + entry.DisplayName + "|" + entry.Requestable.ToString() + "|" + entry.DeadlineUtc.ToString("o", CultureInfo.InvariantCulture) + ";";
            }
            if (_graceForm == null || _graceForm.IsDisposed)
            {
                _graceForm = new Form();
                _graceForm.Text = "OpenPath - " + T("grace-title");
                _graceForm.Width = 460;
                _graceForm.Height = 260;
                _graceForm.StartPosition = FormStartPosition.CenterScreen;
                _graceForm.FormBorderStyle = FormBorderStyle.FixedDialog;
                _graceForm.MaximizeBox = false;
                // Windows does not bring a background process's window to the front; without
                // TopMost the countdown opens behind the app that is about to close.
                _graceForm.TopMost = true;
                _graceHeader = new Label();
                _graceHeader.Left = 12; _graceHeader.Top = 12; _graceHeader.Width = 420; _graceHeader.Height = 36;
                _graceRows = new TableLayoutPanel();
                _graceRows.Left = 12; _graceRows.Top = 52; _graceRows.Width = 420; _graceRows.Height = 160;
                _graceRows.ColumnCount = 2;
                _graceRows.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 65F));
                _graceRows.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 35F));
                _graceForm.Controls.Add(_graceHeader);
                _graceForm.Controls.Add(_graceRows);
                _graceForm.Show();
            }
            DateTime now = DateTime.UtcNow;
            DateTime nearest = DateTime.MaxValue;
            for (int i = 0; i < _graceEntries.Count; i++)
            {
                if (_graceEntries[i].DeadlineUtc < nearest) { nearest = _graceEntries[i].DeadlineUtc; }
            }
            TimeSpan remaining = nearest > now ? nearest - now : TimeSpan.Zero;
            string countdown = FormatCountdown(remaining);
            _graceHeader.Text = string.Format(CultureInfo.InvariantCulture, T("grace-header"), countdown);
            if (!string.Equals(signature, _graceSignature, StringComparison.Ordinal))
            {
                _graceSignature = signature;
                _graceRows.Controls.Clear();
                _graceRows.RowStyles.Clear();
                // One row per program sized to its content; a last filler row takes the spare
                // height, otherwise the last "Request unlock" button stretches to fill it.
                _graceRows.RowCount = _graceEntries.Count + 1;
                for (int i = 0; i < _graceEntries.Count; i++)
                {
                    _graceRows.RowStyles.Add(new RowStyle(SizeType.AutoSize));
                    GraceEntry entry = _graceEntries[i];
                    Label label = new Label();
                    string display = string.IsNullOrEmpty(entry.DisplayName) ? entry.ProductName : entry.DisplayName;
                    TimeSpan entryRemaining = entry.DeadlineUtc > now ? entry.DeadlineUtc - now : TimeSpan.Zero;
                    label.Text = display + "  " + FormatCountdown(entryRemaining);
                    label.AutoSize = true;
                    label.Dock = DockStyle.Fill;
                    _graceRows.Controls.Add(label, 0, i);
                    if (entry.Requestable)
                    {
                        Button requestButton = new Button();
                        requestButton.Text = T("request-unlock");
                        requestButton.Dock = DockStyle.Fill;
                        GraceEntry captured = entry;
                        requestButton.Click += delegate(object s, EventArgs e)
                        {
                            BlockInfo block = new BlockInfo();
                            block.PublisherName = captured.PublisherName;
                            block.ProductName = captured.ProductName;
                            block.BinaryName = captured.ImageName;
                            block.DisplayName = string.IsNullOrEmpty(captured.DisplayName) ? captured.ProductName : captured.DisplayName;
                            block.Classification = "requestable";
                            ShowRequestForm(block);
                        };
                        _graceRows.Controls.Add(requestButton, 1, i);
                    }
                    else
                    {
                        Label noButton = new Label();
                        noButton.Text = "";
                        _graceRows.Controls.Add(noButton, 1, i);
                    }
                }
                _graceRows.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            }
            else
            {
                for (int i = 0; i < _graceEntries.Count && i < _graceRows.Controls.Count; i++)
                {
                    Control control = _graceRows.GetControlFromPosition(0, i);
                    Label label = control as Label;
                    if (label != null)
                    {
                        GraceEntry entry = _graceEntries[i];
                        string display = string.IsNullOrEmpty(entry.DisplayName) ? entry.ProductName : entry.DisplayName;
                        TimeSpan entryRemaining = entry.DeadlineUtc > now ? entry.DeadlineUtc - now : TimeSpan.Zero;
                        label.Text = display + "  " + FormatCountdown(entryRemaining);
                    }
                }
            }
        }

        private string FormatCountdown(TimeSpan span)
        {
            int totalSeconds = (int)Math.Ceiling(span.TotalSeconds);
            if (totalSeconds < 0) { totalSeconds = 0; }
            int minutes = totalSeconds / 60;
            int seconds = totalSeconds % 60;
            return minutes.ToString("00", CultureInfo.InvariantCulture) + ":" + seconds.ToString("00", CultureInfo.InvariantCulture);
        }

        private void EnqueueBlockEvent(EventRecord record)
        {
            if (record == null) { return; }
            PendingBlockEvent pending = new PendingBlockEvent();
            pending.Xml = record.ToXml();
            pending.UserSid = record.UserId != null ? record.UserId.Value : "";
            lock (_pendingBlockEventsLock)
            {
                if (_pendingBlockEvents.Count >= MaxPendingBlockEvents) { _pendingBlockEvents.Dequeue(); }
                _pendingBlockEvents.Enqueue(pending);
            }
        }

        private void DrainBlockEvents()
        {
            List<PendingBlockEvent> drained = new List<PendingBlockEvent>();
            lock (_pendingBlockEventsLock)
            {
                while (_pendingBlockEvents.Count > 0) { drained.Add(_pendingBlockEvents.Dequeue()); }
            }
            for (int i = 0; i < drained.Count; i++)
            {
                HandleBlockEvent(drained[i].Xml, drained[i].UserSid);
            }
        }

        private void HandleBlockEvent(string xml, string userSid)
        {
            if (string.IsNullOrEmpty(xml)) { return; }
            try
            {
                string targetUser = TrayLogic.ExtractXmlField(xml, "TargetUser");
                if (string.IsNullOrEmpty(targetUser)) { targetUser = userSid; }
                if (!string.IsNullOrEmpty(targetUser) && !string.Equals(targetUser, _ownSid, StringComparison.OrdinalIgnoreCase)) { return; }
                string filePath = TrayLogic.ExpandPath(TrayLogic.ExtractXmlField(xml, "FilePath"));
                string fqbn = TrayLogic.ExtractXmlField(xml, "Fqbn");
                if (string.IsNullOrEmpty(fqbn)) { fqbn = TrayLogic.ExtractXmlField(xml, "Publisher"); }
                AppInfo info = TrayLogic.ParseFqbn(fqbn);
                string classification = TrayLogic.Classify(info, _state);
                if (string.Equals(classification, "free-state", StringComparison.OrdinalIgnoreCase)) { return; }
                BlockInfo block = new BlockInfo();
                block.PublisherName = info.PublisherName;
                block.ProductName = info.ProductName;
                block.BinaryName = string.IsNullOrEmpty(info.BinaryName) ? TrayLogic.GetBinaryName(filePath) : info.BinaryName;
                block.DisplayName = GetDisplayName(filePath, info.ProductName);
                block.FilePath = filePath;
                block.Fqbn = fqbn;
                block.Classification = classification;
                block.SeenAtUtc = DateTime.UtcNow;
                string key = info.ProductName + "|" + info.PublisherName;
                DateTime last;
                bool showBalloon = true;
                if (_lastBalloonByProduct.TryGetValue(key, out last) && (DateTime.UtcNow - last).TotalSeconds < 60)
                {
                    showBalloon = false;
                }
                else
                {
                    _lastBalloonByProduct[key] = DateTime.UtcNow;
                }
                if (_state == null || !_state.FeatureAvailable) { showBalloon = false; }
                bool duplicateRecent = false;
                for (int i = 0; i < _recentBlocks.Count; i++)
                {
                    if (string.Equals(_recentBlocks[i].ProductName, block.ProductName, StringComparison.OrdinalIgnoreCase) &&
                        string.Equals(_recentBlocks[i].PublisherName, block.PublisherName, StringComparison.OrdinalIgnoreCase))
                    {
                        duplicateRecent = true;
                        _recentBlocks[i] = block;
                        break;
                    }
                }
                if (!duplicateRecent) { _recentBlocks.Add(block); }
                if (showBalloon)
                {
                    string message = block.DisplayName;
                    if (string.Equals(classification, "never-approvable", StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(classification, "unsigned", StringComparison.OrdinalIgnoreCase))
                    {
                        message += " - " + T("never-approvable");
                    }
                    else if (string.Equals(classification, "approved-but-path-denied", StringComparison.OrdinalIgnoreCase))
                    {
                        message += " - " + T("already-approved");
                    }
                    else
                    {
                        message += " - " + T("blocked-requestable");
                    }
                    _notifyIcon.ShowBalloonTip(5000, "OpenPath", message, ToolTipIcon.Warning);
                }
                RebuildMenu();
            }
            catch { }
        }

        private string GetDisplayName(string filePath, string productName)
        {
            try
            {
                if (!string.IsNullOrEmpty(filePath) && File.Exists(filePath))
                {
                    FileVersionInfo version = FileVersionInfo.GetVersionInfo(filePath);
                    if (version != null && !string.IsNullOrWhiteSpace(version.FileDescription)) { return version.FileDescription; }
                }
            }
            catch { }
            if (!string.IsNullOrEmpty(productName)) { return productName; }
            return TrayLogic.GetBinaryName(filePath);
        }

        public void StartBlockWatcher()
        {
            try
            {
                string queryText = "*[System[(EventID=8004)]]";
                EventLogQuery query = new EventLogQuery("Microsoft-Windows-AppLocker/EXE and DLL", PathType.LogName, queryText);
                EventLogWatcher watcher = new EventLogWatcher(query);
                _watcher = watcher;
                watcher.EventRecordWritten += delegate(object sender, EventRecordWrittenEventArgs args)
                {
                    if (args != null && args.EventRecord != null)
                    {
                        try
                        {
                            EventRecord record = args.EventRecord;
                            try { EnqueueBlockEvent(record); }
                            finally { record.Dispose(); }
                        }
                        catch { }
                    }
                };
                watcher.Enabled = true;
            }
            catch { }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                try { _timer.Stop(); _timer.Dispose(); } catch { }
                if (_watcher != null) { try { _watcher.Enabled = false; _watcher.Dispose(); } catch { } }
                try { _notifyIcon.Visible = false; _notifyIcon.Dispose(); } catch { }
                if (_graceForm != null && !_graceForm.IsDisposed) { try { _graceForm.Close(); } catch { } }
            }
            base.Dispose(disposing);
        }
    }

    internal static class Program
    {
        internal static Mutex ActiveMutex = null;

        private static string DetectRoot()
        {
            try
            {
                string location = Assembly.GetExecutingAssembly().Location;
                if (!string.IsNullOrEmpty(location))
                {
                    string directory = Path.GetDirectoryName(location);
                    if (!string.IsNullOrEmpty(directory))
                    {
                        DirectoryInfo parent = Directory.GetParent(directory);
                        if (parent != null) { return parent.FullName; }
                    }
                }
            }
            catch { }
            return @"C:\OpenPath";
        }

        private static string ResolveRestrictedGroupSid(StudentAppState state)
        {
            if (state != null && !string.IsNullOrEmpty(state.RestrictedGroupSid))
            {
                return state.RestrictedGroupSid;
            }
            try
            {
                NTAccount account = new NTAccount("OpenPath-Restricted");
                SecurityIdentifier sid = account.Translate(typeof(SecurityIdentifier)) as SecurityIdentifier;
                if (sid != null) { return sid.Value; }
            }
            catch { }
            return "";
        }

        private static bool IsEligibleStudentUser(StudentAppState state)
        {
            string groupSid = ResolveRestrictedGroupSid(state);
            bool isAdministrator = true;
            try
            {
                WindowsPrincipal principal = new WindowsPrincipal(WindowsIdentity.GetCurrent());
                isAdministrator = principal.IsInRole(WindowsBuiltInRole.Administrator);
            }
            catch { isAdministrator = true; }
            if (isAdministrator) { return false; }
            if (!string.IsNullOrEmpty(groupSid) && !IsCurrentUserMember(groupSid)) { return false; }
            return true;
        }

        internal static bool IsCurrentUserMember(string groupSid)
        {
            try
            {
                if (string.IsNullOrEmpty(groupSid)) { return false; }
                WindowsIdentity identity = WindowsIdentity.GetCurrent();
                if (identity == null) { return false; }
                if (identity.User != null && string.Equals(identity.User.Value, groupSid, StringComparison.OrdinalIgnoreCase)) { return true; }
                IdentityReferenceCollection groups = identity.Groups;
                if (groups == null) { groups = WindowsIdentity.GetCurrent().Groups; }
                if (groups == null) { return false; }
                foreach (IdentityReference reference in groups)
                {
                    try
                    {
                        SecurityIdentifier sid = reference.Translate(typeof(SecurityIdentifier)) as SecurityIdentifier;
                        if (sid != null && string.Equals(sid.Value, groupSid, StringComparison.OrdinalIgnoreCase)) { return true; }
                    }
                    catch { }
                }
            }
            catch { }
            return false;
        }

        [STAThread]
        public static int Main(string[] args)
        {
            if (args != null && args.Length >= 1 && string.Equals(args[0], "--self-test", StringComparison.OrdinalIgnoreCase))
            {
                if (args.Length < 2) { return 1; }
                return SelfTest.Run(args[1]) ? 0 : 1;
            }
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            bool createdNew = false;
            Mutex mutex = new Mutex(true, "Local\\OpenPath-Tray", out createdNew);
            if (!createdNew)
            {
                mutex.Dispose();
                return 0;
            }
            ActiveMutex = mutex;
            try
            {
                string root = DetectRoot();
                StudentAppState state = TrayStateReader.LoadAppControl(root);
                if (!IsEligibleStudentUser(state))
                {
                    return 0;
                }
                TrayController controller = new TrayController(root, state, mutex);
                controller.StartBlockWatcher();
                Application.Run(controller);
            }
            catch
            {
                return 0;
            }
            finally
            {
                if (ActiveMutex != null)
                {
                    try { ActiveMutex.ReleaseMutex(); } catch { }
                    try { ActiveMutex.Dispose(); } catch { }
                    ActiveMutex = null;
                }
            }
            return 0;
        }
    }
}
