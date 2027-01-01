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
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using System.Drawing;

[assembly: AssemblyTitle("OpenPath")]

namespace OpenPathTray
{
    internal static class Brand
    {
        public const int MaxLength = 40;
        public static string Name = ReadFromAssembly();

        private static string ReadFromAssembly()
        {
            try
            {
                object[] attributes = Assembly.GetExecutingAssembly().GetCustomAttributes(typeof(AssemblyTitleAttribute), false);
                if (attributes != null && attributes.Length > 0)
                {
                    AssemblyTitleAttribute attribute = attributes[0] as AssemblyTitleAttribute;
                    if (attribute != null) { return Normalize(attribute.Title); }
                }
            }
            catch { }
            return "OpenPath";
        }

        internal static string Normalize(string value)
        {
            if (value == null) { return "OpenPath"; }
            StringBuilder builder = new StringBuilder(value.Length);
            bool lastSpace = false;
            for (int i = 0; i < value.Length; i++)
            {
                char c = value[i];
                bool breakChar = char.IsControl(c) || c == '\u2028' || c == '\u2029';
                char output = breakChar ? ' ' : c;
                if (output == ' ')
                {
                    if (lastSpace) { continue; }
                    lastSpace = true;
                }
                else
                {
                    lastSpace = false;
                }
                builder.Append(output);
            }
            string text = builder.ToString().Trim();
            if (text.Length > MaxLength)
            {
                int length = MaxLength;
                if (char.IsHighSurrogate(text[length - 1]) && char.IsLowSurrogate(text[length])) { length--; }
                text = text.Substring(0, length).TrimEnd();
            }
            if (text.Length == 0) { return "OpenPath"; }
            return text;
        }

        private static readonly object WindowIconLock = new object();
        private static Icon _windowIcon = null;
        private static bool _windowIconLoaded = false;

        private static Stream ReadIconResource()
        {
            try
            {
                Assembly assembly = Assembly.GetExecutingAssembly();
                using (Stream stream = assembly.GetManifestResourceStream("brand.ico"))
                {
                    if (stream == null) { return null; }
                    MemoryStream copy = new MemoryStream();
                    byte[] buffer = new byte[8192];
                    int read;
                    while ((read = stream.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        copy.Write(buffer, 0, read);
                    }
                    copy.Position = 0;
                    return copy;
                }
            }
            catch { return null; }
        }

        internal static Icon CreateIcon(Size size)
        {
            try
            {
                using (Stream stream = ReadIconResource())
                {
                    if (stream == null) { return null; }
                    return new Icon(stream, size);
                }
            }
            catch { return null; }
        }

        internal static Icon WindowIcon
        {
            get
            {
                lock (WindowIconLock)
                {
                    if (!_windowIconLoaded)
                    {
                        _windowIconLoaded = true;
                        try
                        {
                            using (Stream stream = ReadIconResource())
                            {
                                if (stream != null) { _windowIcon = new Icon(stream); }
                            }
                        }
                        catch { _windowIcon = null; }
                    }
                    return _windowIcon;
                }
            }
        }

        internal static bool HasIconResource()
        {
            try
            {
                using (Stream stream = ReadIconResource())
                {
                    return stream != null;
                }
            }
            catch { return false; }
        }

        internal static bool MatchesAssemblyTitle()
        {
            string expected = "OpenPath";
            try
            {
                object[] attributes = Assembly.GetExecutingAssembly().GetCustomAttributes(typeof(AssemblyTitleAttribute), false);
                if (attributes != null && attributes.Length > 0)
                {
                    AssemblyTitleAttribute attribute = attributes[0] as AssemblyTitleAttribute;
                    if (attribute != null) { expected = Normalize(attribute.Title); }
                }
            }
            catch { }
            return string.Equals(Name ?? "", expected, StringComparison.Ordinal);
        }
    }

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
        public string SampleBinary = "";
        public string ResolutionNote = "";
        public DateTime SubmittedAtUtc = DateTime.MinValue;
        public DateTime StatusChangedAtUtc = DateTime.MinValue;
        public DateTime LastCheckedUtc = DateTime.MinValue;
        public string Status = "pending";
    }

    internal sealed class AppIdentity
    {
        public string Key = "";
        public bool Requestable = false;
    }

    internal sealed class RequestPollResult
    {
        public string Kind = "";
        public string ResolutionNote = "";
    }

    internal sealed class RequestNotice
    {
        public string Kind = "";
        public string AppName = "";
        public string PublisherName = "";
        public string ProductName = "";
        public string BinaryName = "";
        public string Note = "";
    }

    internal sealed class RequestBatchResult
    {
        public List<PendingRequest> Requests = new List<PendingRequest>();
        public List<RequestNotice> Notices = new List<RequestNotice>();
        public bool Changed = false;
    }

    internal sealed class NoticeText
    {
        public string Title = "";
        public string Text = "";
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
        public RequestPollResult Result;
        public DateTime CompletedAtUtc = DateTime.UtcNow;
    }

    internal sealed class SubmitResult
    {
        public string Kind = "";
        public string RequestId = "";
    }

    internal sealed class AppTarget
    {
        public string PublisherName = "";
        public string ProductName = "";
        public string BinaryName = "";
        public string DisplayName = "";
    }

    internal sealed class AppStateContext
    {
        public StudentAppState State;
        public List<PendingRequest> Requests = new List<PendingRequest>();
        public List<BlockInfo> RecentBlocks = new List<BlockInfo>();
        public List<GraceEntry> GraceEntries = new List<GraceEntry>();
        public List<string> SendingKeys = new List<string>();
        public List<string> ServerNeverApprovableKeys = new List<string>();
        public Dictionary<string, DateTime> ApprovedAtUtc = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);
        public DateTime? GraceWrittenAtUtc = null;
    }

    internal sealed class MenuLine
    {
        public string Kind = "";
        public string Text = "";
        public AppTarget App;
    }

    internal sealed class DoubleClickAction
    {
        public string Kind = "";
        public AppTarget App;
        public NoticeText Notice;
    }

    internal sealed class CountdownButtonInfo
    {
        public string Kind = "";
        public bool HasButton = false;
        public string TextKey = "";
        public string Text = "";
    }

    internal sealed class RestoreDecision
    {
        public bool Armed = false;
        public bool Restore = false;
    }

    internal sealed class SubmitOutcome
    {
        public bool UpdateWindow = false;
        public bool ShowFormError = false;
        public bool RememberNeverApprovable = false;
        public string NoticeKind = "";
    }

    internal sealed class RequestViewSpec
    {
        public string State = "";
        public string BodyKey = "";
        public string BodyText = "";
        public bool ShowReason = false;
        public bool FieldsEnabled = false;
        public bool ShowCancelButton = false;
        public bool ShowRequestButton = false;
        public bool ButtonsEnabled = false;
        public bool ShowRequestAgainButton = false;
        public bool ShowCloseButton = false;
        public bool ShowNote = false;
        public string NoteText = "";
        public bool ShowError = false;
        public string ErrorText = "";
        public string CancelKind = "none";
        public bool FocusReason = false;
        public bool FocusClose = false;
        public bool FormVisibleEditable = false;
    }

    internal sealed class CountdownRow
    {
        public AppTarget App;
        public string DisplayName = "";
        public DateTime DeadlineUtc = DateTime.MinValue;
        public string ButtonKind = "";
        public string ButtonTextKey = "";
        public string State = "";
    }

    internal sealed class CountdownLayout
    {
        public int WindowHeight = 0;
        public int ClientHeight = 0;
        public int ScrollHeight = 0;
        public bool Scrolls = false;
    }

    internal sealed class TrayFileReadDecision
    {
        public string Action = "";
        public int Failures = 0;
    }

    internal sealed class AppControlReadResult
    {
        public string Outcome = "unreadable";
        public StudentAppState State;
        public DateTime WrittenAtUtc = DateTime.MinValue;
    }

    internal sealed class GraceFileReadResult
    {
        public string Outcome = "unreadable";
        public List<GraceEntry> Entries = new List<GraceEntry>();
        public DateTime WrittenAtUtc = DateTime.MinValue;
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
            if (!GetAppIdentity(info.PublisherName, info.ProductName, info.BinaryName).Requestable) { return "unsigned"; }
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

        public static string NormalizeRequestStatus(string status)
        {
            string value = (status ?? "").Trim().ToLowerInvariant();
            if (value == "pending" || value == "approved" || value == "rejected" || value == "unanswered")
            {
                return value;
            }
            return "pending";
        }

        private static bool IsIdentityText(string value)
        {
            if (value == null) { return false; }
            if (value.Length < 1 || value.Length > 1024) { return false; }
            if (value.Trim().Length == 0) { return false; }
            if (string.Equals(value, "-", StringComparison.Ordinal) || string.Equals(value, "*", StringComparison.Ordinal)) { return false; }
            for (int i = 0; i < value.Length; i++)
            {
                char c = value[i];
                if (c == '*' || c == '?' || c == '\\') { return false; }
                if (c < ' ') { return false; }
            }
            return true;
        }

        private static bool SegmentHasOrganizationAttribute(string segment)
        {
            return segment.Trim().StartsWith("O=", StringComparison.OrdinalIgnoreCase);
        }

        private static bool HasPublisherOrganizationAttribute(string publisherName)
        {
            if (publisherName == null) { return false; }
            bool inQuotes = false;
            int segmentStart = 0;
            for (int i = 0; i < publisherName.Length; i++)
            {
                char c = publisherName[i];
                if (c == '"' && (i == 0 || publisherName[i - 1] != '\\'))
                {
                    if (inQuotes && i + 1 < publisherName.Length && publisherName[i + 1] == '"')
                    {
                        i++;
                        continue;
                    }
                    inQuotes = !inQuotes;
                    continue;
                }
                if (c == ',' && !inQuotes && (i == 0 || publisherName[i - 1] != '\\'))
                {
                    if (SegmentHasOrganizationAttribute(publisherName.Substring(segmentStart, i - segmentStart))) { return true; }
                    segmentStart = i + 1;
                }
            }
            return SegmentHasOrganizationAttribute(publisherName.Substring(segmentStart));
        }

        public static AppIdentity GetAppIdentity(string publisherName, string productName, string binaryName)
        {
            string publisher = publisherName ?? "";
            string product = productName ?? "";
            string binary = binaryName ?? "";
            AppIdentity identity = new AppIdentity();
            if (IsIdentityText(publisher) && HasPublisherOrganizationAttribute(publisher) && IsIdentityText(product))
            {
                identity.Requestable = true;
                identity.Key = "I" + publisher.Trim().ToLowerInvariant() + "\u001f" + product.Trim().ToLowerInvariant();
            }
            else
            {
                identity.Requestable = false;
                identity.Key = "B" + binary.ToLowerInvariant();
            }
            return identity;
        }

        public static string ChooseBinaryName(string publisherName, string productName, string fqbnBinaryName, string filePath)
        {
            string fqbnBinary = fqbnBinaryName ?? "";
            string pathBinary = GetBinaryName(filePath);
            bool identifiable = GetAppIdentity(publisherName, productName, "").Requestable;
            if (identifiable)
            {
                string trimmed = fqbnBinary.Trim();
                if (trimmed.Length > 0 &&
                    !string.Equals(trimmed, "-", StringComparison.Ordinal) &&
                    !string.Equals(trimmed, "*", StringComparison.Ordinal))
                {
                    return fqbnBinary;
                }
                return pathBinary;
            }
            if (!string.IsNullOrWhiteSpace(pathBinary)) { return pathBinary; }
            return fqbnBinary;
        }

        public static string ChooseDisplayName(string fileDescription, string productName, string filePath)
        {
            if (!string.IsNullOrWhiteSpace(fileDescription)) { return fileDescription; }
            string product = productName ?? "";
            string trimmed = product.Trim();
            if (trimmed.Length > 0 &&
                !string.Equals(trimmed, "-", StringComparison.Ordinal) &&
                !string.Equals(trimmed, "*", StringComparison.Ordinal))
            {
                return product;
            }
            return GetBinaryName(filePath);
        }

        public static string TruncatePlain(string value, int maxLength)
        {
            if (value == null) { return ""; }
            if (maxLength <= 0) { return ""; }
            if (value.Length <= maxLength) { return value; }
            int length = maxLength;
            if (length > 0 && length < value.Length &&
                char.IsHighSurrogate(value[length - 1]) && char.IsLowSurrogate(value[length]))
            {
                length--;
            }
            return value.Substring(0, length);
        }

        public static string TruncateWithEllipsis(string value, int maxLength)
        {
            if (value == null) { return ""; }
            if (maxLength <= 0) { return ""; }
            if (value.Length <= maxLength) { return value; }
            if (maxLength <= 3) { return TruncatePlain(value, maxLength); }
            int cut = maxLength - 3;
            if (cut > 0 && cut < value.Length &&
                char.IsHighSurrogate(value[cut - 1]) && char.IsLowSurrogate(value[cut]))
            {
                cut--;
            }
            return value.Substring(0, cut) + "...";
        }

        public static string SingleLine(string value)
        {
            if (string.IsNullOrEmpty(value)) { return ""; }
            StringBuilder builder = new StringBuilder(value.Length);
            for (int i = 0; i < value.Length; i++)
            {
                char c = value[i];
                if (c == '\r')
                {
                    if (i + 1 < value.Length && value[i + 1] == '\n') { i++; }
                    builder.Append(' ');
                }
                else if (c == '\n')
                {
                    builder.Append(' ');
                }
                else
                {
                    builder.Append(c);
                }
            }
            return builder.ToString();
        }

        public static string FormatTemplate(string template, string appName, string note)
        {
            if (template == null) { return ""; }
            string app = appName ?? "";
            string replacement = note ?? "";
            StringBuilder builder = new StringBuilder(template.Length + app.Length);
            int index = 0;
            while (index < template.Length)
            {
                if (index + 5 <= template.Length && string.CompareOrdinal(template, index, "{app}", 0, 5) == 0)
                {
                    builder.Append(app);
                    index += 5;
                    continue;
                }
                if (index + 6 <= template.Length && string.CompareOrdinal(template, index, "{nota}", 0, 6) == 0)
                {
                    builder.Append(replacement);
                    index += 6;
                    continue;
                }
                if (index + 6 <= template.Length && string.CompareOrdinal(template, index, "{note}", 0, 6) == 0)
                {
                    builder.Append(replacement);
                    index += 6;
                    continue;
                }
                builder.Append(template[index]);
                index++;
            }
            return builder.ToString();
        }

        public static string Text(string key, bool spanish)
        {
            string template = RawText(key, spanish);
            string brandName = Brand.Name ?? "OpenPath";
            return (template ?? "").Replace("{brand}", brandName);
        }

        private static string RawText(string key, bool spanish)
        {
            switch (key ?? "")
            {
                case "free": return spanish ? "Navegación libre: no hay apps bloqueadas" : "Free browsing: no apps are blocked";
                case "window-blocked": return spanish ? "Esta aplicación está bloqueada en clase. Si la necesitas para tu actividad, puedes solicitar el desbloqueo. Tu docente revisará la solicitud." : "This app is blocked during class. If you need it for your activity, you can request to unblock it. Your teacher will review the request.";
                case "window-cancel": return spanish ? "Cancelar" : "Cancel";
                case "window-request": return spanish ? "Solicitar desbloqueo" : "Request unblock";
                case "window-reason-label": return spanish ? "¿Por qué la necesitas? (opcional)" : "Why do you need it? (optional)";
                case "window-reason-example": return spanish ? "Por ejemplo: la necesito para la actividad de clase" : "For example: I need it for the class activity";
                case "window-sending": return spanish ? "Enviando solicitud..." : "Sending request...";
                case "window-pending": return spanish ? "Solicitud enviada. Tu docente aún no la ha revisado. Puedes cerrar esta ventana: recibirás un aviso cuando responda." : "Request sent. Your teacher has not reviewed it yet. You can close this window: you will get a notice when they answer.";
                case "window-close": return spanish ? "Cerrar" : "Close";
                case "window-approved-on-way": return spanish ? "Solicitud aprobada. El permiso está llegando a este equipo; puede tardar unos minutos." : "Request approved. The permission is on its way to this computer; it may take a few minutes.";
                case "window-approved": return spanish ? "Aplicación aprobada. Ya puedes abrirla." : "App approved. You can open it now.";
                case "window-rejected": return spanish ? "Tu docente ha rechazado la solicitud." : "Your teacher rejected the request.";
                case "window-request-again": return spanish ? "Volver a solicitar" : "Request again";
                case "window-rejection-reason": return spanish ? "Motivo: {nota}" : "Reason: {note}";
                case "window-unanswered": return spanish ? "Nadie ha revisado tu solicitud. Puedes volver a enviarla." : "Nobody has reviewed your request. You can send it again.";
                case "window-unsigned": return spanish ? "Esta aplicación no se puede solicitar porque Windows no puede identificar a su fabricante. Si la necesitas, habla con tu docente." : "This app cannot be requested because Windows cannot identify its publisher. If you need it, talk to your teacher.";
                case "window-never-approvable": return spanish ? "Esta aplicación no está permitida en clase y no se puede solicitar." : "This app is not allowed during class and cannot be requested.";
                case "window-already-allowed": return spanish ? "Esta aplicación ya está permitida, pero Windows la ha bloqueado. Suele pasar al abrirla desde Descargas, el Escritorio o una carpeta temporal. Prueba a abrirla desde el menú Inicio." : "This app is already allowed, but Windows blocked it. This often happens when it is opened from Downloads, the Desktop or a temporary folder. Try opening it from the Start menu.";
                case "submit-error-no-connection": return spanish ? "No hay conexión con el servidor. Comprueba la red y vuelve a intentarlo." : "There is no connection to the server. Check the network and try again.";
                case "submit-error-rate-limited": return spanish ? "Se han enviado muchas solicitudes desde este equipo. Espera un minuto y vuelve a intentarlo." : "Too many requests were sent from this computer. Wait a minute and try again.";
                case "submit-error-not-ready": return spanish ? "Este equipo no está preparado para enviar solicitudes. Avisa a tu docente." : "This computer is not ready to send requests. Tell your teacher.";
                case "submit-error-other": return spanish ? "No se pudo enviar la solicitud. Vuelve a intentarlo en un momento." : "The request could not be sent. Try again in a moment.";
                case "notice-title-blocked": return spanish ? "Aplicación bloqueada" : "App blocked";
                case "notice-title-approved": return spanish ? "Aplicación aprobada" : "App approved";
                case "notice-title-rejected": return spanish ? "Solicitud rechazada" : "Request rejected";
                case "notice-title-unanswered": return spanish ? "Solicitud sin respuesta" : "Request not answered";
                case "notice-title-sent": return spanish ? "Solicitud enviada" : "Request sent";
                case "notice-title-failed": return spanish ? "No se pudo enviar" : "Could not send";
                case "notice-blocked-requestable": return spanish ? "{app}. Pulsa este aviso para solicitar el desbloqueo, o hazlo desde el icono de {brand}, junto al reloj." : "{app}. Click this notice to request to unblock it, or use the {brand} icon next to the clock.";
                case "notice-blocked-not-requestable": return spanish ? "{app}. No se puede solicitar. Pulsa este aviso para saber por qué." : "{app}. It cannot be requested. Click this notice to see why.";
                case "notice-already-allowed": return spanish ? "{app} ya tiene permiso, pero quizá no desde esta carpeta. Pulsa este aviso para saber más." : "{app} is already allowed, but maybe not from this folder. Click this notice to learn more.";
                case "notice-approved-local": return spanish ? "Ya puedes usar {app} en este equipo." : "You can now use {app} on this computer.";
                case "notice-rejected-with-note": return spanish ? "{app}. Motivo: {nota}" : "{app}. Reason: {note}";
                case "notice-rejected-no-note": return spanish ? "{app}. Tu docente no ha indicado el motivo." : "{app}. Your teacher gave no reason.";
                case "notice-unanswered": return spanish ? "Nadie ha revisado tu solicitud de {app}. Pulsa este aviso para volver a enviarla." : "Nobody has reviewed your request for {app}. Click this notice to send it again.";
                case "notice-result": return "{app}";
                case "menu-recent-header": return spanish ? "Bloqueos recientes" : "Recent blocks";
                case "menu-requests-header": return spanish ? "Mis solicitudes" : "My requests";
                case "menu-recent-empty": return spanish ? "No hay bloqueos recientes" : "No recent blocks";
                case "menu-requests-empty": return spanish ? "No has enviado solicitudes" : "You have not sent any requests";
                case "menu-label-request": return spanish ? "solicitar desbloqueo" : "request unblock";
                case "menu-label-pending": return spanish ? "pendiente" : "pending";
                case "menu-label-approved-on-way": return spanish ? "aprobada (en camino)" : "approved (on its way)";
                case "menu-label-approved": return spanish ? "aprobada" : "approved";
                case "menu-label-rejected": return spanish ? "rechazada" : "rejected";
                case "menu-label-unanswered": return spanish ? "sin respuesta" : "not answered";
                case "menu-label-see-why": return spanish ? "ver motivo" : "see why";
                case "menu-label-cannot-request": return spanish ? "no se puede solicitar" : "cannot be requested";
                case "countdown-title": return spanish ? "Guarda tu trabajo" : "Save your work";
                case "countdown-header": return spanish ? "Estas aplicaciones no están permitidas en clase y se cerrarán solas:" : "These apps are not allowed during class and will close on their own:";
                case "countdown-request": return spanish ? "Solicitar desbloqueo" : "Request unblock";
                case "countdown-view-request": return spanish ? "Ver solicitud" : "View request";
                case "countdown-cannot-request": return spanish ? "No se puede solicitar" : "Cannot be requested";
                case "countdown-see-why": return spanish ? "Ver motivo" : "See why";
                case "encoding-probe": return "¿Necesitas información este año?";
                default: return key ?? "";
            }
        }

        public static NoticeText ComposeNotice(string kind, string appName, string note, bool spanish)
        {
            NoticeText output = new NoticeText();
            string normalizedKind = (kind ?? "").Trim().ToLowerInvariant();
            string name = TruncateWithEllipsis(SingleLine(appName ?? ""), 60);
            string normalizedNote = SingleLine(note ?? "");
            string titleKey = "";
            string textKey = "";
            bool rejected = false;
            switch (normalizedKind)
            {
                case "blocked-requestable":
                    titleKey = "notice-title-blocked";
                    textKey = "notice-blocked-requestable";
                    break;
                case "blocked-not-requestable":
                    titleKey = "notice-title-blocked";
                    textKey = "notice-blocked-not-requestable";
                    break;
                case "already-allowed":
                    titleKey = "notice-title-blocked";
                    textKey = "notice-already-allowed";
                    break;
                case "approved-local":
                    titleKey = "notice-title-approved";
                    textKey = "notice-approved-local";
                    break;
                case "rejected":
                    titleKey = "notice-title-rejected";
                    rejected = true;
                    break;
                case "unanswered":
                    titleKey = "notice-title-unanswered";
                    textKey = "notice-unanswered";
                    break;
                case "result-sent":
                    titleKey = "notice-title-sent";
                    textKey = "notice-result";
                    break;
                case "result-failed":
                    titleKey = "notice-title-failed";
                    textKey = "notice-result";
                    break;
                default:
                    return output;
            }
            if (rejected)
            {
                textKey = normalizedNote.Trim().Length == 0 ? "notice-rejected-no-note" : "notice-rejected-with-note";
                if (normalizedNote.Trim().Length == 0) { normalizedNote = ""; }
            }
            output.Title = Text(titleKey, spanish);
            string template = Text(textKey, spanish);
            string body = FormatTemplate(template, name, normalizedNote);
            output.Text = TruncateWithEllipsis(body, 255);
            return output;
        }

        public const int MaxRecentBlocks = 8;

        public static AppTarget CopyTarget(AppTarget source)
        {
            AppTarget copy = new AppTarget();
            if (source == null) { return copy; }
            copy.PublisherName = source.PublisherName ?? "";
            copy.ProductName = source.ProductName ?? "";
            copy.BinaryName = source.BinaryName ?? "";
            copy.DisplayName = source.DisplayName ?? "";
            return copy;
        }

        public static AppTarget TargetFromBlock(BlockInfo block)
        {
            AppTarget target = new AppTarget();
            if (block == null) { return target; }
            target.PublisherName = block.PublisherName ?? "";
            target.ProductName = block.ProductName ?? "";
            target.BinaryName = block.BinaryName ?? "";
            target.DisplayName = block.DisplayName ?? "";
            return target;
        }

        public static AppTarget TargetFromGrace(GraceEntry grace)
        {
            AppTarget target = new AppTarget();
            if (grace == null) { return target; }
            target.PublisherName = grace.PublisherName ?? "";
            target.ProductName = grace.ProductName ?? "";
            target.BinaryName = grace.ImageName ?? "";
            target.DisplayName = grace.DisplayName ?? "";
            return target;
        }

        public static AppTarget TargetFromRequest(PendingRequest request)
        {
            AppTarget target = new AppTarget();
            if (request == null) { return target; }
            target.PublisherName = request.PublisherName ?? "";
            target.ProductName = request.ProductName ?? "";
            target.BinaryName = request.SampleBinary ?? "";
            target.DisplayName = request.DisplayName ?? "";
            return target;
        }

        public static AppTarget TargetFromNotice(RequestNotice notice)
        {
            AppTarget target = new AppTarget();
            if (notice == null) { return target; }
            target.PublisherName = notice.PublisherName ?? "";
            target.ProductName = notice.ProductName ?? "";
            target.BinaryName = notice.BinaryName ?? "";
            target.DisplayName = notice.AppName ?? "";
            return target;
        }

        public static string GetTargetDisplayName(AppTarget app)
        {
            if (app == null) { return ""; }
            if (!string.IsNullOrWhiteSpace(app.DisplayName)) { return app.DisplayName; }
            if (!string.IsNullOrWhiteSpace(app.ProductName)) { return app.ProductName; }
            if (!string.IsNullOrWhiteSpace(app.BinaryName)) { return app.BinaryName; }
            return "";
        }

        public static string GetAppKey(AppTarget app)
        {
            if (app == null) { return GetAppIdentity("", "", "").Key; }
            return GetAppIdentity(app.PublisherName, app.ProductName, app.BinaryName).Key;
        }

        private static string GetApprovedAppKey(AppRef app)
        {
            if (app == null) { return ""; }
            return GetAppIdentity(app.PublisherName, app.ProductName, "").Key;
        }

        public static Dictionary<string, DateTime> UpdateApprovalMemory(
            Dictionary<string, DateTime> previousMemory,
            StudentAppState previousState,
            StudentAppState currentState,
            DateTime appControlWrittenAtUtc)
        {
            Dictionary<string, DateTime> result = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);
            if (currentState == null || currentState.ApprovedApplications == null) { return result; }
            List<string> currentKeys = new List<string>();
            for (int i = 0; i < currentState.ApprovedApplications.Count; i++)
            {
                string key = GetApprovedAppKey(currentState.ApprovedApplications[i]);
                if (!string.IsNullOrEmpty(key) && !currentKeys.Contains(key)) { currentKeys.Add(key); }
            }
            List<string> previousKeys = new List<string>();
            if (previousState != null && previousState.ApprovedApplications != null)
            {
                for (int i = 0; i < previousState.ApprovedApplications.Count; i++)
                {
                    string key = GetApprovedAppKey(previousState.ApprovedApplications[i]);
                    if (!string.IsNullOrEmpty(key) && !previousKeys.Contains(key)) { previousKeys.Add(key); }
                }
            }
            for (int i = 0; i < currentKeys.Count; i++)
            {
                string key = currentKeys[i];
                if (previousKeys.Contains(key))
                {
                    if (previousMemory != null && previousMemory.ContainsKey(key))
                    {
                        result[key] = previousMemory[key];
                    }
                }
                else if (appControlWrittenAtUtc != DateTime.MinValue)
                {
                    result[key] = appControlWrittenAtUtc;
                }
            }
            return result;
        }

        private static bool IsKeyInList(List<string> keys, string key)
        {
            if (keys == null) { return false; }
            for (int i = 0; i < keys.Count; i++)
            {
                if (string.Equals(keys[i] ?? "", key ?? "", StringComparison.OrdinalIgnoreCase)) { return true; }
            }
            return false;
        }

        public static BlockInfo FindBlock(List<BlockInfo> blocks, string key)
        {
            if (blocks == null) { return null; }
            for (int i = 0; i < blocks.Count; i++)
            {
                BlockInfo block = blocks[i];
                if (block == null) { continue; }
                if (string.Equals(GetAppKey(TargetFromBlock(block)), key ?? "", StringComparison.OrdinalIgnoreCase)) { return block; }
            }
            return null;
        }

        public static GraceEntry FindGrace(List<GraceEntry> graceEntries, string key)
        {
            if (graceEntries == null) { return null; }
            for (int i = 0; i < graceEntries.Count; i++)
            {
                GraceEntry grace = graceEntries[i];
                if (grace == null) { continue; }
                if (string.Equals(GetAppKey(TargetFromGrace(grace)), key ?? "", StringComparison.OrdinalIgnoreCase)) { return grace; }
            }
            return null;
        }

        public static PendingRequest FindRequest(List<PendingRequest> requests, string key)
        {
            if (requests == null) { return null; }
            for (int i = 0; i < requests.Count; i++)
            {
                PendingRequest request = requests[i];
                if (request == null) { continue; }
                if (string.Equals(GetAppKey(TargetFromRequest(request)), key ?? "", StringComparison.OrdinalIgnoreCase)) { return request; }
            }
            return null;
        }

        public static List<BlockInfo> AddRecentBlock(List<BlockInfo> existing, BlockInfo block)
        {
            List<BlockInfo> result = new List<BlockInfo>();
            if (block == null)
            {
                if (existing != null)
                {
                    for (int i = 0; i < existing.Count && result.Count < MaxRecentBlocks; i++)
                    {
                        if (existing[i] != null) { result.Add(existing[i]); }
                    }
                }
                return result;
            }
            result.Add(block);
            string key = GetAppKey(TargetFromBlock(block));
            if (existing != null)
            {
                for (int i = 0; i < existing.Count && result.Count < MaxRecentBlocks; i++)
                {
                    BlockInfo old = existing[i];
                    if (old == null) { continue; }
                    string oldKey = GetAppKey(TargetFromBlock(old));
                    if (string.Equals(oldKey, key, StringComparison.OrdinalIgnoreCase)) { continue; }
                    bool duplicate = false;
                    for (int j = 0; j < result.Count; j++)
                    {
                        if (string.Equals(GetAppKey(TargetFromBlock(result[j])), oldKey, StringComparison.OrdinalIgnoreCase))
                        {
                            duplicate = true;
                            break;
                        }
                    }
                    if (!duplicate) { result.Add(old); }
                }
            }
            return result;
        }

        public static string GetAppState(AppTarget app, AppStateContext context)
        {
            AppStateContext ctx = context ?? new AppStateContext();
            AppTarget target = app ?? new AppTarget();
            string key = GetAppKey(target);
            if (IsKeyInList(ctx.SendingKeys, key)) { return "sending"; }
            AppIdentity identity = GetAppIdentity(target.PublisherName, target.ProductName, target.BinaryName);
            if (!identity.Requestable) { return "unsigned"; }
            StudentAppState state = ctx.State;
            if (IsNeverApprovable(target.ProductName, state == null ? null : state.NeverApprovableKeys) ||
                IsKeyInList(ctx.ServerNeverApprovableKeys, key))
            {
                return "never-approvable";
            }
            bool localApproved = state != null && state.IsApproved(target.PublisherName, target.ProductName);
            if (localApproved)
            {
                BlockInfo lastBlock = FindBlock(ctx.RecentBlocks, key);
                bool pathDenied = lastBlock != null &&
                    string.Equals(lastBlock.Classification, "approved-but-path-denied", StringComparison.OrdinalIgnoreCase);
                bool inGrace = FindGrace(ctx.GraceEntries, key) != null;
                if (pathDenied) { return "already-allowed"; }
                if (inGrace)
                {
                    if (ctx.ApprovedAtUtc != null && ctx.ApprovedAtUtc.ContainsKey(key) &&
                        ctx.GraceWrittenAtUtc.HasValue &&
                        ctx.GraceWrittenAtUtc.Value != DateTime.MinValue &&
                        ctx.GraceWrittenAtUtc.Value < ctx.ApprovedAtUtc[key])
                    {
                        return "approved";
                    }
                    return "already-allowed";
                }
                return "approved";
            }
            PendingRequest request = FindRequest(ctx.Requests, key);
            if (request != null)
            {
                string status = NormalizeRequestStatus(request.Status);
                if (status == "approved") { return "approved-on-way"; }
                if (status == "rejected") { return "rejected"; }
                if (status == "unanswered") { return "unanswered"; }
                return "pending";
            }
            return "blocked";
        }

        public static string GetMenuLabel(string state, bool spanish)
        {
            string s = (state ?? "").Trim().ToLowerInvariant();
            switch (s)
            {
                case "sending":
                case "pending":
                    return Text("menu-label-pending", spanish);
                case "approved-on-way":
                    return Text("menu-label-approved-on-way", spanish);
                case "approved":
                    return Text("menu-label-approved", spanish);
                case "rejected":
                    return Text("menu-label-rejected", spanish);
                case "unanswered":
                    return Text("menu-label-unanswered", spanish);
                case "already-allowed":
                    return Text("menu-label-see-why", spanish);
                case "unsigned":
                case "never-approvable":
                    return Text("menu-label-cannot-request", spanish);
                default:
                    return Text("menu-label-request", spanish);
            }
        }

        private static string EscapeMenuText(string text)
        {
            return (text ?? "").Replace("&", "&&");
        }

        private static MenuLine NewMenuLine(string kind, string text, AppTarget app)
        {
            MenuLine line = new MenuLine();
            line.Kind = kind;
            line.Text = text ?? "";
            line.App = app;
            return line;
        }

        private static void AddMenuRequestLines(List<MenuLine> lines, AppStateContext context, bool spanish)
        {
            bool any = false;
            List<string> seen = new List<string>();
            if (context.Requests != null)
            {
                for (int i = 0; i < context.Requests.Count; i++)
                {
                    PendingRequest request = context.Requests[i];
                    if (request == null) { continue; }
                    AppTarget app = TargetFromRequest(request);
                    string key = GetAppKey(app);
                    if (IsKeyInList(seen, key)) { continue; }
                    seen.Add(key);
                    string state = GetAppState(app, context);
                    string name = EscapeMenuText(TruncateWithEllipsis(SingleLine(GetTargetDisplayName(app)), 60));
                    lines.Add(NewMenuLine("app", name + ": " + GetMenuLabel(state, spanish), app));
                    any = true;
                }
            }
            if (!any) { lines.Add(NewMenuLine("empty", Text("menu-requests-empty", spanish), null)); }
        }

        public static List<MenuLine> BuildMenu(AppStateContext context, bool freeNavigation, bool spanish)
        {
            AppStateContext ctx = context ?? new AppStateContext();
            List<MenuLine> lines = new List<MenuLine>();
            if (freeNavigation)
            {
                lines.Add(NewMenuLine("empty", Text("free", spanish), null));
                lines.Add(NewMenuLine("separator", "", null));
                lines.Add(NewMenuLine("header", Text("menu-requests-header", spanish), null));
                AddMenuRequestLines(lines, ctx, spanish);
                return lines;
            }
            lines.Add(NewMenuLine("header", Text("menu-recent-header", spanish), null));
            int recentCount = 0;
            List<string> seen = new List<string>();
            if (ctx.RecentBlocks != null)
            {
                for (int i = 0; i < ctx.RecentBlocks.Count && recentCount < MaxRecentBlocks; i++)
                {
                    BlockInfo block = ctx.RecentBlocks[i];
                    if (block == null) { continue; }
                    AppTarget app = TargetFromBlock(block);
                    string key = GetAppKey(app);
                    if (IsKeyInList(seen, key)) { continue; }
                    seen.Add(key);
                    string state = GetAppState(app, ctx);
                    string name = EscapeMenuText(TruncateWithEllipsis(SingleLine(GetTargetDisplayName(app)), 60));
                    lines.Add(NewMenuLine("app", name + ": " + GetMenuLabel(state, spanish), app));
                    recentCount++;
                }
            }
            if (recentCount == 0) { lines.Add(NewMenuLine("empty", Text("menu-recent-empty", spanish), null)); }
            lines.Add(NewMenuLine("separator", "", null));
            lines.Add(NewMenuLine("header", Text("menu-requests-header", spanish), null));
            AddMenuRequestLines(lines, ctx, spanish);
            return lines;
        }

        public static string DecideOpenRequest(bool isOpen, bool sameApp, bool formVisibleAndEditable, bool hasReason)
        {
            if (!isOpen) { return "switch"; }
            if (sameApp) { return "same"; }
            if (formVisibleAndEditable && hasReason) { return "keep"; }
            return "switch";
        }

        public static DoubleClickAction DecideDoubleClick(AppStateContext context, bool freeNavigation, bool spanish)
        {
            AppStateContext ctx = context ?? new AppStateContext();
            DoubleClickAction action = new DoubleClickAction();
            if (freeNavigation)
            {
                NoticeText notice = new NoticeText();
                notice.Title = Brand.Name;
                notice.Text = Text("free", spanish);
                action.Kind = "notice";
                action.Notice = notice;
                action.App = null;
                return action;
            }
            List<BlockInfo> blocks = ctx.RecentBlocks;
            if (blocks != null)
            {
                for (int i = 0; i < blocks.Count; i++)
                {
                    BlockInfo block = blocks[i];
                    if (block == null) { continue; }
                    AppTarget app = TargetFromBlock(block);
                    string state = GetAppState(app, ctx);
                    if (state == "blocked" || state == "unanswered")
                    {
                        action.Kind = "open";
                        action.App = app;
                        return action;
                    }
                }
                for (int i = 0; i < blocks.Count; i++)
                {
                    if (blocks[i] != null)
                    {
                        action.Kind = "open";
                        action.App = TargetFromBlock(blocks[i]);
                        return action;
                    }
                }
            }
            NoticeText none = new NoticeText();
            none.Title = Brand.Name;
            none.Text = Text("menu-recent-empty", spanish);
            action.Kind = "notice";
            action.Notice = none;
            action.App = null;
            return action;
        }

        public static CountdownButtonInfo GetCountdownButton(string state, bool requestable, bool spanish)
        {
            string s = (state ?? "").Trim().ToLowerInvariant();
            CountdownButtonInfo info = new CountdownButtonInfo();
            string key;
            if (s == "approved")
            {
                info.Kind = "none";
                info.HasButton = false;
                key = "notice-title-approved";
            }
            else if (s == "already-allowed")
            {
                info.Kind = "see-why";
                info.HasButton = true;
                key = "countdown-see-why";
            }
            else if (!requestable || s == "unsigned" || s == "never-approvable")
            {
                info.Kind = "none";
                info.HasButton = false;
                key = "countdown-cannot-request";
            }
            else if (s == "sending" || s == "pending" || s == "approved-on-way" || s == "rejected" || s == "unanswered")
            {
                info.Kind = "view-request";
                info.HasButton = true;
                key = "countdown-view-request";
            }
            else
            {
                info.Kind = "request";
                info.HasButton = true;
                key = "countdown-request";
            }
            info.TextKey = key;
            info.Text = Text(key, spanish);
            return info;
        }

        public static string FormatCountdown(TimeSpan span)
        {
            int totalSeconds = (int)Math.Ceiling(span.TotalSeconds);
            if (totalSeconds < 0) { totalSeconds = 0; }
            int minutes = totalSeconds / 60;
            int seconds = totalSeconds % 60;
            return minutes.ToString("00", CultureInfo.InvariantCulture) + ":" + seconds.ToString("00", CultureInfo.InvariantCulture);
        }

        public static string FormatCountdownWindowTitle(string countdown, bool spanish)
        {
            string title = Text("countdown-title", spanish);
            if (!string.IsNullOrEmpty(countdown))
            {
                return countdown + " - " + title + " - " + Brand.Name;
            }
            return title + " - " + Brand.Name;
        }

        public static CountdownLayout ComputeCountdownLayout(int headerHeight, int contentHeight, int usableHeight, int frameHeight)
        {
            if (headerHeight < 0) { headerHeight = 0; }
            if (contentHeight < 0) { contentHeight = 0; }
            if (frameHeight < 0) { frameHeight = 0; }
            int maxWindowHeight = (int)Math.Floor(usableHeight * 0.6);
            if (maxWindowHeight < 1) { maxWindowHeight = 1; }
            int desiredClientHeight = headerHeight + contentHeight;
            int desiredWindowHeight = desiredClientHeight + frameHeight;
            CountdownLayout layout = new CountdownLayout();
            if (desiredWindowHeight <= maxWindowHeight)
            {
                layout.WindowHeight = desiredWindowHeight;
                layout.ClientHeight = desiredClientHeight;
                layout.ScrollHeight = contentHeight;
                layout.Scrolls = false;
                return layout;
            }
            int availableClient = maxWindowHeight - frameHeight;
            int minimumClient = headerHeight + 1;
            int clientHeight = availableClient > minimumClient ? availableClient : minimumClient;
            if (clientHeight < 1) { clientHeight = 1; }
            int scrollHeight = clientHeight - headerHeight;
            if (scrollHeight < 1) { scrollHeight = 1; }
            layout.ClientHeight = clientHeight;
            layout.WindowHeight = clientHeight + frameHeight;
            layout.ScrollHeight = scrollHeight;
            layout.Scrolls = contentHeight > scrollHeight;
            return layout;
        }

        public static string GetBlockNoticeKind(string appState)
        {
            string state = (appState ?? "").Trim().ToLowerInvariant();
            if (state == "unsigned" || state == "never-approvable") { return "blocked-not-requestable"; }
            if (state == "already-allowed") { return "already-allowed"; }
            return "blocked-requestable";
        }

        public static bool ShouldRequestAgainAfterSubmitError(string appState)
        {
            return string.Equals((appState ?? "").Trim(), "rejected", StringComparison.OrdinalIgnoreCase);
        }

        public static TrayFileReadDecision DecideTrayFileRead(string fileKind, string result, int failuresBefore, bool hasPrevious)
        {
            string kind = (fileKind ?? "").Trim().ToLowerInvariant();
            string outcome = (result ?? "").Trim().ToLowerInvariant();
            TrayFileReadDecision decision = new TrayFileReadDecision();
            if (outcome == "ok")
            {
                decision.Action = "use";
                decision.Failures = 0;
                return decision;
            }
            int failures = failuresBefore < 0 ? 0 : failuresBefore;
            failures++;
            decision.Failures = failures;
            if (!hasPrevious)
            {
                decision.Action = "empty";
                return decision;
            }
            if (kind == "app-control" || kind == "appcontrol")
            {
                if (outcome == "absent")
                {
                    decision.Action = failures >= 2 ? "empty" : "keep";
                }
                else
                {
                    decision.Action = "keep";
                }
                return decision;
            }
            decision.Action = failures >= 2 ? "empty" : "keep";
            return decision;
        }

        public static bool InitialRestoreArmed(int remainingSeconds)
        {
            return remainingSeconds > 30;
        }

        public static RestoreDecision UpdateRestore(bool armed, int remainingSeconds, bool minimized)
        {
            RestoreDecision decision = new RestoreDecision();
            if (remainingSeconds <= 30)
            {
                if (armed)
                {
                    decision.Armed = false;
                    decision.Restore = minimized;
                }
                else
                {
                    decision.Armed = false;
                    decision.Restore = false;
                }
            }
            else
            {
                decision.Armed = true;
                decision.Restore = false;
            }
            return decision;
        }

        public static string GetSubmitErrorKey(string resultKind)
        {
            string kind = (resultKind ?? "").Trim().ToLowerInvariant();
            if (kind == "no-connection") { return "submit-error-no-connection"; }
            if (kind == "rate-limited") { return "submit-error-rate-limited"; }
            if (kind == "not-ready") { return "submit-error-not-ready"; }
            return "submit-error-other";
        }

        public static SubmitOutcome DecideSubmitOutcome(string resultKind, string windowRelation)
        {
            string kind = (resultKind ?? "").Trim().ToLowerInvariant();
            string relation = (windowRelation ?? "").Trim().ToLowerInvariant();
            bool same = relation == "same";
            SubmitOutcome outcome = new SubmitOutcome();
            if (kind == "pending")
            {
                outcome.UpdateWindow = same;
                if (!same) { outcome.NoticeKind = "result-sent"; }
            }
            else if (kind == "already-approved")
            {
                outcome.UpdateWindow = same;
            }
            else if (kind == "never-approvable")
            {
                outcome.UpdateWindow = same;
                outcome.RememberNeverApprovable = true;
                if (!same) { outcome.NoticeKind = "result-failed"; }
            }
            else
            {
                outcome.UpdateWindow = same;
                outcome.ShowFormError = same;
                if (!same) { outcome.NoticeKind = "result-failed"; }
            }
            return outcome;
        }

        public static string ChooseResubmitBinary(string requestBinary, string blockBinary, string productName)
        {
            if (!string.IsNullOrWhiteSpace(requestBinary)) { return requestBinary; }
            if (!string.IsNullOrWhiteSpace(blockBinary)) { return blockBinary; }
            return productName ?? "";
        }

        public static string ResolveTargetBinary(AppTarget app, List<PendingRequest> requests, List<BlockInfo> blocks)
        {
            if (app == null) { return ""; }
            string key = GetAppKey(app);
            PendingRequest request = FindRequest(requests, key);
            string requestBinary = request == null ? "" : request.SampleBinary;
            if (!string.IsNullOrWhiteSpace(requestBinary)) { return requestBinary; }
            if (!string.IsNullOrWhiteSpace(app.BinaryName)) { return app.BinaryName; }
            BlockInfo block = FindBlock(blocks, key);
            string blockBinary = block == null ? "" : block.BinaryName;
            return ChooseResubmitBinary("", blockBinary, app.ProductName);
        }

        public static string FormatWindowName(string name)
        {
            return TruncateWithEllipsis(SingleLine(name ?? ""), 120);
        }

        private static string NormalizeCrLf(string text)
        {
            if (string.IsNullOrEmpty(text)) { return ""; }
            string normalized = text.Replace("\r\n", "\n").Replace('\r', '\n');
            return normalized.Replace("\n", "\r\n");
        }

        public static RequestViewSpec BuildRequestView(string state, bool requestAgain, string note, string errorKey, bool spanish)
        {
            string s = (state ?? "").Trim().ToLowerInvariant();
            RequestViewSpec spec = new RequestViewSpec();
            spec.State = s;
            bool isForm = false;
            bool isSending = s == "sending";
            bool isRejected = s == "rejected" && !requestAgain;
            string bodyKey = "window-blocked";
            switch (s)
            {
                case "blocked":
                    isForm = true;
                    bodyKey = "window-blocked";
                    break;
                case "unanswered":
                    isForm = true;
                    bodyKey = "window-unanswered";
                    break;
                case "rejected":
                    if (requestAgain)
                    {
                        isForm = true;
                        bodyKey = "window-blocked";
                    }
                    else
                    {
                        bodyKey = "window-rejected";
                    }
                    break;
                case "pending":
                    bodyKey = "window-pending";
                    break;
                case "approved-on-way":
                    bodyKey = "window-approved-on-way";
                    break;
                case "approved":
                    bodyKey = "window-approved";
                    break;
                case "unsigned":
                    bodyKey = "window-unsigned";
                    break;
                case "never-approvable":
                    bodyKey = "window-never-approvable";
                    break;
                case "already-allowed":
                    bodyKey = "window-already-allowed";
                    break;
                case "sending":
                    bodyKey = "window-sending";
                    break;
                default:
                    isForm = true;
                    bodyKey = "window-blocked";
                    break;
            }
            bool isMessage = !isForm && !isSending && !isRejected;
            spec.BodyKey = bodyKey;
            spec.BodyText = Text(bodyKey, spanish);
            spec.ShowReason = isForm || isSending;
            spec.FieldsEnabled = isForm;
            spec.ShowCancelButton = isForm || isSending;
            spec.ShowRequestButton = isForm || isSending;
            spec.ButtonsEnabled = isForm;
            spec.ShowRequestAgainButton = isRejected;
            spec.ShowCloseButton = isRejected || isMessage;
            spec.ShowNote = isRejected && !string.IsNullOrWhiteSpace(note);
            spec.NoteText = spec.ShowNote
                ? NormalizeCrLf(FormatTemplate(Text("window-rejection-reason", spanish), "", note ?? ""))
                : "";
            bool showError = isForm && !string.IsNullOrWhiteSpace(errorKey);
            spec.ShowError = showError;
            spec.ErrorText = showError ? Text(errorKey, spanish) : "";
            spec.CancelKind = isForm ? "cancel" : (isSending ? "none" : "close");
            spec.FocusReason = isForm;
            spec.FocusClose = isRejected || isMessage;
            spec.FormVisibleEditable = isForm;
            return spec;
        }

        private static PendingRequest CloneRequest(PendingRequest source)
        {
            PendingRequest copy = new PendingRequest();
            if (source == null) { return copy; }
            copy.RequestId = source.RequestId ?? "";
            copy.PublisherName = source.PublisherName ?? "";
            copy.ProductName = source.ProductName ?? "";
            copy.DisplayName = source.DisplayName ?? "";
            copy.SampleBinary = source.SampleBinary ?? "";
            copy.ResolutionNote = source.ResolutionNote ?? "";
            copy.SubmittedAtUtc = source.SubmittedAtUtc;
            copy.StatusChangedAtUtc = source.StatusChangedAtUtc;
            copy.LastCheckedUtc = source.LastCheckedUtc;
            copy.Status = NormalizeRequestStatus(source.Status);
            return copy;
        }

        private static DateTime EffectiveStatusChangedAt(PendingRequest request)
        {
            if (request.StatusChangedAtUtc != DateTime.MinValue) { return request.StatusChangedAtUtc; }
            return request.SubmittedAtUtc;
        }

        private static RequestNotice CreateRequestNotice(
            string kind,
            string publisherName,
            string productName,
            string binaryName,
            string displayName,
            string note)
        {
            RequestNotice notice = new RequestNotice();
            notice.Kind = kind ?? "";
            notice.AppName = string.IsNullOrEmpty(displayName) ? (productName ?? "") : displayName;
            notice.PublisherName = publisherName ?? "";
            notice.ProductName = productName ?? "";
            notice.BinaryName = binaryName ?? "";
            notice.Note = note ?? "";
            return notice;
        }

        public static RequestBatchResult ApplyTick(List<PendingRequest> requests, StudentAppState state, DateTime now)
        {
            RequestBatchResult result = new RequestBatchResult();
            if (requests == null) { return result; }
            for (int i = 0; i < requests.Count; i++)
            {
                PendingRequest request = CloneRequest(requests[i]);
                string status = NormalizeRequestStatus(request.Status);
                if (state != null && state.IsApproved(request.PublisherName, request.ProductName))
                {
                    result.Notices.Add(CreateRequestNotice("approved-local", request.PublisherName, request.ProductName, request.SampleBinary, request.DisplayName, ""));
                    result.Changed = true;
                    continue;
                }
                DateTime changedAt = EffectiveStatusChangedAt(request);
                if (status == "approved" && (now - changedAt) >= TimeSpan.FromHours(1))
                {
                    result.Changed = true;
                    continue;
                }
                if ((status == "rejected" || status == "unanswered") && (now - changedAt) >= TimeSpan.FromHours(24))
                {
                    result.Changed = true;
                    continue;
                }
                result.Requests.Add(request);
            }
            return result;
        }

        public static RequestBatchResult ApplyPollResult(List<PendingRequest> requests, string requestId, RequestPollResult response, DateTime now)
        {
            RequestBatchResult result = new RequestBatchResult();
            if (requests != null)
            {
                for (int i = 0; i < requests.Count; i++)
                {
                    result.Requests.Add(CloneRequest(requests[i]));
                }
            }
            if (requests == null || response == null || string.IsNullOrEmpty(requestId)) { return result; }
            int index = -1;
            for (int i = 0; i < result.Requests.Count; i++)
            {
                if (string.Equals(result.Requests[i].RequestId, requestId, StringComparison.Ordinal) &&
                    string.Equals(result.Requests[i].Status, "pending", StringComparison.Ordinal))
                {
                    index = i;
                    break;
                }
            }
            if (index < 0) { return result; }
            PendingRequest request = result.Requests[index];
            string kind = (response.Kind ?? "").Trim().ToLowerInvariant();
            string noticeKind = "";
            string noticeNote = "";
            if (kind == "approved")
            {
                request.Status = "approved";
                request.StatusChangedAtUtc = now;
                request.ResolutionNote = response.ResolutionNote ?? "";
                result.Changed = true;
            }
            else if (kind == "rejected")
            {
                request.Status = "rejected";
                request.StatusChangedAtUtc = now;
                request.ResolutionNote = response.ResolutionNote ?? "";
                noticeKind = "rejected";
                noticeNote = request.ResolutionNote;
                result.Changed = true;
            }
            else if (kind == "pending")
            {
                if ((now - request.SubmittedAtUtc) >= TimeSpan.FromHours(24))
                {
                    request.Status = "unanswered";
                    request.StatusChangedAtUtc = now;
                    request.ResolutionNote = "";
                    noticeKind = "unanswered";
                    result.Changed = true;
                }
            }
            else if (kind == "not-found")
            {
                request.Status = "unanswered";
                request.StatusChangedAtUtc = now;
                request.ResolutionNote = "";
                noticeKind = "unanswered";
                result.Changed = true;
            }
            else
            {
                if ((now - request.SubmittedAtUtc) >= TimeSpan.FromDays(7))
                {
                    result.Requests.RemoveAt(index);
                    result.Changed = true;
                }
            }
            if (noticeKind.Length > 0)
            {
                result.Notices.Add(CreateRequestNotice(noticeKind, request.PublisherName, request.ProductName, request.SampleBinary, request.DisplayName, noticeNote));
            }
            return result;
        }

        private static bool IsDue(DateTime lastCheckedUtc, double thresholdSeconds, DateTime now)
        {
            if (lastCheckedUtc == DateTime.MinValue) { return true; }
            if (lastCheckedUtc > now) { return true; }
            return (now - lastCheckedUtc).TotalSeconds >= thresholdSeconds;
        }

        private static bool IsPollDue(PendingRequest request, string visibleKey, DateTime now)
        {
            if (request == null) { return false; }
            if (!string.Equals(NormalizeRequestStatus(request.Status), "pending", StringComparison.Ordinal)) { return false; }
            if (string.IsNullOrEmpty(request.RequestId)) { return false; }
            string key = GetAppIdentity(request.PublisherName, request.ProductName, request.SampleBinary).Key;
            bool visible = !string.IsNullOrEmpty(visibleKey) && string.Equals(key, visibleKey, StringComparison.OrdinalIgnoreCase);
            return IsDue(request.LastCheckedUtc, visible ? 10 : 60, now);
        }

        public static PendingRequest SelectNextPoll(List<PendingRequest> requests, string visibleKey, DateTime now)
        {
            if (requests == null || requests.Count == 0) { return null; }
            PendingRequest bestVisible = null;
            PendingRequest bestOther = null;
            for (int i = 0; i < requests.Count; i++)
            {
                PendingRequest request = requests[i];
                if (request == null) { continue; }
                if (!string.Equals(NormalizeRequestStatus(request.Status), "pending", StringComparison.Ordinal)) { continue; }
                if (string.IsNullOrEmpty(request.RequestId)) { continue; }
                string key = GetAppIdentity(request.PublisherName, request.ProductName, request.SampleBinary).Key;
                bool visible = !string.IsNullOrEmpty(visibleKey) && string.Equals(key, visibleKey, StringComparison.OrdinalIgnoreCase);
                if (!IsDue(request.LastCheckedUtc, visible ? 10 : 60, now)) { continue; }
                if (visible)
                {
                    if (bestVisible == null || request.LastCheckedUtc < bestVisible.LastCheckedUtc) { bestVisible = request; }
                }
                else
                {
                    if (bestOther == null || request.LastCheckedUtc < bestOther.LastCheckedUtc) { bestOther = request; }
                }
            }
            if (bestVisible != null) { return bestVisible; }
            return bestOther;
        }

        public static RequestBatchResult ApplyNetworkFailure(List<PendingRequest> requests, string visibleKey, DateTime now, string currentRequestId)
        {
            RequestBatchResult result = new RequestBatchResult();
            if (requests == null) { return result; }
            for (int i = 0; i < requests.Count; i++)
            {
                PendingRequest request = CloneRequest(requests[i]);
                if (!string.Equals(request.Status, "pending", StringComparison.Ordinal))
                {
                    result.Requests.Add(request);
                    continue;
                }
                if ((now - request.SubmittedAtUtc) >= TimeSpan.FromDays(7))
                {
                    result.Changed = true;
                    continue;
                }
                bool due = !string.IsNullOrEmpty(currentRequestId) &&
                    string.Equals(request.RequestId, currentRequestId, StringComparison.Ordinal);
                if (!due) { due = IsPollDue(request, visibleKey, now); }
                if (due)
                {
                    if (request.LastCheckedUtc != now)
                    {
                        request.LastCheckedUtc = now;
                        result.Changed = true;
                    }
                }
                result.Requests.Add(request);
            }
            return result;
        }

        private static void ReplaceByIdentity(List<PendingRequest> requests, PendingRequest incoming)
        {
            string incomingKey = GetAppIdentity(incoming.PublisherName, incoming.ProductName, incoming.SampleBinary).Key;
            bool replaced = false;
            for (int i = 0; i < requests.Count; )
            {
                string existingKey = GetAppIdentity(requests[i].PublisherName, requests[i].ProductName, requests[i].SampleBinary).Key;
                if (string.Equals(existingKey, incomingKey, StringComparison.Ordinal))
                {
                    if (!replaced)
                    {
                        requests[i] = incoming;
                        replaced = true;
                        i++;
                    }
                    else
                    {
                        requests.RemoveAt(i);
                    }
                }
                else
                {
                    i++;
                }
            }
            if (!replaced) { requests.Add(incoming); }
        }

        public static RequestBatchResult ApplySubmitResult(
            List<PendingRequest> requests,
            string publisherName,
            string productName,
            string displayName,
            string sampleBinary,
            SubmitResult submit,
            DateTime now)
        {
            RequestBatchResult result = new RequestBatchResult();
            if (requests != null)
            {
                for (int i = 0; i < requests.Count; i++)
                {
                    result.Requests.Add(CloneRequest(requests[i]));
                }
            }
            if (submit == null) { return result; }
            string kind = (submit.Kind ?? "").Trim().ToLowerInvariant();
            string noticeKind = "";
            string effectiveDisplayName = string.IsNullOrEmpty(displayName) ? (productName ?? "") : displayName;
            if (kind == "pending")
            {
                if (string.IsNullOrEmpty(submit.RequestId))
                {
                    noticeKind = "result-failed";
                }
                else
                {
                    PendingRequest incoming = new PendingRequest();
                    incoming.RequestId = submit.RequestId;
                    incoming.PublisherName = publisherName ?? "";
                    incoming.ProductName = productName ?? "";
                    incoming.DisplayName = effectiveDisplayName;
                    incoming.SampleBinary = sampleBinary ?? "";
                    incoming.ResolutionNote = "";
                    incoming.SubmittedAtUtc = now;
                    incoming.StatusChangedAtUtc = now;
                    incoming.LastCheckedUtc = now;
                    incoming.Status = "pending";
                    ReplaceByIdentity(result.Requests, incoming);
                    result.Changed = true;
                    noticeKind = "result-sent";
                }
            }
            else if (kind == "already-approved")
            {
                PendingRequest incoming = new PendingRequest();
                incoming.RequestId = "";
                incoming.PublisherName = publisherName ?? "";
                incoming.ProductName = productName ?? "";
                incoming.DisplayName = effectiveDisplayName;
                incoming.SampleBinary = sampleBinary ?? "";
                incoming.ResolutionNote = "";
                incoming.SubmittedAtUtc = now;
                incoming.StatusChangedAtUtc = now;
                incoming.LastCheckedUtc = now;
                incoming.Status = "approved";
                ReplaceByIdentity(result.Requests, incoming);
                result.Changed = true;
            }
            else if (kind == "no-connection" || kind == "rate-limited" || kind == "not-ready" || kind == "other")
            {
                noticeKind = "result-failed";
            }
            if (noticeKind.Length > 0)
            {
                result.Notices.Add(CreateRequestNotice(noticeKind, publisherName, productName, sampleBinary, effectiveDisplayName, ""));
            }
            return result;
        }

        private static JsonObject TryParseJsonObject(string text)
        {
            if (string.IsNullOrEmpty(text)) { return null; }
            try
            {
                return Json.Parse(text) as JsonObject;
            }
            catch
            {
                return null;
            }
        }

        public static SubmitResult InterpretSubmitResponse(int statusCode, string bodyText)
        {
            SubmitResult result = new SubmitResult();
            if (statusCode == 0)
            {
                result.Kind = "no-connection";
                return result;
            }
            if (statusCode == 429)
            {
                result.Kind = "rate-limited";
                return result;
            }
            JsonObject obj = TryParseJsonObject(bodyText);
            string bodyCode = obj == null ? "" : obj.GetString("code", "");
            bool neverApprovable = string.Equals(bodyCode, "APP_NEVER_APPROVABLE", StringComparison.OrdinalIgnoreCase);
            if (statusCode >= 200 && statusCode <= 299)
            {
                if (neverApprovable)
                {
                    result.Kind = "never-approvable";
                    return result;
                }
                if (obj == null || !obj.GetBool("success", false))
                {
                    result.Kind = "other";
                    return result;
                }
                string status = obj.GetString("status", "");
                if (string.Equals(status, "pending", StringComparison.OrdinalIgnoreCase))
                {
                    string id = obj.GetString("requestId", "");
                    if (!string.IsNullOrEmpty(id))
                    {
                        result.Kind = "pending";
                        result.RequestId = id;
                    }
                    else
                    {
                        result.Kind = "other";
                    }
                    return result;
                }
                if (string.Equals(status, "already_approved", StringComparison.OrdinalIgnoreCase))
                {
                    result.Kind = "already-approved";
                    result.RequestId = "";
                    return result;
                }
                result.Kind = "other";
                return result;
            }
            if (neverApprovable)
            {
                result.Kind = "never-approvable";
                return result;
            }
            if (statusCode == 401 || statusCode == 403 || statusCode == 404)
            {
                result.Kind = "not-ready";
                return result;
            }
            result.Kind = "other";
            return result;
        }

        public static RequestPollResult InterpretStatusResponse(int statusCode, string bodyText)
        {
            RequestPollResult result = new RequestPollResult();
            if (statusCode == 0)
            {
                result.Kind = "network-failure";
                return result;
            }
            if (statusCode == 404)
            {
                result.Kind = "not-found";
                return result;
            }
            if (statusCode < 200 || statusCode > 299)
            {
                result.Kind = "http-failure";
                return result;
            }
            JsonObject obj = TryParseJsonObject(bodyText);
            if (obj == null || !obj.GetBool("success", false))
            {
                result.Kind = "http-failure";
                return result;
            }
            string status = obj.GetString("status", "");
            if (string.Equals(status, "pending", StringComparison.OrdinalIgnoreCase))
            {
                result.Kind = "pending";
                result.ResolutionNote = obj.GetString("resolutionNote", "");
                return result;
            }
            if (string.Equals(status, "approved", StringComparison.OrdinalIgnoreCase))
            {
                result.Kind = "approved";
                result.ResolutionNote = obj.GetString("resolutionNote", "");
                return result;
            }
            if (string.Equals(status, "rejected", StringComparison.OrdinalIgnoreCase))
            {
                result.Kind = "rejected";
                result.ResolutionNote = obj.GetString("resolutionNote", "");
                return result;
            }
            result.Kind = "http-failure";
            return result;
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
            string effectiveBinary = string.IsNullOrWhiteSpace(sampleBinary) ? (productName ?? "") : sampleBinary;
            body.Add("publisherName", publisherName ?? "");
            body.Add("productName", productName ?? "");
            body.Add("displayName", TruncatePlain(displayName ?? "", 255));
            body.Add("sampleBinary", TruncatePlain(effectiveBinary, 255));
            if (!string.IsNullOrWhiteSpace(reason)) { body.Add("reason", TruncatePlain(reason, 200)); }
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
        public static bool Run(string fixturePath)
        {
            string originalBrand = Brand.Name;
            if (!Brand.MatchesAssemblyTitle())
            {
                Console.Error.WriteLine("brand self-test: Brand.Name does not match the assembly title");
                return false;
            }
            Brand.Name = "OpenPath";
            try
            {
                if (!LogicSelfTest.RunCore(fixturePath)) { return false; }
                JsonObject root;
                try
                {
                    root = Json.Parse(Utf8Files.ReadAllText(fixturePath)) as JsonObject;
                }
                catch
                {
                    Console.Error.WriteLine("tray self-test fixture could not be read again");
                    return false;
                }
                JsonObject ui = root == null ? null : root.GetObject("uiSelfTest");
                if (ui == null)
                {
                    Console.Error.WriteLine("missing fixture group: uiSelfTest");
                    return false;
                }
                int usableHeight = 720;
                object heightValue = ui.Get("workingAreaHeight");
                if (heightValue != null)
                {
                    try { usableHeight = Convert.ToInt32(heightValue, CultureInfo.InvariantCulture); }
                    catch { usableHeight = 720; }
                }
                List<object> languages = ui.GetArray("languages");
                if (languages == null || languages.Count == 0)
                {
                    Console.Error.WriteLine("missing fixture group: uiSelfTest.languages");
                    return false;
                }
                for (int i = 0; i < languages.Count; i++)
                {
                    string language = Convert.ToString(languages[i], CultureInfo.InvariantCulture) ?? "";
                    bool spanish = language.StartsWith("es", StringComparison.OrdinalIgnoreCase);
                    if (!UiSelfTest.Run(spanish, usableHeight, ui)) { return false; }
                }
                return true;
            }
            finally
            {
                Brand.Name = originalBrand;
            }
        }
    }

    internal static class LogicSelfTest
    {
        private static string GetFirstString(JsonObject obj, string[] names, string fallback)
        {
            for (int i = 0; i < names.Length; i++)
            {
                if (obj.ContainsKey(names[i])) { return obj.GetString(names[i], fallback); }
            }
            return fallback;
        }

        private static string CaseName(JsonObject entry, string fallback)
        {
            if (entry != null && entry.ContainsKey("name"))
            {
                string name = entry.GetString("name", "");
                if (!string.IsNullOrEmpty(name)) { return name; }
            }
            return fallback ?? "";
        }

        private static bool Fail(string caseName, string detail)
        {
            Console.Error.WriteLine(caseName + ": " + detail);
            return false;
        }

        private static int GetInt(JsonObject obj, string key, int fallback)
        {
            object value = obj.Get(key);
            if (value == null) { return fallback; }
            try { return Convert.ToInt32(value, CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }

        private static DateTime ParseDate(string value)
        {
            DateTime parsed;
            if (DateTime.TryParse(value ?? "", CultureInfo.InvariantCulture,
                DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out parsed))
            {
                return parsed.ToUniversalTime();
            }
            return DateTime.MinValue;
        }

        private static DateTime GetDate(JsonObject obj, string key, DateTime fallback)
        {
            if (obj == null || !obj.ContainsKey(key)) { return fallback; }
            object value = obj.Get(key);
            if (value == null) { return fallback; }
            string text = Convert.ToString(value, CultureInfo.InvariantCulture);
            if (string.IsNullOrEmpty(text)) { return fallback; }
            return ParseDate(text);
        }

        private static PendingRequest ReadRequest(JsonObject obj)
        {
            PendingRequest request = new PendingRequest();
            if (obj == null) { return request; }
            request.RequestId = obj.GetString("requestId", "");
            request.PublisherName = obj.GetString("publisherName", "");
            request.ProductName = obj.GetString("productName", "");
            request.DisplayName = obj.GetString("displayName", "");
            request.SampleBinary = obj.GetString("sampleBinary", "");
            request.ResolutionNote = obj.GetString("resolutionNote", "");
            request.Status = TrayLogic.NormalizeRequestStatus(obj.GetString("status", "pending"));
            request.SubmittedAtUtc = GetDate(obj, "submittedAtUtc", DateTime.MinValue);
            request.StatusChangedAtUtc = obj.ContainsKey("statusChangedAtUtc")
                ? GetDate(obj, "statusChangedAtUtc", request.SubmittedAtUtc)
                : request.SubmittedAtUtc;
            request.LastCheckedUtc = GetDate(obj, "lastCheckedUtc", DateTime.MinValue);
            return request;
        }

        private static List<PendingRequest> ReadRequests(JsonObject parent, string key)
        {
            List<PendingRequest> requests = new List<PendingRequest>();
            if (parent == null) { return requests; }
            List<object> items = parent.GetArray(key);
            if (items == null) { return requests; }
            for (int i = 0; i < items.Count; i++)
            {
                JsonObject entry = items[i] as JsonObject;
                if (entry != null) { requests.Add(ReadRequest(entry)); }
            }
            return requests;
        }

        private static List<object> RequireGroup(JsonObject root, string name)
        {
            List<object> items = root.GetArray(name);
            if (items == null || items.Count == 0)
            {
                Console.Error.WriteLine("missing or empty fixture group: " + name);
                return null;
            }
            return items;
        }

        private static string GetRequestString(PendingRequest request, string field)
        {
            switch (field)
            {
                case "requestId": return request.RequestId ?? "";
                case "publisherName": return request.PublisherName ?? "";
                case "productName": return request.ProductName ?? "";
                case "displayName": return request.DisplayName ?? "";
                case "sampleBinary": return request.SampleBinary ?? "";
                case "resolutionNote": return request.ResolutionNote ?? "";
                case "status": return request.Status ?? "";
                default: return "";
            }
        }

        private static DateTime GetRequestDate(PendingRequest request, string field)
        {
            switch (field)
            {
                case "submittedAtUtc": return request.SubmittedAtUtc;
                case "statusChangedAtUtc": return request.StatusChangedAtUtc;
                case "lastCheckedUtc": return request.LastCheckedUtc;
                default: return DateTime.MinValue;
            }
        }

        private static bool CheckRequests(List<object> expectedItems, List<PendingRequest> actual, string caseName)
        {
            if (expectedItems == null) { expectedItems = new List<object>(); }
            if (actual == null) { actual = new List<PendingRequest>(); }
            if (expectedItems.Count != actual.Count)
            {
                return Fail(caseName, "expected " + expectedItems.Count + " requests, got " + actual.Count);
            }
            for (int i = 0; i < expectedItems.Count; i++)
            {
                JsonObject expected = expectedItems[i] as JsonObject;
                if (expected == null) { return Fail(caseName, "expected request " + i + " is not an object"); }
                PendingRequest request = actual[i];
                string[] stringFields = new string[] { "requestId", "publisherName", "productName", "displayName", "sampleBinary", "resolutionNote", "status" };
                for (int f = 0; f < stringFields.Length; f++)
                {
                    string field = stringFields[f];
                    if (!expected.ContainsKey(field)) { continue; }
                    string expectedValue = expected.GetString(field, "");
                    string actualValue = GetRequestString(request, field);
                    if (!string.Equals(expectedValue, actualValue, StringComparison.Ordinal))
                    {
                        return Fail(caseName, "request " + i + " " + field + " expected '" + expectedValue + "' got '" + actualValue + "'");
                    }
                }
                string[] dateFields = new string[] { "submittedAtUtc", "statusChangedAtUtc", "lastCheckedUtc" };
                for (int f = 0; f < dateFields.Length; f++)
                {
                    string field = dateFields[f];
                    if (!expected.ContainsKey(field)) { continue; }
                    DateTime expectedDate = ParseDate(expected.GetString(field, ""));
                    DateTime actualDate = GetRequestDate(request, field);
                    if (expectedDate != actualDate)
                    {
                        return Fail(caseName, "request " + i + " " + field + " expected " + expectedDate.ToString("o", CultureInfo.InvariantCulture) + " got " + actualDate.ToString("o", CultureInfo.InvariantCulture));
                    }
                }
            }
            return true;
        }

        private static bool CheckBatchResult(JsonObject entry, string caseName, RequestBatchResult batch)
        {
            if (entry.ContainsKey("expectedRequests"))
            {
                List<object> expected = entry.GetArray("expectedRequests");
                if (expected == null) { expected = new List<object>(); }
                if (!CheckRequests(expected, batch.Requests, caseName)) { return false; }
            }
            if (entry.ContainsKey("expectedNotices"))
            {
                List<object> expectedKinds = entry.GetArray("expectedNotices");
                if (expectedKinds == null) { expectedKinds = new List<object>(); }
                if (expectedKinds.Count != batch.Notices.Count)
                {
                    return Fail(caseName, "expected " + expectedKinds.Count + " notices, got " + batch.Notices.Count);
                }
                List<object> expectedNotes = entry.GetArray("expectedNoticeNotes");
                List<object> expectedNames = entry.GetArray("expectedNoticeAppNames");
                for (int i = 0; i < expectedKinds.Count; i++)
                {
                    string kind = Convert.ToString(expectedKinds[i], CultureInfo.InvariantCulture) ?? "";
                    RequestNotice notice = batch.Notices[i];
                    if (!string.Equals(kind, notice.Kind, StringComparison.Ordinal))
                    {
                        return Fail(caseName, "notice " + i + " kind expected '" + kind + "' got '" + notice.Kind + "'");
                    }
                    if (expectedNotes != null && i < expectedNotes.Count)
                    {
                        string expectedNote = Convert.ToString(expectedNotes[i], CultureInfo.InvariantCulture) ?? "";
                        if (!string.Equals(expectedNote, notice.Note, StringComparison.Ordinal))
                        {
                            return Fail(caseName, "notice " + i + " note expected '" + expectedNote + "' got '" + notice.Note + "'");
                        }
                    }
                    if (expectedNames != null && i < expectedNames.Count)
                    {
                        string expectedName = Convert.ToString(expectedNames[i], CultureInfo.InvariantCulture) ?? "";
                        if (!string.Equals(expectedName, notice.AppName, StringComparison.Ordinal))
                        {
                            return Fail(caseName, "notice " + i + " app expected '" + expectedName + "' got '" + notice.AppName + "'");
                        }
                    }
                }
            }
            if (entry.ContainsKey("expectedChanged"))
            {
                bool expectedChanged = entry.GetBool("expectedChanged", false);
                if (batch.Changed != expectedChanged)
                {
                    return Fail(caseName, "changed expected " + expectedChanged + " got " + batch.Changed);
                }
            }
            return true;
        }

        private static bool TestNormalization(JsonObject root)
        {
            List<object> normalization = root.GetArray("normalizationVectors");
            if (normalization == null) { return true; }
            foreach (object item in normalization)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("normalization", "entry is not an object"); }
                string input = GetFirstString(entry, new string[] { "input", "Input" }, "");
                string expected = GetFirstString(entry, new string[] { "key", "Key" }, "");
                string caseName = CaseName(entry, input);
                if (!string.Equals(TrayLogic.NormalizeKey(input), expected, StringComparison.Ordinal))
                {
                    return Fail(caseName, "normalization mismatch: " + input);
                }
            }
            return true;
        }

        private static bool TestFqbn(JsonObject root)
        {
            List<object> fqbnEntries = root.GetArray("fqbn");
            if (fqbnEntries == null) { fqbnEntries = root.GetArray("fqbnVectors"); }
            if (fqbnEntries == null) { return true; }
            foreach (object item in fqbnEntries)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("fqbn", "entry is not an object"); }
                string fqbn = GetFirstString(entry, new string[] { "fqbn", "Fqbn", "input" }, "");
                string caseName = CaseName(entry, fqbn);
                AppInfo info = TrayLogic.ParseFqbn(fqbn);
                if (entry.ContainsKey("publisherName") && !string.Equals(info.PublisherName, entry.GetString("publisherName", ""), StringComparison.Ordinal))
                {
                    return Fail(caseName, "publisherName mismatch");
                }
                if (entry.ContainsKey("productName") && !string.Equals(info.ProductName, entry.GetString("productName", ""), StringComparison.Ordinal))
                {
                    return Fail(caseName, "productName mismatch");
                }
                if (entry.ContainsKey("binaryName") && !string.Equals(info.BinaryName, entry.GetString("binaryName", ""), StringComparison.Ordinal))
                {
                    return Fail(caseName, "binaryName mismatch");
                }
                if (entry.ContainsKey("version") && !string.Equals(info.Version, entry.GetString("version", ""), StringComparison.Ordinal))
                {
                    return Fail(caseName, "version mismatch");
                }
                if (entry.ContainsKey("unsigned") && info.Unsigned != entry.GetBool("unsigned", false))
                {
                    return Fail(caseName, "unsigned mismatch");
                }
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
                    if (!string.Equals(observed, expectedClassification, StringComparison.Ordinal))
                    {
                        return Fail(caseName, "classification mismatch: expected " + expectedClassification + " got " + observed);
                    }
                }
            }
            return true;
        }

        private static bool TestClassifications(JsonObject root)
        {
            List<object> classifications = root.GetArray("classifications");
            if (classifications == null) { return true; }
            foreach (object item in classifications)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("classifications", "entry is not an object"); }
                string caseName = CaseName(entry, "classification");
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
                    return Fail(caseName, "expected " + expected + " got " + observed);
                }
            }
            return true;
        }

        private static bool TestPathExpansion(JsonObject root)
        {
            List<object> pathExpansions = root.GetArray("pathExpansion");
            if (pathExpansions == null) { return true; }
            foreach (object item in pathExpansions)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("pathExpansion", "entry is not an object"); }
                string input = GetFirstString(entry, new string[] { "input", "path" }, "");
                string expected = GetFirstString(entry, new string[] { "expected", "output" }, "");
                string observed = TrayLogic.ExpandPath(input);
                if (!string.Equals(observed, expected, StringComparison.Ordinal))
                {
                    return Fail(CaseName(entry, input), "path expansion mismatch: " + observed);
                }
            }
            return true;
        }

        private static bool TestRequestBody(JsonObject root)
        {
            JsonObject requestBody = root.GetObject("requestBody");
            if (requestBody == null) { return true; }
            string publisherName = requestBody.GetString("publisherName", "O=EXAMPLE");
            string productName = requestBody.GetString("productName", "EXAMPLE");
            string displayName = requestBody.GetString("displayName", productName);
            string sampleBinary = requestBody.GetString("sampleBinary", "example.exe");
            string reason = requestBody.GetString("reason", "");
            string clientVersion = requestBody.GetString("clientVersion", "test");
            string serialized = TrayLogic.BuildRequestBodyJson(publisherName, productName, displayName, sampleBinary, reason, clientVersion);
            JsonObject parsedBody = Json.Parse(serialized) as JsonObject;
            if (parsedBody == null) { return Fail("requestBody", "serialized body is not an object"); }
            List<string> allowed = new List<string>(TrayLogic.AllowedRequestKeys);
            List<object> allowedFixture = requestBody.GetArray("allowedKeys");
            if (allowedFixture != null)
            {
                allowed = new List<string>();
                foreach (object allowedItem in allowedFixture) { allowed.Add(Convert.ToString(allowedItem, CultureInfo.InvariantCulture)); }
            }
            foreach (string required in new string[] { "publisherName", "productName", "displayName", "sampleBinary" })
            {
                if (!parsedBody.ContainsKey(required)) { return Fail("requestBody", "missing " + required); }
            }
            for (int i = 0; i < parsedBody.Count; i++)
            {
                string key = parsedBody.KeyAt(i);
                if (!allowed.Contains(key)) { return Fail("requestBody", "unexpected key " + key); }
                if (string.Equals(key, "imagePath", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(key, "filePath", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(key, "userSid", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(key, "processId", StringComparison.OrdinalIgnoreCase))
                {
                    return Fail("requestBody", "forbidden key " + key);
                }
            }
            if (serialized.IndexOf("\\Users\\", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return Fail("requestBody", "serialized body contains a user path");
            }
            return true;
        }

        private static bool TestIdentities(JsonObject root)
        {
            List<object> items = RequireGroup(root, "identities");
            if (items == null) { return false; }
            List<string> names = new List<string>();
            List<string> keys = new List<string>();
            List<bool> requestables = new List<bool>();
            List<JsonObject> entries = new List<JsonObject>();
            for (int i = 0; i < items.Count; i++)
            {
                JsonObject entry = items[i] as JsonObject;
                if (entry == null) { return Fail("identities", "case " + i + " is not an object"); }
                string name = CaseName(entry, "identity#" + i);
                if (!entry.ContainsKey("name")) { return Fail(name, "missing name"); }
                AppIdentity identity = TrayLogic.GetAppIdentity(
                    entry.GetString("publisherName", ""),
                    entry.GetString("productName", ""),
                    entry.GetString("binaryName", ""));
                bool expectedRequestable = entry.GetBool("expectedRequestable", false);
                if (identity.Requestable != expectedRequestable)
                {
                    return Fail(name, "requestable expected " + expectedRequestable + " got " + identity.Requestable);
                }
                if (string.IsNullOrEmpty(identity.Key)) { return Fail(name, "empty identity key"); }
                names.Add(name);
                keys.Add(identity.Key);
                requestables.Add(identity.Requestable);
                entries.Add(entry);
            }
            for (int i = 0; i < entries.Count; i++)
            {
                JsonObject entry = entries[i];
                string name = names[i];
                if (entry.ContainsKey("sameKeyAs"))
                {
                    string reference = entry.GetString("sameKeyAs", "");
                    int index = names.IndexOf(reference);
                    if (index < 0) { return Fail(name, "unknown sameKeyAs " + reference); }
                    if (!string.Equals(keys[i], keys[index], StringComparison.Ordinal))
                    {
                        return Fail(name, "key differs from " + reference);
                    }
                }
                if (entry.ContainsKey("differentKeyFrom"))
                {
                    string reference = entry.GetString("differentKeyFrom", "");
                    int index = names.IndexOf(reference);
                    if (index < 0) { return Fail(name, "unknown differentKeyFrom " + reference); }
                    if (string.Equals(keys[i], keys[index], StringComparison.Ordinal))
                    {
                        return Fail(name, "key matches " + reference);
                    }
                }
            }
            for (int i = 0; i < keys.Count; i++)
            {
                if (!requestables[i]) { continue; }
                for (int j = 0; j < keys.Count; j++)
                {
                    if (requestables[j]) { continue; }
                    if (string.Equals(keys[i], keys[j], StringComparison.Ordinal))
                    {
                        return Fail(names[i], "key collides with non-requestable " + names[j]);
                    }
                }
            }
            return true;
        }

        private static bool TestBinaryChoices(JsonObject root)
        {
            List<object> items = RequireGroup(root, "binaryChoices");
            if (items == null) { return false; }
            List<string> names = new List<string>();
            List<string> keys = new List<string>();
            List<JsonObject> entries = new List<JsonObject>();
            for (int i = 0; i < items.Count; i++)
            {
                JsonObject entry = items[i] as JsonObject;
                if (entry == null) { return Fail("binaryChoices", "case " + i + " is not an object"); }
                string name = CaseName(entry, "binaryChoice#" + i);
                if (!entry.ContainsKey("name")) { return Fail(name, "missing name"); }
                string publisherName;
                string productName;
                string fqbnBinaryName;
                string fqbn = entry.GetString("fqbn", "");
                if (!string.IsNullOrEmpty(fqbn))
                {
                    AppInfo info = TrayLogic.ParseFqbn(fqbn);
                    publisherName = info.PublisherName;
                    productName = info.ProductName;
                    fqbnBinaryName = info.BinaryName;
                }
                else
                {
                    publisherName = entry.GetString("publisherName", "");
                    productName = entry.GetString("productName", "");
                    fqbnBinaryName = entry.GetString("fqbnBinaryName", "");
                }
                string filePath = entry.GetString("filePath", "");
                string chosen = TrayLogic.ChooseBinaryName(publisherName, productName, fqbnBinaryName, filePath);
                string expected = entry.GetString("expectedBinaryName", "");
                if (!string.Equals(chosen, expected, StringComparison.Ordinal))
                {
                    return Fail(name, "binary expected '" + expected + "' got '" + chosen + "'");
                }
                names.Add(name);
                keys.Add(TrayLogic.GetAppIdentity(publisherName, productName, chosen).Key);
                entries.Add(entry);
            }
            for (int i = 0; i < entries.Count; i++)
            {
                JsonObject entry = entries[i];
                string name = names[i];
                if (entry.ContainsKey("sameKeyAs"))
                {
                    string reference = entry.GetString("sameKeyAs", "");
                    int index = names.IndexOf(reference);
                    if (index < 0) { return Fail(name, "unknown sameKeyAs " + reference); }
                    if (!string.Equals(keys[i], keys[index], StringComparison.Ordinal))
                    {
                        return Fail(name, "key differs from " + reference);
                    }
                }
                if (entry.ContainsKey("differentKeyFrom"))
                {
                    string reference = entry.GetString("differentKeyFrom", "");
                    int index = names.IndexOf(reference);
                    if (index < 0) { return Fail(name, "unknown differentKeyFrom " + reference); }
                    if (string.Equals(keys[i], keys[index], StringComparison.Ordinal))
                    {
                        return Fail(name, "key matches " + reference);
                    }
                }
            }
            return true;
        }

        private static bool TestDisplayNames(JsonObject root)
        {
            List<object> items = RequireGroup(root, "displayNames");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("displayNames", "entry is not an object"); }
                string name = CaseName(entry, "displayNames");
                string actual = TrayLogic.ChooseDisplayName(
                    entry.GetString("fileDescription", ""),
                    entry.GetString("productName", ""),
                    entry.GetString("filePath", ""));
                string expected = entry.GetString("expected", "");
                if (!string.Equals(actual, expected, StringComparison.Ordinal))
                {
                    return Fail(name, "display name expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool TestStateTicks(JsonObject root)
        {
            List<object> items = RequireGroup(root, "stateTicks");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("stateTicks", "entry is not an object"); }
                string name = CaseName(entry, "stateTicks");
                JsonObject requestObj = entry.GetObject("request");
                if (requestObj == null) { return Fail(name, "missing request"); }
                List<PendingRequest> requests = new List<PendingRequest>();
                PendingRequest request = ReadRequest(requestObj);
                requests.Add(request);
                StudentAppState state = new StudentAppState();
                state.FeatureAvailable = true;
                state.State = "class";
                if (entry.GetBool("locallyApproved", false))
                {
                    AppRef approved = new AppRef();
                    approved.PublisherName = entry.ContainsKey("approvedPublisherName")
                        ? entry.GetString("approvedPublisherName", "")
                        : request.PublisherName;
                    approved.ProductName = entry.ContainsKey("approvedProductName")
                        ? entry.GetString("approvedProductName", "")
                        : request.ProductName;
                    state.ApprovedApplications.Add(approved);
                }
                DateTime now = GetDate(entry, "now", DateTime.MinValue);
                RequestBatchResult batch = TrayLogic.ApplyTick(requests, state, now);
                if (!CheckBatchResult(entry, name, batch)) { return false; }
                if (!CheckNoticeTargetKeys(batch.Notices, request, name)) { return false; }
            }
            return true;
        }

        private static bool CheckNoticeTargetKeys(List<RequestNotice> notices, PendingRequest source, string caseName)
        {
            if (notices == null || source == null) { return true; }
            string expectedKey = TrayLogic.GetAppKey(TrayLogic.TargetFromRequest(source));
            for (int i = 0; i < notices.Count; i++)
            {
                RequestNotice notice = notices[i];
                if (notice == null) { continue; }
                if (!string.Equals(notice.Kind, "approved-local", StringComparison.Ordinal) &&
                    !string.Equals(notice.Kind, "rejected", StringComparison.Ordinal) &&
                    !string.Equals(notice.Kind, "unanswered", StringComparison.Ordinal))
                {
                    continue;
                }
                AppTarget target = TrayLogic.TargetFromNotice(notice);
                string actualKey = TrayLogic.GetAppKey(target);
                if (!string.Equals(expectedKey, actualKey, StringComparison.Ordinal))
                {
                    return Fail(caseName, "notice " + notice.Kind + " target key expected '" + expectedKey + "' got '" + actualKey + "'");
                }
            }
            return true;
        }

        private static bool TestPollResponses(JsonObject root)
        {
            List<object> items = RequireGroup(root, "pollResponses");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("pollResponses", "entry is not an object"); }
                string name = CaseName(entry, "pollResponses");
                JsonObject requestObj = entry.GetObject("request");
                if (requestObj == null) { return Fail(name, "missing request"); }
                PendingRequest request = ReadRequest(requestObj);
                RequestPollResult response = new RequestPollResult();
                response.Kind = entry.GetString("responseKind", "");
                if (entry.ContainsKey("resolutionNote"))
                {
                    object raw = entry.Get("resolutionNote");
                    response.ResolutionNote = raw == null ? "" : (Convert.ToString(raw, CultureInfo.InvariantCulture) ?? "");
                }
                string responseId = entry.ContainsKey("responseRequestId")
                    ? entry.GetString("responseRequestId", "")
                    : request.RequestId;
                DateTime now = GetDate(entry, "now", DateTime.MinValue);
                List<PendingRequest> requests = new List<PendingRequest>();
                requests.Add(request);
                RequestBatchResult batch = TrayLogic.ApplyPollResult(requests, responseId, response, now);
                if (!CheckBatchResult(entry, name, batch)) { return false; }
                if (!CheckNoticeTargetKeys(batch.Notices, request, name)) { return false; }
            }
            return true;
        }

        private static bool TestRequestSequences(JsonObject root)
        {
            List<object> items = RequireGroup(root, "requestSequences");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("requestSequences", "entry is not an object"); }
                string name = CaseName(entry, "requestSequences");
                List<PendingRequest> current = ReadRequests(entry, "requests");
                List<RequestNotice> notices = new List<RequestNotice>();
                List<object> events = entry.GetArray("events");
                if (events == null || events.Count == 0) { return Fail(name, "missing events"); }
                foreach (object eventItem in events)
                {
                    JsonObject eventObj = eventItem as JsonObject;
                    if (eventObj == null) { return Fail(name, "event is not an object"); }
                    RequestPollResult response = new RequestPollResult();
                    response.Kind = eventObj.GetString("responseKind", "");
                    if (eventObj.ContainsKey("resolutionNote"))
                    {
                        object raw = eventObj.Get("resolutionNote");
                        response.ResolutionNote = raw == null ? "" : (Convert.ToString(raw, CultureInfo.InvariantCulture) ?? "");
                    }
                    DateTime eventNow = GetDate(eventObj, "now", DateTime.MinValue);
                    RequestBatchResult batch = TrayLogic.ApplyPollResult(current, eventObj.GetString("requestId", ""), response, eventNow);
                    current = batch.Requests;
                    notices.AddRange(batch.Notices);
                }
                RequestBatchResult aggregate = new RequestBatchResult();
                aggregate.Requests = current;
                aggregate.Notices = notices;
                if (!CheckBatchResult(entry, name, aggregate)) { return false; }
            }
            return true;
        }

        private static bool TestSubmissions(JsonObject root)
        {
            List<object> items = RequireGroup(root, "submissions");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("submissions", "entry is not an object"); }
                string name = CaseName(entry, "submissions");
                JsonObject submitObj = entry.GetObject("submit");
                if (submitObj == null) { return Fail(name, "missing submit"); }
                List<PendingRequest> existing = ReadRequests(entry, "existing");
                SubmitResult submit = new SubmitResult();
                submit.Kind = submitObj.GetString("kind", "");
                submit.RequestId = submitObj.GetString("requestId", "");
                DateTime now = GetDate(entry, "now", DateTime.MinValue);
                RequestBatchResult batch = TrayLogic.ApplySubmitResult(
                    existing,
                    submitObj.GetString("publisherName", ""),
                    submitObj.GetString("productName", ""),
                    submitObj.GetString("displayName", ""),
                    submitObj.GetString("sampleBinary", ""),
                    submit,
                    now);
                if (!CheckBatchResult(entry, name, batch)) { return false; }
            }
            return true;
        }

        private static bool TestPollQueue(JsonObject root)
        {
            List<object> items = RequireGroup(root, "pollQueue");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("pollQueue", "entry is not an object"); }
                string name = CaseName(entry, "pollQueue");
                List<PendingRequest> requests = ReadRequests(entry, "requests");
                string visibleKey = null;
                JsonObject visibleApp = entry.GetObject("visibleApp");
                if (visibleApp != null)
                {
                    visibleKey = TrayLogic.GetAppIdentity(
                        visibleApp.GetString("publisherName", ""),
                        visibleApp.GetString("productName", ""),
                        visibleApp.GetString("binaryName", "")).Key;
                }
                DateTime now = GetDate(entry, "now", DateTime.MinValue);
                string operation = entry.GetString("operation", "select");
                if (string.Equals(operation, "select", StringComparison.Ordinal))
                {
                    PendingRequest selected = TrayLogic.SelectNextPoll(requests, visibleKey, now);
                    string actual = selected == null ? "" : selected.RequestId;
                    string expected = entry.GetString("expectedRequestId", "");
                    if (!string.Equals(actual, expected, StringComparison.Ordinal))
                    {
                        return Fail(name, "selected expected '" + expected + "' got '" + actual + "'");
                    }
                }
                else if (string.Equals(operation, "network-failure", StringComparison.Ordinal))
                {
                    RequestBatchResult batch = TrayLogic.ApplyNetworkFailure(
                        requests, visibleKey, now, entry.GetString("currentRequestId", ""));
                    if (!CheckBatchResult(entry, name, batch)) { return false; }
                }
                else
                {
                    return Fail(name, "unknown operation " + operation);
                }
            }
            return true;
        }

        private static bool TestHttpSubmit(JsonObject root)
        {
            List<object> items = RequireGroup(root, "httpSubmit");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("httpSubmit", "entry is not an object"); }
                string name = CaseName(entry, "httpSubmit");
                SubmitResult result;
                if (entry.GetBool("missingConfig", false))
                {
                    result = TrayHttp.Submit(null, "{}");
                }
                else
                {
                    result = TrayLogic.InterpretSubmitResponse(GetInt(entry, "statusCode", 0), entry.GetString("body", ""));
                }
                string expectedKind = entry.GetString("expectedKind", "");
                if (!string.Equals(result.Kind, expectedKind, StringComparison.Ordinal))
                {
                    return Fail(name, "kind expected '" + expectedKind + "' got '" + result.Kind + "'");
                }
                if (entry.ContainsKey("expectedRequestId"))
                {
                    string expectedId = entry.GetString("expectedRequestId", "");
                    if (!string.Equals(result.RequestId, expectedId, StringComparison.Ordinal))
                    {
                        return Fail(name, "requestId expected '" + expectedId + "' got '" + result.RequestId + "'");
                    }
                }
            }
            return true;
        }

        private static bool TestHttpStatus(JsonObject root)
        {
            List<object> items = RequireGroup(root, "httpStatus");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("httpStatus", "entry is not an object"); }
                string name = CaseName(entry, "httpStatus");
                RequestPollResult result = TrayLogic.InterpretStatusResponse(GetInt(entry, "statusCode", 0), entry.GetString("body", ""));
                string expectedKind = entry.GetString("expectedKind", "");
                if (!string.Equals(result.Kind, expectedKind, StringComparison.Ordinal))
                {
                    return Fail(name, "kind expected '" + expectedKind + "' got '" + result.Kind + "'");
                }
                if (entry.ContainsKey("expectedNote"))
                {
                    string expectedNote = entry.GetString("expectedNote", "");
                    if (!string.Equals(result.ResolutionNote, expectedNote, StringComparison.Ordinal))
                    {
                        return Fail(name, "note expected '" + expectedNote + "' got '" + result.ResolutionNote + "'");
                    }
                }
            }
            return true;
        }

        private static bool CheckNoticeEntry(JsonObject entry, string caseName)
        {
            string note = null;
            if (entry.ContainsKey("note"))
            {
                object raw = entry.Get("note");
                note = raw == null ? null : entry.GetString("note", "");
            }
            NoticeText notice = TrayLogic.ComposeNotice(
                entry.GetString("kind", ""),
                entry.GetString("appName", ""),
                note,
                entry.GetBool("spanish", true));
            string expectedTitle = entry.GetString("expectedTitle", "");
            string expectedText = entry.GetString("expectedText", "");
            if (!string.Equals(notice.Title, expectedTitle, StringComparison.Ordinal))
            {
                return Fail(caseName, "title expected '" + expectedTitle + "' got '" + notice.Title + "'");
            }
            if (!string.Equals(notice.Text, expectedText, StringComparison.Ordinal))
            {
                return Fail(caseName, "text expected '" + expectedText + "' got '" + notice.Text + "'");
            }
            return true;
        }

        private static bool TestNotices(JsonObject root)
        {
            List<object> items = RequireGroup(root, "notices");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("notices", "entry is not an object"); }
                string name = CaseName(entry, "notices");
                if (!CheckNoticeEntry(entry, name)) { return false; }
            }
            return true;
        }

        private static bool TestTruncation(JsonObject root)
        {
            List<object> items = RequireGroup(root, "truncation");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("truncation", "entry is not an object"); }
                string name = CaseName(entry, "truncation");
                string operation = entry.GetString("operation", "");
                if (string.Equals(operation, "notice", StringComparison.Ordinal))
                {
                    if (!CheckNoticeEntry(entry, name)) { return false; }
                }
                else if (string.Equals(operation, "requestBody", StringComparison.Ordinal))
                {
                    string serialized = TrayLogic.BuildRequestBodyJson(
                        entry.GetString("publisherName", ""),
                        entry.GetString("productName", ""),
                        entry.GetString("displayName", ""),
                        entry.GetString("sampleBinary", ""),
                        entry.GetString("reason", ""),
                        entry.GetString("clientVersion", ""));
                    JsonObject parsed = Json.Parse(serialized) as JsonObject;
                    if (parsed == null) { return Fail(name, "serialized body is not an object"); }
                    string expectedDisplay = entry.GetString("expectedDisplayName", "");
                    string actualDisplay = parsed.GetString("displayName", "");
                    if (!string.Equals(actualDisplay, expectedDisplay, StringComparison.Ordinal))
                    {
                        return Fail(name, "displayName expected '" + expectedDisplay + "' got '" + actualDisplay + "'");
                    }
                    string expectedBinary = entry.GetString("expectedSampleBinary", "");
                    string actualBinary = parsed.GetString("sampleBinary", "");
                    if (!string.Equals(actualBinary, expectedBinary, StringComparison.Ordinal))
                    {
                        return Fail(name, "sampleBinary expected '" + expectedBinary + "' got '" + actualBinary + "'");
                    }
                    bool expectedReasonPresent = entry.GetBool("expectedReasonPresent", true);
                    bool actualReasonPresent = parsed.ContainsKey("reason");
                    if (actualReasonPresent != expectedReasonPresent)
                    {
                        return Fail(name, "reason presence expected " + expectedReasonPresent + " got " + actualReasonPresent);
                    }
                    if (expectedReasonPresent)
                    {
                        string expectedReason = entry.GetString("expectedReason", "");
                        string actualReason = parsed.GetString("reason", "");
                        if (!string.Equals(actualReason, expectedReason, StringComparison.Ordinal))
                        {
                            return Fail(name, "reason expected '" + expectedReason + "' got '" + actualReason + "'");
                        }
                    }
                }
                else
                {
                    return Fail(name, "unknown operation " + operation);
                }
            }
            return true;
        }

        private static bool TestStorage(JsonObject root)
        {
            List<object> items = RequireGroup(root, "storage");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("storage", "entry is not an object"); }
                string name = CaseName(entry, "storage");
                string operation = entry.GetString("operation", "");
                if (string.Equals(operation, "parse", StringComparison.Ordinal))
                {
                    List<PendingRequest> parsed = TrayStateReader.ParsePendingRequests(entry.GetString("text", ""));
                    List<object> expected = entry.GetArray("expectedRequests");
                    if (expected == null) { expected = new List<object>(); }
                    if (!CheckRequests(expected, parsed, name)) { return false; }
                }
                else if (string.Equals(operation, "roundTrip", StringComparison.Ordinal))
                {
                    List<PendingRequest> input = ReadRequests(entry, "requests");
                    string serialized = TrayStateReader.SerializePendingRequests(input);
                    if (string.IsNullOrEmpty(serialized)) { return Fail(name, "empty serialization"); }
                    if (serialized.IndexOf("\"schemaVersion\":1", StringComparison.Ordinal) < 0)
                    {
                        return Fail(name, "schemaVersion is not 1");
                    }
                    if (serialized.IndexOf("\"resolutionNote\"", StringComparison.Ordinal) < 0 ||
                        serialized.IndexOf("\"statusChangedAtUtc\"", StringComparison.Ordinal) < 0 ||
                        serialized.IndexOf("\"sampleBinary\"", StringComparison.Ordinal) < 0)
                    {
                        return Fail(name, "serialized text is missing a new field");
                    }
                    List<PendingRequest> parsed = TrayStateReader.ParsePendingRequests(serialized);
                    List<object> expected = entry.GetArray("expectedRequests");
                    if (expected == null) { expected = new List<object>(); }
                    if (!CheckRequests(expected, parsed, name)) { return false; }
                }
                else
                {
                    return Fail(name, "unknown operation " + operation);
                }
            }
            return true;
        }

        private static bool TestTexts(JsonObject root)
        {
            List<object> items = RequireGroup(root, "texts");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("texts", "entry is not an object"); }
                string name = CaseName(entry, "texts");
                string key = entry.GetString("key", "");
                bool spanish = entry.GetBool("spanish", true);
                string expected = entry.GetString("expected", "");
                string actual = TrayLogic.Text(key, spanish);
                if (!string.Equals(actual, expected, StringComparison.Ordinal))
                {
                    return Fail(name, "text expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool TestBrands(JsonObject root)
        {
            List<object> items = RequireGroup(root, "brand");
            if (items == null) { return false; }
            string previousBrand = Brand.Name;
            try
            {
                foreach (object item in items)
                {
                    JsonObject entry = item as JsonObject;
                    if (entry == null) { return Fail("brand", "entry is not an object"); }
                    string name = CaseName(entry, "brand");
                    string brandName = entry.GetString("brandName", "");
                    Brand.Name = brandName;
                    string kind = entry.GetString("kind", "blocked-requestable");
                    string appName = entry.GetString("appName", "");
                    bool spanish = entry.GetBool("spanish", true);
                    NoticeText notice = TrayLogic.ComposeNotice(kind, appName, "", spanish);
                    string expectedTitle = entry.GetString("expectedTitle", "");
                    if (!string.Equals(notice.Title, expectedTitle, StringComparison.Ordinal))
                    {
                        return Fail(name, "title expected '" + expectedTitle + "' got '" + notice.Title + "'");
                    }
                    if (entry.ContainsKey("expectedText"))
                    {
                        string expectedText = entry.GetString("expectedText", "");
                        if (!string.Equals(notice.Text, expectedText, StringComparison.Ordinal))
                        {
                            return Fail(name, "text expected '" + expectedText + "' got '" + notice.Text + "'");
                        }
                    }
                    if (entry.ContainsKey("expectedMaxTextLength"))
                    {
                        int maxLength = GetInt(entry, "expectedMaxTextLength", 255);
                        if (notice.Text.Length > maxLength)
                        {
                            return Fail(name, "text length " + notice.Text.Length + " exceeds " + maxLength);
                        }
                        if (!notice.Text.StartsWith(appName, StringComparison.Ordinal) ||
                            notice.Text.IndexOf(brandName, StringComparison.Ordinal) < 0)
                        {
                            return Fail(name, "text must contain the app and the brand");
                        }
                    }
                    if (entry.ContainsKey("expectedTextKey"))
                    {
                        string key = entry.GetString("expectedTextKey", "");
                        string resolved = TrayLogic.Text(key, spanish);
                        if (resolved.IndexOf(brandName, StringComparison.Ordinal) < 0)
                        {
                            return Fail(name, "Text(" + key + ") does not contain the brand");
                        }
                        if (resolved.IndexOf("{brand}", StringComparison.Ordinal) >= 0)
                        {
                            return Fail(name, "Text(" + key + ") kept the brand marker");
                        }
                    }
                    if (!string.Equals(appName, "{brand}", StringComparison.Ordinal) &&
                        notice.Text.IndexOf("{brand}", StringComparison.Ordinal) >= 0)
                    {
                        return Fail(name, "notice kept the brand marker");
                    }
                    DoubleClickAction freeAction = TrayLogic.DecideDoubleClick(new AppStateContext(), true, spanish);
                    if (freeAction.Notice == null ||
                        !string.Equals(freeAction.Notice.Title, brandName, StringComparison.Ordinal))
                    {
                        return Fail(name, "free double-click notice title must be the brand");
                    }
                    DoubleClickAction emptyAction = TrayLogic.DecideDoubleClick(new AppStateContext(), false, spanish);
                    if (emptyAction.Notice == null ||
                        !string.Equals(emptyAction.Notice.Title, brandName, StringComparison.Ordinal))
                    {
                        return Fail(name, "empty double-click notice title must be the brand");
                    }
                }
                return true;
            }
            finally
            {
                Brand.Name = previousBrand;
            }
        }

        private static AppTarget ReadTarget(JsonObject obj)
        {
            AppTarget target = new AppTarget();
            if (obj == null) { return target; }
            target.PublisherName = obj.GetString("publisherName", "");
            target.ProductName = obj.GetString("productName", "");
            target.BinaryName = obj.GetString("binaryName", "");
            target.DisplayName = obj.GetString("displayName", "");
            return target;
        }

        private static BlockInfo ReadBlock(JsonObject obj)
        {
            BlockInfo block = new BlockInfo();
            if (obj == null) { return block; }
            block.PublisherName = obj.GetString("publisherName", "");
            block.ProductName = obj.GetString("productName", "");
            block.BinaryName = obj.GetString("binaryName", "");
            block.DisplayName = obj.GetString("displayName", "");
            block.FilePath = obj.GetString("filePath", "");
            block.Fqbn = obj.GetString("fqbn", "");
            block.Classification = obj.GetString("classification", "");
            block.SeenAtUtc = GetDate(obj, "seenAtUtc", DateTime.UtcNow);
            return block;
        }

        private static List<BlockInfo> ReadBlocks(JsonObject entry, string key)
        {
            List<BlockInfo> blocks = new List<BlockInfo>();
            if (entry == null) { return blocks; }
            List<object> items = entry.GetArray(key);
            if (items == null) { return blocks; }
            for (int i = 0; i < items.Count; i++)
            {
                JsonObject obj = items[i] as JsonObject;
                if (obj != null) { blocks.Add(ReadBlock(obj)); }
            }
            return blocks;
        }

        private static GraceEntry ReadGrace(JsonObject obj)
        {
            GraceEntry grace = new GraceEntry();
            if (obj == null) { return grace; }
            grace.DisplayName = obj.GetString("displayName", "");
            grace.ImageName = obj.GetString("imageName", "");
            grace.ProductName = obj.GetString("productName", "");
            grace.PublisherName = obj.GetString("publisherName", "");
            grace.Requestable = obj.GetBool("requestable", true);
            grace.DeadlineUtc = GetDate(obj, "deadlineUtc", DateTime.UtcNow.AddMinutes(2));
            return grace;
        }

        private static List<GraceEntry> ReadGraces(JsonObject entry, string key)
        {
            List<GraceEntry> entries = new List<GraceEntry>();
            if (entry == null) { return entries; }
            List<object> items = entry.GetArray(key);
            if (items == null) { return entries; }
            for (int i = 0; i < items.Count; i++)
            {
                JsonObject obj = items[i] as JsonObject;
                if (obj != null) { entries.Add(ReadGrace(obj)); }
            }
            return entries;
        }

        private static List<string> ReadTargetKeyList(JsonObject entry, string key)
        {
            List<string> keys = new List<string>();
            if (entry == null) { return keys; }
            List<object> items = entry.GetArray(key);
            if (items == null) { return keys; }
            for (int i = 0; i < items.Count; i++)
            {
                JsonObject obj = items[i] as JsonObject;
                if (obj != null)
                {
                    keys.Add(TrayLogic.GetAppKey(ReadTarget(obj)));
                    continue;
                }
                string text = items[i] as string;
                if (!string.IsNullOrEmpty(text)) { keys.Add(text); }
            }
            return keys;
        }

        private static StudentAppState ReadStudentState(JsonObject entry)
        {
            StudentAppState state = new StudentAppState();
            state.FeatureAvailable = entry.GetBool("featureAvailable", true);
            state.State = entry.GetString("studentState", "class");
            List<object> approved = entry.GetArray("approvedApplications");
            if (approved != null)
            {
                for (int i = 0; i < approved.Count; i++)
                {
                    JsonObject obj = approved[i] as JsonObject;
                    if (obj == null) { continue; }
                    AppRef reference = new AppRef();
                    reference.PublisherName = obj.GetString("publisherName", "");
                    reference.ProductName = obj.GetString("productName", "");
                    state.ApprovedApplications.Add(reference);
                }
            }
            List<object> never = entry.GetArray("neverApprovableKeys");
            if (never != null)
            {
                for (int i = 0; i < never.Count; i++)
                {
                    string value = never[i] as string;
                    if (!string.IsNullOrEmpty(value)) { state.NeverApprovableKeys.Add(value); }
                }
            }
            return state;
        }

        private static AppStateContext ReadContext(JsonObject entry, StudentAppState state)
        {
            AppStateContext context = new AppStateContext();
            context.State = state;
            context.Requests = ReadRequests(entry, "requests");
            context.RecentBlocks = ReadBlocks(entry, "recentBlocks");
            context.GraceEntries = ReadGraces(entry, "graceEntries");
            context.SendingKeys = ReadTargetKeyList(entry, "sendingApps");
            context.ServerNeverApprovableKeys = ReadTargetKeyList(entry, "serverNeverApprovable");
            List<object> blockEvents = entry.GetArray("blockEvents");
            if (blockEvents != null)
            {
                for (int i = 0; i < blockEvents.Count; i++)
                {
                    JsonObject obj = blockEvents[i] as JsonObject;
                    if (obj == null) { continue; }
                    context.RecentBlocks = TrayLogic.AddRecentBlock(context.RecentBlocks, ReadBlock(obj));
                }
            }
            if (entry.ContainsKey("graceWrittenAtUtc") && entry.Get("graceWrittenAtUtc") != null)
            {
                context.GraceWrittenAtUtc = GetDate(entry, "graceWrittenAtUtc", DateTime.MinValue);
            }
            if (entry.ContainsKey("approvedAtUtc") && entry.Get("approvedAtUtc") != null)
            {
                AppTarget approvalTarget = new AppTarget();
                approvalTarget.PublisherName = entry.GetString("publisherName", "");
                approvalTarget.ProductName = entry.GetString("productName", "");
                approvalTarget.BinaryName = entry.GetString("binaryName", "");
                context.ApprovedAtUtc[TrayLogic.GetAppKey(approvalTarget)] = GetDate(entry, "approvedAtUtc", DateTime.MinValue);
            }
            return context;
        }

        private static bool TestAppStates(JsonObject root)
        {
            List<object> items = RequireGroup(root, "appStates");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("appStates", "entry is not an object"); }
                string name = CaseName(entry, "appStates");
                AppTarget app = new AppTarget();
                app.PublisherName = entry.GetString("publisherName", "");
                app.ProductName = entry.GetString("productName", "");
                app.BinaryName = entry.GetString("binaryName", "");
                app.DisplayName = entry.GetString("displayName", app.ProductName);
                StudentAppState state = new StudentAppState();
                state.FeatureAvailable = true;
                state.State = entry.GetString("studentState", "class");
                if (entry.GetBool("localApproved", false))
                {
                    AppRef reference = new AppRef();
                    reference.PublisherName = app.PublisherName;
                    reference.ProductName = app.ProductName;
                    state.ApprovedApplications.Add(reference);
                }
                List<object> never = entry.GetArray("neverApprovableKeys");
                if (never != null)
                {
                    for (int i = 0; i < never.Count; i++)
                    {
                        string value = never[i] as string;
                        if (!string.IsNullOrEmpty(value)) { state.NeverApprovableKeys.Add(value); }
                    }
                }
                AppStateContext context = new AppStateContext();
                context.State = state;
                string key = TrayLogic.GetAppKey(app);
                if (entry.GetBool("serverNeverApprovable", false)) { context.ServerNeverApprovableKeys.Add(key); }
                if (entry.GetBool("sending", false)) { context.SendingKeys.Add(key); }
                if (entry.GetBool("inGrace", false))
                {
                    GraceEntry grace = new GraceEntry();
                    grace.PublisherName = app.PublisherName;
                    grace.ProductName = app.ProductName;
                    grace.ImageName = app.BinaryName;
                    grace.DisplayName = app.DisplayName;
                    grace.Requestable = entry.GetBool("graceRequestable", true);
                    context.GraceEntries.Add(grace);
                }
                string classification = entry.GetString("lastBlockClassification", "");
                if (!string.IsNullOrEmpty(classification))
                {
                    BlockInfo block = new BlockInfo();
                    block.PublisherName = app.PublisherName;
                    block.ProductName = app.ProductName;
                    block.BinaryName = app.BinaryName;
                    block.DisplayName = app.DisplayName;
                    block.Classification = classification;
                    context.RecentBlocks.Add(block);
                }
                string requestStatus = entry.GetString("requestStatus", "");
                if (!string.IsNullOrEmpty(requestStatus))
                {
                    PendingRequest request = new PendingRequest();
                    request.RequestId = "r1";
                    request.PublisherName = app.PublisherName;
                    request.ProductName = app.ProductName;
                    request.SampleBinary = app.BinaryName;
                    request.DisplayName = app.DisplayName;
                    request.Status = requestStatus;
                    request.SubmittedAtUtc = new DateTime(2026, 1, 1, 11, 0, 0, DateTimeKind.Utc);
                    request.StatusChangedAtUtc = request.SubmittedAtUtc;
                    request.LastCheckedUtc = request.SubmittedAtUtc;
                    context.Requests.Add(request);
                }
                if (entry.ContainsKey("graceWrittenAtUtc") && entry.Get("graceWrittenAtUtc") != null)
                {
                    context.GraceWrittenAtUtc = GetDate(entry, "graceWrittenAtUtc", DateTime.MinValue);
                }
                if (entry.ContainsKey("approvedAtUtc") && entry.Get("approvedAtUtc") != null)
                {
                    context.ApprovedAtUtc[key] = GetDate(entry, "approvedAtUtc", DateTime.MinValue);
                }
                string expected = entry.GetString("expected", "");
                string actual = TrayLogic.GetAppState(app, context);
                if (!string.Equals(actual, expected, StringComparison.Ordinal))
                {
                    return Fail(name, "state expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool TestApprovalMemory(JsonObject root)
        {
            List<object> items = RequireGroup(root, "approvalMemory");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("approvalMemory", "entry is not an object"); }
                string name = CaseName(entry, "approvalMemory");
                string publisherName = entry.GetString("publisherName", "");
                string productName = entry.GetString("productName", "");
                StudentAppState previousState = new StudentAppState();
                StudentAppState currentState = new StudentAppState();
                AppRef reference = new AppRef();
                reference.PublisherName = publisherName;
                reference.ProductName = productName;
                if (entry.GetBool("previousApproved", false)) { previousState.ApprovedApplications.Add(reference); }
                if (entry.GetBool("approved", false)) { currentState.ApprovedApplications.Add(reference); }
                string key = TrayLogic.GetAppIdentity(publisherName, productName, "").Key;
                Dictionary<string, DateTime> memory = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);
                if (entry.ContainsKey("memoryAtUtc") && entry.Get("memoryAtUtc") != null)
                {
                    memory[key] = GetDate(entry, "memoryAtUtc", DateTime.MinValue);
                }
                DateTime writtenAt = GetDate(entry, "writtenAtUtc", DateTime.MinValue);
                Dictionary<string, DateTime> result = TrayLogic.UpdateApprovalMemory(
                    memory, previousState, currentState, writtenAt);
                bool expectedPresent = entry.GetBool("expectedPresent", false);
                bool actualPresent = result.ContainsKey(key);
                if (actualPresent != expectedPresent)
                {
                    return Fail(name, "present expected " + expectedPresent + " got " + actualPresent);
                }
                if (expectedPresent)
                {
                    DateTime expectedAt = GetDate(entry, "expectedAtUtc", DateTime.MinValue);
                    if (result[key] != expectedAt)
                    {
                        return Fail(name, "time expected " + expectedAt.ToString("o", CultureInfo.InvariantCulture) +
                            " got " + result[key].ToString("o", CultureInfo.InvariantCulture));
                    }
                }
            }
            return true;
        }

        private static bool TestOpenDecisions(JsonObject root)
        {
            List<object> items = RequireGroup(root, "openDecisions");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("openDecisions", "entry is not an object"); }
                string name = CaseName(entry, "openDecisions");
                string actual = TrayLogic.DecideOpenRequest(
                    entry.GetBool("isOpen", false),
                    entry.GetBool("sameApp", false),
                    entry.GetBool("formVisibleEditable", false),
                    entry.GetBool("hasReason", false));
                string expected = entry.GetString("expected", "");
                if (!string.Equals(actual, expected, StringComparison.Ordinal))
                {
                    return Fail(name, "open decision expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool TestMenuLabels(JsonObject root)
        {
            List<object> items = RequireGroup(root, "menuLabels");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("menuLabels", "entry is not an object"); }
                string name = CaseName(entry, "menuLabels");
                string actual = TrayLogic.GetMenuLabel(entry.GetString("state", ""), entry.GetBool("spanish", true));
                string expected = entry.GetString("expected", "");
                if (!string.Equals(actual, expected, StringComparison.Ordinal))
                {
                    return Fail(name, "menu label expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool CheckTargetFields(JsonObject expected, AppTarget actual, string name, string context)
        {
            if (expected.ContainsKey("targetPublisherName") &&
                !string.Equals(expected.GetString("targetPublisherName", ""), actual.PublisherName ?? "", StringComparison.Ordinal))
            {
                return Fail(name, context + " publisher expected '" + expected.GetString("targetPublisherName", "") + "' got '" + (actual.PublisherName ?? "") + "'");
            }
            if (expected.ContainsKey("targetProductName") &&
                !string.Equals(expected.GetString("targetProductName", ""), actual.ProductName ?? "", StringComparison.Ordinal))
            {
                return Fail(name, context + " product expected '" + expected.GetString("targetProductName", "") + "' got '" + (actual.ProductName ?? "") + "'");
            }
            if (expected.ContainsKey("targetBinaryName") &&
                !string.Equals(expected.GetString("targetBinaryName", ""), actual.BinaryName ?? "", StringComparison.Ordinal))
            {
                return Fail(name, context + " binary expected '" + expected.GetString("targetBinaryName", "") + "' got '" + (actual.BinaryName ?? "") + "'");
            }
            if (expected.ContainsKey("targetDisplayName") &&
                !string.Equals(expected.GetString("targetDisplayName", ""), actual.DisplayName ?? "", StringComparison.Ordinal))
            {
                return Fail(name, context + " display expected '" + expected.GetString("targetDisplayName", "") + "' got '" + (actual.DisplayName ?? "") + "'");
            }
            return true;
        }

        private static bool TestMenuCases(JsonObject root)
        {
            List<object> items = RequireGroup(root, "menuCases");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("menuCases", "entry is not an object"); }
                string name = CaseName(entry, "menuCases");
                StudentAppState state = ReadStudentState(entry);
                AppStateContext context = ReadContext(entry, state);
                List<MenuLine> lines = TrayLogic.BuildMenu(
                    context,
                    entry.GetBool("freeNavigation", false),
                    entry.GetBool("spanish", true));
                List<object> expectedLines = entry.GetArray("expectedLines");
                if (expectedLines == null) { return Fail(name, "missing expectedLines"); }
                if (expectedLines.Count != lines.Count)
                {
                    return Fail(name, "line count expected " + expectedLines.Count + " got " + lines.Count);
                }
                for (int i = 0; i < expectedLines.Count; i++)
                {
                    JsonObject expected = expectedLines[i] as JsonObject;
                    if (expected == null) { return Fail(name, "expected line " + i + " is not an object"); }
                    MenuLine line = lines[i];
                    string kind = expected.GetString("kind", "");
                    if (!string.Equals(kind, line.Kind, StringComparison.Ordinal))
                    {
                        return Fail(name, "line " + i + " kind expected '" + kind + "' got '" + line.Kind + "'");
                    }
                    if (expected.ContainsKey("text"))
                    {
                        string text = expected.GetString("text", "");
                        if (!string.Equals(text, line.Text, StringComparison.Ordinal))
                        {
                            return Fail(name, "line " + i + " text expected '" + text + "' got '" + line.Text + "'");
                        }
                    }
                    if (string.Equals(kind, "app", StringComparison.Ordinal))
                    {
                        if (line.App == null) { return Fail(name, "line " + i + " has no app target"); }
                        if (!CheckTargetFields(expected, line.App, name, "line " + i)) { return false; }
                    }
                    else if (line.App != null)
                    {
                        return Fail(name, "line " + i + " should not have an app target");
                    }
                }
            }
            return true;
        }

        private static bool TestDoubleClickCases(JsonObject root)
        {
            List<object> items = RequireGroup(root, "doubleClickCases");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("doubleClickCases", "entry is not an object"); }
                string name = CaseName(entry, "doubleClickCases");
                StudentAppState state = ReadStudentState(entry);
                AppStateContext context = ReadContext(entry, state);
                DoubleClickAction action = TrayLogic.DecideDoubleClick(
                    context,
                    entry.GetBool("freeNavigation", false),
                    entry.GetBool("spanish", true));
                string expectedKind = entry.GetString("expectedKind", "");
                if (!string.Equals(expectedKind, action.Kind, StringComparison.Ordinal))
                {
                    return Fail(name, "action expected '" + expectedKind + "' got '" + action.Kind + "'");
                }
                if (string.Equals(expectedKind, "open", StringComparison.Ordinal))
                {
                    if (action.App == null) { return Fail(name, "missing app target"); }
                    if (!CheckTargetFields(entry, action.App, name, "target")) { return false; }
                }
                else
                {
                    if (action.Notice == null) { return Fail(name, "missing notice"); }
                    if (action.App != null) { return Fail(name, "notice should not carry an app"); }
                    string expectedTitle = entry.GetString("expectedTitle", "");
                    string expectedText = entry.GetString("expectedText", "");
                    if (!string.Equals(expectedTitle, action.Notice.Title, StringComparison.Ordinal))
                    {
                        return Fail(name, "notice title expected '" + expectedTitle + "' got '" + action.Notice.Title + "'");
                    }
                    if (!string.Equals(expectedText, action.Notice.Text, StringComparison.Ordinal))
                    {
                        return Fail(name, "notice text expected '" + expectedText + "' got '" + action.Notice.Text + "'");
                    }
                }
            }
            return true;
        }

        private static bool TestCountdownButtons(JsonObject root)
        {
            List<object> items = RequireGroup(root, "countdownButtons");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("countdownButtons", "entry is not an object"); }
                string name = CaseName(entry, "countdownButtons");
                string state = entry.GetString("state", "");
                bool requestable = entry.GetBool("requestable", true);
                string expectedKind = entry.GetString("expectedKind", "");
                string expectedEs = entry.GetString("expectedTextEs", "");
                string expectedEn = entry.GetString("expectedTextEn", "");
                CountdownButtonInfo spanishInfo = TrayLogic.GetCountdownButton(state, requestable, true);
                CountdownButtonInfo englishInfo = TrayLogic.GetCountdownButton(state, requestable, false);
                bool expectedHasButton = !string.Equals(expectedKind, "none", StringComparison.Ordinal);
                if (!string.Equals(expectedKind, spanishInfo.Kind, StringComparison.Ordinal) ||
                    !string.Equals(expectedKind, englishInfo.Kind, StringComparison.Ordinal))
                {
                    return Fail(name, "kind expected '" + expectedKind + "' got '" + spanishInfo.Kind + "'");
                }
                if (spanishInfo.HasButton != expectedHasButton || englishInfo.HasButton != expectedHasButton)
                {
                    return Fail(name, "hasButton expected " + expectedHasButton);
                }
                if (string.IsNullOrEmpty(spanishInfo.TextKey) ||
                    !string.Equals(expectedEs, spanishInfo.Text, StringComparison.Ordinal) ||
                    !string.Equals(expectedEn, englishInfo.Text, StringComparison.Ordinal))
                {
                    return Fail(name, "text expected '" + expectedEs + "' / '" + expectedEn + "' got '" + spanishInfo.Text + "' / '" + englishInfo.Text + "'");
                }
            }
            return true;
        }

        private static bool TestCountdownTimes(JsonObject root)
        {
            List<object> items = RequireGroup(root, "countdownTimes");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("countdownTimes", "entry is not an object"); }
                int seconds = GetInt(entry, "seconds", 0);
                string expected = entry.GetString("expected", "");
                string actual = TrayLogic.FormatCountdown(TimeSpan.FromSeconds(seconds));
                if (!string.Equals(expected, actual, StringComparison.Ordinal))
                {
                    return Fail(CaseName(entry, "seconds=" + seconds), "time expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool TestRestoreCases(JsonObject root)
        {
            List<object> items = RequireGroup(root, "restoreCases");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("restoreCases", "entry is not an object"); }
                string name = CaseName(entry, "restoreCases");
                int initial = GetInt(entry, "initialRemainingSeconds", 0);
                bool armed = TrayLogic.InitialRestoreArmed(initial);
                List<object> steps = entry.GetArray("steps");
                if (steps == null || steps.Count == 0) { return Fail(name, "missing steps"); }
                for (int i = 0; i < steps.Count; i++)
                {
                    JsonObject step = steps[i] as JsonObject;
                    if (step == null) { return Fail(name, "step " + i + " is not an object"); }
                    int remaining = GetInt(step, "remainingSeconds", 0);
                    bool minimized = step.GetBool("minimized", false);
                    RestoreDecision decision = TrayLogic.UpdateRestore(armed, remaining, minimized);
                    bool expectedArmed = step.GetBool("expectedArmed", false);
                    bool expectedRestore = step.GetBool("expectedRestore", false);
                    if (decision.Armed != expectedArmed || decision.Restore != expectedRestore)
                    {
                        return Fail(name, "step " + i + " expected armed=" + expectedArmed + " restore=" + expectedRestore +
                            " got armed=" + decision.Armed + " restore=" + decision.Restore);
                    }
                    armed = decision.Armed;
                }
            }
            return true;
        }

        private static bool TestSubmitOutcomes(JsonObject root)
        {
            List<object> items = RequireGroup(root, "submitOutcomes");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("submitOutcomes", "entry is not an object"); }
                string name = CaseName(entry, "submitOutcomes");
                SubmitOutcome outcome = TrayLogic.DecideSubmitOutcome(
                    entry.GetString("resultKind", ""),
                    entry.GetString("windowRelation", ""));
                string expectedNotice = entry.GetString("expectedNoticeKind", "");
                bool expectedUpdate = entry.GetBool("expectedUpdateWindow", false);
                bool expectedError = entry.GetBool("expectedFormError", false);
                bool expectedRemember = entry.GetBool("expectedRememberNever", false);
                if (!string.Equals(expectedNotice, outcome.NoticeKind, StringComparison.Ordinal) ||
                    expectedUpdate != outcome.UpdateWindow ||
                    expectedError != outcome.ShowFormError ||
                    expectedRemember != outcome.RememberNeverApprovable)
                {
                    return Fail(name, "outcome expected notice='" + expectedNotice + "' update=" + expectedUpdate +
                        " error=" + expectedError + " remember=" + expectedRemember +
                        " got notice='" + outcome.NoticeKind + "' update=" + outcome.UpdateWindow +
                        " error=" + outcome.ShowFormError + " remember=" + outcome.RememberNeverApprovable);
                }
            }
            return true;
        }

        private static bool TestSubmitErrorKeys(JsonObject root)
        {
            List<object> items = RequireGroup(root, "submitErrorKeys");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("submitErrorKeys", "entry is not an object"); }
                string name = CaseName(entry, "submitErrorKeys");
                string key = TrayLogic.GetSubmitErrorKey(entry.GetString("resultKind", ""));
                string actual = TrayLogic.Text(key, entry.GetBool("spanish", true));
                string expected = entry.GetString("expected", "");
                if (!string.Equals(expected, actual, StringComparison.Ordinal))
                {
                    return Fail(name, "error text expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool TestResubmitBinaries(JsonObject root)
        {
            List<object> items = RequireGroup(root, "resubmitBinaries");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("resubmitBinaries", "entry is not an object"); }
                string name = CaseName(entry, "resubmitBinaries");
                string actual = TrayLogic.ChooseResubmitBinary(
                    entry.GetString("requestBinary", ""),
                    entry.GetString("blockBinary", ""),
                    entry.GetString("productName", ""));
                string expected = entry.GetString("expected", "");
                if (!string.Equals(expected, actual, StringComparison.Ordinal))
                {
                    return Fail(name, "binary expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool TestRequestViews(JsonObject root)
        {
            List<object> items = RequireGroup(root, "requestViews");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("requestViews", "entry is not an object"); }
                string name = CaseName(entry, "requestViews");
                bool spanish = entry.GetBool("spanish", true);
                string state = entry.GetString("state", "");
                bool requestAgain = entry.GetBool("requestAgain", false);
                string note = entry.ContainsKey("note") ? entry.GetString("note", "") : "";
                string errorKey = entry.GetString("errorKey", "");
                RequestViewSpec spec = TrayLogic.BuildRequestView(state, requestAgain, note, errorKey, spanish);
                if (!string.Equals(entry.GetString("expectedBodyKey", ""), spec.BodyKey, StringComparison.Ordinal))
                {
                    return Fail(name, "body key expected '" + entry.GetString("expectedBodyKey", "") + "' got '" + spec.BodyKey + "'");
                }
                if (!string.Equals(TrayLogic.Text(spec.BodyKey, spanish), spec.BodyText, StringComparison.Ordinal))
                {
                    return Fail(name, "body text does not match body key");
                }
                if (entry.GetBool("expectedShowReason", false) != spec.ShowReason ||
                    entry.GetBool("expectedFieldsEnabled", false) != spec.FieldsEnabled ||
                    entry.GetBool("expectedShowCancelButton", false) != spec.ShowCancelButton ||
                    entry.GetBool("expectedShowRequestButton", false) != spec.ShowRequestButton ||
                    entry.GetBool("expectedButtonsEnabled", false) != spec.ButtonsEnabled ||
                    entry.GetBool("expectedShowRequestAgainButton", false) != spec.ShowRequestAgainButton ||
                    entry.GetBool("expectedShowCloseButton", false) != spec.ShowCloseButton ||
                    entry.GetBool("expectedShowNote", false) != spec.ShowNote ||
                    entry.GetBool("expectedShowError", false) != spec.ShowError ||
                    entry.GetBool("expectedFocusReason", false) != spec.FocusReason ||
                    entry.GetBool("expectedFocusClose", false) != spec.FocusClose ||
                    entry.GetBool("expectedFormVisibleEditable", false) != spec.FormVisibleEditable)
                {
                    return Fail(name, "view visibility flags mismatch");
                }
                string expectedCancelKind = entry.GetString("expectedCancelKind", "none");
                if (!string.Equals(expectedCancelKind, spec.CancelKind, StringComparison.Ordinal))
                {
                    return Fail(name, "cancel kind expected '" + expectedCancelKind + "' got '" + spec.CancelKind + "'");
                }
                if (entry.ContainsKey("expectedNoteText") &&
                    !string.Equals(entry.GetString("expectedNoteText", ""), spec.NoteText, StringComparison.Ordinal))
                {
                    return Fail(name, "note text expected '" + entry.GetString("expectedNoteText", "") + "' got '" + spec.NoteText + "'");
                }
                if (entry.ContainsKey("expectedErrorText") &&
                    !string.Equals(entry.GetString("expectedErrorText", ""), spec.ErrorText, StringComparison.Ordinal))
                {
                    return Fail(name, "error text expected '" + entry.GetString("expectedErrorText", "") + "' got '" + spec.ErrorText + "'");
                }
            }
            return true;
        }

        private static bool TestWindowNames(JsonObject root)
        {
            List<object> items = RequireGroup(root, "windowNames");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("windowNames", "entry is not an object"); }
                string name = CaseName(entry, "windowNames");
                string actual = TrayLogic.FormatWindowName(entry.GetString("input", ""));
                string expected = entry.GetString("expected", "");
                if (!string.Equals(expected, actual, StringComparison.Ordinal))
                {
                    return Fail(name, "window name expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool TestCountdownLayouts(JsonObject root)
        {
            List<object> items = RequireGroup(root, "countdownLayoutCases");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("countdownLayoutCases", "entry is not an object"); }
                string name = CaseName(entry, "countdownLayoutCases");
                CountdownLayout layout = TrayLogic.ComputeCountdownLayout(
                    GetInt(entry, "headerHeight", 0),
                    GetInt(entry, "contentHeight", 0),
                    GetInt(entry, "usableHeight", 0),
                    GetInt(entry, "frameHeight", 0));
                if (layout.WindowHeight != GetInt(entry, "expectedWindowHeight", -1) ||
                    layout.ClientHeight != GetInt(entry, "expectedClientHeight", -1) ||
                    layout.ScrollHeight != GetInt(entry, "expectedScrollHeight", -1) ||
                    layout.Scrolls != entry.GetBool("expectedScrolls", false))
                {
                    return Fail(name, "layout expected window=" + GetInt(entry, "expectedWindowHeight", -1) +
                        " client=" + GetInt(entry, "expectedClientHeight", -1) +
                        " scroll=" + GetInt(entry, "expectedScrollHeight", -1) +
                        " scrolls=" + entry.GetBool("expectedScrolls", false) +
                        " got window=" + layout.WindowHeight + " client=" + layout.ClientHeight +
                        " scroll=" + layout.ScrollHeight + " scrolls=" + layout.Scrolls);
                }
            }
            return true;
        }

        private static bool TestTargetBinaries(JsonObject root)
        {
            List<object> items = RequireGroup(root, "targetBinaries");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("targetBinaries", "entry is not an object"); }
                string name = CaseName(entry, "targetBinaries");
                AppTarget app = ReadTarget(entry.GetObject("app"));
                List<PendingRequest> requests = ReadRequests(entry, "requests");
                List<BlockInfo> blocks = ReadBlocks(entry, "recentBlocks");
                string actual = TrayLogic.ResolveTargetBinary(app, requests, blocks);
                string expected = entry.GetString("expected", "");
                if (!string.Equals(actual, expected, StringComparison.Ordinal))
                {
                    return Fail(name, "binary expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool TestBlockNoticeKinds(JsonObject root)
        {
            List<object> items = RequireGroup(root, "blockNoticeKinds");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("blockNoticeKinds", "entry is not an object"); }
                string name = CaseName(entry, "blockNoticeKinds:" + entry.GetString("state", ""));
                string actual = TrayLogic.GetBlockNoticeKind(entry.GetString("state", ""));
                string expected = entry.GetString("expected", "");
                if (!string.Equals(actual, expected, StringComparison.Ordinal))
                {
                    return Fail(name, "block notice kind expected '" + expected + "' got '" + actual + "'");
                }
            }
            return true;
        }

        private static bool TestSubmitFailureForms(JsonObject root)
        {
            List<object> items = RequireGroup(root, "submitFailureForms");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("submitFailureForms", "entry is not an object"); }
                string state = entry.GetString("state", "");
                bool actual = TrayLogic.ShouldRequestAgainAfterSubmitError(state);
                bool expected = entry.GetBool("expected", false);
                if (actual != expected)
                {
                    return Fail(CaseName(entry, "state=" + state), "request again after error expected " + expected + " got " + actual);
                }
            }
            return true;
        }

        private static bool TestFileReadDecisions(JsonObject root)
        {
            List<object> items = RequireGroup(root, "fileReadDecisions");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("fileReadDecisions", "entry is not an object"); }
                string name = CaseName(entry, "fileReadDecisions");
                TrayFileReadDecision decision = TrayLogic.DecideTrayFileRead(
                    entry.GetString("file", ""),
                    entry.GetString("result", ""),
                    GetInt(entry, "failuresBefore", 0),
                    entry.GetBool("hasPrevious", true));
                string expectedAction = entry.GetString("expectedAction", "");
                int expectedFailures = GetInt(entry, "expectedFailures", -1);
                if (!string.Equals(expectedAction, decision.Action, StringComparison.Ordinal) ||
                    expectedFailures != decision.Failures)
                {
                    return Fail(name, "file read expected action=" + expectedAction + " failures=" + expectedFailures +
                        " got action=" + decision.Action + " failures=" + decision.Failures);
                }
            }
            return true;
        }

        private static bool TestFileReadSequences(JsonObject root)
        {
            List<object> items = RequireGroup(root, "fileReadSequences");
            if (items == null) { return false; }
            foreach (object item in items)
            {
                JsonObject entry = item as JsonObject;
                if (entry == null) { return Fail("fileReadSequences", "entry is not an object"); }
                string name = CaseName(entry, "fileReadSequences");
                List<object> results = entry.GetArray("results");
                List<object> expectedActions = entry.GetArray("expectedActions");
                List<object> expectedFailures = entry.GetArray("expectedFailures");
                if (results == null || expectedActions == null || expectedFailures == null ||
                    results.Count != expectedActions.Count || results.Count != expectedFailures.Count)
                {
                    return Fail(name, "invalid sequence fixture");
                }
                int failures = 0;
                bool hasPrevious = entry.GetBool("hasPrevious", true);
                for (int i = 0; i < results.Count; i++)
                {
                    string result = Convert.ToString(results[i], CultureInfo.InvariantCulture) ?? "";
                    TrayFileReadDecision decision = TrayLogic.DecideTrayFileRead(entry.GetString("file", ""), result, failures, hasPrevious);
                    string expectedAction = Convert.ToString(expectedActions[i], CultureInfo.InvariantCulture) ?? "";
                    int expectedFailure = Convert.ToInt32(expectedFailures[i], CultureInfo.InvariantCulture);
                    if (!string.Equals(expectedAction, decision.Action, StringComparison.Ordinal) ||
                        expectedFailure != decision.Failures)
                    {
                        return Fail(name, "step " + i + " expected action=" + expectedAction + " failures=" + expectedFailure +
                            " got action=" + decision.Action + " failures=" + decision.Failures);
                    }
                    failures = decision.Failures;
                }
            }
            return true;
        }

        public static bool Run(string fixturePath)
        {
            string originalBrand = Brand.Name;
            if (!Brand.MatchesAssemblyTitle())
            {
                Console.Error.WriteLine("brand self-test: Brand.Name does not match the assembly title");
                return false;
            }
            Brand.Name = "OpenPath";
            try
            {
                return RunCore(fixturePath);
            }
            finally
            {
                Brand.Name = originalBrand;
            }
        }

        internal static bool RunCore(string fixturePath)
        {
            try
            {
                if (string.IsNullOrEmpty(fixturePath) || !File.Exists(fixturePath)) { return false; }
                string text = Utf8Files.ReadAllText(fixturePath);
                JsonObject root = Json.Parse(text) as JsonObject;
                if (root == null) { return false; }
                if (!TestNormalization(root)) { return false; }
                if (!TestFqbn(root)) { return false; }
                if (!TestClassifications(root)) { return false; }
                if (!TestPathExpansion(root)) { return false; }
                if (!TestRequestBody(root)) { return false; }
                if (!TestIdentities(root)) { return false; }
                if (!TestBinaryChoices(root)) { return false; }
                if (!TestDisplayNames(root)) { return false; }
                if (!TestStateTicks(root)) { return false; }
                if (!TestPollResponses(root)) { return false; }
                if (!TestRequestSequences(root)) { return false; }
                if (!TestSubmissions(root)) { return false; }
                if (!TestPollQueue(root)) { return false; }
                if (!TestHttpSubmit(root)) { return false; }
                if (!TestHttpStatus(root)) { return false; }
                if (!TestNotices(root)) { return false; }
                if (!TestTruncation(root)) { return false; }
                if (!TestStorage(root)) { return false; }
                if (!TestTexts(root)) { return false; }
                if (!TestBrands(root)) { return false; }
                if (!TestApprovalMemory(root)) { return false; }
                if (!TestAppStates(root)) { return false; }
                if (!TestOpenDecisions(root)) { return false; }
                if (!TestMenuLabels(root)) { return false; }
                if (!TestMenuCases(root)) { return false; }
                if (!TestDoubleClickCases(root)) { return false; }
                if (!TestCountdownButtons(root)) { return false; }
                if (!TestCountdownTimes(root)) { return false; }
                if (!TestRestoreCases(root)) { return false; }
                if (!TestSubmitOutcomes(root)) { return false; }
                if (!TestSubmitErrorKeys(root)) { return false; }
                if (!TestResubmitBinaries(root)) { return false; }
                if (!TestRequestViews(root)) { return false; }
                if (!TestWindowNames(root)) { return false; }
                if (!TestCountdownLayouts(root)) { return false; }
                if (!TestTargetBinaries(root)) { return false; }
                if (!TestBlockNoticeKinds(root)) { return false; }
                if (!TestSubmitFailureForms(root)) { return false; }
                if (!TestFileReadDecisions(root)) { return false; }
                if (!TestFileReadSequences(root)) { return false; }
                return true;
            }
            catch
            {
                Console.Error.WriteLine("tray logic self-test failed");
                return false;
            }
        }
    }

    internal static class TrayStateReader
    {
        public static AppControlReadResult ReadAppControl(string root)
        {
            AppControlReadResult result = new AppControlReadResult();
            string path = Path.Combine(Path.Combine(root, "student"), "app-control.json");
            if (!File.Exists(path))
            {
                result.Outcome = "absent";
                return result;
            }
            try { result.WrittenAtUtc = File.GetLastWriteTimeUtc(path); } catch { result.WrittenAtUtc = DateTime.MinValue; }
            try
            {
                string text = Utf8Files.ReadAllText(path);
                JsonObject obj = Json.Parse(text) as JsonObject;
                if (obj == null)
                {
                    result.Outcome = "unreadable";
                    return result;
                }
                StudentAppState state = new StudentAppState();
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
                result.Outcome = "ok";
                result.State = state;
                return result;
            }
            catch
            {
                result.Outcome = File.Exists(path) ? "unreadable" : "absent";
                return result;
            }
        }

        public static StudentAppState LoadAppControl(string root)
        {
            AppControlReadResult result = ReadAppControl(root);
            if (string.Equals(result.Outcome, "ok", StringComparison.Ordinal)) { return result.State; }
            if (string.Equals(result.Outcome, "absent", StringComparison.Ordinal)) { return new StudentAppState(); }
            return null;
        }

        public static GraceFileReadResult ReadGraceEntries(string root, string sid)
        {
            GraceFileReadResult result = new GraceFileReadResult();
            string path = Path.Combine(Path.Combine(Path.Combine(root, "student"), "grace"), sid + ".json");
            if (!File.Exists(path))
            {
                result.Outcome = "absent";
                return result;
            }
            try { result.WrittenAtUtc = File.GetLastWriteTimeUtc(path); } catch { result.WrittenAtUtc = DateTime.MinValue; }
            try
            {
                string text = Utf8Files.ReadAllText(path);
                JsonObject obj = Json.Parse(text) as JsonObject;
                if (obj == null)
                {
                    result.Outcome = "unreadable";
                    return result;
                }
                result.Outcome = "ok";
                List<object> list = obj.GetArray("entries");
                if (list == null) { return result; }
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
                    result.Entries.Add(grace);
                }
                return result;
            }
            catch
            {
                result.Outcome = File.Exists(path) ? "unreadable" : "absent";
                return result;
            }
        }

        public static List<GraceEntry> LoadGraceEntries(string root, string sid)
        {
            GraceFileReadResult result = ReadGraceEntries(root, sid);
            if (string.Equals(result.Outcome, "ok", StringComparison.Ordinal) && result.Entries != null)
            {
                return result.Entries;
            }
            return new List<GraceEntry>();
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

        public static string FormatUtc(DateTime value)
        {
            if (value.Kind == DateTimeKind.Utc)
            {
                return value.ToString("o", CultureInfo.InvariantCulture);
            }
            if (value.Kind == DateTimeKind.Unspecified)
            {
                return DateTime.SpecifyKind(value, DateTimeKind.Utc).ToString("o", CultureInfo.InvariantCulture);
            }
            return value.ToUniversalTime().ToString("o", CultureInfo.InvariantCulture);
        }

        private static DateTime ParseUtcOrMin(string value)
        {
            DateTime parsed;
            if (DateTime.TryParse(value ?? "", CultureInfo.InvariantCulture,
                DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out parsed))
            {
                return parsed.ToUniversalTime();
            }
            return DateTime.MinValue;
        }

        public static List<PendingRequest> ParsePendingRequests(string text)
        {
            List<PendingRequest> list = new List<PendingRequest>();
            try
            {
                JsonObject root = Json.Parse(text) as JsonObject;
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
                    pending.SampleBinary = obj.GetString("sampleBinary", "");
                    pending.ResolutionNote = obj.GetString("resolutionNote", "");
                    pending.Status = TrayLogic.NormalizeRequestStatus(obj.GetString("status", "pending"));
                    if (string.IsNullOrEmpty(pending.RequestId) && !string.Equals(pending.Status, "approved", StringComparison.Ordinal))
                    {
                        continue;
                    }
                    pending.SubmittedAtUtc = ParseUtcOrMin(obj.GetString("submittedAtUtc", ""));
                    pending.StatusChangedAtUtc = obj.ContainsKey("statusChangedAtUtc")
                        ? ParseUtcOrMin(obj.GetString("statusChangedAtUtc", ""))
                        : pending.SubmittedAtUtc;
                    if (pending.StatusChangedAtUtc == DateTime.MinValue)
                    {
                        pending.StatusChangedAtUtc = pending.SubmittedAtUtc;
                    }
                    pending.LastCheckedUtc = ParseUtcOrMin(obj.GetString("lastCheckedUtc", ""));
                    list.Add(pending);
                }
            }
            catch { }
            return list;
        }

        public static string SerializePendingRequests(List<PendingRequest> pending)
        {
            JsonObject root = new JsonObject();
            root.Add("schemaVersion", 1);
            List<object> items = new List<object>();
            if (pending != null)
            {
                for (int i = 0; i < pending.Count; i++)
                {
                    PendingRequest item = pending[i];
                    if (item == null) { continue; }
                    JsonObject obj = new JsonObject();
                    obj.Add("requestId", item.RequestId ?? "");
                    obj.Add("publisherName", item.PublisherName ?? "");
                    obj.Add("productName", item.ProductName ?? "");
                    obj.Add("displayName", item.DisplayName ?? "");
                    obj.Add("sampleBinary", item.SampleBinary ?? "");
                    obj.Add("submittedAtUtc", FormatUtc(item.SubmittedAtUtc));
                    obj.Add("statusChangedAtUtc", FormatUtc(item.StatusChangedAtUtc));
                    obj.Add("lastCheckedUtc", FormatUtc(item.LastCheckedUtc));
                    obj.Add("status", TrayLogic.NormalizeRequestStatus(item.Status));
                    obj.Add("resolutionNote", item.ResolutionNote ?? "");
                    items.Add(obj);
                }
            }
            root.Add("requests", items);
            return Json.Stringify(root);
        }

        public static List<PendingRequest> LoadPendingRequests()
        {
            try
            {
                string path = GetRequestsStorePath();
                if (!File.Exists(path)) { return new List<PendingRequest>(); }
                return ParsePendingRequests(Utf8Files.ReadAllText(path));
            }
            catch { return new List<PendingRequest>(); }
        }

        public static void SavePendingRequests(List<PendingRequest> pending)
        {
            try
            {
                Utf8Files.WriteAllText(GetRequestsStorePath(), SerializePendingRequests(pending));
            }
            catch { }
        }
    }

    internal static class TrayHttp
    {
        private const int TimeoutMilliseconds = 10000;

        private static string ReadResponseBody(HttpWebResponse response)
        {
            using (Stream stream = response.GetResponseStream())
            using (StreamReader reader = new StreamReader(stream, Encoding.UTF8))
            {
                return reader.ReadToEnd();
            }
        }

        private static void ReadResponse(HttpWebRequest request, out int statusCode, out string body)
        {
            statusCode = 0;
            body = "";
            try
            {
                using (HttpWebResponse response = (HttpWebResponse)request.GetResponse())
                {
                    statusCode = (int)response.StatusCode;
                    try
                    {
                        body = ReadResponseBody(response);
                    }
                    catch
                    {
                        statusCode = 0;
                        body = "";
                    }
                }
            }
            catch (WebException ex)
            {
                HttpWebResponse response = ex.Response as HttpWebResponse;
                if (response != null)
                {
                    try
                    {
                        using (response)
                        {
                            statusCode = (int)response.StatusCode;
                            try
                            {
                                body = ReadResponseBody(response);
                            }
                            catch
                            {
                                body = "";
                            }
                        }
                    }
                    catch { }
                }
                else
                {
                    statusCode = 0;
                    body = "";
                }
            }
            catch
            {
                statusCode = 0;
                body = "";
            }
        }

        public static SubmitResult Submit(NativeConfig config, string bodyJson)
        {
            if (config == null || string.IsNullOrEmpty(config.ApiBaseUrl) || string.IsNullOrEmpty(config.MachineToken))
            {
                SubmitResult missing = new SubmitResult();
                missing.Kind = "not-ready";
                return missing;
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
                request.Timeout = TimeoutMilliseconds;
                request.ReadWriteTimeout = TimeoutMilliseconds;
                byte[] bytes = new UTF8Encoding(false).GetBytes(bodyJson ?? "");
                request.ContentLength = bytes.Length;
                using (Stream stream = request.GetRequestStream())
                {
                    stream.Write(bytes, 0, bytes.Length);
                }
                int statusCode;
                string body;
                ReadResponse(request, out statusCode, out body);
                return TrayLogic.InterpretSubmitResponse(statusCode, body);
            }
            catch
            {
                return TrayLogic.InterpretSubmitResponse(0, "");
            }
        }

        public static RequestPollResult GetStatus(NativeConfig config, string requestId)
        {
            if (config == null || string.IsNullOrEmpty(config.ApiBaseUrl) ||
                string.IsNullOrEmpty(config.MachineToken) || string.IsNullOrEmpty(requestId))
            {
                RequestPollResult missing = new RequestPollResult();
                missing.Kind = "http-failure";
                return missing;
            }
            try
            {
                ServicePointManager.SecurityProtocol = ServicePointManager.SecurityProtocol | SecurityProtocolType.Tls12;
                string url = config.ApiBaseUrl + "/api/machines/app-requests/" + Uri.EscapeDataString(requestId);
                HttpWebRequest request = (HttpWebRequest)WebRequest.Create(url);
                request.Method = "GET";
                request.Accept = "application/json";
                request.Headers["Authorization"] = "Bearer " + config.MachineToken;
                request.Timeout = TimeoutMilliseconds;
                request.ReadWriteTimeout = TimeoutMilliseconds;
                int statusCode;
                string body;
                ReadResponse(request, out statusCode, out body);
                return TrayLogic.InterpretStatusResponse(statusCode, body);
            }
            catch
            {
                return TrayLogic.InterpretStatusResponse(0, "");
            }
        }
    }

    internal sealed class RequestWindow : Form
    {
        private const int WindowClientWidth = 480;
        private const int PaddingSize = 16;
        private const int Gap = 8;

        private readonly bool _spanish;
        private readonly Font _boldFont;
        private readonly Label _nameLabel;
        private readonly Label _bodyLabel;
        private readonly TextBox _noteBox;
        private readonly Label _reasonLabel;
        private readonly TextBox _reasonBox;
        private readonly Label _exampleLabel;
        private readonly Label _errorLabel;
        private readonly Button _cancelButton;
        private readonly Button _requestButton;
        private readonly Button _requestAgainButton;
        private readonly Button _closeButton;
        private AppTarget _app;
        private string _state = "";
        private string _note = "";
        private string _errorKey = "";
        private bool _requestAgain = false;
        private string _lastFingerprint = "";
        private RequestViewSpec _lastSpec;
        private readonly Dictionary<Control, bool> _visibleRequested = new Dictionary<Control, bool>();

        public event EventHandler SubmitRequested;

        public RequestWindow(bool spanish)
        {
            _spanish = spanish;
            Text = Brand.Name;
            if (Brand.WindowIcon != null) { Icon = Brand.WindowIcon; }
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            TopMost = true;
            Font = SystemFonts.MessageBoxFont;
            AutoScaleMode = AutoScaleMode.None;
            _boldFont = new Font(SystemFonts.MessageBoxFont, FontStyle.Bold);

            _nameLabel = new Label();
            _nameLabel.Name = "name";
            _nameLabel.AutoSize = false;
            _nameLabel.UseMnemonic = false;
            _nameLabel.Font = _boldFont;

            _bodyLabel = new Label();
            _bodyLabel.Name = "body";
            _bodyLabel.AutoSize = false;
            _bodyLabel.UseMnemonic = false;
            _bodyLabel.Font = SystemFonts.MessageBoxFont;

            _noteBox = new TextBox();
            _noteBox.Name = "note";
            _noteBox.Multiline = true;
            _noteBox.ReadOnly = true;
            _noteBox.WordWrap = true;
            _noteBox.BorderStyle = BorderStyle.FixedSingle;
            _noteBox.Font = SystemFonts.MessageBoxFont;
            _noteBox.TabStop = true;

            _reasonLabel = new Label();
            _reasonLabel.Name = "reasonLabel";
            _reasonLabel.AutoSize = false;
            _reasonLabel.UseMnemonic = false;
            _reasonLabel.Font = SystemFonts.MessageBoxFont;
            _reasonLabel.Text = TrayLogic.Text("window-reason-label", spanish);

            _reasonBox = new TextBox();
            _reasonBox.Name = "reasonBox";
            _reasonBox.Multiline = true;
            _reasonBox.AcceptsReturn = true;
            _reasonBox.WordWrap = true;
            _reasonBox.MaxLength = 200;
            _reasonBox.ScrollBars = ScrollBars.Vertical;
            _reasonBox.Font = SystemFonts.MessageBoxFont;
            _reasonBox.TabStop = true;
            _reasonBox.HideSelection = false;

            _exampleLabel = new Label();
            _exampleLabel.Name = "example";
            _exampleLabel.AutoSize = false;
            _exampleLabel.UseMnemonic = false;
            _exampleLabel.Font = SystemFonts.MessageBoxFont;
            _exampleLabel.Text = TrayLogic.Text("window-reason-example", spanish);

            _errorLabel = new Label();
            _errorLabel.Name = "error";
            _errorLabel.AutoSize = false;
            _errorLabel.UseMnemonic = false;
            _errorLabel.Font = SystemFonts.MessageBoxFont;
            _errorLabel.ForeColor = Color.Firebrick;

            _cancelButton = new Button();
            _cancelButton.Name = "cancel";
            _cancelButton.Text = TrayLogic.Text("window-cancel", spanish);
            _cancelButton.Font = SystemFonts.MessageBoxFont;
            _cancelButton.AutoSize = false;
            _cancelButton.Click += delegate(object s, EventArgs e) { Close(); };

            _requestButton = new Button();
            _requestButton.Name = "request";
            _requestButton.Text = TrayLogic.Text("window-request", spanish);
            _requestButton.Font = SystemFonts.MessageBoxFont;
            _requestButton.AutoSize = false;
            _requestButton.Click += delegate(object s, EventArgs e)
            {
                if (_lastSpec == null || !_lastSpec.ButtonsEnabled) { return; }
                EventHandler handler = SubmitRequested;
                if (handler != null) { handler(this, EventArgs.Empty); }
            };

            _requestAgainButton = new Button();
            _requestAgainButton.Name = "requestAgain";
            _requestAgainButton.Text = TrayLogic.Text("window-request-again", spanish);
            _requestAgainButton.Font = SystemFonts.MessageBoxFont;
            _requestAgainButton.AutoSize = false;
            _requestAgainButton.Click += delegate(object s, EventArgs e)
            {
                if (_lastSpec == null || !_lastSpec.ShowRequestAgainButton) { return; }
                SetRequestAgain(true);
            };

            _closeButton = new Button();
            _closeButton.Name = "close";
            _closeButton.Text = TrayLogic.Text("window-close", spanish);
            _closeButton.Font = SystemFonts.MessageBoxFont;
            _closeButton.AutoSize = false;
            _closeButton.Click += delegate(object s, EventArgs e) { Close(); };

            SetControlShown(_nameLabel, false);
            SetControlShown(_bodyLabel, false);
            SetControlShown(_noteBox, false);
            SetControlShown(_reasonLabel, false);
            SetControlShown(_reasonBox, false);
            SetControlShown(_exampleLabel, false);
            SetControlShown(_errorLabel, false);
            SetControlShown(_cancelButton, false);
            SetControlShown(_requestButton, false);
            SetControlShown(_requestAgainButton, false);
            SetControlShown(_closeButton, false);

            Controls.Add(_nameLabel);
            Controls.Add(_bodyLabel);
            Controls.Add(_noteBox);
            Controls.Add(_reasonLabel);
            Controls.Add(_reasonBox);
            Controls.Add(_exampleLabel);
            Controls.Add(_errorLabel);
            Controls.Add(_cancelButton);
            Controls.Add(_requestButton);
            Controls.Add(_requestAgainButton);
            Controls.Add(_closeButton);
        }

        public AppTarget CurrentApp { get { return _app; } }
        public string ReasonText { get { return _reasonBox.Text; } }
        public bool IsRequestAgain { get { return _requestAgain; } }
        public bool IsFormVisibleAndEditable { get { return _lastSpec != null && _lastSpec.FormVisibleEditable; } }
        public string CurrentState { get { return _state; } }

        public void ResetForApp(AppTarget app)
        {
            _app = TrayLogic.CopyTarget(app);
            _reasonBox.Text = "";
            _reasonBox.SelectionStart = 0;
            _errorKey = "";
            _requestAgain = false;
            _state = "";
            _note = "";
            _lastFingerprint = "";
            _lastSpec = null;
        }

        private static bool ShowsForm(string state, bool requestAgain)
        {
            string normalized = (state ?? "").Trim().ToLowerInvariant();
            return normalized == "blocked" || normalized == "unanswered" ||
                (normalized == "rejected" && requestAgain);
        }

        public void SetError(string errorKey)
        {
            string normalized = errorKey ?? "";
            if (normalized.Length > 0 && !ShowsForm(_state, _requestAgain)) { normalized = ""; }
            if (string.Equals(_errorKey, normalized, StringComparison.Ordinal)) { return; }
            _errorKey = normalized;
            Render();
        }

        public void SetRequestAgain(bool value)
        {
            if (_requestAgain == value) { return; }
            _requestAgain = value;
            if (value || !ShowsForm(_state, _requestAgain)) { _errorKey = ""; }
            Render();
        }

        public void ClearReason()
        {
            if (_reasonBox.Text.Length == 0) { return; }
            _reasonBox.Text = "";
            _reasonBox.SelectionStart = 0;
        }

        public void UpdateState(string state, string note)
        {
            string normalized = (state ?? "").Trim().ToLowerInvariant();
            if (normalized == "pending" || normalized == "approved-on-way" || normalized == "approved" ||
                normalized == "never-approvable" || normalized == "already-allowed" || normalized == "unsigned")
            {
                _requestAgain = false;
            }
            _state = normalized;
            _note = note ?? "";
            if (!ShowsForm(_state, _requestAgain)) { _errorKey = ""; }
            Render();
        }

        private void Render()
        {
            RequestViewSpec spec = TrayLogic.BuildRequestView(_state, _requestAgain, _note, _errorKey, _spanish);
            string appName = TrayLogic.GetTargetDisplayName(_app);
            string fingerprint = (TrayLogic.GetAppKey(_app) ?? "") + "\u001f" + appName + "\u001f" + _state + "\u001f" +
                (_requestAgain ? "1" : "0") + "\u001f" + _note + "\u001f" + _errorKey + "\u001f" + (_spanish ? "1" : "0");
            if (_lastSpec != null && string.Equals(fingerprint, _lastFingerprint, StringComparison.Ordinal)) { return; }
            bool formToForm = _lastSpec != null && _lastSpec.FormVisibleEditable && spec.FormVisibleEditable;
            _lastFingerprint = fingerprint;
            _lastSpec = spec;

            SuspendLayout();
            int clientWidth = WindowClientWidth;
            int contentWidth = clientWidth - 2 * PaddingSize;
            int y = PaddingSize;

            SetControlShown(_nameLabel, true);
            _nameLabel.Font = _boldFont;
            _nameLabel.UseMnemonic = false;
            string wrappedName = WrapText(TrayLogic.FormatWindowName(appName), _boldFont, contentWidth);
            _nameLabel.Text = wrappedName;
            int nameHeight = LabelHeight(_nameLabel, _boldFont, contentWidth);
            _nameLabel.Bounds = new Rectangle(PaddingSize, y, contentWidth, nameHeight);
            y += nameHeight + Gap;

            SetControlShown(_bodyLabel, true);
            _bodyLabel.Font = SystemFonts.MessageBoxFont;
            _bodyLabel.UseMnemonic = false;
            string wrappedBody = WrapText(spec.BodyText, _bodyLabel.Font, contentWidth);
            _bodyLabel.Text = wrappedBody;
            int bodyHeight = LabelHeight(_bodyLabel, _bodyLabel.Font, contentWidth);
            _bodyLabel.Bounds = new Rectangle(PaddingSize, y, contentWidth, bodyHeight);
            y += bodyHeight + Gap;

            if (spec.ShowNote)
            {
                SetControlShown(_noteBox, true);
                _noteBox.Font = SystemFonts.MessageBoxFont;
                _noteBox.Text = spec.NoteText;
                int noteContentWidth = contentWidth - 8;
                string wrappedNote = WrapText(spec.NoteText, _noteBox.Font, noteContentWidth);
                int naturalHeight = MeasureWrappedHeight(wrappedNote, _noteBox.Font, noteContentWidth);
                int maxNoteHeight = _noteBox.Font.Height * 6 + 6;
                int noteHeight = Math.Min(naturalHeight + 6, maxNoteHeight);
                if (noteHeight < _noteBox.Font.Height + 6) { noteHeight = _noteBox.Font.Height + 6; }
                _noteBox.ScrollBars = naturalHeight + 6 > maxNoteHeight ? ScrollBars.Vertical : ScrollBars.None;
                _noteBox.Bounds = new Rectangle(PaddingSize, y, contentWidth, noteHeight);
                y += noteHeight + Gap;
            }
            else
            {
                SetControlShown(_noteBox, false);
                _noteBox.Text = "";
            }

            if (spec.ShowReason)
            {
                SetControlShown(_reasonLabel, true);
                _reasonLabel.Font = SystemFonts.MessageBoxFont;
                _reasonLabel.UseMnemonic = false;
                string wrappedLabel = WrapText(TrayLogic.Text("window-reason-label", _spanish), _reasonLabel.Font, contentWidth);
                _reasonLabel.Text = wrappedLabel;
                int reasonLabelHeight = LabelHeight(_reasonLabel, _reasonLabel.Font, contentWidth);
                _reasonLabel.Bounds = new Rectangle(PaddingSize, y, contentWidth, reasonLabelHeight);
                y += reasonLabelHeight + 4;

                SetControlShown(_reasonBox, true);
                _reasonBox.Enabled = spec.FieldsEnabled;
                _reasonBox.Font = SystemFonts.MessageBoxFont;
                _reasonBox.TabStop = spec.FieldsEnabled;
                int reasonHeight = _reasonBox.Font.Height * 3 + 10;
                _reasonBox.Bounds = new Rectangle(PaddingSize, y, contentWidth, reasonHeight);
                y += reasonHeight + 4;

                SetControlShown(_exampleLabel, true);
                _exampleLabel.Font = SystemFonts.MessageBoxFont;
                _exampleLabel.UseMnemonic = false;
                string wrappedExample = WrapText(TrayLogic.Text("window-reason-example", _spanish), _exampleLabel.Font, contentWidth);
                _exampleLabel.Text = wrappedExample;
                int exampleHeight = LabelHeight(_exampleLabel, _exampleLabel.Font, contentWidth);
                _exampleLabel.Bounds = new Rectangle(PaddingSize, y, contentWidth, exampleHeight);
                y += exampleHeight + Gap;
            }
            else
            {
                SetControlShown(_reasonLabel, false);
                SetControlShown(_reasonBox, false);
                _reasonBox.Enabled = false;
                SetControlShown(_exampleLabel, false);
            }

            if (spec.ShowError)
            {
                SetControlShown(_errorLabel, true);
                _errorLabel.Font = SystemFonts.MessageBoxFont;
                _errorLabel.UseMnemonic = false;
                string wrappedError = WrapText(spec.ErrorText, _errorLabel.Font, contentWidth);
                _errorLabel.Text = wrappedError;
                int errorHeight = LabelHeight(_errorLabel, _errorLabel.Font, contentWidth);
                _errorLabel.Bounds = new Rectangle(PaddingSize, y, contentWidth, errorHeight);
                y += errorHeight + Gap;
            }
            else
            {
                SetControlShown(_errorLabel, false);
            }

            SetControlShown(_cancelButton, spec.ShowCancelButton);
            SetControlShown(_requestButton, spec.ShowRequestButton);
            SetControlShown(_requestAgainButton, spec.ShowRequestAgainButton);
            SetControlShown(_closeButton, spec.ShowCloseButton);
            _cancelButton.Enabled = spec.ButtonsEnabled;
            _requestButton.Enabled = spec.ButtonsEnabled;
            _requestAgainButton.Enabled = spec.ShowRequestAgainButton;
            _closeButton.Enabled = spec.ShowCloseButton;

            int buttonHeight = Math.Max(30, SystemFonts.MessageBoxFont.Height + 10);
            if (spec.ShowCancelButton || spec.ShowRequestButton)
            {
                int cancelWidth = ButtonWidth(_cancelButton);
                int requestWidth = ButtonWidth(_requestButton);
                int totalWidth = cancelWidth + Gap + requestWidth;
                int left = clientWidth - PaddingSize - totalWidth;
                _cancelButton.Bounds = new Rectangle(left, y, cancelWidth, buttonHeight);
                _requestButton.Bounds = new Rectangle(left + cancelWidth + Gap, y, requestWidth, buttonHeight);
                y += buttonHeight;
            }
            else if (spec.ShowRequestAgainButton && spec.ShowCloseButton)
            {
                int againWidth = ButtonWidth(_requestAgainButton);
                int closeWidth = ButtonWidth(_closeButton);
                int totalWidth = againWidth + Gap + closeWidth;
                int left = clientWidth - PaddingSize - totalWidth;
                _requestAgainButton.Bounds = new Rectangle(left, y, againWidth, buttonHeight);
                _closeButton.Bounds = new Rectangle(left + againWidth + Gap, y, closeWidth, buttonHeight);
                y += buttonHeight;
            }
            else if (spec.ShowCloseButton)
            {
                int closeWidth = ButtonWidth(_closeButton);
                int left = clientWidth - PaddingSize - closeWidth;
                _closeButton.Bounds = new Rectangle(left, y, closeWidth, buttonHeight);
                y += buttonHeight;
            }

            int tab = 0;
            if (IsControlShown(_noteBox)) { _noteBox.TabIndex = tab++; }
            if (IsControlShown(_reasonBox)) { _reasonBox.TabIndex = tab++; }
            if (IsControlShown(_cancelButton)) { _cancelButton.TabIndex = tab++; }
            if (IsControlShown(_requestButton)) { _requestButton.TabIndex = tab++; }
            if (IsControlShown(_requestAgainButton)) { _requestAgainButton.TabIndex = tab++; }
            if (IsControlShown(_closeButton)) { _closeButton.TabIndex = tab++; }

            ClientSize = new Size(clientWidth, y + PaddingSize);
            if (spec.CancelKind == "cancel") { CancelButton = _cancelButton; }
            else if (spec.CancelKind == "close") { CancelButton = _closeButton; }
            else { CancelButton = null; }
            AcceptButton = null;

            if (!formToForm)
            {
                if (spec.FocusReason && spec.FieldsEnabled) { SetActiveControlSafe(_reasonBox); }
                else if (spec.FocusClose && spec.ShowCloseButton) { SetActiveControlSafe(_closeButton); }
            }
            ResumeLayout(false);
        }

        private void SetControlShown(Control control, bool visible)
        {
            _visibleRequested[control] = visible;
            control.Visible = visible;
        }

        internal bool IsControlShown(Control control)
        {
            if (control == null) { return false; }
            bool visible;
            return _visibleRequested.TryGetValue(control, out visible) && visible;
        }

        private int ButtonWidth(Button button)
        {
            int width = MeasureSingleLineWidth(button.Text, button.Font) + 24;
            return Math.Max(72, width);
        }

        internal static int LabelHeight(Label label, Font font, int maxWidth)
        {
            label.Font = font;
            int measured = MeasureWrappedHeight(label.Text, font, maxWidth);
            int preferred = label.GetPreferredSize(new Size(maxWidth, 0)).Height + 2;
            return Math.Max(measured, preferred);
        }

        private void SetActiveControlSafe(Control control)
        {
            try
            {
                ActiveControl = control;
                if (Visible && control != null && control.CanFocus) { control.Focus(); }
            }
            catch { }
        }

        protected override void OnShown(EventArgs e)
        {
            base.OnShown(e);
            if (_lastSpec == null) { return; }
            if (_lastSpec.FocusReason && _lastSpec.FieldsEnabled)
            {
                SetActiveControlSafe(_reasonBox);
                try { _reasonBox.Focus(); } catch { }
            }
            else if (_lastSpec.FocusClose && _lastSpec.ShowCloseButton)
            {
                SetActiveControlSafe(_closeButton);
                try { _closeButton.Focus(); } catch { }
            }
        }

        protected override void Dispose(bool disposing)
        {
            base.Dispose(disposing);
            if (disposing && _boldFont != null) { _boldFont.Dispose(); }
        }

        internal static int MeasureSingleLineWidth(string text, Font font)
        {
            if (string.IsNullOrEmpty(text)) { return 0; }
            Size size = TextRenderer.MeasureText(text, font, new Size(100000, 100000), TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
            return size.Width;
        }

        internal static int MeasureWrappedHeight(string text, Font font, int maxWidth)
        {
            if (string.IsNullOrEmpty(text)) { return font.Height + 2; }
            Size size = TextRenderer.MeasureText(text, font, new Size(maxWidth, 100000), TextFormatFlags.NoPrefix | TextFormatFlags.WordBreak);
            return Math.Max(font.Height, size.Height) + 2;
        }

        private static void WrapWords(string paragraph, Font font, int maxWidth, List<string> lines)
        {
            string[] words = paragraph.Split(new char[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < words.Length; i++)
            {
                string word = words[i];
                if (lines.Count > 0 && lines[lines.Count - 1].Length > 0)
                {
                    string candidate = lines[lines.Count - 1] + " " + word;
                    if (MeasureSingleLineWidth(candidate, font) <= maxWidth)
                    {
                        lines[lines.Count - 1] = candidate;
                        continue;
                    }
                }
                string remaining = word;
                while (remaining.Length > 0)
                {
                    if (MeasureSingleLineWidth(remaining, font) <= maxWidth)
                    {
                        lines.Add(remaining);
                        break;
                    }
                    int take = 0;
                    for (int len = 1; len <= remaining.Length; len++)
                    {
                        if (MeasureSingleLineWidth(remaining.Substring(0, len), font) > maxWidth) { break; }
                        take = len;
                    }
                    if (take >= remaining.Length)
                    {
                        lines.Add(remaining);
                        break;
                    }
                    if (take < 1) { take = 1; }
                    if (take < remaining.Length && take > 1 &&
                        char.IsHighSurrogate(remaining[take - 1]) && char.IsLowSurrogate(remaining[take]))
                    {
                        take--;
                    }
                    lines.Add(remaining.Substring(0, take));
                    remaining = remaining.Substring(take);
                }
            }
        }

        internal static string WrapText(string text, Font font, int maxWidth)
        {
            if (string.IsNullOrEmpty(text)) { return ""; }
            if (maxWidth <= 0) { return text; }
            List<string> lines = new List<string>();
            string normalized = text.Replace("\r\n", "\n").Replace('\r', '\n');
            string[] paragraphs = normalized.Split('\n');
            for (int p = 0; p < paragraphs.Length; p++)
            {
                if (paragraphs[p].Length == 0)
                {
                    lines.Add("");
                    continue;
                }
                List<string> paragraphLines = new List<string>();
                WrapWords(paragraphs[p], font, maxWidth, paragraphLines);
                lines.AddRange(paragraphLines);
            }
            return string.Join("\n", lines.ToArray());
        }
    }

    internal sealed class CountdownWindow : Form
    {
        private const int WindowClientWidth = 640;
        private const int PaddingSize = 16;
        private const int Gap = 8;
        private const int RowGap = 6;
        private const int WsExTopMost = 0x00000008;
        private const int SwShowNoActivate = 4;

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        private sealed class RowView
        {
            public CountdownRow Row;
            public Label TimeLabel;
        }

        private readonly bool _spanish;
        private readonly int _usableHeight;
        private readonly Action<AppTarget> _openApp;
        private readonly Font _boldFont;
        private readonly Label _headingLabel;
        private readonly Label _introLabel;
        private readonly Panel _scroll;
        private readonly List<RowView> _rowViews = new List<RowView>();
        private List<CountdownRow> _rows = new List<CountdownRow>();
        private bool _rowsBuilt = false;
        private string _lastSignature = "";
        private bool _restoreArmed = false;
        private bool _hasRestoreState = false;
        private bool _codeClosing = false;
        private int _layoutClientHeight = 0;
        private bool _applyingLayout = false;

        public CountdownWindow(bool spanish, int usableHeight, Action<AppTarget> openApp)
        {
            _spanish = spanish;
            _usableHeight = usableHeight > 0 ? usableHeight : 768;
            _openApp = openApp;
            Text = TrayLogic.FormatCountdownWindowTitle("", spanish);
            if (Brand.WindowIcon != null) { Icon = Brand.WindowIcon; }
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = true;
            StartPosition = FormStartPosition.CenterScreen;
            ShowInTaskbar = true;
            Font = SystemFonts.MessageBoxFont;
            AutoScaleMode = AutoScaleMode.None;
            _boldFont = new Font(SystemFonts.MessageBoxFont, FontStyle.Bold);

            _headingLabel = new Label();
            _headingLabel.Name = "heading";
            _headingLabel.AutoSize = false;
            _headingLabel.UseMnemonic = false;
            _headingLabel.Font = _boldFont;
            _headingLabel.Text = TrayLogic.Text("countdown-title", spanish);

            _introLabel = new Label();
            _introLabel.Name = "intro";
            _introLabel.AutoSize = false;
            _introLabel.UseMnemonic = false;
            _introLabel.Font = SystemFonts.MessageBoxFont;
            _introLabel.Text = TrayLogic.Text("countdown-header", spanish);

            _scroll = new Panel();
            _scroll.Name = "scroll";
            _scroll.AutoScroll = true;
            _scroll.HorizontalScroll.Enabled = false;

            Controls.Add(_headingLabel);
            Controls.Add(_introLabel);
            Controls.Add(_scroll);
        }

        internal Panel ScrollPanel { get { return _scroll; } }
        internal List<CountdownRow> Rows { get { return _rows; } }
        internal bool RestoreArmed { get { return _restoreArmed; } }

        protected override bool ShowWithoutActivation
        {
            get { return true; }
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                cp.ExStyle |= WsExTopMost;
                return cp;
            }
        }

        protected override void OnResize(EventArgs e)
        {
            base.OnResize(e);
            if (!_applyingLayout && WindowState == FormWindowState.Normal && _layoutClientHeight > 0)
            {
                ApplyClientSize(_layoutClientHeight);
            }
        }

        private void ApplyClientSize(int height)
        {
            _applyingLayout = true;
            try { ClientSize = new Size(WindowClientWidth, height); }
            finally { _applyingLayout = false; }
        }

        internal bool KeepsFocusOnShow { get { return ShowWithoutActivation; } }
        internal bool UsesTopMostStyle { get { return (CreateParams.ExStyle & WsExTopMost) != 0; } }

        internal bool HandleClosing(CloseReason reason)
        {
            if (reason == CloseReason.UserClosing && !_codeClosing)
            {
                if (WindowState != FormWindowState.Minimized) { WindowState = FormWindowState.Minimized; }
                return true;
            }
            return false;
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            if (HandleClosing(e.CloseReason))
            {
                e.Cancel = true;
                return;
            }
            base.OnFormClosing(e);
        }

        public void CloseByCode()
        {
            _codeClosing = true;
            try
            {
                if (IsHandleCreated) { Close(); }
                else { Dispose(); }
            }
            finally
            {
                _codeClosing = false;
            }
        }

        public void SetRows(List<CountdownRow> rows)
        {
            List<CountdownRow> incoming = new List<CountdownRow>();
            if (rows != null)
            {
                for (int i = 0; i < rows.Count; i++)
                {
                    if (rows[i] != null) { incoming.Add(rows[i]); }
                }
            }
            _rows = incoming;
            StringBuilder builder = new StringBuilder();
            for (int i = 0; i < _rows.Count; i++)
            {
                CountdownRow row = _rows[i];
                builder.Append(TrayLogic.GetAppKey(row.App));
                builder.Append("\u001f");
                builder.Append(row.DisplayName ?? "");
                builder.Append("\u001f");
                builder.Append(row.DeadlineUtc.ToString("o", CultureInfo.InvariantCulture));
                builder.Append("\u001f");
                builder.Append(row.ButtonKind ?? "");
                builder.Append("\u001f");
                builder.Append(row.ButtonTextKey ?? "");
                builder.Append("|");
            }
            string signature = builder.ToString();
            if (_rowsBuilt && string.Equals(signature, _lastSignature, StringComparison.Ordinal)) { return; }
            _lastSignature = signature;
            _rowsBuilt = true;
            RebuildRows(incoming);
        }

        private void DisposeRowControls()
        {
            while (_scroll.Controls.Count > 0)
            {
                Control control = _scroll.Controls[0];
                _scroll.Controls.RemoveAt(0);
                control.Dispose();
            }
            _rowViews.Clear();
        }

        private void RebuildRows(List<CountdownRow> rows)
        {
            int savedScroll = 0;
            try { savedScroll = -_scroll.AutoScrollPosition.Y; } catch { savedScroll = 0; }
            try { _scroll.AutoScrollPosition = new Point(0, 0); } catch { }
            _scroll.SuspendLayout();
            DisposeRowControls();

            Font font = SystemFonts.MessageBoxFont;
            int clientWidth = WindowClientWidth;
            int contentWidth = clientWidth - 2 * PaddingSize;

            _headingLabel.Font = _boldFont;
            _headingLabel.Text = TrayLogic.Text("countdown-title", _spanish);
            int headingHeight = RequestWindow.LabelHeight(_headingLabel, _boldFont, contentWidth);
            _headingLabel.Bounds = new Rectangle(PaddingSize, PaddingSize, contentWidth, headingHeight);
            int headerY = PaddingSize + headingHeight + 4;

            _introLabel.Font = font;
            string introText = RequestWindow.WrapText(TrayLogic.Text("countdown-header", _spanish), font, contentWidth);
            _introLabel.Text = introText;
            int introHeight = RequestWindow.LabelHeight(_introLabel, font, contentWidth);
            _introLabel.Bounds = new Rectangle(PaddingSize, headerY, contentWidth, introHeight);
            int headerBottom = headerY + introHeight + Gap;

            int scrollWidth = clientWidth - 2 * PaddingSize;
            int rowWidth = scrollWidth - SystemInformation.VerticalScrollBarWidth - 4;
            int buttonColWidth = Math.Max(
                RequestWindow.MeasureSingleLineWidth(TrayLogic.Text("countdown-request", _spanish), font) + 28,
                Math.Max(
                    RequestWindow.MeasureSingleLineWidth(TrayLogic.Text("countdown-view-request", _spanish), font) + 28,
                    Math.Max(
                        RequestWindow.MeasureSingleLineWidth(TrayLogic.Text("countdown-see-why", _spanish), font) + 28,
                        Math.Max(
                            RequestWindow.MeasureSingleLineWidth(TrayLogic.Text("countdown-cannot-request", _spanish), font) + 8,
                            RequestWindow.MeasureSingleLineWidth(TrayLogic.Text("notice-title-approved", _spanish), font) + 8))));
            if (buttonColWidth < 120) { buttonColWidth = 120; }
            int timeColWidth = Math.Max(RequestWindow.MeasureSingleLineWidth("00:00", font) + 12, 48);
            int nameColWidth = rowWidth - timeColWidth - buttonColWidth - 2 * Gap;
            if (nameColWidth < 100) { nameColWidth = 100; }
            int buttonHeight = Math.Max(28, font.Height + 10);

            int y = 0;
            for (int i = 0; i < rows.Count; i++)
            {
                CountdownRow row = rows[i];
                string display = TrayLogic.SingleLine(row.DisplayName ?? "");
                string wrappedName = RequestWindow.WrapText(display, font, nameColWidth);
                string buttonText = TrayLogic.Text(row.ButtonTextKey ?? "", _spanish);
                bool hasButton = !string.Equals(row.ButtonKind, "none", StringComparison.OrdinalIgnoreCase);
                string wrappedNoButton = "";
                if (!hasButton)
                {
                    wrappedNoButton = RequestWindow.WrapText(buttonText, font, buttonColWidth - 4);
                }

                Label nameLabel = new Label();
                nameLabel.Name = "rowName" + i;
                nameLabel.AutoSize = false;
                nameLabel.UseMnemonic = false;
                nameLabel.Font = font;
                nameLabel.Text = wrappedName;
                int nameHeight = RequestWindow.LabelHeight(nameLabel, font, nameColWidth);

                Label timeLabel = new Label();
                timeLabel.Name = "rowTime" + i;
                timeLabel.AutoSize = false;
                timeLabel.UseMnemonic = false;
                timeLabel.Font = font;
                timeLabel.Text = "00:00";
                int timeHeight = RequestWindow.LabelHeight(timeLabel, font, timeColWidth);

                Label noButton = null;
                int noButtonHeight = 0;
                if (!hasButton)
                {
                    noButton = new Label();
                    noButton.Name = "rowCannot" + i;
                    noButton.AutoSize = false;
                    noButton.UseMnemonic = false;
                    noButton.Font = font;
                    noButton.Text = wrappedNoButton;
                    noButtonHeight = RequestWindow.LabelHeight(noButton, font, buttonColWidth - 4);
                }
                int rowHeight = Math.Max(nameHeight, Math.Max(timeHeight, Math.Max(buttonHeight, noButtonHeight)));

                nameLabel.Bounds = new Rectangle(0, y, nameColWidth, nameHeight);
                _scroll.Controls.Add(nameLabel);
                timeLabel.Bounds = new Rectangle(nameColWidth + Gap, y, timeColWidth, timeHeight);
                _scroll.Controls.Add(timeLabel);

                int buttonX = nameColWidth + Gap + timeColWidth + Gap;
                if (hasButton)
                {
                    Button button = new Button();
                    button.Name = "rowButton" + i;
                    button.AutoSize = false;
                    button.Font = font;
                    button.Text = buttonText;
                    button.Bounds = new Rectangle(buttonX, y, buttonColWidth, buttonHeight);
                    AppTarget captured = row.App;
                    button.Click += delegate(object s, EventArgs e)
                    {
                        Action<AppTarget> callback = _openApp;
                        if (callback != null && captured != null) { callback(captured); }
                    };
                    _scroll.Controls.Add(button);
                }
                else
                {
                    noButton.Bounds = new Rectangle(buttonX, y, buttonColWidth, noButtonHeight);
                    _scroll.Controls.Add(noButton);
                }

                RowView view = new RowView();
                view.Row = row;
                view.TimeLabel = timeLabel;
                _rowViews.Add(view);
                y += rowHeight + RowGap;
            }
            int contentHeight = y > 0 ? y - RowGap : 0;

            int frameHeight = SizeFromClientSize(new Size(WindowClientWidth, 100)).Height - 100;
            if (frameHeight < 0) { frameHeight = 0; }
            int headerHeight = headerBottom + PaddingSize;
            CountdownLayout layout = TrayLogic.ComputeCountdownLayout(headerHeight, contentHeight, _usableHeight, frameHeight);
            _layoutClientHeight = layout.ClientHeight;
            ApplyClientSize(layout.ClientHeight);
            _scroll.Bounds = new Rectangle(PaddingSize, headerBottom, scrollWidth, layout.ScrollHeight);
            _scroll.AutoScrollMinSize = new Size(0, contentHeight);
            _scroll.ResumeLayout(true);
            if (savedScroll > 0)
            {
                try { _scroll.AutoScrollPosition = new Point(0, savedScroll); } catch { }
            }
        }

        public void UpdateTime(DateTime now)
        {
            if (_rows == null || _rows.Count == 0)
            {
                Text = TrayLogic.FormatCountdownWindowTitle("", _spanish);
                return;
            }
            DateTime nearest = DateTime.MaxValue;
            for (int i = 0; i < _rows.Count; i++)
            {
                if (_rows[i].DeadlineUtc < nearest) { nearest = _rows[i].DeadlineUtc; }
            }
            TimeSpan nearestRemaining = nearest > now ? nearest - now : TimeSpan.Zero;
            string countdown = TrayLogic.FormatCountdown(nearestRemaining);
            Text = TrayLogic.FormatCountdownWindowTitle(countdown, _spanish);
            for (int i = 0; i < _rowViews.Count; i++)
            {
                RowView view = _rowViews[i];
                TimeSpan remaining = view.Row.DeadlineUtc > now ? view.Row.DeadlineUtc - now : TimeSpan.Zero;
                view.TimeLabel.Text = TrayLogic.FormatCountdown(remaining);
            }
            int remainingSeconds = (int)Math.Ceiling(nearestRemaining.TotalSeconds);
            if (remainingSeconds < 0) { remainingSeconds = 0; }
            if (!_hasRestoreState)
            {
                _restoreArmed = TrayLogic.InitialRestoreArmed(remainingSeconds);
                _hasRestoreState = true;
            }
            bool minimized = WindowState == FormWindowState.Minimized;
            RestoreDecision decision = TrayLogic.UpdateRestore(_restoreArmed, remainingSeconds, minimized);
            _restoreArmed = decision.Armed;
            if (decision.Restore && WindowState == FormWindowState.Minimized)
            {
                ShowWindow(Handle, SwShowNoActivate);
                if (_layoutClientHeight > 0 && WindowState == FormWindowState.Normal)
                {
                    ApplyClientSize(_layoutClientHeight);
                }
            }
        }

        protected override void Dispose(bool disposing)
        {
            base.Dispose(disposing);
            if (disposing && _boldFont != null) { _boldFont.Dispose(); }
        }
    }

    internal static class UiSelfTest
    {
        private static bool Fail(bool spanish, string state, string control, string detail)
        {
            Console.Error.WriteLine("ui self-test [language=" + (spanish ? "es" : "en") + "] [state=" + state +
                "] [control=" + control + "]: " + detail);
            return false;
        }

        private static int GetInt(JsonObject obj, string key, int fallback)
        {
            if (obj == null) { return fallback; }
            object value = obj.Get(key);
            if (value == null) { return fallback; }
            try { return Convert.ToInt32(value, CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }

        public static bool Run(bool spanish, int usableHeight, JsonObject config)
        {
            int longNameLength = GetInt(config, "longNameLength", 120);
            int noteLength = GetInt(config, "noteLength", 500);
            List<int> counts = new List<int>();
            List<object> rawCounts = config == null ? null : config.GetArray("countdownRowCounts");
            if (rawCounts != null)
            {
                for (int i = 0; i < rawCounts.Count; i++)
                {
                    try { counts.Add(Convert.ToInt32(rawCounts[i], CultureInfo.InvariantCulture)); }
                    catch { }
                }
            }
            if (counts.Count == 0)
            {
                counts.Add(1);
                counts.Add(5);
                counts.Add(12);
            }
            List<string> states = new List<string>();
            List<object> rawStates = config == null ? null : config.GetArray("requestStates");
            if (rawStates != null)
            {
                for (int i = 0; i < rawStates.Count; i++)
                {
                    string token = Convert.ToString(rawStates[i], CultureInfo.InvariantCulture);
                    if (!string.IsNullOrEmpty(token)) { states.Add(token); }
                }
            }
            if (states.Count == 0)
            {
                states.Add("blocked");
                states.Add("unanswered");
                states.Add("rejected");
                states.Add("rejected-again");
                states.Add("pending");
                states.Add("approved-on-way");
                states.Add("approved");
                states.Add("unsigned");
                states.Add("never-approvable");
                states.Add("already-allowed");
                states.Add("sending");
            }
            try
            {
                if (!TestBrandIcon(spanish, usableHeight)) { return false; }
                if (!TestRequestWindow(spanish, longNameLength, noteLength, states)) { return false; }
                if (!TestCountdownWindow(spanish, usableHeight, counts)) { return false; }
                if (!TestCountdownLayoutRefresh(spanish, usableHeight)) { return false; }
                if (!TestCountdownClose(spanish, usableHeight)) { return false; }
                return true;
            }
            catch (Exception ex)
            {
                return Fail(spanish, "general", "window", "exception " + ex.GetType().Name);
            }
        }

        private static bool TestBrandIcon(bool spanish, int usableHeight)
        {
            bool hasResource = Brand.HasIconResource();
            Icon icon16 = null;
            Icon icon32 = null;
            RequestWindow requestWindow = null;
            CountdownWindow countdownWindow = null;
            try
            {
                icon16 = Brand.CreateIcon(new Size(16, 16));
                icon32 = Brand.CreateIcon(new Size(32, 32));
                Icon shared = Brand.WindowIcon;
                if (hasResource)
                {
                    if (icon16 == null) { return Fail(spanish, "brand-icon", "icon16", "CreateIcon(16) returned null"); }
                    if (icon32 == null) { return Fail(spanish, "brand-icon", "icon32", "CreateIcon(32) returned null"); }
                    if (shared == null) { return Fail(spanish, "brand-icon", "window-icon", "WindowIcon returned null"); }
                }
                else
                {
                    if (icon16 != null) { return Fail(spanish, "brand-icon", "icon16", "CreateIcon(16) must be null without a resource"); }
                    if (icon32 != null) { return Fail(spanish, "brand-icon", "icon32", "CreateIcon(32) must be null without a resource"); }
                    if (shared != null) { return Fail(spanish, "brand-icon", "window-icon", "WindowIcon must be null without a resource"); }
                }
                requestWindow = new RequestWindow(spanish);
                countdownWindow = new CountdownWindow(spanish, usableHeight, delegate(AppTarget target) { });
                if (hasResource)
                {
                    if (!object.ReferenceEquals(requestWindow.Icon, shared))
                    {
                        return Fail(spanish, "brand-icon", "request-window", "window icon must equal Brand.WindowIcon");
                    }
                    if (!object.ReferenceEquals(countdownWindow.Icon, shared))
                    {
                        return Fail(spanish, "brand-icon", "countdown-window", "window icon must equal Brand.WindowIcon");
                    }
                }
                return true;
            }
            finally
            {
                if (icon16 != null) { icon16.Dispose(); }
                if (icon32 != null) { icon32.Dispose(); }
                if (requestWindow != null) { requestWindow.Dispose(); }
                if (countdownWindow != null) { countdownWindow.Dispose(); }
            }
        }

        private static Control FindControl(Control owner, string name)
        {
            if (owner == null) { return null; }
            for (int i = 0; i < owner.Controls.Count; i++)
            {
                if (string.Equals(owner.Controls[i].Name, name, StringComparison.Ordinal)) { return owner.Controls[i]; }
            }
            return null;
        }

        private static bool CheckTextFits(bool spanish, string state, Control control)
        {
            if (control == null || string.IsNullOrEmpty(control.Text)) { return true; }
            if (control is TextBox) { return true; }
            if (control is Label)
            {
                int width = control.ClientSize.Width;
                if (width <= 0) { return Fail(spanish, state, control.Name, "zero width"); }
                Size needed = TextRenderer.MeasureText(control.Text, control.Font, new Size(width, 100000),
                    TextFormatFlags.NoPrefix | TextFormatFlags.WordBreak);
                if (needed.Height > control.ClientSize.Height + 1)
                {
                    return Fail(spanish, state, control.Name, "text clipped in height " + needed.Height + " > " + control.ClientSize.Height);
                }
                int preferredHeight = control.GetPreferredSize(new Size(width, 0)).Height;
                if (preferredHeight > control.Height + 1)
                {
                    return Fail(spanish, state, control.Name, "text clipped by preferred height " + preferredHeight + " > " + control.Height);
                }
                string[] lines = control.Text.Split('\n');
                for (int i = 0; i < lines.Length; i++)
                {
                    if (lines[i].Length == 0) { continue; }
                    Size lineSize = TextRenderer.MeasureText(lines[i], control.Font, new Size(100000, 100000),
                        TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
                    if (lineSize.Width > width + 1)
                    {
                        return Fail(spanish, state, control.Name, "text clipped in width " + lineSize.Width + " > " + width);
                    }
                }
            }
            else if (control is Button)
            {
                Size needed = TextRenderer.MeasureText(control.Text, control.Font, new Size(100000, 100000),
                    TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
                if (needed.Width > control.ClientSize.Width + 1 || needed.Height > control.ClientSize.Height + 1)
                {
                    return Fail(spanish, state, control.Name, "button text does not fit " + needed.Width + "x" + needed.Height +
                        " in " + control.ClientSize.Width + "x" + control.ClientSize.Height);
                }
            }
            return true;
        }

        private static bool CheckBoundsAndOverlap(bool spanish, string state, Control container, List<Control> controls, bool checkVertical)
        {
            for (int i = 0; i < controls.Count; i++)
            {
                Control control = controls[i];
                Rectangle bounds = control.Bounds;
                if (bounds.Left < 0 || bounds.Top < 0 || bounds.Right > container.ClientSize.Width ||
                    (checkVertical && bounds.Bottom > container.ClientSize.Height))
                {
                    return Fail(spanish, state, control.Name, "outside the window: " + bounds.Width + "x" + bounds.Height +
                        " at " + bounds.X + "," + bounds.Y + " with window " + container.ClientSize.Width + "x" + container.ClientSize.Height);
                }
                if (bounds.Width <= 0 || bounds.Height <= 0)
                {
                    return Fail(spanish, state, control.Name, "visible control without size");
                }
                for (int j = 0; j < i; j++)
                {
                    if (bounds.IntersectsWith(controls[j].Bounds))
                    {
                        return Fail(spanish, state, control.Name, "overlaps with " + controls[j].Name);
                    }
                }
            }
            return true;
        }

        private static bool ValidateRequestWindow(bool spanish, string stateLabel, RequestWindow window,
            AppTarget app, string state, bool requestAgain, string note, string errorKey)
        {
            RequestViewSpec spec = TrayLogic.BuildRequestView(state, requestAgain, note, errorKey, spanish);
            if (!window.TopMost) { return Fail(spanish, stateLabel, "window", "TopMost must be true"); }
            if (window.FormBorderStyle != FormBorderStyle.FixedDialog) { return Fail(spanish, stateLabel, "window", "must be FixedDialog"); }
            if (window.MaximizeBox) { return Fail(spanish, stateLabel, "window", "must not be maximizable"); }
            if (window.MinimizeBox) { return Fail(spanish, stateLabel, "window", "must not be minimizable"); }
            if (window.AcceptButton != null) { return Fail(spanish, stateLabel, "window", "AcceptButton must be null"); }

            Control name = FindControl(window, "name");
            Control body = FindControl(window, "body");
            Control noteBox = FindControl(window, "note");
            Control reasonLabel = FindControl(window, "reasonLabel");
            Control reasonBox = FindControl(window, "reasonBox");
            Control example = FindControl(window, "example");
            Control error = FindControl(window, "error");
            Control cancel = FindControl(window, "cancel");
            Control request = FindControl(window, "request");
            Control requestAgainButton = FindControl(window, "requestAgain");
            Control close = FindControl(window, "close");
            if (name == null || body == null || noteBox == null || reasonLabel == null || reasonBox == null ||
                example == null || error == null || cancel == null || request == null ||
                requestAgainButton == null || close == null)
            {
                return Fail(spanish, stateLabel, "controls", "missing request window controls");
            }

            if (!window.IsControlShown(name) || !window.IsControlShown(body)) { return Fail(spanish, stateLabel, "name/body", "must be shown"); }
            if (window.IsControlShown(noteBox) != spec.ShowNote) { return Fail(spanish, stateLabel, "note", "shown expected " + spec.ShowNote); }
            if (window.IsControlShown(reasonLabel) != spec.ShowReason) { return Fail(spanish, stateLabel, "reasonLabel", "shown expected " + spec.ShowReason); }
            if (window.IsControlShown(reasonBox) != spec.ShowReason) { return Fail(spanish, stateLabel, "reasonBox", "shown expected " + spec.ShowReason); }
            if (window.IsControlShown(example) != spec.ShowReason) { return Fail(spanish, stateLabel, "example", "shown expected " + spec.ShowReason); }
            if (window.IsControlShown(error) != spec.ShowError) { return Fail(spanish, stateLabel, "error", "shown expected " + spec.ShowError); }
            if (window.IsControlShown(cancel) != spec.ShowCancelButton) { return Fail(spanish, stateLabel, "cancel", "shown expected " + spec.ShowCancelButton); }
            if (window.IsControlShown(request) != spec.ShowRequestButton) { return Fail(spanish, stateLabel, "request", "shown expected " + spec.ShowRequestButton); }
            if (window.IsControlShown(requestAgainButton) != spec.ShowRequestAgainButton) { return Fail(spanish, stateLabel, "requestAgain", "shown expected " + spec.ShowRequestAgainButton); }
            if (window.IsControlShown(close) != spec.ShowCloseButton) { return Fail(spanish, stateLabel, "close", "shown expected " + spec.ShowCloseButton); }

            if (reasonBox.Enabled != spec.FieldsEnabled) { return Fail(spanish, stateLabel, "reasonBox", "enabled expected " + spec.FieldsEnabled); }
            if (cancel.Enabled != spec.ButtonsEnabled) { return Fail(spanish, stateLabel, "cancel", "enabled expected " + spec.ButtonsEnabled); }
            if (request.Enabled != spec.ButtonsEnabled) { return Fail(spanish, stateLabel, "request", "enabled expected " + spec.ButtonsEnabled); }
            if (requestAgainButton.Enabled != spec.ShowRequestAgainButton) { return Fail(spanish, stateLabel, "requestAgain", "enabled expected " + spec.ShowRequestAgainButton); }
            if (close.Enabled != spec.ShowCloseButton) { return Fail(spanish, stateLabel, "close", "enabled expected " + spec.ShowCloseButton); }

            if (spec.CancelKind == "cancel")
            {
                if (window.CancelButton != cancel) { return Fail(spanish, stateLabel, "window", "CancelButton must be Cancel"); }
            }
            else if (spec.CancelKind == "close")
            {
                if (window.CancelButton != close) { return Fail(spanish, stateLabel, "window", "CancelButton must be Close"); }
            }
            else if (window.CancelButton != null)
            {
                return Fail(spanish, stateLabel, "window", "CancelButton must be null in sending");
            }

            Label[] labels = new Label[] { name as Label, body as Label, reasonLabel as Label, example as Label, error as Label };
            for (int i = 0; i < labels.Length; i++)
            {
                if (labels[i] != null && labels[i].UseMnemonic)
                {
                    return Fail(spanish, stateLabel, labels[i].Name, "UseMnemonic must be false");
                }
            }
            if (!((Label)name).Font.Bold) { return Fail(spanish, stateLabel, "name", "name must be bold"); }
            if (!string.Equals(((Label)body).Text.Replace("\n", " "), spec.BodyText, StringComparison.Ordinal))
            {
                return Fail(spanish, stateLabel, "body", "unexpected body text");
            }
            TextBox noteControl = (TextBox)noteBox;
            if (!noteControl.ReadOnly || !noteControl.Multiline) { return Fail(spanish, stateLabel, "note", "note must be read-only and multiline"); }
            if (!string.Equals(noteControl.Text, spec.NoteText, StringComparison.Ordinal))
            {
                return Fail(spanish, stateLabel, "note", "unexpected note text");
            }
            if (spec.ShowError && !string.Equals(((Label)error).Text.Replace("\n", " "), spec.ErrorText, StringComparison.Ordinal))
            {
                return Fail(spanish, stateLabel, "error", "unexpected error text");
            }

            if (spec.ShowError)
            {
                int minButtonTop = Int32.MaxValue;
                Control[] buttons = new Control[] { cancel, request, requestAgainButton, close };
                for (int i = 0; i < buttons.Length; i++)
                {
                    if (window.IsControlShown(buttons[i]) && buttons[i].Top < minButtonTop) { minButtonTop = buttons[i].Top; }
                }
                if (minButtonTop != Int32.MaxValue && error.Bottom > minButtonTop)
                {
                    return Fail(spanish, stateLabel, "error", "error must be above the buttons");
                }
            }

            List<Control> visible = new List<Control>();
            for (int i = 0; i < window.Controls.Count; i++)
            {
                if (window.IsControlShown(window.Controls[i])) { visible.Add(window.Controls[i]); }
            }
            if (!CheckBoundsAndOverlap(spanish, stateLabel, window, visible, true)) { return false; }
            for (int i = 0; i < visible.Count; i++)
            {
                if (!CheckTextFits(spanish, stateLabel, visible[i])) { return false; }
            }
            return true;
        }

        private static AppTarget SampleApp(string name)
        {
            AppTarget app = new AppTarget();
            app.PublisherName = "O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US";
            app.ProductName = "VISUAL STUDIO CODE";
            app.BinaryName = "Code.exe";
            app.DisplayName = name;
            return app;
        }

        private static bool RunRequestScenario(bool spanish, string stateLabel, AppTarget app,
            string state, bool requestAgain, string note, string errorKey,
            int longNoteLength, bool checkLongNote)
        {
            RequestWindow window = new RequestWindow(spanish);
            try
            {
                window.ResetForApp(app);
                window.UpdateState(state, note);
                if (requestAgain) { window.SetRequestAgain(true); }
                if (!string.IsNullOrEmpty(errorKey)) { window.SetError(errorKey); }
                if (!ValidateRequestWindow(spanish, stateLabel, window, app, state, requestAgain, note, errorKey)) { return false; }
                if (checkLongNote)
                {
                    Control noteBox = FindControl(window, "note");
                    if (noteBox == null || !window.IsControlShown(noteBox)) { return Fail(spanish, stateLabel, "note", "long note is not shown"); }
                    if (noteBox.Text.Length < longNoteLength)
                    {
                        return Fail(spanish, stateLabel, "note", "long note is incomplete: " + noteBox.Text.Length + " < " + longNoteLength);
                    }
                    if (!noteBox.Text.Contains(note))
                    {
                        return Fail(spanish, stateLabel, "note", "long note was altered");
                    }
                    if (((TextBox)noteBox).ScrollBars != ScrollBars.Vertical)
                    {
                        return Fail(spanish, stateLabel, "note", "long note must have a vertical scrollbar");
                    }
                    if (noteBox.Height > SystemFonts.MessageBoxFont.Height * 6 + 10)
                    {
                        return Fail(spanish, stateLabel, "note", "long note exceeds six lines of height");
                    }
                }
                return true;
            }
            finally
            {
                if (!window.IsDisposed) { window.Dispose(); }
            }
        }

        private static bool TestRequestWindow(bool spanish, int longNameLength, int noteLength, List<string> stateTokens)
        {
            AppTarget app = SampleApp("Visual Studio Code");
            for (int i = 0; i < stateTokens.Count; i++)
            {
                string token = stateTokens[i];
                string state = token;
                bool requestAgain = false;
                string note = "";
                if (string.Equals(token, "rejected-again", StringComparison.Ordinal))
                {
                    state = "rejected";
                    requestAgain = true;
                    note = "Teacher note";
                }
                else if (string.Equals(token, "rejected", StringComparison.Ordinal))
                {
                    note = "Teacher note";
                }
                if (!RunRequestScenario(spanish, token, app, state, requestAgain, note, "", noteLength, false))
                {
                    return false;
                }
            }

            if (longNameLength < 1) { longNameLength = 120; }
            StringBuilder withSpaces = new StringBuilder();
            while (withSpaces.Length < longNameLength)
            {
                if (withSpaces.Length > 0) { withSpaces.Append(' '); }
                withSpaces.Append("word");
            }
            string spacedName = withSpaces.ToString().Substring(0, longNameLength);
            if (!RunRequestScenario(spanish, "name-with-spaces", SampleApp(spacedName), "blocked", false, "", "", noteLength, false))
            {
                return false;
            }
            string noSpaceName = new string('W', longNameLength);
            if (!RunRequestScenario(spanish, "name-without-spaces", SampleApp(noSpaceName), "blocked", false, "", "", noteLength, false))
            {
                return false;
            }

            if (noteLength < 1) { noteLength = 500; }
            string longNote = new string('n', noteLength);
            if (!RunRequestScenario(spanish, "long-note", app, "rejected", false, longNote, "", noteLength, true))
            {
                return false;
            }

            string[] errorKeys = new string[] { "submit-error-no-connection", "submit-error-rate-limited", "submit-error-not-ready", "submit-error-other" };
            string longestKey = errorKeys[0];
            int longestLength = 0;
            for (int i = 0; i < errorKeys.Length; i++)
            {
                string text = TrayLogic.Text(errorKeys[i], spanish);
                if (text.Length > longestLength)
                {
                    longestLength = text.Length;
                    longestKey = errorKeys[i];
                }
            }
            if (!RunRequestScenario(spanish, "longest-error", app, "blocked", false, "", longestKey, noteLength, false))
            {
                return false;
            }

            RequestWindow preserve = new RequestWindow(spanish);
            try
            {
                preserve.ResetForApp(app);
                preserve.UpdateState("blocked", "");
                TextBox reasonBox = FindControl(preserve, "reasonBox") as TextBox;
                if (reasonBox == null) { return Fail(spanish, "form-to-form", "reasonBox", "missing reason box"); }
                Control cancelButton = FindControl(preserve, "cancel");
                if (cancelButton == null) { return Fail(spanish, "form-to-form", "cancel", "missing cancel button"); }
                reasonBox.Text = "Keep this reason";
                reasonBox.SelectionStart = 4;
                preserve.ActiveControl = cancelButton;
                preserve.UpdateState("unanswered", "");
                if (preserve.ActiveControl != cancelButton)
                {
                    return Fail(spanish, "form-to-form", "cancel", "ActiveControl changed when switching forms");
                }
                if (!string.Equals(reasonBox.Text, "Keep this reason", StringComparison.Ordinal))
                {
                    return Fail(spanish, "form-to-form", "reasonBox", "reason was cleared when switching forms");
                }
                if (reasonBox.SelectionStart != 4)
                {
                    return Fail(spanish, "form-to-form", "reasonBox", "caret moved when switching forms");
                }
            }
            finally
            {
                if (!preserve.IsDisposed) { preserve.Dispose(); }
            }

            RequestWindow failed = new RequestWindow(spanish);
            try
            {
                failed.ResetForApp(app);
                failed.UpdateState("sending", "");
                failed.UpdateState("rejected", "Teacher rejected");
                if (TrayLogic.ShouldRequestAgainAfterSubmitError("rejected"))
                {
                    failed.SetRequestAgain(true);
                }
                failed.SetError("submit-error-other");
                if (!ValidateRequestWindow(spanish, "failed-rejected", failed, app, "rejected", true, "Teacher rejected", "submit-error-other"))
                {
                    return false;
                }
            }
            finally
            {
                if (!failed.IsDisposed) { failed.Dispose(); }
            }

            RequestWindow oldError = new RequestWindow(spanish);
            try
            {
                oldError.ResetForApp(app);
                oldError.UpdateState("blocked", "");
                oldError.SetError("submit-error-no-connection");
                oldError.UpdateState("pending", "");
                oldError.UpdateState("blocked", "");
                if (!ValidateRequestWindow(spanish, "old-error-cleared", oldError, app, "blocked", false, "", ""))
                {
                    return false;
                }
            }
            finally
            {
                if (!oldError.IsDisposed) { oldError.Dispose(); }
            }
            return true;
        }

        private static List<CountdownRow> BuildCountdownRows(int count, bool spanish, DateTime now)
        {
            List<CountdownRow> rows = new List<CountdownRow>();
            for (int i = 0; i < count; i++)
            {
                CountdownRow row = new CountdownRow();
                row.DisplayName = "Program " + (i + 1);
                row.App = SampleApp(row.DisplayName);
                row.App.ProductName = "PROGRAM " + (i + 1);
                row.App.BinaryName = "program" + (i + 1) + ".exe";
                row.DeadlineUtc = now.AddSeconds(120 - i * 5);
                int mode = i % 5;
                if (mode == 0)
                {
                    row.State = "blocked";
                }
                else if (mode == 1)
                {
                    row.State = "pending";
                }
                else if (mode == 2)
                {
                    row.State = "unsigned";
                }
                else if (mode == 3)
                {
                    row.State = "already-allowed";
                }
                else
                {
                    row.State = "approved";
                }
                CountdownButtonInfo info = TrayLogic.GetCountdownButton(row.State, true, spanish);
                row.ButtonKind = info.Kind;
                row.ButtonTextKey = info.TextKey;
                rows.Add(row);
            }
            return rows;
        }

        private static bool ValidateCountdownLayout(bool spanish, string state, CountdownWindow window,
            List<CountdownRow> rows, DateTime now)
        {
            if (window.TopMost) { return Fail(spanish, state, "window", "TopMost must be false"); }
            if (!window.UsesTopMostStyle) { return Fail(spanish, state, "window", "WS_EX_TOPMOST must be set"); }
            if (window.FormBorderStyle != FormBorderStyle.FixedDialog) { return Fail(spanish, state, "window", "must be FixedDialog"); }
            if (window.MaximizeBox) { return Fail(spanish, state, "window", "must not be maximizable"); }
            if (!window.KeepsFocusOnShow)
            {
                return Fail(spanish, state, "window", "ShowWithoutActivation must be true");
            }
            Control heading = FindControl(window, "heading");
            Control intro = FindControl(window, "intro");
            Panel scroll = window.ScrollPanel;
            if (heading == null || intro == null || scroll == null) { return Fail(spanish, state, "controls", "missing countdown window controls"); }
            if (!((Label)heading).Font.Bold) { return Fail(spanish, state, "heading", "heading must be bold"); }
            if (!string.Equals(heading.Text.Replace("\n", " "), TrayLogic.Text("countdown-title", spanish), StringComparison.Ordinal))
            {
                return Fail(spanish, state, "heading", "unexpected heading text");
            }
            if (!string.Equals(intro.Text.Replace("\n", " "), TrayLogic.Text("countdown-header", spanish), StringComparison.Ordinal))
            {
                return Fail(spanish, state, "intro", "unexpected fixed text");
            }
            if (!scroll.AutoScroll) { return Fail(spanish, state, "scroll", "AutoScroll must be active"); }
            if (scroll.AutoScrollMinSize.Width != 0) { return Fail(spanish, state, "scroll", "must not scroll horizontally"); }

            List<Control> topControls = new List<Control>();
            topControls.Add(heading);
            topControls.Add(intro);
            topControls.Add(scroll);
            if (!CheckBoundsAndOverlap(spanish, state, window, topControls, true)) { return false; }
            for (int i = 0; i < topControls.Count; i++)
            {
                if (!CheckTextFits(spanish, state, topControls[i])) { return false; }
            }

            List<Control> rowControls = new List<Control>();
            for (int i = 0; i < scroll.Controls.Count; i++)
            {
                rowControls.Add(scroll.Controls[i]);
            }
            if (rowControls.Count != rows.Count * 3)
            {
                return Fail(spanish, state, "scroll", "row controls expected " + (rows.Count * 3) + " and there are " + rowControls.Count);
            }
            if (!CheckBoundsAndOverlap(spanish, state, scroll, rowControls, false)) { return false; }
            for (int i = 0; i < rowControls.Count; i++)
            {
                if (!CheckTextFits(spanish, state, rowControls[i])) { return false; }
            }

            DateTime nearest = DateTime.MaxValue;
            for (int i = 0; i < rows.Count; i++)
            {
                if (rows[i].DeadlineUtc < nearest) { nearest = rows[i].DeadlineUtc; }
                Control timeLabel = FindControl(scroll, "rowTime" + i);
                if (timeLabel == null) { return Fail(spanish, state, "rowTime" + i, "missing time label"); }
                string expectedTime = TrayLogic.FormatCountdown(rows[i].DeadlineUtc > now ? rows[i].DeadlineUtc - now : TimeSpan.Zero);
                if (!string.Equals(timeLabel.Text, expectedTime, StringComparison.Ordinal))
                {
                    return Fail(spanish, state, "rowTime" + i, "expected time '" + expectedTime + "' got '" + timeLabel.Text + "'");
                }
                Control nameLabel = FindControl(scroll, "rowName" + i);
                if (nameLabel == null) { return Fail(spanish, state, "rowName" + i, "missing row name"); }
                bool hasButton = !string.Equals(rows[i].ButtonKind, "none", StringComparison.OrdinalIgnoreCase);
                if (hasButton)
                {
                    Control button = FindControl(scroll, "rowButton" + i);
                    if (button == null) { return Fail(spanish, state, "rowButton" + i, "missing row button"); }
                    string buttonText = TrayLogic.Text(rows[i].ButtonTextKey, spanish);
                    if (!string.Equals(button.Text, buttonText, StringComparison.Ordinal))
                    {
                        return Fail(spanish, state, "rowButton" + i, "expected text '" + buttonText + "' got '" + button.Text + "'");
                    }
                }
                else
                {
                    Control cannot = FindControl(scroll, "rowCannot" + i);
                    if (cannot == null) { return Fail(spanish, state, "rowCannot" + i, "missing not-requestable text"); }
                    string cannotText = TrayLogic.Text(rows[i].ButtonTextKey, spanish);
                    if (!string.Equals(cannot.Text.Replace("\n", " "), cannotText, StringComparison.Ordinal))
                    {
                        return Fail(spanish, state, "rowCannot" + i, "expected text '" + cannotText + "' got '" + cannot.Text + "'");
                    }
                }
            }
            if (rows.Count > 0)
            {
                string expectedTitle = TrayLogic.FormatCountdownWindowTitle(TrayLogic.FormatCountdown(nearest > now ? nearest - now : TimeSpan.Zero), spanish);
                if (!string.Equals(window.Text, expectedTitle, StringComparison.Ordinal))
                {
                    return Fail(spanish, state, "window", "expected title '" + expectedTitle + "' got '" + window.Text + "'");
                }
            }
            return true;
        }

        private static bool TestCountdownWindow(bool spanish, int usableHeight, List<int> counts)
        {
            DateTime now = new DateTime(2026, 1, 1, 12, 0, 0, DateTimeKind.Utc);
            for (int c = 0; c < counts.Count; c++)
            {
                int count = counts[c];
                if (count < 1) { continue; }
                string stateLabel = "countdown-" + count;
                List<CountdownRow> rows = BuildCountdownRows(count, spanish, now);
                CountdownWindow window = new CountdownWindow(spanish, usableHeight, delegate(AppTarget target) { });
                bool disposed = false;
                try
                {
                    window.SetRows(rows);
                    window.UpdateTime(now);
                    if (!ValidateCountdownLayout(spanish, stateLabel, window, rows, now)) { return false; }
                    int maxHeight = (int)Math.Floor(usableHeight * 0.6);
                    if (window.Height > maxHeight)
                    {
                        return Fail(spanish, stateLabel, "window", "height " + window.Height + " exceeds 60% of " + usableHeight);
                    }
                    Panel scroll = window.ScrollPanel;
                    if (count == 12)
                    {
                        if (scroll.AutoScrollMinSize.Height <= scroll.ClientSize.Height)
                        {
                            return Fail(spanish, stateLabel, "scroll", "with 12 rows the content must exceed the visible area");
                        }
                    }
                    else if (scroll.AutoScrollMinSize.Height > scroll.ClientSize.Height)
                    {
                        return Fail(spanish, stateLabel, "scroll", "with " + count + " rows vertical scrolling should not be needed");
                    }

                    Control firstBefore = scroll.Controls.Count > 0 ? scroll.Controls[0] : null;
                    window.UpdateTime(now.AddSeconds(5));
                    if (firstBefore != null && (scroll.Controls.Count == 0 || scroll.Controls[0] != firstBefore))
                    {
                        return Fail(spanish, stateLabel, "scroll", "time update rebuilt the rows");
                    }
                    for (int i = 0; i < rows.Count; i++)
                    {
                        Control timeLabel = FindControl(scroll, "rowTime" + i);
                        string expectedTime = TrayLogic.FormatCountdown(rows[i].DeadlineUtc > now.AddSeconds(5) ? rows[i].DeadlineUtc - now.AddSeconds(5) : TimeSpan.Zero);
                        if (timeLabel == null || !string.Equals(timeLabel.Text, expectedTime, StringComparison.Ordinal))
                        {
                            return Fail(spanish, stateLabel, "rowTime" + i, "time did not update without rebuilding");
                        }
                    }
                    if (count == 1)
                    {
                        List<CountdownRow> changed = new List<CountdownRow>();
                        CountdownRow changedRow = new CountdownRow();
                        changedRow.App = rows[0].App;
                        changedRow.DisplayName = rows[0].DisplayName;
                        changedRow.DeadlineUtc = rows[0].DeadlineUtc;
                        changedRow.State = "pending";
                        CountdownButtonInfo changedInfo = TrayLogic.GetCountdownButton(changedRow.State, true, spanish);
                        changedRow.ButtonKind = changedInfo.Kind;
                        changedRow.ButtonTextKey = changedInfo.TextKey;
                        changed.Add(changedRow);
                        window.SetRows(changed);
                        window.UpdateTime(now);
                        if (firstBefore != null && !firstBefore.IsDisposed)
                        {
                            return Fail(spanish, stateLabel, "scroll", "removed controls were not disposed");
                        }
                    }
                    window.Dispose();
                    disposed = true;
                    if (!window.IsDisposed) { return Fail(spanish, stateLabel, "window", "window was not disposed"); }
                }
                finally
                {
                    if (!disposed && !window.IsDisposed) { window.Dispose(); }
                }
            }
            return true;
        }

        private static bool TestCountdownLayoutRefresh(bool spanish, int usableHeight)
        {
            DateTime now = new DateTime(2026, 1, 1, 12, 0, 0, DateTimeKind.Utc);
            CountdownWindow window = new CountdownWindow(spanish, usableHeight, delegate(AppTarget target) { });
            try
            {
                IntPtr handle = window.Handle;
                if (handle == IntPtr.Zero || !window.IsHandleCreated)
                {
                    return Fail(spanish, "scroll-refresh", "window", "could not create a window handle");
                }
                Panel scroll = window.ScrollPanel;
                List<int> layoutHeights = new List<int>();
                bool recording = false;
                scroll.Layout += delegate(object s, LayoutEventArgs e)
                {
                    if (recording) { layoutHeights.Add(scroll.AutoScrollMinSize.Height); }
                };
                List<CountdownRow> rows5 = BuildCountdownRows(5, spanish, now);
                List<CountdownRow> rows12 = BuildCountdownRows(12, spanish, now);
                window.SetRows(rows5);
                window.UpdateTime(now);

                layoutHeights.Clear();
                recording = true;
                window.SetRows(rows12);
                recording = false;
                int height12 = scroll.AutoScrollMinSize.Height;
                if (!layoutHeights.Contains(height12))
                {
                    return Fail(spanish, "scroll-refresh", "scroll", "no Layout event with the new AutoScrollMinSize after 5 to 12 rows");
                }

                layoutHeights.Clear();
                recording = true;
                window.SetRows(rows5);
                recording = false;
                int height5 = scroll.AutoScrollMinSize.Height;
                if (!layoutHeights.Contains(height5))
                {
                    return Fail(spanish, "scroll-refresh", "scroll", "no Layout event with the new AutoScrollMinSize after 12 to 5 rows");
                }
                window.UpdateTime(now);
                return true;
            }
            finally
            {
                if (!window.IsDisposed) { window.Dispose(); }
            }
        }

        private static void InvokeOnFormClosing(CountdownWindow window, FormClosingEventArgs args)
        {
            MethodInfo method = typeof(CountdownWindow).GetMethod("OnFormClosing", BindingFlags.Instance | BindingFlags.NonPublic);
            if (method == null) { throw new InvalidOperationException("missing OnFormClosing"); }
            method.Invoke(window, new object[] { args });
        }

        private static bool TestCountdownClose(bool spanish, int usableHeight)
        {
            CountdownWindow window = new CountdownWindow(spanish, usableHeight, delegate(AppTarget target) { });
            try
            {
                FormClosingEventArgs userArgs = new FormClosingEventArgs(CloseReason.UserClosing, false);
                InvokeOnFormClosing(window, userArgs);
                if (!userArgs.Cancel) { return Fail(spanish, "close", "window", "X must cancel closing"); }
                if (window.IsDisposed) { return Fail(spanish, "close", "window", "X must not close the window"); }
                if (window.WindowState != FormWindowState.Minimized) { return Fail(spanish, "close", "window", "X must minimize the window"); }
                FormClosingEventArgs shutdownArgs = new FormClosingEventArgs(CloseReason.WindowsShutDown, false);
                InvokeOnFormClosing(window, shutdownArgs);
                if (shutdownArgs.Cancel) { return Fail(spanish, "close", "window", "WindowsShutDown must not be cancelled"); }
            }
            finally
            {
                if (!window.IsDisposed) { window.Dispose(); }
            }

            CountdownWindow codeWindow = new CountdownWindow(spanish, usableHeight, delegate(AppTarget target) { });
            try
            {
                codeWindow.CloseByCode();
                if (!codeWindow.IsDisposed) { return Fail(spanish, "close", "window", "close by code must close the window"); }
            }
            finally
            {
                if (!codeWindow.IsDisposed) { codeWindow.Dispose(); }
            }

            CountdownWindow handleWindow = new CountdownWindow(spanish, usableHeight, delegate(AppTarget target) { });
            try
            {
                IntPtr handle = handleWindow.Handle;
                if (handle == IntPtr.Zero || !handleWindow.IsHandleCreated)
                {
                    return Fail(spanish, "close", "window", "could not create a window handle");
                }
                handleWindow.CloseByCode();
                if (!handleWindow.IsDisposed)
                {
                    return Fail(spanish, "close", "window", "close by code with a handle must close the window");
                }
            }
            finally
            {
                if (!handleWindow.IsDisposed) { handleWindow.Dispose(); }
            }
            return true;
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
        // menu, balloon and recent blocks belong to the UI thread, so the watcher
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
        private readonly Dictionary<string, DateTime> _approvedAtUtc = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);
        private DateTime? _graceWrittenAtUtc = null;
        private NativeConfig _nativeConfig;
        private List<GraceEntry> _graceEntries = new List<GraceEntry>();
        private List<PendingRequest> _pendingRequests;
        private readonly List<string> _sendingKeys = new List<string>();
        private readonly List<string> _serverNeverApprovableKeys = new List<string>();
        private RequestWindow _requestWindow;
        private CountdownWindow _countdownWindow;
        private AppTarget _lastNoticeApp;
        private DateTime _lastSelfCheckUtc = DateTime.MinValue;
        private bool _restarting = false;
        private int _appControlReadFailures = 0;
        private int _graceReadFailures = 0;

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
            GraceFileReadResult initialGrace = TrayStateReader.ReadGraceEntries(root, _ownSid);
            if (string.Equals(initialGrace.Outcome, "ok", StringComparison.Ordinal) && initialGrace.Entries != null)
            {
                _graceEntries = initialGrace.Entries;
                _graceWrittenAtUtc = initialGrace.WrittenAtUtc;
            }

            _menu = new ContextMenuStrip();
            _notifyIcon = new NotifyIcon();
            _notifyIcon.Icon = Brand.CreateIcon(SystemInformation.SmallIconSize);
            if (_notifyIcon.Icon == null) { _notifyIcon.Icon = SystemIcons.Application; }
            _notifyIcon.Text = Brand.Name;
            _notifyIcon.ContextMenuStrip = _menu;
            bool active = _state != null && _state.FeatureAvailable;
            _notifyIcon.Visible = active;
            _notifyIcon.DoubleClick += OnTrayDoubleClick;
            _notifyIcon.BalloonTipClicked += OnBalloonTipClicked;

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

        private AppStateContext BuildAppStateContext()
        {
            AppStateContext context = new AppStateContext();
            context.State = _state;
            context.Requests = _pendingRequests == null ? new List<PendingRequest>() : _pendingRequests;
            context.RecentBlocks = _recentBlocks;
            context.GraceEntries = _graceEntries == null ? new List<GraceEntry>() : _graceEntries;
            context.SendingKeys = _sendingKeys;
            context.ServerNeverApprovableKeys = _serverNeverApprovableKeys;
            context.ApprovedAtUtc = _approvedAtUtc;
            context.GraceWrittenAtUtc = _graceWrittenAtUtc;
            return context;
        }

        private string ComputeAppState(AppTarget app)
        {
            return TrayLogic.GetAppState(app, BuildAppStateContext());
        }

        private bool IsRequestWindowOpen()
        {
            RequestWindow window = _requestWindow;
            return window != null && !window.IsDisposed && window.Visible;
        }

        private string GetVisibleRequestKey()
        {
            RequestWindow window = _requestWindow;
            if (window == null || window.IsDisposed || !window.Visible || window.CurrentApp == null) { return null; }
            return TrayLogic.GetAppKey(window.CurrentApp);
        }

        private string GetRequestWindowRelation(AppTarget app)
        {
            RequestWindow window = _requestWindow;
            if (window == null || window.IsDisposed || !window.Visible || window.CurrentApp == null) { return "closed"; }
            return string.Equals(TrayLogic.GetAppKey(window.CurrentApp), TrayLogic.GetAppKey(app), StringComparison.OrdinalIgnoreCase)
                ? "same"
                : "other";
        }

        private static bool ContainsKey(List<string> keys, string key)
        {
            for (int i = 0; i < keys.Count; i++)
            {
                if (string.Equals(keys[i] ?? "", key ?? "", StringComparison.OrdinalIgnoreCase)) { return true; }
            }
            return false;
        }

        private void OnTrayDoubleClick(object sender, EventArgs e)
        {
            bool active = _state != null && _state.FeatureAvailable;
            bool free = active && string.Equals(_state.State, "free", StringComparison.OrdinalIgnoreCase);
            DoubleClickAction action = TrayLogic.DecideDoubleClick(BuildAppStateContext(), free, IsSpanish());
            if (string.Equals(action.Kind, "open", StringComparison.Ordinal) && action.App != null)
            {
                OpenRequest(action.App);
            }
            else if (string.Equals(action.Kind, "notice", StringComparison.Ordinal) && action.Notice != null)
            {
                ShowNotice(action.Notice, null);
            }
        }

        private void OnBalloonTipClicked(object sender, EventArgs e)
        {
            AppTarget app = _lastNoticeApp;
            if (app != null) { OpenRequest(app); }
        }

        private void OnTimerTick(object sender, EventArgs e)
        {
            try
            {
                StudentAppState previousState = _state;
                AppControlReadResult appRead = TrayStateReader.ReadAppControl(_root);
                TrayFileReadDecision appDecision = TrayLogic.DecideTrayFileRead(
                    "app-control", appRead.Outcome, _appControlReadFailures, _state != null);
                _appControlReadFailures = appDecision.Failures;
                if (string.Equals(appDecision.Action, "use", StringComparison.Ordinal) && appRead.State != null)
                {
                    _state = appRead.State;
                }
                else if (string.Equals(appDecision.Action, "empty", StringComparison.Ordinal))
                {
                    _state = new StudentAppState();
                }
                Dictionary<string, DateTime> updatedApprovals = TrayLogic.UpdateApprovalMemory(
                    _approvedAtUtc, previousState, _state, appRead.WrittenAtUtc);
                _approvedAtUtc.Clear();
                foreach (KeyValuePair<string, DateTime> pair in updatedApprovals)
                {
                    _approvedAtUtc[pair.Key] = pair.Value;
                }
                if (_state != null && !string.IsNullOrEmpty(_state.RestrictedGroupSid) && !Program.IsCurrentUserMember(_state.RestrictedGroupSid))
                {
                    ExitThread();
                    return;
                }
                _nativeConfig = TrayStateReader.LoadNativeConfig(_root);
                GraceFileReadResult graceRead = TrayStateReader.ReadGraceEntries(_root, _ownSid);
                TrayFileReadDecision graceDecision = TrayLogic.DecideTrayFileRead(
                    "grace", graceRead.Outcome, _graceReadFailures, _graceEntries != null);
                _graceReadFailures = graceDecision.Failures;
                if (string.Equals(graceDecision.Action, "use", StringComparison.Ordinal) && graceRead.Entries != null)
                {
                    _graceEntries = graceRead.Entries;
                    _graceWrittenAtUtc = graceRead.WrittenAtUtc;
                }
                else if (string.Equals(graceDecision.Action, "empty", StringComparison.Ordinal))
                {
                    _graceEntries = new List<GraceEntry>();
                    _graceWrittenAtUtc = null;
                }
                DrainBlockEvents();
                DrainHttpResults();
                DateTime now = DateTime.UtcNow;
                ApplyRequestTick(now);
                QueueNextStatusPoll(now);
                if ((now - _lastSelfCheckUtc).TotalSeconds >= 2)
                {
                    _lastSelfCheckUtc = now;
                    CheckForSelfRestart();
                    if (_restarting) { return; }
                }
                RefreshUi();
            }
            catch { }
        }

        private void ApplyRequestTick(DateTime now)
        {
            if (_pendingRequests == null) { _pendingRequests = new List<PendingRequest>(); }
            RequestBatchResult batch = TrayLogic.ApplyTick(_pendingRequests, _state, now);
            if (batch.Changed)
            {
                _pendingRequests = batch.Requests;
                TrayStateReader.SavePendingRequests(_pendingRequests);
            }
            ShowRequestNotices(batch.Notices);
        }

        private void ShowRequestNotices(List<RequestNotice> notices)
        {
            if (notices == null) { return; }
            bool spanish = IsSpanish();
            for (int i = 0; i < notices.Count; i++)
            {
                RequestNotice notice = notices[i];
                if (notice == null) { continue; }
                NoticeText text = TrayLogic.ComposeNotice(notice.Kind, notice.AppName, notice.Note, spanish);
                if (string.IsNullOrEmpty(text.Title) && string.IsNullOrEmpty(text.Text)) { continue; }
                ShowNotice(text, TrayLogic.TargetFromNotice(notice));
            }
        }

        private void ShowNotice(NoticeText text, AppTarget app)
        {
            if (text == null) { return; }
            if (string.IsNullOrEmpty(text.Title) && string.IsNullOrEmpty(text.Text)) { return; }
            _lastNoticeApp = app;
            try { _notifyIcon.ShowBalloonTip(5000, text.Title, text.Text, ToolTipIcon.Info); } catch { }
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
            bool teardownStarted = false;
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
                teardownStarted = true;
                _timer.Stop();
                CloseRequestWindowByCode();
                CloseCountdownWindowByCode();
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
            catch
            {
                if (teardownStarted)
                {
                    try { ExitThread(); } catch { }
                }
                else
                {
                    _restarting = false;
                }
            }
        }

        private void RefreshUi()
        {
            bool active = _state != null && _state.FeatureAvailable;
            _notifyIcon.Visible = active;
            if (!active)
            {
                CloseRequestWindowByCode();
                CloseCountdownWindowByCode();
            }
            RebuildMenu();
            RefreshRequestWindow();
            UpdateCountdownWindow(DateTime.UtcNow);
        }

        private string ComputeMenuSignature(List<MenuLine> lines)
        {
            StringBuilder builder = new StringBuilder();
            if (lines != null)
            {
                for (int i = 0; i < lines.Count; i++)
                {
                    MenuLine line = lines[i];
                    builder.Append(line.Kind ?? "");
                    builder.Append("\u001f");
                    builder.Append(line.Text ?? "");
                    builder.Append("\u001f");
                    if (line.App != null)
                    {
                        builder.Append(TrayLogic.GetAppKey(line.App));
                        builder.Append("\u001f");
                        builder.Append(line.App.DisplayName ?? "");
                    }
                    builder.Append("|");
                }
            }
            return builder.ToString();
        }

        private void RebuildMenu()
        {
            if (_menu.Visible) { return; }
            bool active = _state != null && _state.FeatureAvailable;
            bool free = active && string.Equals(_state.State, "free", StringComparison.OrdinalIgnoreCase);
            List<MenuLine> lines = TrayLogic.BuildMenu(BuildAppStateContext(), free, IsSpanish());
            string sig = ComputeMenuSignature(lines);
            if (string.Equals(sig, _menuSignature, StringComparison.Ordinal)) { return; }
            _menuSignature = sig;
            _menu.Items.Clear();
            for (int i = 0; i < lines.Count; i++)
            {
                MenuLine line = lines[i];
                if (string.Equals(line.Kind, "separator", StringComparison.Ordinal))
                {
                    _menu.Items.Add(new ToolStripSeparator());
                    continue;
                }
                ToolStripMenuItem item = new ToolStripMenuItem(line.Text ?? "");
                if (string.Equals(line.Kind, "app", StringComparison.Ordinal) && line.App != null)
                {
                    AppTarget captured = line.App;
                    item.Click += delegate(object s, EventArgs e) { OpenRequest(captured); };
                }
                else
                {
                    item.Enabled = false;
                }
                _menu.Items.Add(item);
            }
        }

        private void OpenRequest(AppTarget app)
        {
            if (app == null) { return; }
            AppTarget normalized = TrayLogic.CopyTarget(app);
            normalized.BinaryName = TrayLogic.ResolveTargetBinary(normalized, _pendingRequests, _recentBlocks);
            bool isOpen = IsRequestWindowOpen();
            bool sameApp = isOpen && _requestWindow.CurrentApp != null &&
                string.Equals(TrayLogic.GetAppKey(_requestWindow.CurrentApp), TrayLogic.GetAppKey(normalized), StringComparison.OrdinalIgnoreCase);
            bool formVisibleEditable = isOpen && _requestWindow.IsFormVisibleAndEditable;
            bool hasReason = isOpen && !string.IsNullOrWhiteSpace(_requestWindow.ReasonText);
            string decision = TrayLogic.DecideOpenRequest(isOpen, sameApp, formVisibleEditable, hasReason);
            if (string.Equals(decision, "keep", StringComparison.Ordinal))
            {
                BringRequestWindowToFront();
                return;
            }
            if (string.Equals(decision, "same", StringComparison.Ordinal))
            {
                RefreshRequestWindow();
                BringRequestWindowToFront();
                return;
            }
            RequestWindow window = _requestWindow;
            if (window == null || window.IsDisposed)
            {
                window = new RequestWindow(IsSpanish());
                window.SubmitRequested += OnRequestWindowSubmitRequested;
                window.FormClosed += OnRequestWindowFormClosed;
                _requestWindow = window;
            }
            window.ResetForApp(normalized);
            RefreshRequestWindow();
            if (!window.Visible)
            {
                window.StartPosition = FormStartPosition.CenterScreen;
                window.Show();
            }
            BringRequestWindowToFront();
        }

        private void BringRequestWindowToFront()
        {
            RequestWindow window = _requestWindow;
            if (window == null || window.IsDisposed || !window.Visible) { return; }
            try
            {
                window.TopMost = true;
                window.BringToFront();
                window.Activate();
            }
            catch { }
        }

        private void OnRequestWindowSubmitRequested(object sender, EventArgs e)
        {
            RequestWindow window = sender as RequestWindow;
            if (window == null || window.IsDisposed) { return; }
            SubmitRequest(window.CurrentApp, window.ReasonText);
        }

        private void OnRequestWindowFormClosed(object sender, FormClosedEventArgs e)
        {
            if (object.ReferenceEquals(_requestWindow, sender)) { _requestWindow = null; }
        }

        private void RefreshRequestWindow()
        {
            RequestWindow window = _requestWindow;
            if (window == null || window.IsDisposed) { return; }
            AppTarget app = window.CurrentApp;
            if (app == null) { return; }
            string state = ComputeAppState(app);
            string note = "";
            PendingRequest request = TrayLogic.FindRequest(_pendingRequests, TrayLogic.GetAppKey(app));
            if (request != null) { note = request.ResolutionNote ?? ""; }
            window.UpdateState(state, note);
        }

        private void CloseRequestWindowByCode()
        {
            RequestWindow window = _requestWindow;
            _requestWindow = null;
            if (window != null && !window.IsDisposed)
            {
                try { window.Close(); } catch { }
                try { if (!window.IsDisposed) { window.Dispose(); } } catch { }
            }
        }

        private void OnCountdownWindowFormClosed(object sender, FormClosedEventArgs e)
        {
            if (object.ReferenceEquals(_countdownWindow, sender)) { _countdownWindow = null; }
        }

        private void CloseCountdownWindowByCode()
        {
            CountdownWindow window = _countdownWindow;
            _countdownWindow = null;
            if (window != null && !window.IsDisposed)
            {
                try { window.CloseByCode(); } catch { }
                try { if (!window.IsDisposed) { window.Dispose(); } } catch { }
            }
        }

        private int GetUsableScreenHeight()
        {
            try
            {
                Screen screen = Screen.PrimaryScreen;
                if (screen != null) { return screen.WorkingArea.Height; }
            }
            catch { }
            return 768;
        }

        private void UpdateCountdownWindow(DateTime now)
        {
            bool active = _state != null && _state.FeatureAvailable;
            bool free = active && string.Equals(_state.State, "free", StringComparison.OrdinalIgnoreCase);
            if (!active || free || _graceEntries == null || _graceEntries.Count == 0)
            {
                CloseCountdownWindowByCode();
                return;
            }
            AppStateContext context = BuildAppStateContext();
            List<CountdownRow> rows = new List<CountdownRow>();
            for (int i = 0; i < _graceEntries.Count; i++)
            {
                GraceEntry entry = _graceEntries[i];
                if (entry == null) { continue; }
                AppTarget target = TrayLogic.TargetFromGrace(entry);
                string state = TrayLogic.GetAppState(target, context);
                CountdownButtonInfo info = TrayLogic.GetCountdownButton(state, entry.Requestable, IsSpanish());
                CountdownRow row = new CountdownRow();
                row.App = target;
                row.DisplayName = TrayLogic.GetTargetDisplayName(target);
                row.DeadlineUtc = entry.DeadlineUtc;
                row.State = state;
                row.ButtonKind = info.Kind;
                row.ButtonTextKey = info.TextKey;
                rows.Add(row);
            }
            CountdownWindow window = _countdownWindow;
            if (window == null || window.IsDisposed)
            {
                window = new CountdownWindow(IsSpanish(), GetUsableScreenHeight(), delegate(AppTarget app) { OpenRequest(app); });
                window.FormClosed += OnCountdownWindowFormClosed;
                _countdownWindow = window;
                window.SetRows(rows);
                window.UpdateTime(now);
                window.Show();
            }
            else
            {
                window.SetRows(rows);
                window.UpdateTime(now);
                if (!window.Visible) { window.Show(); }
            }
        }

        private void SubmitRequest(AppTarget app, string reason)
        {
            if (app == null) { return; }
            string key = TrayLogic.GetAppKey(app);
            if (ContainsKey(_sendingKeys, key)) { return; }
            _sendingKeys.Add(key);
            if (_requestWindow != null && !_requestWindow.IsDisposed) { _requestWindow.SetError(""); }
            RefreshRequestWindow();
            AppTarget appCopy = TrayLogic.CopyTarget(app);
            string body = TrayLogic.BuildRequestBodyJson(
                appCopy.PublisherName,
                appCopy.ProductName,
                TrayLogic.GetTargetDisplayName(appCopy),
                appCopy.BinaryName,
                reason ?? "",
                TrayLogic.DefaultClientVersion());
            BlockInfo block = new BlockInfo();
            block.PublisherName = appCopy.PublisherName;
            block.ProductName = appCopy.ProductName;
            block.BinaryName = appCopy.BinaryName;
            block.DisplayName = TrayLogic.GetTargetDisplayName(appCopy);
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
            DateTime now = DateTime.UtcNow;
            for (int i = 0; i < submits.Count; i++)
            {
                CompletedSubmit completed = submits[i];
                BlockInfo block = completed.Block;
                SubmitResult result = completed.Result;
                if (block == null || result == null) { continue; }
                AppTarget app = TrayLogic.TargetFromBlock(block);
                string key = TrayLogic.GetAppKey(app);
                for (int k = _sendingKeys.Count - 1; k >= 0; k--)
                {
                    if (string.Equals(_sendingKeys[k] ?? "", key, StringComparison.OrdinalIgnoreCase)) { _sendingKeys.RemoveAt(k); }
                }
                string relation = GetRequestWindowRelation(app);
                SubmitOutcome outcome = TrayLogic.DecideSubmitOutcome(result.Kind, relation);
                if (outcome.RememberNeverApprovable && !ContainsKey(_serverNeverApprovableKeys, key))
                {
                    _serverNeverApprovableKeys.Add(key);
                }
                if (_pendingRequests == null) { _pendingRequests = new List<PendingRequest>(); }
                RequestBatchResult batch = TrayLogic.ApplySubmitResult(
                    _pendingRequests,
                    block.PublisherName,
                    block.ProductName,
                    block.DisplayName,
                    block.BinaryName,
                    result,
                    now);
                if (batch.Changed)
                {
                    _pendingRequests = batch.Requests;
                    TrayStateReader.SavePendingRequests(_pendingRequests);
                }
                if (string.Equals(relation, "same", StringComparison.Ordinal) && outcome.UpdateWindow)
                {
                    if (!outcome.ShowFormError && _requestWindow != null && !_requestWindow.IsDisposed)
                    {
                        _requestWindow.ClearReason();
                    }
                    RefreshRequestWindow();
                    if (outcome.ShowFormError && _requestWindow != null && !_requestWindow.IsDisposed)
                    {
                        string failureState = ComputeAppState(app);
                        if (TrayLogic.ShouldRequestAgainAfterSubmitError(failureState))
                        {
                            _requestWindow.SetRequestAgain(true);
                        }
                        _requestWindow.SetError(TrayLogic.GetSubmitErrorKey(result.Kind));
                    }
                }
                if (!string.IsNullOrEmpty(outcome.NoticeKind))
                {
                    NoticeText notice = TrayLogic.ComposeNotice(outcome.NoticeKind, TrayLogic.GetTargetDisplayName(app), "", IsSpanish());
                    ShowNotice(notice, app);
                }
            }
            if (polls.Count > 0)
            {
                try
                {
                    for (int i = 0; i < polls.Count; i++)
                    {
                        CompletedStatusPoll poll = polls[i];
                        if (_pendingRequests == null) { break; }
                        RequestBatchResult batch;
                        string kind = poll.Result == null ? "http-failure" : (poll.Result.Kind ?? "");
                        DateTime completedAt = poll.CompletedAtUtc == DateTime.MinValue ? now : poll.CompletedAtUtc;
                        if (string.Equals(kind, "network-failure", StringComparison.OrdinalIgnoreCase))
                        {
                            batch = TrayLogic.ApplyNetworkFailure(_pendingRequests, GetVisibleRequestKey(), completedAt, poll.RequestId);
                        }
                        else
                        {
                            RequestPollResult result = poll.Result ?? new RequestPollResult();
                            if (string.IsNullOrEmpty(result.Kind)) { result.Kind = "http-failure"; }
                            batch = TrayLogic.ApplyPollResult(_pendingRequests, poll.RequestId, result, completedAt);
                        }
                        if (batch.Changed)
                        {
                            _pendingRequests = batch.Requests;
                            TrayStateReader.SavePendingRequests(_pendingRequests);
                        }
                        ShowRequestNotices(batch.Notices);
                    }
                }
                finally
                {
                    _pollInFlight = false;
                }
            }
        }

        private void QueueNextStatusPoll(DateTime now)
        {
            if (_pollInFlight || _pendingRequests == null || _pendingRequests.Count == 0) { return; }
            PendingRequest next = TrayLogic.SelectNextPoll(_pendingRequests, GetVisibleRequestKey(), now);
            if (next == null || string.IsNullOrEmpty(next.RequestId)) { return; }
            next.LastCheckedUtc = now;
            TrayStateReader.SavePendingRequests(_pendingRequests);
            string requestId = next.RequestId;
            NativeConfig configSnapshot = _nativeConfig;
            _pollInFlight = true;
            ThreadPool.QueueUserWorkItem(delegate(object unused)
            {
                CompletedStatusPoll poll;
                try
                {
                    RequestPollResult status = TrayHttp.GetStatus(configSnapshot, requestId);
                    poll = new CompletedStatusPoll();
                    poll.RequestId = requestId;
                    poll.Result = status ?? TrayLogic.InterpretStatusResponse(0, "");
                    poll.CompletedAtUtc = DateTime.UtcNow;
                }
                catch
                {
                    poll = new CompletedStatusPoll();
                    poll.RequestId = requestId;
                    poll.Result = TrayLogic.InterpretStatusResponse(0, "");
                    poll.CompletedAtUtc = DateTime.UtcNow;
                }
                lock (_httpResultsLock) { _completedPolls.Enqueue(poll); }
            });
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
                block.BinaryName = TrayLogic.ChooseBinaryName(info.PublisherName, info.ProductName, info.BinaryName, filePath);
                block.DisplayName = GetDisplayName(filePath, info.ProductName);
                block.FilePath = filePath;
                block.Fqbn = fqbn;
                block.Classification = classification;
                block.SeenAtUtc = DateTime.UtcNow;
                string key = TrayLogic.GetAppKey(TrayLogic.TargetFromBlock(block));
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
                List<BlockInfo> updated = TrayLogic.AddRecentBlock(_recentBlocks, block);
                _recentBlocks.Clear();
                _recentBlocks.AddRange(updated);
                if (showBalloon)
                {
                    AppTarget blockTarget = TrayLogic.TargetFromBlock(block);
                    string blockState = TrayLogic.GetAppState(blockTarget, BuildAppStateContext());
                    string noticeKind = TrayLogic.GetBlockNoticeKind(blockState);
                    NoticeText text = TrayLogic.ComposeNotice(noticeKind, block.DisplayName, "", IsSpanish());
                    ShowNotice(text, blockTarget);
                }
                RebuildMenu();
            }
            catch { }
        }

        private string GetDisplayName(string filePath, string productName)
        {
            string description = "";
            try
            {
                if (!string.IsNullOrEmpty(filePath) && File.Exists(filePath))
                {
                    FileVersionInfo version = FileVersionInfo.GetVersionInfo(filePath);
                    if (version != null && !string.IsNullOrWhiteSpace(version.FileDescription)) { description = version.FileDescription; }
                }
            }
            catch { }
            return TrayLogic.ChooseDisplayName(description, productName, filePath);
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
                CloseRequestWindowByCode();
                CloseCountdownWindowByCode();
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
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            if (args != null && args.Length >= 1 && string.Equals(args[0], "--self-test", StringComparison.OrdinalIgnoreCase))
            {
                if (args.Length < 2) { return 1; }
                return SelfTest.Run(args[1]) ? 0 : 1;
            }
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
